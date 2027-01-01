require_relative "../../helper"

# ruby/spec covers the basics.
class TestDescendants < ZRuby::TestCase
  def test_order_is_depth_first
    mod = Module.new
    a = Class.new { include mod }
    b = Class.new(a)
    c = Class.new(b)
    d = Class.new(a)
    assert_equal [a, b, c, d], mod.descendants
    assert_equal [b, c, d], a.descendants
  end

  def test_included_twice_is_listed_once
    mod = Module.new
    middle = Module.new { include mod }
    klass = Class.new { include mod, middle }
    assert_equal [middle, klass].sort_by(&:object_id), mod.descendants.sort_by(&:object_id)
  end

  def test_singleton_class_has_none
    parent = Class.new
    child = Class.new(parent)
    child.singleton_class
    assert_equal [], parent.singleton_class.descendants
  end

  def test_result_is_a_new_array
    parent = Class.new
    child = Class.new(parent)
    parent.descendants.clear
    assert_equal [child], parent.descendants
  end

  def test_survives_collection
    parent = Class.new
    kept = Array.new(20) { Class.new(parent) }
    50.times { Class.new(parent) }
    GC.start
    assert_equal kept, parent.descendants & kept
  end
end
