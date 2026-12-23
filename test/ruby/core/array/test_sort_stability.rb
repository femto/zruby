# frozen_string_literal: true

require_relative "../../helper"

class TestStableSort < ZRuby::TestCase
  Card = Data.define(:rank, :suit)

  Item = Data.define(:key, :seq) do
    def <=> other
      key <=> other.key
    end
  end

  class EnumWrapper
    include Enumerable

    def initialize ary
      @ary = ary
    end

    def each &blk
      @ary.each(&blk)
    end
  end

  def assert_stable sorted, key_proc
    i = 1
    while i < sorted.length
      prev = sorted[i - 1]
      curr = sorted[i]
      k_prev = key_proc.call(prev)
      k_curr = key_proc.call(curr)
      cmp = k_prev <=> k_curr
      assert(cmp <= 0) { "Out of order at #{i}: #{k_prev.inspect} > #{k_curr.inspect}" }
      if cmp == 0
        assert(prev.seq < curr.seq) { "Unstable at #{i} for key #{k_curr.inspect}: seq #{prev.seq} before #{curr.seq}" }
      end
      i += 1
    end
  end

  def test_sort_by_preserves_order_for_equal_data_elements
    ace_of_spades = Card.new(:ace, :spade)
    ace_of_hearts = Card.new(:ace, :heart)

    assert_equal [ace_of_hearts, ace_of_spades], [ace_of_hearts, ace_of_spades].sort_by(&:rank)
    assert_equal [ace_of_spades, ace_of_hearts], [ace_of_spades, ace_of_hearts].sort_by(&:rank)
  end

  def test_sort_by_is_stable_for_symbol_fixnum_float_string_and_object_keys
    srand(12345)
    ranks = [:two, :three, :four, :five, :six, :seven, :eight, :nine, :ten, :jack, :queen, :king, :ace]
    # Sizes across insertion-sort cutoff (<32), multi-run merge, and galloping merges.
    [0, 1, 2, 15, 31, 32, 33, 100].each do |n|
      sym_items = Array.new(n) { |seq| Item.new(ranks[rand(ranks.size)], seq) }
      assert_stable sym_items.sort_by(&:key), ->(x) { x.key }
      assert_stable EnumWrapper.new(sym_items).sort_by(&:key), ->(x) { x.key }
      dup_sym = sym_items.dup
      dup_sym.sort_by!(&:key)
      assert_stable dup_sym, ->(x) { x.key }

      int_items = Array.new(n) { |seq| Item.new(rand(17) - 8, seq) }
      assert_stable int_items.sort_by(&:key), ->(x) { x.key }
      dup_int = int_items.dup
      dup_int.sort_by!(&:key)
      assert_stable dup_int, ->(x) { x.key }

      flt_items = Array.new(n) { |seq| Item.new((rand(9) - 4).to_f, seq) }
      assert_stable flt_items.sort_by(&:key), ->(x) { x.key }

      str_items = Array.new(n) { |seq| Item.new("k#{rand(11)}", seq) }
      assert_stable str_items.sort_by(&:key), ->(x) { x.key }

      obj_items = Array.new(n) { |seq| Item.new([rand(5), rand(3)], seq) }
      assert_stable obj_items.sort_by(&:key), ->(x) { x.key }
    end
  end

  def test_sort_and_sort_bang_are_stable_with_spaceship_and_blocks
    srand(67890)
    [0, 1, 2, 17, 32, 128].each do |n|
      items = Array.new(n) { |seq| Item.new(rand(13), seq) }

      assert_stable items.sort, ->(x) { x.key }
      assert_stable EnumWrapper.new(items).sort, ->(x) { x.key }
      assert_stable items.sort { |a, b| a.key <=> b.key }, ->(x) { x.key }
      assert_stable items.sort { |a, b| b.key <=> a.key }, ->(x) { -x.key }

      dup_items = items.dup
      dup_items.sort!
      assert_stable dup_items, ->(x) { x.key }

      dup_blk = items.dup
      dup_blk.sort! { |a, b| a.key <=> b.key }
      assert_stable dup_blk, ->(x) { x.key }
    end
  end

  def test_stability_on_descending_and_sawtooth_runs_with_ties
    # Descending runs with equal elements must not reverse tied groups.
    items = []
    seq = 0
    50.downto(0) do |k|
      3.times do
        items << Item.new(k, seq)
        seq += 1
      end
    end

    assert_stable items.sort, ->(x) { x.key }
    assert_stable items.sort_by(&:key), ->(x) { x.key }
    assert_stable items.sort { |a, b| a.key <=> b.key }, ->(x) { x.key }
  end

  def test_stability_for_negative_and_positive_zero_floats
    items = [Item.new(-0.0, 0), Item.new(0.0, 1), Item.new(-0.0, 2), Item.new(0.0, 3)]
    sorted = items.sort_by(&:key)
    assert_equal [0, 1, 2, 3], sorted.map(&:seq)
  end

  def test_sort_allocating_inside_comparator_remains_correct_under_gc
    items = Array.new(200) { |seq| Item.new((seq * 37) % 19, seq) }
    sorted = items.sort do |a, b|
      _garbage = "x" * 128
      a.key <=> b.key
    end
    assert_stable sorted, ->(x) { x.key }
  end

  def test_sort_fast_paths_handle_sorted_reverse_and_random_primitives
    srand(99)
    [0, 1, 2, 31, 32, 33, 100].each do |n|
      a = Array.new(n) { rand(1000) - 500 }
      expected = a.sort { |x, y| x <=> y }
      assert_equal expected, a.sort
      assert_equal (0...n).to_a, (0...n).to_a.sort
      assert_equal (0...n).to_a, (0...n).to_a.reverse.sort

      f = Array.new(n) { (rand(200) - 100) / 3.0 }
      assert_equal f.sort { |x, y| x <=> y }, f.sort

      s = Array.new(n) { "s%03d" % rand(200) }
      assert_equal s.sort { |x, y| x <=> y }, s.sort

      syms = Array.new(n) { :"sym_#{rand(200)}" }
      assert_equal syms.sort { |x, y| x <=> y }, syms.sort
    end
  end

  def test_sort_raises_on_nan_floats
    assert_raise(ArgumentError) { [1.0, Float::NAN, 2.0].sort }
    assert_raise(ArgumentError) { [Float::NAN, 1.0].sort }
  end

  class CustomEachArray < Array
    def each
      super { |x| yield x * 10 }
    end
  end

  class PlainSubArray < Array
  end

  class HeapCmpResult
    def initialize val
      @val = val
    end

    def > other
      _garbage = "a" * 128
      @val > other
    end

    def < other
      _garbage = "b" * 128
      @val < other
    end
  end

  def test_sort_by_respects_custom_each_on_array_subclass_and_singleton
    sub = CustomEachArray.new([3, 1, 2])
    assert_equal [10, 20, 30], sub.sort_by { |x| x }
    assert_equal [10, 20, 30], sub.sort_by! { |x| x }

    plain_sub = PlainSubArray.new([3, 1, 2])
    assert_equal [1, 2, 3], plain_sub.sort_by { |x| x }
    assert_equal [1, 2, 3], plain_sub.sort_by! { |x| x }

    sing = [3, 1, 2]
    def sing.each
      super { |x| yield x * 10 }
    end
    assert_equal [10, 20, 30], sing.sort_by { |x| x }
    assert_equal [10, 20, 30], sing.sort_by! { |x| x }
  end

  def test_sort_with_heap_comparator_result_that_allocates
    items = Array.new(40) { |seq| Item.new((seq * 17) % 7, seq) }
    sorted = items.sort { |a, b| HeapCmpResult.new(a.key - b.key) }
    assert_stable sorted, ->(x) { x.key }

    big = 1 << 80
    big_sorted = items.sort { |a, b| (a.key - b.key) * big }
    assert_stable big_sorted, ->(x) { x.key }
  end

  def test_sort_and_sort_by_maintain_gc_write_barriers
    "a3" =~ /([a-z]+)(\d+)/
    assert_equal ["3", "a"], [$1, $2].sort.tap { GC.start }

    # Exercise RubyTimsort reverse and insertion-sort shifts as well as sort_by.
    assert_equal ["1", "2", "3", "4"], ["4", "3", "2", "1"].sort { |a, b| a <=> b }.tap { GC.start }
    assert_equal ["1", "2", "3", "4"], ["3", "1", "4", "2"].sort { |a, b| a <=> b }.tap { GC.start }
    assert_equal ["b", "a"], ["a", "b"].sort_by { |s| s == "a" ? 2 : 1 }.tap { GC.start }
  end
end
