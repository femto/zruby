# frozen_string_literal: true

class IO
  class ConsoleMode
    def initialize bytes
      @bytes = bytes
    end

    def initialize_copy orig
      super
      @bytes = orig.__bytes__.dup
      self
    end

    def __bytes__
      @bytes
    end

    def echo?
      ZRuby::IOConsole.modify_termios(@bytes, 3)
    end
    alias echo echo?

    def echo= val
      @bytes = ZRuby::IOConsole.modify_termios(@bytes, 2, val ? true : false)
      val
    end

    def min
      ZRuby::IOConsole.modify_termios(@bytes, 4)
    end

    def min= val
      @bytes = ZRuby::IOConsole.modify_termios(@bytes, 5, Integer(val))
      val
    end

    def time
      ZRuby::IOConsole.modify_termios(@bytes, 6)
    end

    def time= val
      @bytes = ZRuby::IOConsole.modify_termios(@bytes, 7, Integer(val))
      val
    end

    def raw! min: nil, time: nil, intr: false
      vmin = min.nil? ? -1 : Integer(min)
      vtime = time.nil? ? -1 : (Float(time) * 10).round
      @bytes = ZRuby::IOConsole.modify_termios(@bytes, 0, vmin, vtime, intr ? true : false)
      self
    end

    def raw min: nil, time: nil, intr: false
      dup.raw!(min: min, time: time, intr: intr)
    end
  end

  module Console
    VERSION = "0.9.6"

    @stringio_methods = Module.new do
      def getch
        getc
      end

      def getpass(prompt = nil)
        unless prompt.nil?
          p_str = String.try_convert(prompt)
          raise TypeError, "no implicit conversion of #{prompt.class} into String" if p_str.nil?
          write(p_str)
          flush
        end
        begin
          gets("\n", chomp: true)
        ensure
          write("\n")
        end
      end
    end
  end

  def raw min: nil, time: nil, intr: false
    saved = ZRuby::IOConsole.get_termios(self)
    vmin = min.nil? ? -1 : Integer(min)
    vtime = time.nil? ? -1 : (Float(time) * 10).round
    modified = ZRuby::IOConsole.modify_termios(saved, 0, vmin, vtime, intr ? true : false)
    ZRuby::IOConsole.set_termios(self, modified, 0)
    begin
      yield self
    ensure
      ZRuby::IOConsole.set_termios(self, saved, 0) rescue nil
    end
  end

  def raw! min: nil, time: nil, intr: false
    saved = ZRuby::IOConsole.get_termios(self)
    vmin = min.nil? ? -1 : Integer(min)
    vtime = time.nil? ? -1 : (Float(time) * 10).round
    modified = ZRuby::IOConsole.modify_termios(saved, 0, vmin, vtime, intr ? true : false)
    ZRuby::IOConsole.set_termios(self, modified, 0)
    self
  end

  def cooked
    saved = ZRuby::IOConsole.get_termios(self)
    modified = ZRuby::IOConsole.modify_termios(saved, 1)
    ZRuby::IOConsole.set_termios(self, modified, 0)
    begin
      yield self
    ensure
      ZRuby::IOConsole.set_termios(self, saved, 0) rescue nil
    end
  end

  def cooked!
    saved = ZRuby::IOConsole.get_termios(self)
    modified = ZRuby::IOConsole.modify_termios(saved, 1)
    ZRuby::IOConsole.set_termios(self, modified, 0)
    self
  end

  def echo?
    ZRuby::IOConsole.modify_termios(ZRuby::IOConsole.get_termios(self), 3)
  end

  def echo= val
    saved = ZRuby::IOConsole.get_termios(self)
    modified = ZRuby::IOConsole.modify_termios(saved, 2, val ? true : false)
    ZRuby::IOConsole.set_termios(self, modified, 0)
    val
  end

  def noecho
    saved = ZRuby::IOConsole.get_termios(self)
    modified = ZRuby::IOConsole.modify_termios(saved, 2, false)
    ZRuby::IOConsole.set_termios(self, modified, 0)
    begin
      yield self
    ensure
      ZRuby::IOConsole.set_termios(self, saved, 0) rescue nil
    end
  end

  def console_mode
    ConsoleMode.new(ZRuby::IOConsole.get_termios(self))
  end

  def console_mode= mode
    raise TypeError, "wrong argument type #{mode.class} (expected IO::ConsoleMode)" unless mode.is_a?(ConsoleMode)
    ZRuby::IOConsole.set_termios(self, mode.__bytes__, 0)
    mode
  end

  def getch min: nil, time: nil, intr: false
    if tty?
      raw(min: min, time: time, intr: intr) { |io| io.getc }
    else
      getc
    end
  end

  def getpass prompt = nil
    wio = self == $stdin ? $stderr : self
    if prompt
      wio.write(prompt)
      wio.flush
    end
    line = if tty?
      noecho { gets }
    else
      gets
    end
    wio.write("
") if tty?
    line&.chomp
  end

  def winsize
    ZRuby::IOConsole.winsize(self)
  end

  def winsize= size
    ary = Array(size)
    unless ary.size == 2 || ary.size == 4
      raise ArgumentError, "wrong number of arguments (given #{ary.size}, expected 2 or 4)"
    end
    coerced = ary.map { |v| v.nil? ? nil : Integer(v) }
    ZRuby::IOConsole.winsize(self, coerced)
    size
  end

  def iflush
    ZRuby::IOConsole.flush(self, 0)
  end

  def oflush
    ZRuby::IOConsole.flush(self, 1)
  end

  def ioflush
    ZRuby::IOConsole.flush(self, 2)
  end

  def beep
    write("\a")
    self
  end

  def goto row, col
    write("\e[#{row + 1};#{col + 1}H")
    self
  end

  # The cursor position as [row, column], from 0, as the terminal reports it.
  def cursor
    resp = raw(intr: true) do
      write("\e[6n")
      # Buffered, the query would never reach the terminal.
      flush
      __vt_response
    end
    return nil unless resp && resp.size == 3 && resp[2] == "R"
    [resp[0] - 1, resp[1] - 1]
  end

  def cursor= pos
    pos = Array.try_convert(pos) or raise TypeError, "no implicit conversion of #{pos.class} into Array"
    raise ArgumentError, "expected 2D coordinate" unless pos.size == 2
    goto(pos[0], pos[1])
  end

  # A terminal's reply to a query: ESC [ then numbers split by ";" and a final
  # byte, as [numbers..., final]. nil when it isn't one.
  private def __vt_response
    return nil unless getbyte == 0x1b && getbyte == 0x5b # ESC [
    nums = []
    num = nil
    while (b = getbyte)
      if b >= 0x30 && b <= 0x39
        num = (num || 0) * 10 + (b - 0x30)
      elsif b == 0x3b # ;
        nums << (num || 0)
        num = nil
      elsif b >= 0x40 && b <= 0x7e
        nums << num if num
        return nums << b.chr
      else
        return nil
      end
    end
    nil
  end

  def goto_column col
    write("\e[#{col + 1}G")
    self
  end

  def cursor_up n
    write("\e[#{n}A") if n > 0
    self
  end

  def cursor_down n
    write("\e[#{n}B") if n > 0
    self
  end

  def cursor_right n
    write("\e[#{n}C") if n > 0
    self
  end

  def cursor_left n
    write("\e[#{n}D") if n > 0
    self
  end

  def erase_line mode
    n = case mode
    when 0, :after, nil then 0
    when 1, :before then 1
    when 2, :all then 2
    else raise ArgumentError, "invalid erase mode: #{mode.inspect}"
    end
    write("\e[#{n}K")
    self
  end

  def erase_screen mode
    n = case mode
    when 0, :after, nil then 0
    when 1, :before then 1
    when 2, :all then 2
    when 3, :scrollback then 3
    else raise ArgumentError, "invalid erase mode: #{mode.inspect}"
    end
    write("\e[#{n}J")
    self
  end

  def clear_screen
    erase_screen(2)
    goto(0, 0)
  end

  def scroll_forward n
    write("\e[#{n}S") if n > 0
    self
  end

  def scroll_backward n
    write("\e[#{n}T") if n > 0
    self
  end

  def hide_cursor
    write("\e[?25l")
    self
  end

  def show_cursor
    write("\e[?25h")
    self
  end

  def ttyname
    ZRuby::IOConsole.ttyname(self)
  end

  def input_pending?
    !wait_readable(0).nil?
  end

  def self.console sym = nil, *args
    if sym == :close
      if defined?(@console) && @console && !@console.closed?
        @console.close
        @console = nil
      end
      return nil
    end

    if !defined?(@console) || @console.nil? || @console.closed?
      @console = begin
        File.open("/dev/tty", "r+")
      rescue SystemCallError
        nil
      end
    end

    return nil if @console.nil?
    return @console.public_send(sym, *args) if sym
    @console
  end
end

::StringIO.include(IO::Console.instance_variable_get(:@stringio_methods)) if defined?(::StringIO)
