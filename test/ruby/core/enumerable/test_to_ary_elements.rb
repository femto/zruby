require_relative "../../helper"

class TestEnumerableToAryElements < ZRuby::TestCase
  # An element that responds to to_ary reaches the block whole; only a block that
  # takes several parameters destructures it.
  class Elem
    attr_reader :n
    def initialize(n) = @n = n
    def to_ary = [[:inner, @n]]
    def odd? = @n.odd?
  end

  def test_symbol_to_proc_gets_the_element_itself
    xs = [Elem.new(1), Elem.new(2), Elem.new(3)]
    assert_equal [1, 3], xs.select(&:odd?).map(&:n)
    assert_equal 2, xs.count(&:odd?)
    assert_equal [2], xs.reject(&:odd?).map(&:n)
    assert_equal 1, xs.find(&:odd?).n
  end

  def test_flat_map_flattens_what_to_ary_gives
    assert_equal [[:inner, 1]], [1].flat_map { Elem.new(1) }
    hidden = Object.new
    def hidden.to_ary = [:a, :b]
    hidden.singleton_class.send(:private, :to_ary)
    assert_equal [:a, :b], [1].flat_map { hidden }
  end

  def test_pairs_still_destructure
    assert_equal [[3, 4]], [[1, 2], [3, 4]].select { |_, b| b > 2 }
    assert_equal 1, [[1, 2], [3, 4]].count { |a, _| a > 1 }
  end
end
