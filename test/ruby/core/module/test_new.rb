# frozen_string_literal: true

require_relative "../../helper"

class TestModuleNew < ZRuby::TestCase
  class Tagged < Module
    attr_reader :tag, :options

    def initialize(tag, **options, &blk)
      super(&blk)
      @tag = tag
      @options = options
    end
  end

  class Plain < Module; end

  class Hooked < Module
    def initialize(name) = @name = name

    def included(base) = base.define_method(@name) { :hooked }
  end

  def test_subclass_initialize_gets_the_arguments_and_the_block
    mod = Tagged.new(:t, a: 1) { def hi = :hi }
    assert_instance_of Tagged, mod
    assert_equal :t, mod.tag
    assert_equal({ a: 1 }, mod.options)
    assert_equal :hi, Class.new { include mod }.new.hi
  end

  def test_subclass_initialize_without_super
    assert_equal :hooked, Class.new { include Hooked.new(:run) }.new.run
  end

  def test_block_is_evaluated_in_the_module
    seen = nil
    mod = Plain.new { |m| seen = [self, m] }
    assert_same mod, seen[0]
    assert_same mod, seen[1]
    assert_same Module, Module.new.class
  end

  def test_argument_count
    err = assert_raise(ArgumentError) { Tagged.new }
    assert_equal "wrong number of arguments (given 0, expected 1)", err.message
    err = assert_raise(ArgumentError) { Module.new(1) }
    assert_equal "wrong number of arguments (given 1, expected 0)", err.message
  end

  def test_initialize_is_private_and_takes_a_block_again
    assert Module.private_instance_methods(false).include?(:initialize)
    mod = Module.new
    mod.send(:initialize) { def late = 1 }
    assert_equal [:late], mod.instance_methods
  end

  def test_allocate
    assert_raise(NoMethodError) { Module.allocate }
    assert_raise(NoMethodError) { Plain.allocate }
    assert_instance_of Object, Object.allocate
  end
end
