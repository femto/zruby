require_relative "../../helper"

class TestProcessStatusWait < ZRuby::TestCase
  def test_it_returns_the_status
    pid = fork { exit! 3 }
    status = Process::Status.wait(pid)
    assert_kind_of Process::Status, status
    assert_equal [pid, 3], [status.pid, status.exitstatus]
  end

  def test_it_waits_for_any_child
    pid = fork { exit! 0 }
    assert_equal pid, Process::Status.wait.pid
  end

  def test_it_leaves_the_last_status_alone
    Process.wait(fork { exit! 1 })
    last = $?
    Process::Status.wait(fork { exit! 0 })
    assert_same last, $?
  end

  def test_no_child
    status = Process::Status.wait(Process.pid)
    assert_equal [-1, 0, 0], [status.pid, status.to_i, status.exitstatus]
  end

  def test_not_blocking
    reader, writer = IO.pipe
    pid = fork do
      writer.close
      reader.read
      exit! 0
    end
    assert_equal nil, Process::Status.wait(pid, Process::WNOHANG)
    writer.close
    assert_equal pid, Process::Status.wait(pid).pid
    pid = nil
  ensure
    reader.close
    writer.close
    Process.wait(pid) if pid
  end

  # Unlike Process.wait, which raises Errno::EINVAL.
  def test_invalid_flags
    pid = fork { exit! 0 }
    assert_equal(-1, Process::Status.wait(pid, 0x4000).pid)
  ensure
    Process.wait(pid)
  end

  def test_a_subclass
    assert_same Process::Status, Class.new(Process::Status).wait.class
  end

  def test_a_status_is_frozen
    assert_predicate Process::Status.wait, :frozen?
    Process.wait(fork { exit! 0 })
    assert_predicate $?, :frozen?
  end

  def test_a_wrong_argument
    assert_raise(TypeError) { Process::Status.wait("1") }
    assert_raise(TypeError) { Process::Status.wait(nil) }
  end
end
