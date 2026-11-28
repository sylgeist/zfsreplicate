# test/test_dataset.rb
require 'test_helper'
require 'zfsreplicate/snapshot'
require 'zfsreplicate/dataset'
require 'zfsreplicate/executor'

ZFS_LIST_OUTPUT = <<~OUTPUT
  tank/vms@zfsreplicate-20260401-000000
  tank/vms@zfsreplicate-20260410-000000
  tank/vms@manual
  tank/vms@zfsreplicate-20260420-000000
OUTPUT

class MockExecutor
  attr_reader :last_cmd

  def initialize(response)
    @response = response
    @last_cmd = nil
  end

  def run(cmd)
    @last_cmd = cmd
    @response
  end
end

class RaisingExecutor
  def run(cmd)
    raise ZFSReplicate::ExecutorError, "dataset does not exist: #{cmd}"
  end
end

class TestDataset < Minitest::Test
  def setup
    @exec = MockExecutor.new(ZFS_LIST_OUTPUT)
    @ds = ZFSReplicate::Dataset.new('tank/vms', executor: @exec)
  end

  def test_snapshots_returns_parsed_list
    snaps = @ds.snapshots
    assert_equal 4, snaps.length
    assert_instance_of ZFSReplicate::Snapshot, snaps.first
    # -d 1 makes the "this dataset's snapshots only" depth explicit instead of
    # relying on newer OpenZFS implicit-depth behavior.
    assert_equal 'zfs list -t snapshot -d 1 -H -o name -s creation tank/vms',
                 @exec.last_cmd
  end

  def test_snapshots_are_sorted_oldest_first
    snaps = @ds.snapshots
    assert_equal 'manual', snaps[0].tag
    assert_equal 'zfsreplicate-20260401-000000', snaps[1].tag
    assert_equal 'zfsreplicate-20260410-000000', snaps[2].tag
    assert_equal 'zfsreplicate-20260420-000000', snaps[3].tag
  end

  def test_managed_snapshots_filters_by_prefix
    snaps = @ds.managed_snapshots(prefix: 'zfsreplicate')
    assert_equal 3, snaps.length
    assert snaps.none? { |s| s.tag == 'manual' }
  end

  def test_latest_snapshot_returns_most_recent
    latest = @ds.latest_snapshot(prefix: 'zfsreplicate')
    assert_equal 'zfsreplicate-20260420-000000', latest.tag
  end

  def test_snapshots_returns_empty_when_none
    exec = MockExecutor.new('')
    ds = ZFSReplicate::Dataset.new('tank/vms', executor: exec)
    assert_empty ds.snapshots
  end

  def test_exists_true_when_list_succeeds
    exec = MockExecutor.new("tank/vms\n")
    ds = ZFSReplicate::Dataset.new('tank/vms', executor: exec)
    assert ds.exists?
    assert_match /zfs list -H -o name tank\/vms/, exec.last_cmd
  end

  def test_exists_false_when_list_raises
    exec = RaisingExecutor.new
    ds = ZFSReplicate::Dataset.new('tank/missing', executor: exec)
    refute ds.exists?
  end

  # A transient SSH failure must not be read as "dataset does not exist" — the
  # replicator would then treat an existing destination as fresh and overwrite
  # it with a full recv -F.
  def test_exists_reraises_on_non_missing_errors
    exec = Object.new
    def exec.run(_cmd)
      raise ZFSReplicate::ExecutorError,
            'ssh exited with status 255: Connection reset by peer'
    end
    ds = ZFSReplicate::Dataset.new('backup/vms', executor: exec)
    assert_raises(ZFSReplicate::ExecutorError) { ds.exists? }
  end

  RECURSIVE_LIST = <<~OUTPUT
    tank/vms@zfsreplicate-20260420-000000
    tank/vms/child@zfsreplicate-20260420-000000
    tank/vms/child@manual
    tank/vms/child/grand@zfsreplicate-20260420-000000
    tank/vms/other@zfsreplicate-20260410-000000
  OUTPUT

  def test_descendants_with_snapshot_returns_relative_paths
    exec = MockExecutor.new(RECURSIVE_LIST)
    ds = ZFSReplicate::Dataset.new('tank/vms', executor: exec)
    got = ds.descendants_with_snapshot('zfsreplicate-20260420-000000')
    assert_equal ['', 'child', 'child/grand'], got
    assert_match(/zfs list -t snapshot -r -H -o name tank\/vms/, exec.last_cmd)
  end

  def test_create_snapshot_plain_by_default
    @ds.create_snapshot('tag1')
    assert_equal 'zfs snapshot tank/vms@tag1', @exec.last_cmd
  end

  def test_create_snapshot_recursive
    @ds.create_snapshot('tag1', recursive: true)
    assert_equal 'zfs snapshot -r tank/vms@tag1', @exec.last_cmd
  end

  def test_destroy_snapshot_plain_by_default
    @ds.destroy_snapshot('tag1')
    assert_equal 'zfs destroy tank/vms@tag1', @exec.last_cmd
  end

  def test_destroy_snapshot_recursive
    @ds.destroy_snapshot('tag1', recursive: true)
    assert_equal 'zfs destroy -r tank/vms@tag1', @exec.last_cmd
  end

  def test_resume_token_returns_value
    exec = MockExecutor.new("1-abc123\n")
    ds = ZFSReplicate::Dataset.new('backup/vms', executor: exec)
    assert_equal '1-abc123', ds.resume_token
    assert_match /zfs get -H -o value receive_resume_token backup\/vms/, exec.last_cmd
  end

  def test_resume_token_nil_when_dash
    exec = MockExecutor.new("-\n")
    ds = ZFSReplicate::Dataset.new('backup/vms', executor: exec)
    assert_nil ds.resume_token
  end

  def test_resume_token_nil_when_dataset_missing
    exec = RaisingExecutor.new
    ds = ZFSReplicate::Dataset.new('backup/vms', executor: exec)
    assert_nil ds.resume_token
  end

  # A -R receive lands child-by-child, so an interrupted one leaves the token
  # on whichever member was in flight — usually not the top-level dataset.
  def test_descendant_resume_tokens_lists_members_holding_one
    exec = MockExecutor.new("backup/vms\t-\nbackup/vms/a\t-\nbackup/vms/a/b\t1-tok\n")
    ds = ZFSReplicate::Dataset.new('backup/vms', executor: exec)
    assert_equal({ 'a/b' => '1-tok' }, ds.descendant_resume_tokens)
    assert_equal 'zfs get -r -H -t filesystem,volume -o name,value receive_resume_token backup/vms',
                 exec.last_cmd
  end

  def test_descendant_resume_tokens_leaves_out_the_top_level
    exec = MockExecutor.new("backup/vms\t1-top\nbackup/vms/a\t-\n")
    ds = ZFSReplicate::Dataset.new('backup/vms', executor: exec)
    assert_empty ds.descendant_resume_tokens
  end

  def test_descendant_resume_tokens_empty_when_dataset_missing
    ds = ZFSReplicate::Dataset.new('backup/vms', executor: RaisingExecutor.new)
    assert_empty ds.descendant_resume_tokens
  end
end
