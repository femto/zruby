# frozen_string_literal: true

require_relative "../../helper"

class TestMethodInspect < ZRuby::TestCase
  LINE = __LINE__ + 2
  class Base
    def params(a, b = 1, *c, d, k:, l: 2, **o, &blk) = nil
    def forward(...) = nil
    def forward_after(a, ...) = nil
    def no_keywords(**nil) = nil
    def destructured((a, b), c) = nil
    def anonymous_rest(*) = nil
    def none = nil
    alias aliased none
    alias aliased_again aliased
    def self.on_class = nil
    define_method(:block) { |x, y = 1| }
    define_method(:from_method, instance_method(:none))
    def no_block(a, &nil) = nil
  end

  module Mixin
    def mixed_in = nil
  end

  class Sub < Base
    include Mixin
  end

  def at(offset) = " #{__FILE__}:#{LINE + offset}>"

  def base(name) = Base.new.method(name).inspect.delete_prefix("#<Method: TestMethodInspect::Base#")

  def test_parameters_and_location
    assert_equal "params(a, b=..., *c, d, k:, l: ..., **o, &blk)#{at(0)}", base(:params)
    assert_equal "forward(...)#{at(1)}", base(:forward)
    assert_equal "forward_after(a, *, ...)#{at(2)}", base(:forward_after)
    assert_equal "no_keywords(**nil)#{at(3)}", base(:no_keywords)
    assert_equal "destructured(_, c)#{at(4)}", base(:destructured)
    assert_equal "anonymous_rest(*)#{at(5)}", base(:anonymous_rest)
    assert_equal "none()#{at(6)}", base(:none)
    assert_equal "no_block(a, &nil)#{at(12)}", base(:no_block)
    assert_equal "block(x, y=...)#{at(10)}", base(:block)
  end

  def test_original_name
    assert_equal "aliased(none)()#{at(6)}", base(:aliased)
    assert_equal "from_method(none)()#{at(6)}", base(:from_method)
    names = %i[none aliased aliased_again from_method].map { |m| Base.instance_method(m).original_name }
    assert_equal %i[none none none none], names
    assert_equal :none, Base.new.method(:aliased).original_name
    assert_equal :kind_of?, Kernel.instance_method(:kind_of?).original_name
  end

  def test_owner
    assert_equal "#<Method: TestMethodInspect::Sub(TestMethodInspect::Base)#none()#{at(6)}", Sub.new.method(:none).inspect
    assert_equal "#<Method: TestMethodInspect::Sub(TestMethodInspect::Mixin)#mixed_in()#{at(16)}", Sub.new.method(:mixed_in).inspect
    assert_equal "#<UnboundMethod: TestMethodInspect::Base#none()#{at(6)}", Sub.instance_method(:none).inspect
  end

  def test_singleton_methods
    assert_equal "#<Method: TestMethodInspect::Base.on_class()#{at(9)}", Base.method(:on_class).inspect
    assert_equal "#<Method: TestMethodInspect::Sub(TestMethodInspect::Base).on_class()#{at(9)}", Sub.method(:on_class).inspect
    assert Base.method(:name).inspect.start_with?("#<Method: #<Class:TestMethodInspect::Base>(Module)#name(")
    obj = Object.new
    def obj.inspect = "obj"
    assert_equal "#<Method: obj.inspect() #{__FILE__}:#{__LINE__ - 1}>", obj.method(:inspect).inspect
  end

  def test_anonymous_class
    klass = Class.new { def foo = nil }
    # Without the address, which changes when the GC moves the class.
    shown = klass.new.method(:foo).inspect.sub(/0x\h+/, "0x")
    assert_equal "#<Method: #<Class:0x>#foo() #{__FILE__}:#{__LINE__ - 3}>", shown
  end

  def test_parameters_before_forwarding
    expected = [[:req, :a], [:rest, :*], [:keyrest, :**], [:block, :&]]
    assert_equal expected, Base.instance_method(:forward_after).parameters
  end
end
