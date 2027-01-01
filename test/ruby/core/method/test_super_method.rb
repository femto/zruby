require_relative "../../helper"

# ruby/spec covers the basics.
class TestSuperMethod < ZRuby::TestCase
  module Mixin
    def run = [:mixin]
  end

  class Base
    def run = [:base]
  end

  class Middle < Base
    include Mixin
    def run = [:middle, *super]
  end

  module Front
    def run = [:front, *super]
  end

  class Leaf < Middle
    prepend Front
    def run = [:leaf, *super]
    define_method(:block) { super() }
  end

  def owners(method)
    list = []
    until method.nil?
      list << method.owner
      method = method.super_method
    end
    list
  end

  def test_visits_what_super_does
    obj = Leaf.new
    assert_equal [Front, Leaf, Middle, Mixin, Base], owners(obj.method(:run))
    assert_equal [Front, Leaf, Middle, Mixin, Base], owners(Leaf.instance_method(:run))
    assert_equal [:leaf, :middle, :mixin], obj.method(:run).super_method.call
    assert_nil obj.method(:block).super_method
  end

  def test_singleton_survives_unbind
    obj = Middle.new
    def obj.run = super
    unbound = obj.method(:run).unbind
    assert_equal [obj.singleton_class, Middle, Mixin, Base], owners(unbound)
    assert_equal [obj.singleton_class, Middle, Mixin, Base], owners(unbound.bind(obj))
  end

  def test_unbound_module_method_stays_in_the_module
    assert_nil Mixin.instance_method(:run).super_method
    assert_equal [Mixin, Base], owners(Mixin.instance_method(:run).bind(Middle.new))
  end

  def test_class_keeps_its_kind
    assert_instance_of Method, Leaf.new.method(:run).super_method
    assert_instance_of UnboundMethod, Leaf.instance_method(:run).super_method
  end

  def test_module_included_twice
    parent = Class.new { def run = [:parent] }
    child = Class.new(parent) do
      include Mixin
      def run = super
    end
    parent.include(Mixin)
    assert_equal [child, Mixin, parent, Mixin], owners(child.new.method(:run))
  end

  def test_missing_method_has_none
    klass = Class.new do
      def respond_to_missing?(*) = true
      def method_missing(name, *) = name
    end
    assert_nil klass.new.method(:anything).super_method
  end

  module Refined
    refine(Base) { def run = [:refined, *super] }
  end
  using Refined

  def test_refinement
    method = Base.new.method(:run)
    assert_equal [:refined, :base], method.call
    assert_equal Base, method.super_method.owner
    assert_nil method.super_method.super_method
  end
end
