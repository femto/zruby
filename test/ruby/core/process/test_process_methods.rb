# frozen_string_literal: true

require_relative "../../helper"

class TestProcessMethods < ZRuby::TestCase
  def in_child
    r, w = IO.pipe
    pid = fork do
      r.close
      w.write yield.inspect
      w.close
      exit! 0
    end
    w.close
    r.read
  ensure
    r.close
    Process.wait pid
  end

  def test_waitall
    assert_equal [], Process.waitall
    pids = 3.times.map { |i| fork { exit! i } }
    statuses = Process.waitall
    assert_equal pids.sort, statuses.map(&:first).sort
    assert_equal({pids[0] => 0, pids[1] => 1, pids[2] => 2}, statuses.to_h { |pid, status| [pid, status.exitstatus] })
  end

  def test_process_groups
    assert_equal Process.getpgrp, Process.getpgid(0)
    assert_equal Process.getpgrp, Process.getpgid(Process.pid)
    assert_equal "[0, true]", in_child { [Process.setpgrp, Process.getpgrp == Process.pid] }
    assert_equal "[0, true]", in_child { [Process.setpgid(0, 0), Process.getpgrp == Process.pid] }
    assert_raise(RangeError) { Process.getpgid(2**40) }
  end

  def test_sessions
    assert_equal Process.getsid, Process.getsid(Process.pid)
    assert_equal "[true, true, Errno::EPERM]", in_child {
      sid = Process.setsid
      again = begin
        Process.setsid
      rescue SystemCallError => e
        e.class
      end
      [sid == Process.pid, Process.getsid == Process.pid, again]
    }
  end

  def test_clock_getres
    res = Process.clock_getres(Process::CLOCK_MONOTONIC, :nanosecond)
    assert res.between?(1, 10_000_000)
    assert_equal res / 1e9, Process.clock_getres(Process::CLOCK_MONOTONIC)
    assert_equal 1.0, Process.clock_getres(:TIME_BASED_CLOCK_REALTIME)
    assert_equal 1.0, Process.clock_getres(:TIME_BASED_CLOCK_REALTIME, nil)
    assert_kind_of Float, Process.clock_gettime(Process::CLOCK_MONOTONIC, nil)
    assert_equal 1_000_000.0, Process.clock_getres(:GETTIMEOFDAY_BASED_CLOCK_REALTIME, :hertz)
    e = assert_raise(Errno::EINVAL) { Process.clock_getres(9999) }
    assert_equal "Invalid argument - clock_getres(9999)", e.message
    assert_raise(Errno::EINVAL) { Process.clock_getres(:NOPE) }
    assert_raise(ArgumentError) { Process.clock_gettime(Process::CLOCK_MONOTONIC, :hertz) }
  end

  def test_times
    t = Process.times
    assert_instance_of Process::Tms, t
    assert(t.to_a.all? { |v| v.is_a?(Float) && v >= 0 })
    assert_equal %i[utime stime cutime cstime], t.members
  end
end
