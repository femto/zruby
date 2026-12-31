require_relative "../../helper"

class TestMethodDup < ZRuby::TestCase
  def test_dup_and_clone_copy_the_method
    m = method(:puts)
    [m.dup, m.clone].each do |copy|
      assert_equal m, copy
      refute_same m, copy
      assert_instance_of Method, copy
    end
    u = Kernel.instance_method(:puts)
    assert_equal u, u.dup
    assert_instance_of UnboundMethod, u.clone
  end

  # A Method's dup, like any dup, doesn't carry its singleton methods; a clone does.
  def test_singleton_methods
    m = method(:puts)
    def m.extra = 1
    refute m.dup.respond_to?(:extra)
    assert m.clone.respond_to?(:extra)
  end

  def test_clone_takes_only_true_false_or_nil_for_freeze
    m = method(:puts)
    looks_true = Object.new
    def looks_true.==(_) = true
    assert_raise(ArgumentError) { m.clone(freeze: looks_true) }
    assert m.clone(freeze: true).frozen?
  end
end
