# frozen_string_literal: true

require_relative "../../helper"
require "stringio"
require "io/console"

class TestStringIO < ZRuby::TestCase
  def test_open_detaches_string_and_preserves_encoding
    captured = nil
    duped = nil
    ret = StringIO.open(+"hello") do |io|
      captured = io
      duped = io.dup
      io.read
    end
    assert_equal "hello", ret
    assert_predicate captured, :closed?
    assert_nil captured.string
    assert_equal 0, captured.size
    assert_equal Encoding::UTF_8, captured.external_encoding
    assert_predicate duped, :closed?
    assert_nil duped.string
    assert_raise(IOError) { captured.read }
    assert_raise(IOError) { captured.write("x") }
    assert_raise(IOError) { duped.read }
  end

  def test_open_when_frozen_inside_block
    ret = StringIO.open(+"hello") do |io|
      io.freeze
      :ok
    end
    assert_equal :ok, ret
  end

  def test_null_device_stringio
    io = StringIO.new(nil)
    assert_nil io.string
    assert_nil io.external_encoding
    assert_equal 0, io.size
    assert_predicate io, :eof?
    assert_nil io.read
    buf = +"keep"
    assert_nil io.read(nil, buf)
    assert_equal "keep", buf
    assert_nil io.read(1)
    assert_equal "", io.read(0)
    assert_nil io.gets
    assert_nil io.gets(0)
    assert_nil io.getc
    assert_nil io.getbyte
    assert_equal 0, io.write("ignored")
    assert_equal false, io.truncate(0)
    assert_nil io.ungetc("a")
  end

  def test_frozen_stringio_checks_frozen_before_mutation_or_validation
    str = +"hello"
    io = StringIO.new(str)
    io.freeze

    # Only eof? and pread succeed on a frozen StringIO.
    refute_predicate io, :eof?
    assert_equal "he".b, io.pread(2, 0)

    # Mutators and position-advancing reads raise FrozenError without corrupting @string.
    assert_raise(FrozenError) { io.truncate(0) }
    assert_raise(FrozenError) { io.write("X") }
    assert_raise(FrozenError) { io.write("") }
    assert_raise(FrozenError) { io.putc("") }
    assert_raise(FrozenError) { io.ungetc("X") }
    assert_raise(FrozenError) { io.ungetc(nil) }
    assert_raise(FrozenError) { io.ungetbyte(nil) }
    assert_raise(FrozenError) { io.read(0) }
    assert_raise(FrozenError) { io.read }
    assert_raise(FrozenError) { io.gets }
    assert_raise(FrozenError) { io.getc }
    assert_raise(FrozenError) { io.getbyte }
    assert_raise(FrozenError) { io.string = Object.new }
    assert_raise(FrozenError) { io.pos = -1 }
    assert_raise(FrozenError) { io.lineno = "bad" }
    assert_raise(FrozenError) { io.seek(-1) }
    assert_raise(FrozenError) { io.rewind }
    assert_raise(FrozenError) { io.close }
    assert_raise(FrozenError) { io.close_read }
    assert_raise(FrozenError) { io.close_write }
    assert_raise(FrozenError) { io.binmode }
    assert_raise(FrozenError) { io.set_encoding(Encoding::BINARY) }
    assert_raise(FrozenError) { io.set_encoding_by_bom }
    assert_raise(FrozenError) { io.reopen(+"nope") }
    assert_equal "hello", str
    assert_equal 0, io.pos
  end

  def test_mode_and_option_validation
    assert_raise(ArgumentError) { StringIO.new(+"abc", "rw") }
    assert_raise(ArgumentError) { StringIO.new(+"abc", "rx") }
    assert_raise(ArgumentError) { StringIO.new(+"abc", "rgarbage") }
    assert_raise(ArgumentError) { StringIO.new(+"abc", "wb+t") }
    assert_raise(ArgumentError) { StringIO.new(+"abc", "r", binmode: true, textmode: true) }
    assert_raise(ArgumentError) { StringIO.new(+"abc", "r", binmode: false, textmode: true) }
    assert_raise(TypeError) { StringIO.new(+"abc", "r+", flags: "bad") }

    s1 = +"abc"
    io1 = StringIO.new(s1, "r+", flags: IO::TRUNC)
    assert_equal "", io1.string

    s2 = +"abc"
    io2 = StringIO.new(s2, "r+", flags: IO::APPEND)
    io2.write("d")
    assert_equal "abcd", io2.string

    io3 = StringIO.new(+"abc", "r", binmode: 1)
    assert_equal Encoding::ASCII_8BIT, io3.external_encoding

    io4 = StringIO.new(+"abc", "r", binmode: nil, textmode: true)
    assert_predicate io4, :closed_write?

    io5 = StringIO.new(+"abc", "r", flags: IO::RDWR)
    refute_predicate io5, :closed_read?
    refute_predicate io5, :closed_write?

    io6 = StringIO.new(+"abc", "w", flags: IO::RDWR)
    assert_predicate io6, :closed_read?
    assert_predicate io6, :closed_write?
  end

  def test_reopen_and_dup_shared_state
    a = StringIO.new(+"hello")
    b = a.dup
    assert_equal "he", a.read(2)
    assert_equal 2, b.pos
    b.close_read
    refute_predicate a, :closed_read?
    assert_predicate b, :closed_read?

    io = StringIO.new("frozen".freeze)
    io.reopen
    assert_equal "", io.string
    refute_predicate io, :closed_write?

    str_obj = Object.new
    def str_obj.to_str
      +"from_to_str"
    end
    io.reopen(str_obj, nil)
    assert_equal "from_to_str", io.string

    holder = Object.new
    def holder.to_strio
      StringIO.new(+"from_strio", "r")
    end
    io.reopen(holder)
    assert_equal "from_strio", io.string
    assert_predicate io, :closed_write?

    assert_raise(Errno::EACCES) { io.reopen("frozen".freeze, "w") }
    assert_raise(FrozenError) { io.reopen("frozen".freeze, IO::RDONLY | IO::TRUNC) }
  end

  def test_encoding_rules_and_readonly_isolation
    s = +"abc"
    ro = StringIO.new(s, "r")
    ro.binmode
    assert_equal Encoding::ASCII_8BIT, ro.external_encoding
    assert_equal Encoding::UTF_8, s.encoding

    rw = StringIO.new(+"abc".b)
    rw.set_encoding(nil)
    assert_equal Encoding::UTF_8, rw.external_encoding
    assert_equal Encoding::UTF_8, rw.string.encoding

    io = StringIO.new(+"a")
    io.binmode
    io.string = +"utf8"
    assert_equal Encoding::ASCII_8BIT, io.external_encoding

    assert_raise(TypeError) { io.string = nil }
    io.string = "frozen".freeze
    assert_predicate io, :closed_write?
    assert_raise(IOError) { io.close_write }
    io.string = +"mutable"
    refute_predicate io, :closed_write?
  end

  def test_gets_readline_readlines_each_line_edge_cases
    io = StringIO.new("a\nb\nc")
    assert_equal "a", io.gets(chomp: true)
    assert_equal "b\n", io.readline
    assert_equal ["c"], io.readlines
    assert_raise(EOFError) { io.readline }

    assert_raise(ArgumentError) { StringIO.new("abc").readlines(0) }
    assert_raise(ArgumentError) { StringIO.new("abc").each_line(0) { |_| } }

    # Explicit nil separator ignores chomp: true; chomp accepts any truthy/falsy value.
    assert_equal "abc\n", StringIO.new("abc\n").gets(nil, chomp: true)
    assert_equal "a\n", StringIO.new("a\n").gets(chomp: nil)
    assert_equal "a", StringIO.new("a\n").gets(chomp: 1)
    assert_equal ["a"], StringIO.new("a\n").readlines(chomp: 1)
    assert_equal ["a\n"], StringIO.new("a\n").each_line(chomp: nil).to_a

    # chomp: true only strips matched separator (and preceding \r for "\n"), never bare \r.
    assert_equal "ab", StringIO.new("ab\r\n").gets("\n", chomp: true)
    assert_equal "ab\r", StringIO.new("ab\r").gets("\n", chomp: true)
    assert_equal "ab\r", StringIO.new("ab\r\n").gets("\n", 3, chomp: true)

    # Paragraph mode chomp only strips paragraph boundaries, and limit is respected.
    assert_equal ["a", "b\n"], StringIO.new("a\n\nb\n").readlines("", chomp: true)
    assert_equal "ab\n", StringIO.new("ab\ncd\n\nef").gets("", 3, chomp: true)
    assert StringIO.new("a\n\n\n\nb").gets("", 4).bytesize <= 4

    # Separator encoding mismatch raises ArgumentError.
    assert_raise(ArgumentError) { StringIO.new("café\n").gets("\xC3".b) }
    assert_raise(ArgumentError) { StringIO.new("café\n".b).gets("é") }

    # gets(0) at EOF returns "".
    eof_io = StringIO.new("a")
    eof_io.gets
    assert_equal "", eof_io.gets(0)

    # Multibyte limit does not split a UTF-8 codepoint mid-sequence.
    mb = StringIO.new("aé😀z")
    assert_equal "aé", mb.gets(2)
    assert_equal "😀", mb.gets(1)
    assert_equal "z", mb.gets(10)

    # Enumerator does not expose internal sentinels.
    enum = StringIO.new("x\ny").each_line
    assert_equal ["x\n", "y"], enum.to_a
    refute enum.inspect.include?("Object")
  end

  def test_getc_each_char_each_codepoint_and_console_methods
    io = StringIO.new("aé😀")
    assert_equal "a", io.getc
    assert_equal "é", io.getch
    assert_equal "😀", io.readchar
    assert_nil io.getc
    assert_raise(EOFError) { io.readchar }

    io.rewind
    assert_equal ["a", "é", "😀"], io.each_char.to_a
    io.rewind
    assert_equal [97, 233, 128512], io.each_codepoint.to_a

    # Truncated multibyte UTF-8 at EOF is returned as one chunk, not split into 1-byte pieces.
    assert_equal [240, 159, 152], StringIO.new("\xF0\x9F\x98".dup.force_encoding(Encoding::UTF_8)).getc.bytes
    assert_equal [226, 130], StringIO.new("\xE2\x82".dup.force_encoding(Encoding::UTF_8)).getc.bytes
    assert_equal [226], StringIO.new("\xE2\x82a".dup.force_encoding(Encoding::UTF_8)).getc.bytes

    # Invalid UTF-8 in each_codepoint raises without advancing pos past bad byte.
    bad = StringIO.new("\xFFa".dup.force_encoding(Encoding::UTF_8))
    assert_raise(ArgumentError) { bad.each_codepoint { |_| } }
    assert_equal 0, bad.pos

    # getpass writes prompt & trailing newline to self and validates prompt type.
    gp = StringIO.new(+"secret\n")
    assert_equal "et", gp.getpass("pw: ")
    assert_equal "pw: et\n\n", gp.string
    assert_raise(TypeError) { StringIO.new(+"a\n").getpass(false) }
  end

  def test_ungetc_and_ungetbyte_edge_cases
    io = StringIO.new(+"abcd")
    io.pos = 2
    assert_nil io.ungetc("é")
    assert_equal 0, io.pos
    assert_equal "écd", io.string

    io_neg = StringIO.new(+"ab")
    io_neg.pos = 1
    assert_nil io_neg.ungetc(-1)
    assert_equal [255, 98], io_neg.string.bytes

    frozen_io = StringIO.new("abc".freeze)
    assert_raise(IOError) { frozen_io.ungetc(nil) }
    assert_raise(IOError) { frozen_io.ungetc("") }
    assert_raise(IOError) { frozen_io.ungetbyte(nil) }
    assert_raise(IOError) { frozen_io.ungetbyte("") }

    io2 = StringIO.new(+"\u01a9")
    assert_equal 0xc6, io2.getbyte
    assert_nil io2.ungetbyte(0xce)
    assert_equal "\u03a9", io2.string

    io3 = StringIO.new(+"ab")
    io3.pos = 5
    io3.ungetc("Z")
    assert_equal "ab\x00\x00Z", io3.string
    assert_equal 4, io3.pos
  end

  def test_seek_whence_variants
    io = StringIO.new("abcdef")
    assert_equal 0, io.seek(2, nil)
    assert_equal 2, io.pos
    assert_equal 0, io.seek(1, :CUR)
    assert_equal 3, io.pos
    assert_equal 0, io.seek(-2, :END)
    assert_equal 4, io.pos
    assert_equal 0, io.seek(1, :SET)
    assert_equal 1, io.pos

    w = Object.new
    def w.to_int = IO::SEEK_CUR
    assert_equal 0, io.seek(2, w)
    assert_equal 3, io.pos
    assert_raise(TypeError) { io.seek(0, "bad") }
  end

  def test_truncate_read_outbuf_and_pread
    str = +"abcdef"
    io = StringIO.new(str)
    io.pos = 5
    assert_equal 0, io.truncate(3)
    assert_same str, io.string
    assert_equal "abc", str
    assert_equal 5, io.pos
    assert_equal 0, io.truncate(5)
    assert_equal "abc\x00\x00", str
    assert_raise(Errno::EINVAL) { io.truncate(-1) }

    # Cannot read into underlying @string.
    assert_raise(ArgumentError) { io.read(1, str) }

    # read_nonblock requires at least 1 argument.
    assert_raise(ArgumentError) { io.read_nonblock }

    # pread forces ASCII-8BIT on outbuf and does not clear outbuf on EOF.
    io.pos = 1
    pbuf = (+"").force_encoding(Encoding::UTF_8)
    assert_same pbuf, io.pread(2, 1, pbuf)
    assert_equal "bc".b, pbuf
    assert_equal Encoding::ASCII_8BIT, pbuf.encoding
    assert_equal 1, io.pos
    assert_raise(EOFError) { io.pread(2, 10, pbuf) }
    assert_equal "bc".b, pbuf

    # read(length, outbuf) preserves outbuf encoding; read(nil, outbuf) uses external_encoding.
    rio = StringIO.new("hello")
    utf8_buf = (+"").force_encoding(Encoding::UTF_8)
    assert_same utf8_buf, rio.read(2, utf8_buf)
    assert_equal Encoding::UTF_8, utf8_buf.encoding
    bin_buf = +"".b
    assert_same bin_buf, rio.read(2, bin_buf)
    assert_equal Encoding::ASCII_8BIT, bin_buf.encoding
    bin_buf2 = +"".b
    assert_same bin_buf2, rio.read(nil, bin_buf2)
    assert_equal Encoding::UTF_8, bin_buf2.encoding
  end

  def test_set_encoding_by_bom_offset_and_utf8
    io = StringIO.new("\xEF\xBB\xBFhello".b, "rb")
    assert_equal Encoding::UTF_8, io.set_encoding_by_bom
    assert_equal Encoding::UTF_8, io.external_encoding
    assert_equal 3, io.pos
    assert_equal "hello", io.read

    # Always inspects from offset 0, not @pos.
    mid = StringIO.new("xx\xEF\xBB\xBFhi".b, "rb")
    mid.pos = 2
    assert_nil mid.set_encoding_by_bom
    assert_equal 2, mid.pos

    # Detects BOM in non-binary "r" mode too.
    r_io = StringIO.new("\xEF\xBB\xBFhi".b, "r")
    assert_equal Encoding::UTF_8, r_io.set_encoding_by_bom
    assert_equal 3, r_io.pos

    inc = StringIO.new("\xEF\xBBa".b, "rb")
    assert_nil inc.set_encoding_by_bom
    assert_equal Encoding::ASCII_8BIT, inc.external_encoding
    assert_equal "\xEF\xBBa".b, inc.read
  end

  # Puma's IOBuffer relies on this.
  def test_initialize_returns_the_stringio
    result = nil
    klass = Class.new(StringIO) do
      define_method(:initialize) { |*args| result = super(*args) }
    end
    assert_same klass.new, result
    assert_same klass.new("a"), result
    assert_same klass.new(+"a", "r+"), result
  end
end
