# frozen_string_literal: true

require_relative "../../helper"

class TestMethodHash < ZRuby::TestCase
  class Base
    def foo; end
    alias bar foo
    def other; end
  end

  class Sub < Base
  end

  class Anything
    def respond_to_missing?(*) = true
    def method_missing(*) = nil
  end

  def test_equal_methods_have_equal_hashes
    obj = Base.new
    assert_equal obj.method(:foo).hash, obj.method(:foo).hash
    assert_equal obj.method(:foo).hash, obj.method(:bar).hash
    assert_equal 1.method(:+).hash, 1.method(:+).hash
    refute_equal obj.method(:foo).hash, obj.method(:other).hash
    refute_equal obj.method(:foo).hash, Base.new.method(:foo).hash
  end

  def test_unbound_methods
    foo = Base.instance_method(:foo)
    assert_equal foo.hash, Sub.instance_method(:foo).hash
    assert_equal foo.hash, Sub.new.method(:foo).unbind.hash
    refute_equal foo.hash, Base.instance_method(:other).hash
  end

  def test_methods_from_respond_to_missing
    obj = Anything.new
    assert_equal obj.method(:a).hash, obj.method(:a).hash
    refute_equal obj.method(:a).hash, obj.method(:b).hash

    # Compared by the name they were looked up by, not the one they're defined as.
    klass = Class.new(Anything)
    obj = klass.new
    missing = obj.method(:a)
    klass.define_method(:x, missing)
    klass.define_method(:y, missing)
    assert_equal obj.method(:x), obj.method(:y)
    assert_equal obj.method(:x), missing
    assert_equal 1, [obj.method(:x), obj.method(:y), missing].map(&:hash).uniq.size
    refute_equal obj.method(:x), obj.method(:b)
  end

  def test_methods_as_hash_keys
    obj = Base.new
    assert_equal 1, { obj.method(:foo) => 1 }[obj.method(:foo)]
    assert_equal 1, [obj.method(:foo), obj.method(:bar)].uniq.size
  end

  def test_hash_survives_gc
    obj = Base.new
    m = obj.method(:foo)
    pr = proc { obj }
    hashes = [m.hash, pr.hash]
    table = { m => :method, pr => :proc }
    3.times do
      Array.new(10_000) { Object.new }
      GC.start
    end
    assert_equal hashes, [m.hash, pr.hash]
    assert_equal :method, table[obj.method(:foo)]
    assert_equal :proc, table[pr.dup]
  end

  def test_procs
    pr = proc {}
    assert_equal pr.hash, pr.dup.hash
    assert_equal 1, { pr => 1 }[pr.clone]
    procs = Array.new(3) { |i| proc { i } }
    assert_equal 3, procs.uniq.size
    assert_equal 3, procs.map(&:hash).uniq.size
  end
end
