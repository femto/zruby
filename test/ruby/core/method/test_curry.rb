# frozen_string_literal: true

require_relative "../../helper"

class TestMethodCurry < ZRuby::TestCase
  def two(a, b) = [a, b]
  def optional(a, b = 9) = [a, b]
  def splat(a, *rest) = [a, rest]

  def test_curry
    assert_equal [1, 2], method(:two).curry[1][2]
    assert_equal [1, 2], method(:two).curry[1, 2]
    assert_equal [1, 9], method(:optional).curry[1]
  end

  def test_arity
    assert_equal [1, 2], method(:optional).curry(2)[1][2]
    assert_equal [1, [2, 3]], method(:splat).curry(3)[1][2][3]
    e = assert_raise(ArgumentError) { method(:two).curry(1) }
    assert_equal "wrong number of arguments (given 1, expected 2)", e.message
    assert_raise(ArgumentError) { method(:optional).curry(3) }
  end

  def test_lambda
    assert method(:two).curry.lambda?
    assert method(:two).curry[1].lambda?
    refute proc { |a, b| [a, b] }.curry.lambda?
    refute proc { |a, b| [a, b] }.curry[1].lambda?
  end

  def test_curried_proc_under_instance_exec
    curried = proc { |a, b| [self, a, b] }.curry
    assert_equal [self, 1, 2], "other".instance_exec(1, 2, &curried)
    assert_equal [self, 1, 2], "other".instance_exec(2, &curried[1])
  end
end
