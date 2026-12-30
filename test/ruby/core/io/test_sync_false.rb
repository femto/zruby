# frozen_string_literal: true

require "socket"
require "tmpdir"
require_relative "../../helper"

# With `sync = false` an IO holds back what's written to it, but never loses it.
class TestIOSyncFalse < ZRuby::TestCase
  def run_program code
    out = IO.popen([RbConfig.ruby, "run", "-e", "$stdout.sync = $stderr.sync = false\n#{code}"], err: %i[child out], &:read)
    [out, $?.termsig || $?.exitstatus]
  end

  def with_pipe
    r, w = IO.pipe
    w.sync = false
    yield r, w
  ensure
    r.close
    w.close unless w.closed?
  end

  def pending? reader
    reader.read_nonblock(1, exception: false) == :wait_readable
  end

  def test_written_at_the_end
    assert_equal ["out", 0], run_program('print "out"')
    assert_equal ["err", 0], run_program('$stderr.print "err"')
    assert_equal ["out", 3], run_program('print "out"; exit 3')
    assert_equal ["out", 0], run_program('at_exit { print "out" }')
    assert_equal ["out", Signal.list["TERM"]], run_program('print "out"; Process.kill :TERM, $$; sleep')
    out, status = run_program('print "out"; raise "oops"')
    assert_equal 1, status
    assert_match(/oops \(RuntimeError\)\nout\z/, out)
  end

  def test_other_ios_written_at_the_end
    with_pipe do |r, w|
      Process.wait(fork { w.write "from child" })
      w.close
      assert_equal "from child", r.read
    end
  end

  def test_ractors_have_their_own
    assert_equal ["ractor 0ractor 1main", 0], run_program(<<~RUBY)
      print "main"
      2.times { |i| Ractor.new(i) { |n| $stdout.sync = false; print "ractor ", n }.join }
    RUBY
  end

  def test_new_descriptor
    with_pipe do |r, w|
      IO.pipe do |r2, w2|
        w.write "old"
        w.send(:initialize, w2.fileno, "w", autoclose: false)
        w.write "new"
        w.flush
        assert_equal %w[old new], [r.read_nonblock(10), r2.read_nonblock(10)]
      end
    end
  end

  # The parent is in the middle of writing "a"s, and the rest of them aren't the child's.
  def test_fork_during_a_flush
    r, w = IO.pipe
    code = '$stdout.sync = false; trap(:USR1) { Process.wait fork { print "child"; $stdout.flush } }; print "a" * 300_000; print "end"'
    pid = spawn(RbConfig.ruby, "run", "-e", code, out: w)
    w.close
    out = r.read(1)
    Process.kill :USR1, pid
    sleep 0.2
    out << r.read
    Process.wait pid
    assert_equal [300_000, 1, 1], [out.scan(/a+/).sum(&:size), out.scan("child").size, out.scan("end").size]
  ensure
    r.close
  end

  def test_missing_program
    Dir.mktmpdir do |dir|
      File.write("#{dir}/lib.rb", '$stdout.sync = false; print "lib"')
      out = IO.popen([RbConfig.ruby, "run", "-r", "#{dir}/lib.rb", "#{dir}/missing.rb"], err: File::NULL, &:read)
      assert_equal "lib", out
    end
  end

  def test_exit_bang_drops_it
    assert_equal ["", 1], run_program('print "out"; exit!')
  end

  def test_large_output
    assert_equal ["x" * 100_000, 0], run_program('100.times { print "x" * 1000 }')
  end

  def test_written_once_with_a_child
    assert_equal ["abc", 0], run_program('print "a"; Process.wait fork { print "b" }; print "c"')
    assert_equal ["abc", 0], run_program('print "a"; system "printf b"; print "c"')
  end

  def test_held_back_until_full
    with_pipe do |r, w|
      w.write "x" * 8191
      assert pending?(r)
      w.write "y"
      assert_equal "#{"x" * 8191}y", r.readpartial(10_000)
      w.write "z"
      assert pending?(r)
      w.flush
      assert_equal "z", r.readpartial(10)
    end
  end

  def test_written_when_collected
    r, w = IO.pipe
    w.sync = false
    w.write "collected"
    w = nil
    20.times do
      GC.start
      Array.new(1000) { "x" }
    end
    assert_equal "collected", r.read_nonblock(20, exception: false)
    r.close
  end

  def test_written_before_other_operations
    with_pipe do |r, w|
      w.write "a"
      w.write_nonblock "b"
      assert_equal "ab", r.readpartial(10)
      w.write "c"
      w.dup.close
      assert_equal "c", r.readpartial(10)
      w.write "d"
      IO.pipe do |r2, w2|
        w.reopen(w2)
        assert_equal "d", r.readpartial(10)
        w.write "e"
        w.flush
        assert_equal "e", r2.readpartial(10)
      end
    end
  end

  def test_written_before_a_read
    a, b = UNIXSocket.pair
    a.sync = false
    echo = Thread.new { 4.times { b.write b.readpartial(10) } }
    a.write "1"
    assert_equal "1", a.readpartial(10)
    a.write "2"
    assert_equal "2", a.getc
    a.write "3\n"
    assert_equal "3\n", a.gets
    a.write "4"
    assert_equal "4", a.read(1)
    echo.join
    a.write "5"
    a.close_write
    assert_equal "5", b.read
  ensure
    a.close
    b.close
  end

  def test_threads_keep_their_order
    with_pipe do |r, w|
      writers = Array.new(4) do |i|
        Thread.new { 40.times { |n| w.write "#{i}:#{n}:#{"x" * (n * 150)}\n" } }
      end
      reader = Thread.new do
        got = +""
        while (part = r.read(5000))
          got << part
          sleep 0.0002
        end
        got
      end
      writers.each(&:join)
      w.close
      lines = reader.value.lines.group_by { |l| l[0] }
      4.times do |i|
        assert_equal Array.new(40) { |n| "#{i}:#{n}:#{"x" * (n * 150)}\n" }, lines[i.to_s]
      end
    end
  end

  def test_flushed_by_two_threads_at_once
    with_pipe do |r, w|
      threads = [Thread.new { w.write "a" * 200_000 }, Thread.new { w.flush }, Thread.new { w.flush }]
      reader = Thread.new do
        sleep 0.1
        r.read
      end
      threads.each(&:join)
      w.close
      assert_equal 200_000, reader.value.size
    end
  end

  def test_trap_handler_writes_during_a_flush
    with_pipe do |r, w|
      old = trap(:USR1) { w.write "T" * 9000 }
      reader = Thread.new do
        sleep 0.1
        r.read
      end
      Thread.new do
        sleep 0.02
        Process.kill :USR1, $$
      end
      w.write "a" * 200_000
      w.close
      assert_equal "#{"a" * 200_000}#{"T" * 9000}", reader.value
    ensure
      trap(:USR1, old)
    end
  end

  def test_error_is_raised_by_flush_and_close
    r, w = IO.pipe
    w.sync = false
    w.write "x"
    r.close
    assert_raise(Errno::EPIPE) { w.flush }
    assert_raise(Errno::EPIPE) { w.close }
    assert w.closed?
  end
end
