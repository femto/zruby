# frozen_string_literal: true

require_relative "../../helper"
require "tmpdir"

# Everything that shares an open file also shares its position: dups, child processes,
# and streams reopened onto it.
class TestIOSharedPosition < ZRuby::TestCase
  def with_files
    Dir.mktmpdir do |dir|
      @log = File.join(dir, "log")
      @lines = File.join(dir, "lines")
      File.write(@lines, "l1\nl2\nl3\n")
      yield
    end
  end

  def log
    File.open(@log, "w") do |f|
      f.sync = true
      f.print "A\n"
      yield f
      f.print "C\n"
    end
    File.read(@log)
  end

  def test_child_writes
    with_files do
      assert_equal "A\nB\nC\n", log { |f| system("echo B", out: f) }
      assert_equal "A\nB\nE\nC\n", log { |f| Process.wait spawn("echo B; echo E >&2", [:out, :err] => f) }
      assert_equal "A\nB\nC\n", log { |f| IO.popen("cat", "w", out: f) { |io| io.print "B\n" } }
      assert_equal "A\nB\nC\n", log { |f| Process.wait fork { f.print "B\n"; exit!(0) } }
    end
  end

  def test_dup_and_for_fd
    with_files do
      assert_equal "A\nB\nC\n", log { |f| f.dup.tap { |g| g.print "B\n" }.close }
      assert_equal "A\nB\nC\n", log { |f| IO.for_fd(f.fileno, "w", autoclose: false).tap { |g| g.print "B\n" }.flush }
      File.open(@lines) do |f|
        assert_equal "l1\n", f.sysread(3)
        g = f.dup
        assert_equal 3, g.pos
        assert_equal "l2\n", g.sysread(3)
        assert_equal 6, f.pos
        g.close
      end
    end
  end

  def test_reopen
    with_files do
      written = log do |f|
        old = $stdout.dup
        $stdout.reopen(f)
        $stdout.puts "B"
        $stdout.flush
        system("echo S")
      ensure
        $stdout.reopen(old)
        old.close
      end
      assert_equal "A\nB\nS\nC\n", written
    end
  end

  def test_child_reads
    with_files do
      File.open(@lines) do |f|
        assert_equal "l1\n", f.sysread(3)
        assert_equal "l2\nl3\n", IO.popen("cat", in: f, &:read)
        assert_equal 9, f.pos
        assert_equal true, f.eof?
      end
    end
  end

  def test_copy_stream
    with_files do
      File.open(@lines) do |src|
        src.seek(3)
        written = log do |f|
          assert_equal 3, IO.copy_stream(src, f, 3)
          assert_equal 6, src.pos
          assert_equal 2, IO.copy_stream(src, f, 2, 1)
          assert_equal 6, src.pos
          system("echo B", out: f)
        end
        assert_equal "A\nl2\n1\nB\nC\n", written
        src.rewind
        assert_equal 9, IO.copy_stream(src, @log)
        assert_equal 9, src.pos
      end
      assert_equal "l1\nl2\nl3\n", File.read(@log)
    end
  end

  def test_copy_stream_whole_file_then_write
    with_files do
      File.open(@lines) do |src|
        File.open(@log, "w") do |dst|
          assert_equal 9, IO.copy_stream(src, dst)
          assert_equal [9, 9], [src.pos, dst.pos]
          dst.print "end"
        end
      end
      assert_equal "l1\nl2\nl3\nend", File.read(@log)
      File.open(@lines) { |src| File.open(@log, "a") { |dst| IO.copy_stream(src, dst) } }
      assert_equal "l1\nl2\nl3\nendl1\nl2\nl3\n", File.read(@log)
    end
  end

  def test_append
    with_files do
      File.open(@lines, "a+") do |f|
        f.sync = true
        assert_equal "l1\n", f.gets
        f.print "l4\n"
        assert_equal 12, f.pos
        assert_equal nil, f.gets
      end
    end
  end

  def test_threads
    with_files do
      File.open(@log, "w") do |f|
        f.sync = true
        4.times.map { |i| Thread.new { 100.times { f.write("#{i}#{i}#{i}\n") } } }.each(&:join)
      end
      assert_equal %w[000 111 222 333].product([100]), File.readlines(@log, chomp: true).tally.sort
    end
  end
end
