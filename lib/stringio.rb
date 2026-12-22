# frozen_string_literal: true

class StringIO
  include Enumerable

  VERSION = "3.2.1"
  MAX_LENGTH = (1 << 63) - 1

  UNSET = Object.new.freeze
  KERNEL_TO_S = Kernel.instance_method(:to_s)

  class State
    #: String?
    attr_accessor :string
    #: Integer
    attr_accessor :pos
    #: Integer
    attr_accessor :lineno
    #: Encoding?
    attr_accessor :encoding
    #: bool
    attr_accessor :detached

    #: (String?, Integer, Integer, Encoding?) -> void
    def initialize(string, pos, lineno, encoding)
      @string = string
      @pos = pos
      @lineno = lineno
      @encoding = encoding
      @detached = false
    end
  end

  private_constant :UNSET, :KERNEL_TO_S, :State

  #: (*untyped, **untyped) -> instance
  def self.new(*args, **kwargs)
    if block_given?
      warn "warning: #{self}::new() does not take block; use #{self}::open() instead"
    end
    super(*args, **kwargs)
  end

  #: (*untyped, **untyped) ?{ (instance) -> untyped } -> untyped
  def self.open(*args, **kwargs)
    io = new(*args, **kwargs)
    return io unless block_given?
    begin
      yield io
    ensure
      io.send(:detach_after_open) unless io.frozen?
    end
  end

  #: (?untyped, ?untyped, **untyped) -> void
  def initialize(string = UNSET, mode = nil, **opts)
    init_io(string, mode, opts)
  end

  #: (?untyped, ?untyped, **untyped) -> self
  def reopen(other = UNSET, mode = UNSET, **opts)
    check_frozen

    if other.equal?(UNSET) && mode.equal?(UNSET) && opts.empty?
      init_io(UNSET, nil, opts)
      return self
    end

    if mode.equal?(UNSET) && opts.empty?
      if other.is_a?(StringIO)
        copy_handle_from(other)
        return self
      elsif other.is_a?(String)
        init_io(other, nil, opts)
        return self
      elsif other.respond_to?(:to_strio)
        converted = other.to_strio
        unless converted.is_a?(StringIO)
          raise TypeError, "can't convert #{other.class} to StringIO (#{other.class}#to_strio gives #{converted.class})"
        end
        copy_handle_from(converted)
        return self
      else
        raise TypeError, "no implicit conversion of #{other.class} into StringIO"
      end
    end

    init_io(other, mode.equal?(UNSET) ? nil : mode, opts)
    self
  end

  #: () -> String?
  def string
    @state.string
  end

  #: (string) -> String
  def string=(str)
    check_frozen
    str = coerce_str(str)
    @state.string = str
    @state.pos = 0
    @state.lineno = 0
    str
  end

  #: () -> Integer
  def pos
    @state.pos
  end
  alias tell pos

  #: (int) -> Integer
  def pos=(n)
    check_frozen
    n = coerce_int(n)
    raise Errno::EINVAL if n < 0
    @state.pos = n
  end

  #: () -> Integer
  def lineno
    @state.lineno
  end

  #: (int) -> Integer
  def lineno=(n)
    check_frozen
    @state.lineno = coerce_int(n)
  end

  #: () -> Integer
  def rewind
    check_frozen
    @state.pos = 0
    @state.lineno = 0
    0
  end

  #: (int, ?(int | Symbol)?) -> Integer
  def seek(offset, whence = IO::SEEK_SET)
    check_frozen
    offset = coerce_int(offset)
    raise IOError, "closed stream" if closed?
    whence = case whence
    when nil, :SET then IO::SEEK_SET
    when :CUR then IO::SEEK_CUR
    when :END then IO::SEEK_END
    else coerce_int(whence)
    end
    new_pos = case whence
    when IO::SEEK_SET
      offset
    when IO::SEEK_CUR
      @state.pos + offset
    when IO::SEEK_END
      size + offset
    else
      raise Errno::EINVAL, "invalid whence"
    end
    raise Errno::EINVAL if new_pos < 0
    @state.pos = new_pos
    0
  end

  #: () -> nil
  def close
    check_frozen
    @closed_read = true
    @closed_write = true
    nil
  end

  #: () -> nil
  def close_read
    check_frozen
    raise IOError, "closing non-duplex IO for reading" unless @readable && !@state.detached
    @closed_read = true
    nil
  end

  #: () -> nil
  def close_write
    check_frozen
    raise IOError, "closing non-duplex IO for writing" unless @writable && !@state.detached && !string_frozen?
    @closed_write = true
    nil
  end

  #: () -> bool
  def closed?
    closed_read? && closed_write?
  end

  #: () -> bool
  def closed_read?
    @closed_read || @state.detached
  end

  #: () -> bool
  def closed_write?
    @closed_write || @state.detached || string_frozen?
  end

  #: () -> bool
  def eof?
    check_readable(check_frozen: false)
    str = @state.string
    str.nil? || @state.pos >= str.bytesize
  end
  alias eof eof?

  #: () -> self
  def binmode
    check_frozen
    apply_encoding(Encoding::ASCII_8BIT)
    self
  end

  #: () -> self
  def flush
    self
  end

  #: () -> Integer
  def fsync
    0
  end

  #: () -> nil
  def fileno
    nil
  end

  #: () -> nil
  def pid
    nil
  end

  #: () -> bool
  def tty?
    false
  end
  alias isatty tty?

  #: () -> bool
  def sync
    true
  end

  #: (untyped) -> untyped
  def sync=(val)
    val
  end

  #: (*untyped) -> bot
  def fcntl(*_args)
    raise NotImplementedError, "fcntl() function is unimplemented on this machine"
  end

  #: () -> String
  def inspect
    to_s
  end

  #: () -> Integer
  def size
    str = @state.string
    str ? str.bytesize : 0
  end
  alias length size

  #: (int) -> (Integer | false)
  def truncate(len)
    check_writable
    len = coerce_int(len)
    raise Errno::EINVAL, "negative length" if len < 0
    str = @state.string
    return false if str.nil?
    cur = str.bytesize
    if len < cur
      orig_enc = str.encoding
      if orig_enc == Encoding::ASCII_8BIT
        str.slice!(len, cur - len)
      else
        begin
          str.force_encoding(Encoding::ASCII_8BIT)
          str.slice!(len, cur - len)
        ensure
          str.force_encoding(orig_enc)
        end
      end
    elsif len > cur
      str << ("\x00" * (len - cur)).force_encoding(str.encoding)
    end
    0
  end

  #: () -> Encoding?
  def external_encoding
    @state.encoding || @state.string&.encoding
  end

  #: () -> nil
  def internal_encoding
    nil
  end

  #: ((Encoding | string)?, ?(Encoding | string)?, **untyped) -> self
  def set_encoding(ext_enc, _int_enc = nil, **_opts)
    check_frozen
    if ext_enc.nil?
      apply_encoding(Encoding.default_external)
      return self
    end

    if ext_enc.is_a?(Encoding)
      enc = ext_enc
    else
      spec = coerce_str(ext_enc)
      if spec.include?(":")
        ext_name, _int_name = spec.split(":", 2)
        enc = ext_name.empty? ? Encoding.default_external : Encoding.find(ext_name)
      else
        enc = Encoding.find(spec)
      end
    end

    apply_encoding(enc)
    self
  end

  #: () -> Encoding?
  def set_encoding_by_bom
    check_frozen
    return nil if @closed_read
    str = @state.string
    return nil if str.nil?

    len = str.bytesize
    return nil if len < 2

    b0 = str.getbyte(0)
    b1 = str.getbyte(1)
    enc = nil
    skip = 0

    if b0 == 0xEF && b1 == 0xBB && len >= 3 && str.getbyte(2) == 0xBF
      enc = Encoding::UTF_8
      skip = 3
    elsif b0 == 0x00 && b1 == 0x00 && len >= 4 && str.getbyte(2) == 0xFE && str.getbyte(3) == 0xFF
      enc = Encoding::UTF_32BE
      skip = 4
    elsif b0 == 0xFF && b1 == 0xFE
      if len >= 4 && str.getbyte(2) == 0x00 && str.getbyte(3) == 0x00
        enc = Encoding::UTF_32LE
        skip = 4
      else
        enc = Encoding::UTF_16LE
        skip = 2
      end
    elsif b0 == 0xFE && b1 == 0xFF
      enc = Encoding::UTF_16BE
      skip = 2
    end

    return nil unless enc
    apply_encoding(enc)
    @state.pos = skip
    enc
  end

  #: (*untyped) -> Integer
  def write(*strs)
    check_writable
    str = @state.string
    return 0 if str.nil?
    total = 0
    strs.each do |s|
      unless s.is_a?(String)
        orig = s
        s = orig.to_s
        s = KERNEL_TO_S.bind_call(orig) unless s.is_a?(String)
      end
      ext = external_encoding
      if s.encoding != Encoding::ASCII_8BIT && ext && ext != Encoding::ASCII_8BIT && s.encoding != ext
        s = s.encode(ext)
      end
      len = s.bytesize
      next if len == 0

      cur_size = str.bytesize
      pos = @append ? cur_size : @state.pos
      orig_enc = str.encoding

      if pos == cur_size && (orig_enc == s.encoding || s.ascii_only?)
        str << s
      elsif orig_enc == Encoding::ASCII_8BIT
        str << ("\x00".b * (pos - cur_size)) if pos > cur_size
        str[pos, len] = s.b
      else
        begin
          str.force_encoding(Encoding::ASCII_8BIT)
          str << ("\x00".b * (pos - cur_size)) if pos > cur_size
          str[pos, len] = s.b
        ensure
          str.force_encoding(orig_enc)
        end
      end

      @state.pos = pos + len
      total += len
    end
    total
  end

  #: (untyped) -> self
  def <<(str)
    write(str)
    self
  end

  #: (untyped) -> Integer
  def syswrite(str)
    write(str)
  end

  #: (untyped, **untyped) -> Integer
  def write_nonblock(str, **_)
    write(str)
  end

  #: (untyped) -> untyped
  def putc(ch)
    check_writable
    if ch.is_a?(String)
      write(ch[0] || "")
    else
      write([coerce_int(ch) & 0xff].pack("C"))
    end
    ch
  end

  #: (*untyped) -> nil
  def print(*args)
    check_writable
    sep = $,
    args.each_with_index do |a, i|
      write(sep) if sep && i > 0
      write(a)
    end
    write($\) if $\
    nil
  end

  #: (string, *untyped) -> nil
  def printf(fmt, *args)
    check_writable
    write(sprintf(fmt, *args))
    nil
  end

  #: (*untyped) -> nil
  def puts(*args)
    check_writable
    if args.empty?
      write("\n")
      return nil
    end
    seen = nil
    args.each { |a| seen = write_puts_item(a, seen) }
    nil
  end

  #: (?int?, ?string?) -> String?
  def read(length = nil, outbuf = nil)
    check_readable
    outbuf = coerce_outbuf(outbuf) unless outbuf.nil?
    str = @state.string
    if length.nil?
      return nil if str.nil?
      enc = external_encoding
      if @state.pos >= str.bytesize
        res = (+"").force_encoding(enc)
      else
        res = str.byteslice(@state.pos, str.bytesize - @state.pos)
        @state.pos = str.bytesize
        res.force_encoding(enc)
      end
      if outbuf
        outbuf.replace(res)
        return outbuf
      end
      return res
    end

    len = coerce_int(length)
    raise ArgumentError, "negative length #{len} given" if len < 0
    if len == 0
      if outbuf
        outbuf.clear
        return outbuf
      end
      return "".b
    end

    if str.nil? || @state.pos >= str.bytesize
      outbuf.clear if outbuf
      return nil
    end

    chunk = str.byteslice(@state.pos, len)
    @state.pos += chunk.bytesize
    chunk.force_encoding(Encoding::ASCII_8BIT)
    return fill_outbuf(outbuf, chunk) if outbuf
    chunk
  end

  #: (?int?, ?string?) -> String
  def sysread(maxlen = nil, outbuf = nil)
    val = read(maxlen, outbuf)
    raise EOFError, "end of file reached" if val.nil?
    val
  end
  alias readpartial sysread

  #: (int?, ?string?, ?exception: boolish, **untyped) -> String?
  def read_nonblock(maxlen, outbuf = nil, exception: true, **_)
    val = read(maxlen, outbuf)
    if val.nil?
      return nil if exception.equal?(false)
      raise EOFError, "end of file reached"
    end
    val
  end

  #: (int, int, ?string?) -> String
  def pread(maxlen, offset, outbuf = nil)
    check_readable(check_frozen: false)
    len = coerce_int(maxlen)
    raise ArgumentError, "negative length #{len} given" if len < 0
    off = coerce_int(offset)
    raise Errno::EINVAL if off < 0
    outbuf = coerce_outbuf(outbuf) unless outbuf.nil?
    if len == 0
      if outbuf
        outbuf.clear
        return outbuf
      end
      return "".b
    end
    str = @state.string
    if str.nil? || off >= str.bytesize
      raise EOFError, "end of file reached"
    end
    chunk = str.byteslice(off, len)
    chunk.force_encoding(Encoding::ASCII_8BIT)
    if outbuf
      outbuf.replace(chunk)
      return outbuf
    end
    chunk
  end

  #: () -> Integer?
  def getbyte
    check_readable
    str = @state.string
    return nil if str.nil? || @state.pos >= str.bytesize
    b = str.getbyte(@state.pos)
    @state.pos += 1
    b
  end

  #: () -> Integer
  def readbyte
    b = getbyte
    raise EOFError, "end of file reached" if b.nil?
    b
  end

  #: () -> String?
  def getc
    check_readable
    str = @state.string
    return nil if str.nil? || @state.pos >= str.bytesize
    enc = external_encoding
    clen = enc == Encoding::ASCII_8BIT ? 1 : utf8_char_len(str, @state.pos, str.bytesize)
    ch = str.byteslice(@state.pos, clen)
    ch.force_encoding(enc)
    @state.pos += clen
    ch
  end

  #: () -> String
  def readchar
    ch = getc
    raise EOFError, "end of file reached" if ch.nil?
    ch
  end

  #: ((Integer | string)?) -> nil
  def ungetbyte(b)
    check_readable
    str = @state.string
    return nil if str.nil?
    raise IOError, "not modifiable string" if str.frozen?
    return nil if b.nil?
    bytes = b.is_a?(Integer) ? [b & 0xff].pack("C") : coerce_str(b).b
    pushback_bytes(bytes)
    nil
  end

  #: ((Integer | string)?) -> nil
  def ungetc(ch)
    check_readable
    str = @state.string
    return nil if str.nil?
    raise IOError, "not modifiable string" if str.frozen?
    return nil if ch.nil?
    bytes = if ch.is_a?(Integer)
      if ch < 0
        [ch & 0xff].pack("C")
      else
        ch.chr(str.encoding).b
      end
    else
      coerce_str(ch).b
    end
    pushback_bytes(bytes)
    nil
  end

  #: (?untyped, ?untyped, ?chomp: boolish) -> String?
  def gets(sep = UNSET, limit = UNSET, chomp: false)
    check_readable
    sep_default = sep.equal?(UNSET)
    sep, limit = parse_gets_args(sep, limit)
    if limit == 0
      return nil if @state.string.nil?
      enc = external_encoding
      return enc ? (+"").force_encoding(enc) : +""
    end
    next_line(sep, limit, chomp && (sep_default || !sep.nil?))
  end

  #: (?untyped, ?untyped, ?chomp: boolish) -> String
  def readline(sep = UNSET, limit = UNSET, chomp: false)
    line = gets(sep, limit, chomp: chomp)
    raise EOFError, "end of file reached" if line.nil?
    line
  end

  #: (?untyped, ?untyped, ?chomp: boolish) -> Array[String]
  def readlines(sep = UNSET, limit = UNSET, chomp: false)
    check_readable
    sep_default = sep.equal?(UNSET)
    sep, limit = parse_gets_args(sep, limit)
    raise ArgumentError, "invalid limit: 0 for readlines" if limit == 0
    do_chomp = chomp && (sep_default || !sep.nil?)
    lines = []
    while (line = next_line(sep, limit, do_chomp))
      lines << line
    end
    lines
  end

  #: (*untyped, ?chomp: boolish) ?{ (String) -> untyped } -> (self | Enumerator)
  def each_line(*args, chomp: false)
    unless block_given?
      return chomp ? to_enum(:each_line, *args, chomp: chomp) : to_enum(:each_line, *args)
    end
    if args.size > 2
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..2)"
    end
    check_readable
    sep_arg = args.size >= 1 ? args[0] : UNSET
    limit_arg = args.size >= 2 ? args[1] : UNSET
    sep_default = sep_arg.equal?(UNSET)
    sep, limit = parse_gets_args(sep_arg, limit_arg)
    raise ArgumentError, "invalid limit: 0 for each_line" if limit == 0
    do_chomp = chomp && (sep_default || !sep.nil?)
    while (line = next_line(sep, limit, do_chomp))
      yield line
    end
    self
  end
  alias each each_line

  #: () ?{ (Integer) -> untyped } -> (self | Enumerator)
  def each_byte
    return to_enum(:each_byte) unless block_given?
    check_readable
    while (b = getbyte)
      yield b
    end
    self
  end

  #: () ?{ (String) -> untyped } -> (self | Enumerator)
  def each_char
    return to_enum(:each_char) unless block_given?
    check_readable
    while (ch = getc)
      yield ch
    end
    self
  end

  #: () ?{ (Integer) -> untyped } -> (self | Enumerator)
  def each_codepoint
    return to_enum(:each_codepoint) unless block_given?
    check_readable
    loop do
      check_readable
      str = @state.string
      break if str.nil? || @state.pos >= str.bytesize
      enc = external_encoding
      clen = enc == Encoding::ASCII_8BIT ? 1 : utf8_char_len(str, @state.pos, str.bytesize)
      ch = str.byteslice(@state.pos, clen)
      ch.force_encoding(enc)
      cp = ch.ord
      @state.pos += clen
      yield cp
    end
    self
  end

  if defined?(::IO::Console) && (m = ::IO::Console.instance_variable_get(:@stringio_methods))
    include m
  end

  private

  #: () -> void
  def detach_after_open
    @state.encoding = external_encoding
    @state.string = nil
    @state.pos = 0
    @state.lineno = 0
    @state.detached = true
    @closed_read = true
    @closed_write = true
  end

  #: (StringIO) -> void
  def copy_handle_from(orig)
    @state = orig.instance_variable_get(:@state)
    @readable = orig.instance_variable_get(:@readable)
    @writable = orig.instance_variable_get(:@writable)
    @closed_read = orig.instance_variable_get(:@closed_read)
    @closed_write = orig.instance_variable_get(:@closed_write)
    @append = orig.instance_variable_get(:@append)
  end

  #: (untyped, untyped, Hash[Symbol, untyped]) -> void
  def init_io(string, mode, opts)
    if string.equal?(UNSET)
      str = (+"").force_encoding(Encoding.default_external)
    elsif string.nil?
      str = nil
    else
      str = coerce_str(string)
    end

    opt_mode = opts.delete(:mode)
    opt_binmode = opts.key?(:binmode) ? opts.delete(:binmode) : UNSET
    opt_textmode = opts.key?(:textmode) ? opts.delete(:textmode) : UNSET
    opt_encoding = opts.key?(:encoding) ? opts.delete(:encoding) : UNSET
    opt_ext_enc = opts.key?(:external_encoding) ? opts.delete(:external_encoding) : UNSET
    opt_int_enc = opts.key?(:internal_encoding) ? opts.delete(:internal_encoding) : UNSET
    opt_flags = opts.key?(:flags) ? opts.delete(:flags) : UNSET
    unless opts.empty?
      raise ArgumentError, "unknown keyword: #{opts.keys.map(&:inspect).join(', ')}"
    end

    if !mode.nil? && !opt_mode.nil?
      raise ArgumentError, "mode specified twice"
    end
    mode = opt_mode if mode.nil?

    if !opt_binmode.equal?(UNSET) && !opt_binmode.nil? && !opt_textmode.equal?(UNSET) && opt_textmode
      raise ArgumentError, "both textmode and binmode specified"
    end

    if !opt_encoding.equal?(UNSET) && (!opt_ext_enc.equal?(UNSET) || !opt_int_enc.equal?(UNSET))
      raise ArgumentError, "encoding specified twice"
    end

    oflags = 0
    append = false
    trunc = false
    mode_bin = false
    mode_text = false
    mode_enc = nil

    if mode.nil?
      oflags = (!str.nil? && str.frozen?) ? IO::RDONLY : IO::RDWR
    elsif (mstr = String.try_convert(mode))
      if mstr.include?(":")
        mstr, mode_enc = mstr.split(":", 2)
        if !opt_encoding.equal?(UNSET) || !opt_ext_enc.equal?(UNSET) || !opt_int_enc.equal?(UNSET)
          raise ArgumentError, "encoding specified twice"
        end
      end

      raise ArgumentError, "invalid access mode #{mstr}" if mstr.empty?
      base = mstr[0]
      rest = mstr[1..]
      plus = false
      rest.each_char do |c|
        case c
        when "+" then plus = true
        when "b" then mode_bin = true
        when "t" then mode_text = true
        when "x"
          raise ArgumentError, "invalid access mode #{mstr}" unless base == "w"
        else
          raise ArgumentError, "invalid access mode #{mstr}"
        end
      end
      if mode_bin && mode_text
        raise ArgumentError, "both textmode and binmode specified"
      end
      if (mode_bin || mode_text) && (!opt_binmode.equal?(UNSET) || !opt_textmode.equal?(UNSET))
        raise ArgumentError, "binmode/textmode specified twice"
      end

      case base
      when "r"
        oflags = plus ? IO::RDWR : IO::RDONLY
      when "w"
        oflags = plus ? IO::RDWR : IO::WRONLY
        trunc = true
      when "a"
        oflags = plus ? IO::RDWR : IO::WRONLY
        append = true
      else
        raise ArgumentError, "invalid access mode #{mstr}"
      end
    elsif (m = Integer.try_convert(mode))
      oflags = m & 3
      append = (m & IO::APPEND) != 0
      trunc = (m & IO::TRUNC) != 0
      mode_bin = defined?(IO::BINARY) && (m & IO::BINARY) != 0
    else
      raise TypeError, "no implicit conversion of #{mode.class} into Integer"
    end

    unless opt_flags.equal?(UNSET) || opt_flags.nil?
      f = coerce_int(opt_flags)
      oflags |= (f & 3)
      append = true if (f & IO::APPEND) != 0
      trunc = true if (f & IO::TRUNC) != 0
      mode_bin = true if defined?(IO::BINARY) && (f & IO::BINARY) != 0
    end

    rw = oflags & 3
    closed_read = (rw == IO::WRONLY || rw == 3)
    closed_write = (rw == IO::RDONLY || rw == 3)

    if !closed_write && !str.nil? && str.frozen?
      raise Errno::EACCES, "not modifiable string"
    end

    str.clear if trunc && !str.nil?

    @state = State.new(str, 0, 0, nil)
    @readable = !closed_read
    @writable = !closed_write
    @closed_read = closed_read
    @closed_write = closed_write
    @append = append

    if mode_bin || (!opt_binmode.equal?(UNSET) && opt_binmode)
      apply_encoding(Encoding::ASCII_8BIT)
    end

    if mode_enc
      set_encoding(mode_enc)
    elsif !opt_encoding.equal?(UNSET) && !opt_encoding.nil?
      set_encoding(opt_encoding)
    elsif !opt_ext_enc.equal?(UNSET) && !opt_ext_enc.nil?
      set_encoding(opt_ext_enc)
    end
  end

  #: () -> bool
  def string_frozen?
    str = @state.string
    !str.nil? && str.frozen?
  end

  #: (Encoding) -> void
  def apply_encoding(enc)
    str = @state.string
    str.force_encoding(enc) unless closed_write? || str.nil?
    @state.encoding = enc
  end

  #: () -> void
  def check_frozen
    raise FrozenError, "can't modify frozen StringIO" if frozen?
  end

  #: (?check_frozen: bool) -> void
  def check_readable(check_frozen: true)
    self.check_frozen if check_frozen
    raise IOError, "not opened for reading" if closed_read?
  end

  #: () -> void
  def check_writable
    check_frozen
    raise IOError, "not opened for writing" if closed_write?
  end

  #: (untyped) -> String
  def coerce_str(val)
    res = String.try_convert(val)
    raise TypeError, "no implicit conversion of #{val.class} into String" if res.nil?
    res
  end

  #: (untyped) -> Integer
  def coerce_int(val)
    res = Integer.try_convert(val)
    raise TypeError, "no implicit conversion of #{val.class} into Integer" if res.nil?
    res
  end

  #: (untyped) -> String
  def coerce_outbuf(val)
    buf = coerce_str(val)
    raise FrozenError, "can't modify frozen String" if buf.frozen?
    raise ArgumentError, "cannot read into the underlying string" if buf.equal?(@state.string)
    buf
  end

  #: (String, String) -> String
  def fill_outbuf(outbuf, data)
    enc = outbuf.encoding
    outbuf.replace(data.b)
    outbuf.force_encoding(enc)
    outbuf
  end

  #: (untyped, Hash[Integer, bool]?) -> Hash[Integer, bool]?
  def write_puts_item(item, seen)
    if item.is_a?(String)
      item.getbyte(-1) == 0x0A ? write(item) : write(item, "\n")
    elsif item.is_a?(Array) || (ary = Array.try_convert(item))
      arr = ary || item
      seen ||= {}
      id = arr.object_id
      if seen[id]
        write("[...]\n")
      else
        seen[id] = true
        begin
          arr.each { |el| seen = write_puts_item(el, seen) }
        ensure
          seen.delete(id)
        end
      end
    else
      s = item.to_s
      s = KERNEL_TO_S.bind_call(item) unless s.is_a?(String)
      s.getbyte(-1) == 0x0A ? write(s) : write(s, "\n")
    end
    seen
  end

  #: (String) -> void
  def pushback_bytes(bytes)
    len = bytes.bytesize
    return if len == 0

    str = @state.string
    orig_enc = str.encoding
    flip = orig_enc != Encoding::ASCII_8BIT
    begin
      str.force_encoding(Encoding::ASCII_8BIT) if flip
      pos = @state.pos
      cur_size = str.bytesize
      str << ("\x00".b * (pos - cur_size)) if pos > cur_size
      if pos >= len
        pos -= len
        str[pos, len] = bytes
      else
        str[0, pos] = bytes
        pos = 0
      end
      @state.pos = pos
    ensure
      str.force_encoding(orig_enc) if flip
    end
  end

  #: (untyped, untyped) -> [String?, Integer?]
  def parse_gets_args(sep, limit)
    if sep.equal?(UNSET) && limit.equal?(UNSET)
      return [$/, nil]
    end

    if limit.equal?(UNSET)
      if sep.nil?
        return [nil, nil]
      elsif (s = String.try_convert(sep))
        return [s, nil]
      elsif (n = Integer.try_convert(sep))
        return [$/, n]
      else
        raise TypeError, "no implicit conversion of #{sep.class} into String"
      end
    end

    sep_val = sep.nil? ? nil : coerce_str(sep)
    lim_val = limit.nil? ? nil : coerce_int(limit)
    [sep_val, lim_val]
  end

  #: (String?, Integer?, boolish) -> String?
  def next_line(sep, limit, chomp)
    str = @state.string
    return nil if str.nil?
    total = str.bytesize
    return nil if @state.pos >= total
    enc = external_encoding
    limit = nil if limit && limit < 0

    if sep && enc && enc != sep.encoding && !sep.ascii_only?
      raise ArgumentError, "encoding mismatch: #{enc} IO with #{sep.encoding} RS"
    end

    start = @state.pos
    if sep.nil?
      raw = slice_at_limit(str, start, total, limit, enc)
      @state.pos = start + raw.bytesize
      @state.lineno += 1
      return chomp ? raw.chomp : raw
    elsif sep.empty?
      while start < total && str.getbyte(start) == 0x0A
        start += 1
      end
      @state.pos = start
      return nil if start >= total
      idx = str.byteindex(str.encoding == Encoding::BINARY ? "\n\n".b : "\n\n", start)
      if idx
        raw_end = idx + 2
        if limit && (raw_end - start) > limit
          raw = slice_at_limit(str, start, total, limit, enc)
          @state.pos = start + raw.bytesize
          @state.lineno += 1
          return raw
        end
        max_end = limit && (start + limit) < total ? start + limit : total
        extra = raw_end
        while extra < max_end && str.getbyte(extra) == 0x0A
          extra += 1
        end
        @state.pos = extra
        @state.lineno += 1
        out_len = chomp ? (idx - start) : (extra - start)
        res = str.byteslice(start, out_len)
        res.force_encoding(enc)
        return res
      else
        raw = slice_at_limit(str, start, total, limit, enc)
        @state.pos = start + raw.bytesize
        @state.lineno += 1
        return raw
      end
    else
      # A separator is bytes, so the default UTF-8 `$/` still splits a binary String.
      sep = sep.dup.force_encoding(str.encoding) unless sep.encoding == str.encoding
      idx = str.byteindex(sep, start)
      if idx
        sep_len = sep.bytesize
        raw_len = (idx - start) + sep_len
        if limit && raw_len > limit
          raw = slice_at_limit(str, start, total, limit, enc)
          @state.pos = start + raw.bytesize
          @state.lineno += 1
          return raw
        end
        @state.pos = start + raw_len
        @state.lineno += 1
        out_len = raw_len
        if chomp
          out_len -= sep_len
          if sep == "\n" && out_len > 0 && str.getbyte(start + out_len - 1) == 0x0D
            out_len -= 1
          end
        end
        res = str.byteslice(start, out_len)
        res.force_encoding(enc)
        return res
      else
        raw = slice_at_limit(str, start, total, limit, enc)
        @state.pos = start + raw.bytesize
        @state.lineno += 1
        return raw
      end
    end
  end

  #: (String, Integer, Integer, Integer?, Encoding) -> String
  def slice_at_limit(str, start, total, limit, enc)
    avail = total - start
    if limit.nil? || avail <= limit
      res = str.byteslice(start, avail)
      res.force_encoding(enc)
      return res
    end
    end_pos = start + limit
    if enc != Encoding::ASCII_8BIT && end_pos < total && (str.getbyte(end_pos) & 0xC0) == 0x80
      lead = end_pos - 1
      min_lead = end_pos > 3 ? end_pos - 3 : 0
      min_lead = start if min_lead < start
      while lead > min_lead && (str.getbyte(lead) & 0xC0) == 0x80
        lead -= 1
      end
      clen = utf8_char_len(str, lead, total)
      end_pos = lead + clen if lead + clen > end_pos
    end
    res = str.byteslice(start, end_pos - start)
    res.force_encoding(enc)
    res
  end

  #: (String, Integer, Integer) -> Integer
  def utf8_char_len(str, pos, total)
    b0 = str.getbyte(pos)
    return 1 if b0 < 0x80
    rem = total - pos
    return 1 if rem < 2
    b1 = str.getbyte(pos + 1)
    if b0 >= 0xC2 && b0 <= 0xDF
      return 2 if (b1 & 0xC0) == 0x80
    elsif b0 >= 0xE0 && b0 <= 0xEF
      b1_ok = b0 == 0xE0 ? (b1 >= 0xA0 && b1 <= 0xBF) :
              b0 == 0xED ? (b1 >= 0x80 && b1 <= 0x9F) :
                           (b1 >= 0x80 && b1 <= 0xBF)
      if b1_ok
        return 2 if rem == 2
        return 3 if (str.getbyte(pos + 2) & 0xC0) == 0x80
      end
    elsif b0 >= 0xF0 && b0 <= 0xF4
      b1_ok = b0 == 0xF0 ? (b1 >= 0x90 && b1 <= 0xBF) :
              b0 == 0xF4 ? (b1 >= 0x80 && b1 <= 0x8F) :
                           (b1 >= 0x80 && b1 <= 0xBF)
      if b1_ok
        return 2 if rem == 2
        if (str.getbyte(pos + 2) & 0xC0) == 0x80
          return 3 if rem == 3
          return 4 if (str.getbyte(pos + 3) & 0xC0) == 0x80
        end
      end
    end
    1
  end
end
