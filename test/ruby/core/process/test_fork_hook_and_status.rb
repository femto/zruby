require_relative "../../helper"

class TestForkHookAndStatus < ZRuby::TestCase
  module CountForks
    def _fork
      pid = super
      if pid == 0
        $stdout.write("child ran the hook\n")
        $stdout.flush
      end
      pid
    end
  end

  # fork goes through Process._fork, so a library that prepends its own (Active
  # Support's ForkTracker, connection pools) runs around every fork.
  def test_fork_calls_an_overridden_process_fork
    r, w = IO.pipe
    pid = fork do
      r.close
      $stdout.reopen(w)
      Process.singleton_class.prepend(CountForks)
      inner = fork { exit!(0) }
      Process.wait(inner)
      exit!(0)
    end
    w.close
    Process.wait(pid)
    assert_equal "child ran the hook\n", r.read
  ensure
    r&.close
  end

  def test_status_of_a_killed_child
    pid = fork { sleep 10 }
    Process.kill(:KILL, pid)
    _, status = Process.wait2(pid)
    assert_equal "pid #{pid} SIGKILL (signal 9)", status.to_s
    assert_equal "#<Process::Status: pid #{pid} SIGKILL (signal 9)>", status.inspect
    refute status.coredump?
  end

  def test_status_of_an_exited_child
    pid = fork { exit!(3) }
    Process.wait(pid)
    assert_equal "pid #{pid} exit 3", $?.to_s
    assert_equal "#<Process::Status: pid #{pid} exit 3>", $?.inspect
  end

  class MyStatus < Process::Status; end

  def test_an_uninitialized_status
    assert_equal "#<Process::Status: uninitialized>", Process::Status.allocate.inspect
    assert_equal "#<TestForkHookAndStatus::MyStatus: uninitialized>", MyStatus.allocate.inspect
    assert_equal "pid 0 exit 0", Process::Status.allocate.to_s
  end
end
