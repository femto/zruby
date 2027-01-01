# frozen_string_literal: true

require_relative "../../helper"
require "pty"
require "rbconfig"

# The children turn echo off, since on macOS one can't exit while there is output that
# nobody has read.
class TestPTY < ZRuby::TestCase
  def test_open
    master, slave = PTY.open
    assert_equal [IO, File], [master.class, slave.class]
    assert slave.tty?
    assert_equal "masterpty:#{slave.path}", master.path
    assert_equal 0o600, File.stat(slave.path).mode & 0o777
    slave.puts "out"
    assert_equal "out\r\n", master.gets
    master.puts "in"
    assert_equal "in\n", slave.gets
  ensure
    master&.close
    slave&.close
  end

  def test_open_closes_both_after_a_block
    pair = nil
    assert_equal(:result, PTY.open { |both| pair = both; :result })
    assert pair.all?(&:closed?)
  end

  def test_spawn_gives_the_child_a_controlling_terminal
    script = 'echo "$GREETING"; pwd; test -t 0 && test -t 1 && test -t 2 && echo tty; echo from /dev/tty > /dev/tty'
    lines, path = run_in_pty({ "GREETING" => "hi" }, script, chdir: "/")
    assert_equal ["hi\r\n", "/\r\n", "tty\r\n", "from /dev/tty\r\n"], lines
    assert path.start_with?("/dev/")
  end

  def test_spawn_applies_redirects_on_top_of_the_terminal
    read, write = IO.pipe
    lines, = run_in_pty("echo terminal; echo pipe >&2", err: write)
    write.close
    assert_equal ["terminal\r\n"], lines
    assert_equal "pipe\n", read.read
  ensure
    read&.close
    write&.close
  end

  def test_spawn_when_stdio_is_closed
    script = <<~'RUBY'
      [0, 1].each { |fd| IO.for_fd(fd).close }
      reader, writer, pid = PTY.spawn("stty -echo; for fd in 0 1 2; do test -t $fd && echo $fd; done; echo end; read line")
      lines = Array.new(4) { reader.gets.chomp }
      writer.puts
      Process.wait(pid)
      $stderr.print lines.inspect
    RUBY
    res = IO.popen([RbConfig.ruby, "run", "-rpty", "-e", script], err: [:child, :out], &:read)
    assert_equal '["0", "1", "2", "end"]', res
  end

  def test_control_c_interrupts_the_child
    # The child would ignore it too if these tests were started that way, as by `&` in a shell.
    old = trap("INT", "DEFAULT")
    reader, writer, pid = PTY.spawn("stty -echo; echo ready; exec cat")
    assert_equal "ready\r\n", reader.gets
    writer.write "\x03"
    _, status = Process.wait2(pid)
    assert_equal Signal.list["INT"], status.termsig
  ensure
    trap("INT", old || "DEFAULT")
    reader&.close
    writer&.close
  end

  def test_spawn_with_a_missing_program
    assert_raise(Errno::ENOENT) { PTY.spawn("/no/such/program") }
  end

  def test_check
    reader, writer, pid = PTY.spawn("stty -echo; echo ready; read line; exit 3")
    assert_equal "ready\r\n", reader.gets
    assert_nil PTY.check(pid)
    writer.puts
    status = nil
    sleep 0.01 until (status = begin
      PTY.check(pid, true)
    rescue PTY::ChildExited => e
      assert_equal "pty - exited: #{pid}", e.message
      e.status
    end)
    assert_equal 3, status.exitstatus
    assert_nil PTY.check(pid)
  ensure
    reader&.close
    writer&.close
  end

  private

  # The child waits for a line at the end, since on Linux what it wrote can be lost with it.
  def run_in_pty(*command, **options)
    script = command.pop
    reader, writer, pid = PTY.spawn(*command, "stty -echo; #{script}; echo end; read line", **options)
    lines = []
    while (line = reader.gets) && line != "end\r\n"
      lines << line
    end
    writer.puts
    Process.wait(pid)
    [lines, reader.path]
  ensure
    reader&.close
    writer&.close
  end
end
