# frozen_string_literal: true

require_relative "../../helper"

class TestWeakMap < ZRuby::TestCase
  def setup
    @key = Object.new
    @map = ObjectSpace::WeakMap.new
    @map[@key] = 1
  end

  def test_copies_start_empty
    [@map.dup, @map.clone].each do |copy|
      assert_equal 0, copy.size
      copy[@key] = 2
      assert_equal 2, copy[@key]
      assert_equal 1, @map[@key]
    end
  end

  def test_frozen_map_cannot_change
    @map.freeze
    assert_raise(FrozenError) { @map[:a] = 2 }
    assert_raise(FrozenError) { @map.delete(@key) }
    assert_equal 1, @map[@key]
  end
end
