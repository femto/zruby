require_relative "../helper"

class TestNoMatchingPattern < ZRuby::TestCase
  def assert_no_match reason, value, &block
    error = assert_raise(NoMatchingPatternError, &block)
    assert_equal NoMatchingPatternError, error.class
    assert_equal "#{value.inspect}#{": #{reason}" if reason}", error.message
  end

  def test_a_value
    six = 6
    assert_no_match("6 === 5 does not return true", 5) { 5 => 6 }
    assert_no_match("6 === 5 does not return true", 5) { 5 => ^six }
    assert_no_match("7 === 5 does not return true", 5) { 5 => ^(six + 1) }
    assert_no_match("String === 5 does not return true", 5) { 5 => String => _name }
    assert_no_match("Symbol === 5 does not return true", 5) { 5 => String | Symbol }
    assert_no_match("6 === 5 does not return true", 5) { case 5; in 6; end }
  end

  def test_an_array
    assert_no_match("[1, 2] length mismatch (given 2, expected 1)", [1, 2]) { [1, 2] => [_a] }
    assert_no_match("[1, 2] length mismatch (given 2, expected 3+)", [1, 2]) { [1, 2] => [_a, _b, _c, *] }
    assert_no_match("3 === 2 does not return true", [1, [2]]) { [1, [2]] => [1, [3]] }
    assert_no_match("5 does not respond to #deconstruct", 5) { 5 => [_a] }
    assert_no_match("String === [1] does not return true", [1]) { [1] => String(_a) }
    assert_no_match("[1, 2] does not match to find pattern", [1, 2]) { [1, 2] => [*, 9, *] }
    assert_no_match("[1, 2] does not match to find pattern", [1, 2]) { [1, 2] => [*, {a: 1}, *] }
    assert_no_match("[1] length mismatch (given 1, expected 2+)", [1]) { [1] => [*, 1, 2, *] }
  end

  def test_a_hash
    assert_no_match("2 === 1 does not return true", { a: 1 }) { { a: 1 } => { a: 2 } }
    assert_no_match("{a: 1} is not empty", { a: 1 }) { { a: 1 } => {} }
    assert_no_match("rest of {b: 2} is not empty", { a: 1, b: 2 }) { { a: 1, b: 2 } => { a: 1, **nil } }
    assert_no_match("5 does not respond to #deconstruct_keys", 5) { 5 => { a: 1 } }
  end

  def test_a_guard
    assert_no_match("guard clause does not return true", 5) { case 5; in a if a > 9; end }
    assert_no_match("guard clause does not return true", 5) { case 5; in a unless a < 9; end }
    assert_no_match("6 === 5 does not return true", 5) { case 5; in 6 if true; end }
  end

  # With several clauses there is no single reason to give.
  def test_several_clauses
    assert_no_match(nil, 5) { case 5; in 6; in 7; end }
    assert_no_match(nil, { a: 1 }) { case({ a: 1 }); in { a: 2 }; in { b: 1 }; end }
  end

  def test_a_missing_key
    value = { a: { b: 1 } }
    error = assert_raise(NoMatchingPatternKeyError) { value => { a: { c: } } }
    assert_equal "{a: {b: 1}}: key not found: :c", error.message
    assert_equal :c, error.key
    assert_same value[:a], error.matchee
  end

  # The last side of an alternative that was tried gives the reason.
  def test_a_missing_key_in_an_alternative
    error = assert_raise(NoMatchingPatternKeyError) { { a: 1 } => 5 | { b: 2 } }
    assert_equal "{a: 1}: key not found: :b", error.message
    assert_no_match("5 === {a: 1} does not return true", { a: 1 }) { { a: 1 } => { b: 1 } | 5 }
    { a: 1 } => { b: 1 } | { a: 1 }
  end

  class Counted
    attr_reader :count
    def inspect = "counted #{@count = @count.to_i + 1}"
  end

  def test_a_match_does_not_inspect
    value = Counted.new
    value => Counted => _other
    assert_equal nil, value.count
  end

  def test_in_a_loop
    messages = [1, "a", :b].map do |value|
      value => String | Integer
      :matched
    rescue NoMatchingPatternError => e
      e.message
    end
    assert_equal [:matched, :matched, ":b: Integer === :b does not return true"], messages
  end
end
