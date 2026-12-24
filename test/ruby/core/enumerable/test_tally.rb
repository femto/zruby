# frozen_string_literal: true

require_relative "../../helper"

class TestEnumerableTally < ZRuby::TestCase
  def test_without_a_hash
    assert_equal({ "a" => 2, "b" => 1 }, %w[a b a].tally)
    assert_equal({}, [].tally)
  end

  def test_adds_to_the_given_hash
    counts = { "a" => 1, "z" => 5 }
    assert_same counts, %w[a b a].tally(counts)
    assert_equal({ "a" => 3, "z" => 5, "b" => 1 }, counts)
    assert_equal({ 1 => 2**64 + 1 }, [1].tally({ 1 => 2**64 }))
  end

  def test_ignores_the_default
    assert_equal({ 1 => 2 }, [1, 1].tally(Hash.new(10)))
    assert_equal({ 1 => 2 }, [1, 1].tally(Hash.new { raise "called" }))
  end

  def test_ignores_a_block
    assert_equal({ 1 => 2 }, [1, 1].tally { raise "called the block" })
  end

  class Overrides < Hash
    def []=(key, _count)
      super(key, 99)
    end
    def frozen? = false
  end

  def test_ignores_overridden_hash_methods
    assert_equal 2, [1, 1].tally(Overrides.new).fetch(1)
    assert_raise(FrozenError) { [].tally(Overrides.new.freeze) }
  end

  def test_compares_keys_as_the_hash_does
    a = "a"
    assert_equal [2, 1], [a, a, "a".dup].tally({}.compare_by_identity).values
  end

  def test_converts_with_to_hash
    obj = Object.new
    def obj.to_hash = { 1 => 1 }
    assert_equal({ 1 => 2 }, [1].tally(obj))
    e = assert_raise(TypeError) { [1].tally(nil) }
    assert_equal "no implicit conversion of nil into Hash", e.message
  end

  def test_frozen_hash
    e = assert_raise(FrozenError) { [].tally({}.freeze) }
    assert_equal "can't modify frozen Hash: {}", e.message
  end

  def test_count_that_is_not_an_integer
    e = assert_raise(TypeError) { %w[a].tally({ "a" => "x" }) }
    assert_equal "wrong argument type String (expected Integer)", e.message
    e = assert_raise(TypeError) { %w[a].tally({ "a" => nil }) }
    assert_equal "wrong argument type nil (expected Integer)", e.message
  end
end
