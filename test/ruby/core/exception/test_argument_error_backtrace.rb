require_relative "../../helper"

# An ArgumentError from binding a method's arguments starts at the method's def
# line, with the call below it. Action View tells a template's missing or
# unknown strict local from an ArgumentError raised inside it this way.
class TestArgumentErrorBacktrace < ZRuby::TestCase
  def keywords(a,
               b:)
    a
  end

  def optional(a, b = 1) = a

  define_method(:defined) do |a, b:|
    a
  end

  def top_two
    yield
  rescue ArgumentError => e
    top, below = e.backtrace_locations
    [top.lineno, top.label, below.lineno]
  end

  def test_missing_and_unknown_keywords
    assert_equal [7, "TestArgumentErrorBacktrace#keywords", __LINE__], top_two { keywords(1) }
    assert_equal [7, "TestArgumentErrorBacktrace#keywords", __LINE__], top_two { keywords(1, b: 1, c: 2) }
  end

  def test_wrong_number_of_arguments
    assert_equal [12, "TestArgumentErrorBacktrace#optional", __LINE__], top_two { optional }
    assert_equal [12, "TestArgumentErrorBacktrace#optional", __LINE__], top_two { public_send(:optional, 1, 2, 3) }
  end

  def test_a_define_method_body
    top, line = top_two { defined(1) }.values_at(0, 2)
    assert_equal [14, __LINE__ - 1], [top, line]
  end

  def test_a_builtin_has_the_callers_line
    top = begin
      [1].first(*[1, 2])
    rescue ArgumentError => e
      loc = e.backtrace_locations.first
      [loc.path, loc.lineno, loc.label]
    end
    assert_equal [__FILE__, __LINE__ - 5, "Array#first"], top
  end
end
