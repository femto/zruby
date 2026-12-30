# frozen_string_literal: true

require_relative "../../helper"

# When the main thread ends, the others are killed and their `ensure`s run.
class TestThreadProgramEnd < ZRuby::TestCase
  WAITING = 'Thread.new { begin; sleep; ensure; puts "ensure"; end }; sleep 0.05'

  def assert_program(out, status, code)
    actual = IO.popen([RbConfig.ruby, "run", "-e", "$stdout.sync = true\n#{code}"], err: %i[child out], &:read)
    assert_equal [out, status], [actual, $?.termsig || $?.exitstatus]
  end

  def test_waiting_threads
    assert_program "main\nensure\n", 0, "#{WAITING}; puts 'main'"
    ["Queue.new.pop", "loop {}", "r, w = IO.pipe; r.read", "Mutex.new.then { |m| m.lock; ConditionVariable.new.wait(m) }"].each do |wait|
      assert_program "main\nensure\n", 0, "Thread.new { begin; #{wait}; ensure; puts 'ensure'; end }; sleep 0.05; puts 'main'"
    end
  end

  def test_runs_after_at_exit
    assert_program "main\nat_exit\nensure\n", 0, "at_exit { puts 'at_exit' }; #{WAITING}; puts 'main'"
    assert_program "at_exit\nensure\n", 0, "at_exit { #{WAITING}; puts 'at_exit' }"
  end

  def test_keeps_the_status
    assert_program "ensure\n", 3, "#{WAITING}; exit 3"
    assert_program "ensure\n", Signal.list["TERM"], "#{WAITING}; Process.kill :TERM, $$; sleep"
    assert_program "", 3, "#{WAITING}; exit! 3"
    assert_program "", 3, "Thread.new { begin; sleep; ensure; exit 7; end }; sleep 0.05; exit 3"
  end

  def test_uncaught_exception_is_printed_after
    assert_program "nil\n-e:2:in '<main>': oops (RuntimeError)\n", 1, "Thread.new { begin; sleep; ensure; p $!; end }; sleep 0.05; raise 'oops'"
  end

  def test_waits_for_the_ensure
    assert_program "0\n1\n2\n", 0, "Thread.new { begin; sleep; ensure; 3.times { |i| puts i; sleep 0.02 }; end }; sleep 0.05"
    assert_program "done\n", 0, "Thread.new { Thread.handle_interrupt(Object => :never) { sleep 0.1; puts 'done' }; puts 'no' }; sleep 0.05"
  end

  # `other` ends while the first thread is still in its `ensure`.
  def test_what_an_ensure_sends_main_does_not_end_the_wait
    ["exit 7", "Thread.main.raise 'late'", "Thread.main.kill", "Thread.current.abort_on_exception = true; raise 'late'"].each do |send|
      assert_program "done\n", 0, <<~RUBY
        Thread.report_on_exception = false
        other = nil
        slow = Thread.new { begin; sleep; ensure; Thread.pass while other.alive?; sleep 0.05; puts "done"; end }
        other = Thread.new { begin; sleep; ensure; #{send}; end }
        Thread.pass until slow.stop? && other.stop?
      RUBY
    end
  end

  def test_releases_mutexes_of_main
    assert_program "locked\n", 0, "m = Mutex.new; m.lock; Thread.new { begin; sleep; ensure; m.synchronize { puts 'locked' }; end }; sleep 0.05"
  end

  # Another kill ends a wait in an `ensure` that nothing else would.
  def test_does_not_wait_forever
    assert_program "outer\n", 0, "Thread.new { begin; begin; sleep; ensure; Queue.new.pop; end; ensure; puts 'outer'; end }; sleep 0.05"
    assert_program "", 0, "Thread.new { Thread.handle_interrupt(Object => :never) { Queue.new.pop } }; sleep 0.05"
    assert_program "ensure\n", 0, <<~RUBY
      Thread.new { begin; sleep; ensure; begin; Process.kill :TERM, $$; sleep; ensure; puts "ensure"; end; end }
      sleep 0.05
    RUBY
  end

  def test_trap_handler_does_not_end_the_wait
    assert_program "trap\nensure\n", 0, <<~RUBY
      trap(:USR1) { puts "trap" }
      Thread.new { begin; sleep; ensure; Process.kill :USR1, $$; sleep 0.2; puts "ensure"; end }
      sleep 0.05
    RUBY
  end

  def test_no_new_threads
    assert_program "can't alloc thread\n", 0, "Thread.new { begin; sleep; ensure; begin; Thread.new { }; rescue ThreadError => e; puts e.message; end; end }; sleep 0.05"
  end

  def test_child
    assert_program "ensure\nparent\n", 0, "Process.wait fork { #{WAITING} }; puts 'parent'"
    # One that's forked while the program ends can start threads.
    assert_program "ensure\n", 0, "Thread.new { begin; sleep; ensure; Process.wait fork { #{WAITING} }; end }; sleep 0.05"
  end

  def test_ractor
    assert_program "ensure\n1\n", 0, "p Ractor.new { #{WAITING}; 1 }.value"
    assert_program "outer\n1\n", 0, "p Ractor.new { Thread.new { begin; begin; sleep; ensure; Queue.new.pop; end; ensure; puts 'outer'; end }; sleep 0.05; 1 }.value"
  end
end
