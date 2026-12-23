# frozen_string_literal: true

require_relative "../helper"

# A bare `*`, `**` or `&` passes on the method's anonymous parameter, from the method
# itself or from a block inside it.
class TestAnonymousArguments < ZRuby::TestCase
  def all(*args, **kwargs, &blk) = [args, kwargs, blk&.call]

  def once = yield

  def rest(*) = once { all(*) }

  def keywords(**) = once { all(**) }

  def block(&) = once { all(&) }

  def test_each_kind_from_a_block
    assert_equal [[1, 2], {}, nil], rest(1, 2)
    assert_equal [[], {}, nil], rest
    assert_equal [[], { a: 1 }, nil], keywords(a: 1)
    assert_equal [[], {}, nil], keywords
    assert_equal [[], {}, :b], block { :b }
    assert_equal [[], {}, nil], block
  end

  def nested(a, *, k: 1, **, &) = once { once { all(a, *, 9, k:, **, z: 1, &) } }

  def test_nested_blocks_and_other_arguments
    assert_equal [[1, 2, 3, 9], { k: 4, q: 5, z: 1 }, :b], nested(1, 2, 3, k: 4, q: 5) { :b }
  end

  def deferred(*, **, &) = -> { all(*, **, &) }

  def test_a_lambda_that_outlives_the_method
    first = deferred(1, k: 2) { :x }
    deferred(3, k: 4) { :y }
    GC.start
    assert_equal [[1], { k: 2 }, :x], first.call
    assert_equal [[1], { k: 2 }, :x], first.call
  end

  def in_for(*)
    got = nil
    for i in [1, 2] do got = all(*, i) end
    got
  end

  def in_rescue(*)
    once do
      raise "x"
    rescue RuntimeError
      all(*)
    end
  end

  def in_thread(*) = Thread.new { all(*) }.value

  def in_fiber(*) = Fiber.new { all(*) }.resume

  def test_other_scopes
    assert_equal [[5, 2], {}, nil], in_for(5)
    assert_equal [[5], {}, nil], in_rescue(5)
    assert_equal [[5], {}, nil], in_thread(5)
    assert_equal [[5], {}, nil], in_fiber(5)
  end

  def yielded(*, **) = once { yield(*, **) }

  def implicit_rest(*) = [[1, 2]].map { |a,| [a, all(*)] }

  def test_yield_and_a_block_with_an_implicit_rest
    assert_equal [[5], { a: 1 }], yielded(5, a: 1) { |*args, **kwargs| [args, kwargs] }
    assert_equal [[1, [[5], {}, nil]]], implicit_rest(5)
  end

  def array(*) = [*]

  def longer_array(*) = [0, *, 9]

  def array_in_block(*) = once { [[*], [0, *]] }

  def test_array_literals
    args = [1, 2]
    assert_equal args, array(*args)
    refute_same args, array(*args)
    assert_equal [], array
    assert_equal [0, 1, 2, 9], longer_array(1, 2)
    assert_equal [[1, 2], [0, 1, 2]], array_in_block(1, 2)
  end

  def hash_in_block(**) = once { { a: 0, **, c: 3 } }

  def test_hash_literal
    assert_equal({ a: 1, b: 2, c: 3 }, hash_in_block(a: 1, b: 2))
  end

  class Parent
    def m(*args, **kwargs, &blk) = [args, kwargs, blk&.call]
  end

  class Child < Parent
    def m(*, **, &) = [1].map { super(*, **, &) }.first
  end

  def test_explicit_super_in_a_block
    assert_equal [[1], { a: 2 }, :c], Child.new.m(1, a: 2) { :c }
  end
end
