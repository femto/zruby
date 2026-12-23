# frozen_string_literal: true

require_relative "../../helper"

class TestProcCompose < ZRuby::TestCase
  class Callable
    def call(x) = [:called, x]
  end

  class PrivateCallable
    private def call(x) = [:private, x]
  end

  INC = proc { |x| x + 1 }
  DOUBLE = ->(x) { x * 2 }

  def test_order
    assert_equal 8, (INC >> DOUBLE).call(3)
    assert_equal 7, (INC << DOUBLE).call(3)
    assert_equal 8, (3.method(:+) >> DOUBLE).call(1)
    assert_equal 5, (3.method(:+) << DOUBLE).call(1)
    assert_equal [4, 6], [1, 2].map(&(INC >> DOUBLE))
  end

  def test_any_callable
    assert_equal [:called, 4], (INC >> Callable.new).call(3)
    assert_equal :called, (:first.to_proc << Callable.new).call(3)
    assert_equal [:called, 4], (3.method(:+) >> Callable.new).call(1)
  end

  def test_private_call
    assert_equal [:private, 4], (INC >> PrivateCallable.new).call(3)
    assert_equal [:private, 4], (3.method(:+) >> PrivateCallable.new).call(1)
    composed = INC << PrivateCallable.new
    assert_raise(NoMethodError) { composed.call(3) }
  end

  def test_not_callable
    [INC, DOUBLE, 3.method(:+)].each do |callee|
      [:>>, :<<].each do |op|
        e = assert_raise(TypeError) { callee.public_send(op, :to_s) }
        assert_equal "callable object is expected", e.message
      end
    end
  end

  def test_lambda
    assert (DOUBLE >> INC).lambda?
    refute (INC >> DOUBLE).lambda?
    assert (INC << DOUBLE).lambda?
    refute (DOUBLE << INC).lambda?
    assert (INC << Callable.new).lambda?
    assert (3.method(:+) >> INC).lambda?
    refute (3.method(:+) << INC).lambda?
  end

  def test_arguments_go_to_the_first_callable
    first = ->(a, b = 2, k: 3, &blk) { [a, b, k, blk&.call] }
    assert_equal [[1, 2, 4, 5]], (first >> ->(x) { [x] }).call(1, k: 4) { 5 }
    assert_equal [{k: 1}, 2, 3, nil], (first >> :itself.to_proc).call({k: 1})
    assert_equal [1, 2], (proc { |x| x } >> proc { |x| x }).call([1, 2])
  end

  def test_keeps_self_under_instance_exec
    assert_equal 8, "other".instance_exec(3, &(INC >> DOUBLE))
  end
end
