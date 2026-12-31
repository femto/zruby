require_relative "../helper"

# A module included into a class and then into one of its ancestors sits in the
# class's ancestors twice. Active Support does this with its to_json override
# (into Hash, Array, ... and then Object), and the `super` from the second copy
# must carry on past it rather than land back on it.
class TestSuperModuleTwice < ZRuby::TestCase
  module Base
    def hi(d = 0) = [:base, d]
    def implicit(d = 0) = [:base, d]
    def from_block(d = 0) = [:base, d]
  end

  module Twice
    def hi(d = 0)
      return [:loop] if d > 5
      [:twice, *super(d + 1)]
    end

    def implicit(d = 0)
      return [:loop] if d > 5
      d += 1
      [:twice, *super]
    end

    def from_block(d = 0)
      return [:loop] if d > 5
      [:twice, *[1].map { super(d + 1) }.first]
    end
  end

  class Top
    include Base
  end

  class Bottom < Top
    include Twice
  end

  Top.include(Twice)

  def test_ancestors_hold_the_module_twice
    assert_equal [Bottom, Twice, Top, Twice, Base], Bottom.ancestors.take(5)
  end

  def test_super_from_the_second_copy_moves_on
    assert_equal [:twice, :twice, :base, 2], Bottom.new.hi
    assert_equal [:twice, :base, 1], Top.new.hi
  end

  def test_implicit_super
    assert_equal [:twice, :twice, :base, 2], Bottom.new.implicit
  end

  def test_super_from_a_block
    assert_equal [:twice, :twice, :base, 2], Bottom.new.from_block
  end
end
