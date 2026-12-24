# frozen_string_literal: true

require_relative "../../helper"

class TestRegexpUnion < ZRuby::TestCase
  class Pattern
    def initialize(result) = @result = result
    def to_regexp = @result
  end

  def test_try_convert
    re = /a/
    assert_same re, Regexp.try_convert(re)
    assert_same re, Regexp.try_convert(Pattern.new(re))
    assert_nil Regexp.try_convert("a")
    assert_nil Regexp.try_convert(Pattern.new(nil))
    assert_raise(TypeError) { Regexp.try_convert(Pattern.new("a")) }
  end

  def test_union_converts_its_arguments
    assert_equal(/a\.b/, Regexp.union(:"a.b"))
    assert_equal(/a/i, Regexp.union(Pattern.new(/a/i)))
    assert_equal(/(?i-mx:a)|b/, Regexp.union(Pattern.new(/a/i), "b"))
    assert_raise(TypeError) { Regexp.union("a", 1) }
    assert_raise(TypeError) { Regexp.union("a", :b) }
  end

  def test_escape
    assert_equal '\n\t\r\f\v\ \#\-\[\]\{\}\(\)\|\*\.\?\+\^\$\\\\', Regexp.escape("\n\t\r\f\v #-[]{}()|*.?+^$\\")
    assert_equal "a\\.b", Regexp.escape(:"a.b")
    assert_equal "é\\.", Regexp.escape("é.")
    text = "a\nb\tc d#e"
    assert Regexp.new(Regexp.escape(text), Regexp::EXTENDED).match?(text)
  end

  def test_escape_returns_a_new_string
    str = +"abc"
    Regexp.escape(str) << "def"
    assert_equal "abc", str
  end
end
