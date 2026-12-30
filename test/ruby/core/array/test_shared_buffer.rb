# frozen_string_literal: true

require_relative "../../helper"

# Long slices and copies share their source's buffer until one of them is written to.
class TestSharedBuffer < ZRuby::TestCase
  SIZE = 200

  WRITES = {
    "aset" => ->(a) { a[0] = :new },
    "aset past the end" => ->(a) { a[a.size + 2] = :new },
    "aset with a range" => ->(a) { a[0..2] = [:new] },
    "aset of the same length" => ->(a) { a[1, 2] = [:new, :new] },
    "aset of itself" => ->(a) { a[1, 2] = a },
    "push" => ->(a) { a << :new },
    "pop then push" => ->(a) { a.pop; a << :new },
    "shift then unshift" => ->(a) { a.shift; a.unshift(:new) },
    "unshift" => ->(a) { a.unshift(:new) },
    "concat of itself" => ->(a) { a.concat(a) },
    "insert" => ->(a) { a.insert(5, :new) },
    "delete" => ->(a) { a.delete(a[7]) },
    "delete_at" => ->(a) { a.delete_at(3) },
    "slice!" => ->(a) { a.slice!(2, 5) },
    "rotate!" => ->(a) { a.rotate!(3) },
    "reverse!" => ->(a) { a.reverse! },
    "sort!" => ->(a) { a.sort! { |x, y| y <=> x } },
    "map!" => ->(a) { a.map! { :new } },
    "select!" => ->(a) { a.select!(&:even?) },
    "fill" => ->(a) { a.fill(:new) },
    "clear then push" => ->(a) { a.clear; a << :new }
  }

  COPIES = {
    "dup" => ->(a) { a.dup },
    "a tail slice" => ->(a) { a[3..] },
    "a head slice" => ->(a) { a[0, SIZE - 3] },
    "a splat" => ->(a) { [*a] },
    "a multiple assignment" => ->(a) { _, *rest = a; rest }
  }

  COPIES.each do |copy_name, copy|
    WRITES.each do |write_name, write|
      define_method :"test_#{write_name} after #{copy_name}" do
        source = Array.new(SIZE) { |i| i }
        expected = Array.new(SIZE) { |i| i }
        taken = copy.call(source)
        before = taken.map { |x| x }

        write.call(taken)
        assert_equal expected, source

        taken = copy.call(source)
        write.call(source)
        assert_equal before, taken
      end
    end
  end

  def test_a_copy_of_a_frozen_array_is_writable
    source = Array.new(SIZE) { |i| i }.freeze
    copy = source.dup
    copy[0] = :new
    assert_equal 0, source[0]
    assert_equal :new, copy[0]
  end

  def test_delete_when_comparing_copies_the_array
    source = Array.new(SIZE) { |i| i }
    copy = nil
    item = Object.new
    item.define_singleton_method(:==) do |other|
      copy = source.dup if other == 6
      other == 5
    end
    assert_equal 5, source.delete(item)
    assert_equal [4, 6, 7], source[4, 3]
    assert_equal [4, 5, 6, 7], copy[4, 4]
  end

  def test_delete_when_comparing_freezes_the_array
    source = Array.new(SIZE) { |i| i }
    copy = nil
    item = Object.new
    item.define_singleton_method(:==) do |other|
      copy = source.freeze.dup if other == 6
      other == 5
    end
    assert_raise(FrozenError) { source.delete(item) }
    assert_equal [4, 5, 6, 7], copy[4, 4]
  end

  def test_aset_when_converting_an_argument_freezes_the_array
    [
      [:to_int, 3, ->(a, arg) { a[arg] = :new }],
      [:to_ary, [:new], ->(a, arg) { a[3, 1] = arg }]
    ].each do |name, result, write|
      source = Array.new(SIZE) { |i| i }
      copy = nil
      arg = Object.new
      arg.define_singleton_method(name) do
        copy = source.freeze.dup
        result
      end
      assert_raise(FrozenError) { write.call(source, arg) }
      assert_equal 3, source[3]
      assert_equal 3, copy[3]
    end
  end

  def test_a_ractor_message_is_independent_of_the_array_it_was_copied_from
    source = Array.new(SIZE) { |i| i.to_s.dup }
    slice = source[1..]
    first = Ractor.new(slice) { |a| a[0] << "!"; a[1] = nil; a[0] }.value
    assert_equal "1!", first
    assert_equal ["1", "2"], slice[0, 2]
    assert_equal ["1", "2"], source[1, 2]
  end
end
