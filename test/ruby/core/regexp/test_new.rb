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

  def test_casefold
    assert(/a/i.casefold?)
    refute(/a/mx.casefold?)
  end
end
