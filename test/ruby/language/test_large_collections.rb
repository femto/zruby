# frozen_string_literal: true

require_relative "../helper"
require "tempfile"

# These loop over a collection in Zig, holding each element across an allocation.
# The handle stack is a fixed size, so holding them all at once overflows it.
class TestLargeCollections < ZRuby::TestCase
  SIZE = 1_000

  class Wrapped
    def initialize(io) = @io = io
    def to_io = @io
  end

  def test_hash_rehash
    h = (1..SIZE).to_h { |i| [i.to_s, "v#{i}"] }
    assert_same h, h.rehash
    assert_equal SIZE, h.size
    assert_equal "v#{SIZE}", h[SIZE.to_s]
    assert_equal (1..SIZE).map(&:to_s), h.keys
  end

  def test_marshal_hash
    h = (1..SIZE).to_h { |i| [i, i.to_s] }
    assert_equal h, Marshal.load(Marshal.dump(h))
  end

  def test_marshal_set
    s = (1..SIZE).to_set(&:to_s)
    assert_equal s, Marshal.load(Marshal.dump(s))
  end

  def test_include
    mods = Array.new(SIZE) { Module.new }
    klass = Class.new { include(*mods) }
    assert_equal mods, klass.ancestors[1, SIZE]
  end

  def test_autoload_of_a_file_with_many_constants
    Tempfile.create(["many_constants", ".rb"]) do |f|
      SIZE.times { |i| f.puts "ManyConstants#{i} = #{i}" }
      f.flush
      SIZE.times { |i| Object.autoload(:"ManyConstants#{i}", f.path) }
      assert_equal 0, ManyConstants0
      assert_equal SIZE - 1, Object.const_get("ManyConstants#{SIZE - 1}")
    end
  end

  def test_select_with_objects_that_convert_to_io
    r, w = IO.pipe
    w << "x"
    ios = Array.new(SIZE) { Wrapped.new(r) }
    assert_equal ios, IO.select(ios, nil, nil, 0)[0]
  ensure
    r&.close
    w&.close
  end
end
