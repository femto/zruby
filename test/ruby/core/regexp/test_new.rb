# frozen_string_literal: true

require_relative "../../helper"

class TestRegexpNew < ZRuby::TestCase
  I = Regexp::IGNORECASE
  X = Regexp::EXTENDED
  M = Regexp::MULTILINE

  def options(...) = Regexp.new(...).options

  def test_string_options
    assert_equal I | M, options("a", "mi")
    assert_equal I | M, options("a", "mimi")
    assert_equal I | X | M, options("a", "imx")
    assert_equal 0, options("a", "")
    assert_equal M, Regexp.compile("a", "m").options
  end

  class Flags < String
    def each_char = self
    def to_s = "x"
    def to_str = "x"
  end

  def test_string_subclass_options
    assert_equal I | M, options("a", Flags.new("mi"))
    e = assert_raise(ArgumentError) { Regexp.new("a", Flags.new("q")) }
    assert_match(/\Aunknown regexp option/, e.message)
  end

  def test_unknown_string_option
    e = assert_raise(ArgumentError) { Regexp.new("a", "mjx") }
    assert_equal "unknown regexp option: mjx", e.message
    assert_raise(ArgumentError) { Regexp.linear_time?("a", "q") }
  end

  def test_other_options
    assert_equal I, options("a", true)
    assert_equal 0, options("a", false)
    assert_equal 0, options("a", nil)
    assert_equal X | M, options("a", X | M)
    assert_equal I, options("a", :m)
  end

  def test_other_options_warn_in_verbose_mode
    verbose, $VERBOSE = $VERBOSE, true
    assert_warning(/test_new\.rb:\d+: warning: expected true or false as ignorecase: :m/) { options("a", :m) }
  ensure
    $VERBOSE = verbose
  end

  def test_a_regexp_keeps_its_own_options
    assert_warning(/test_new\.rb:\d+: warning: flags ignored/) do
      assert_equal M, options(/a/m, "i")
    end
    assert_equal M, options(/a/m)
  end

  def test_pattern_converts_with_to_str
    obj = Object.new
    def obj.to_str = "a.b"
    assert_equal(/a.b/, Regexp.new(obj))
    assert_equal "no implicit conversion of nil into String", assert_raise(TypeError) { Regexp.new(nil) }.message
  end

  class Joined < Regexp
    attr_reader :parts

    def initialize(a, b, flags = nil)
      super(a.is_a?(Regexp) ? a : a + b, flags, timeout: 2.0)
      @parts = [a, b]
    end
  end

  def test_subclass_initialize
    [Joined.new("a", "b", "i"), Joined.compile("a", "b", "i")].each do |re|
      assert_instance_of Joined, re
      assert_equal(/ab/i, re)
      assert_equal 2.0, re.timeout
      assert_equal %w[a b], re.parts
      refute re.frozen?
    end
    line = Joined.instance_method(:initialize).source_location[1] + 1
    assert_warning(/test_new\.rb:#{line}: warning: flags ignored/) { Joined.new(/a/, "b", "i") }
  end

  class NoSuper < Regexp
    def initialize pattern = nil
      super if pattern
    end
  end

  def test_uninitialized
    re = NoSuper.new
    [
      -> { re.source }, -> { re.options }, -> { re.to_s }, -> { re.names }, -> { re.timeout }, -> { re.hash },
      -> { re =~ "a" }, -> { re.match?("a") }, -> { "a".sub(re, "") }, -> { "a".scan(re) }, -> { "a".split(re) },
      -> { re.dup }, -> { Regexp.new(re) }, -> { Regexp.union(re, "a") }, -> { Regexp.linear_time?(re) },
      -> { Marshal.dump(re) }
    ].each do |use|
      assert_equal "uninitialized Regexp", assert_raise(TypeError, &use).message
    end
    assert_match(/\A#<TestRegexpNew::NoSuper:0x\h+>\z/, re.inspect)

    assert_equal Encoding::UTF_8, Encoding.compatible?(re, "a")
    assert_nil Encoding.compatible?("é", re)
    assert_raise(RegexpError) { re.send(:initialize, "[") }
    re.send(:initialize, "a")
    assert_equal 1, re =~ "ba"
  end

  def test_unicode_escape_in_a_binary_pattern
    re = Regexp.new('\u00e9'.b)
    assert_equal Encoding::UTF_8, re.encoding
    assert_equal 1, re =~ "aé"
  end

  def test_noencoding
    re = Regexp.new('[\x80-\xff]', Regexp::NOENCODING)
    assert re.fixed_encoding?
    assert_equal 1, re =~ "a\xe9".b
    assert_raise(RegexpError) { Regexp.new("é", Regexp::NOENCODING) }
    assert_raise(RegexpError) { Regexp.new('\u00e9', Regexp::NOENCODING) }
  end

  def test_escapes_in_comments_are_not_checked
    assert_equal 0, Regexp.new('a(?#\x)') =~ "a"
    assert_equal 0, Regexp.new("a # \\x\n", X) =~ "a"
    assert_raise(RegexpError) { Regexp.new('[\x]') }
  end

  def test_escapes_in_comments_do_not_fix_the_encoding
    refute Regexp.new('a(?#\u00e9\xff)').fixed_encoding?
    refute Regexp.new("a # \\u00e9\n", X).fixed_encoding?
    refute Regexp.new("(?x)a # \\u00e9\n").fixed_encoding?
    assert_equal 0, Regexp.new('a(?#\u00e9)', Regexp::NOENCODING) =~ "a"
    assert Regexp.new('[#\u00e9]', X).fixed_encoding?
    assert Regexp.new('a(?#é)').fixed_encoding?
  end

  def test_casefold
    assert(/a/i.casefold?)
    refute(/a/mx.casefold?)
  end
end
