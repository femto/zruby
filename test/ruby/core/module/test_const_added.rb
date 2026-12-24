# frozen_string_literal: true

require_relative "../../helper"

class TestConstAdded < ZRuby::TestCase
  def recorder
    Module.new do
      def self.log = @log ||= []
      def self.const_added(name) = log << name
    end
  end

  def test_each_way_to_set_a_constant
    m = recorder
    m.module_eval <<~RUBY
      ASSIGNED = 1
      self::SCOPED = 1
      DEFAULTED ||= 1
      DEFAULTED ||= 2
      module Mod; end
      module Mod; end
      class Klass; end
      class Klass; end
    RUBY
    m.const_set("SET", 1)
    m.autoload(:Lazy, "no/such/file")
    assert_equal %i[ASSIGNED SCOPED DEFAULTED Mod Klass SET Lazy], m.log
  end

  def test_the_constant_is_already_set
    values = []
    m = Module.new { define_singleton_method(:const_added) { |name| values << const_get(name) } }
    m.module_eval "ONE = 1; class Klass; end"
    assert_equal [1, m::Klass], values
  end

  def test_runs_before_inherited_and_the_body
    log = []
    m = Module.new { define_singleton_method(:const_added) { |name| log << name } }
    parent = Class.new { define_singleton_method(:inherited) { |_| log << :inherited } }
    parent.define_singleton_method(:body) { log << :body }
    m.const_set(:Parent, parent)
    log.clear
    m.module_eval "class Child < self::Parent; body; end"
    assert_equal %i[Child inherited body], log
  end

  def test_reports_the_defining_line
    lines = []
    m = Module.new do
      define_singleton_method(:const_added) { |_| lines << caller_locations(1, 1).first.lineno }
    end
    m.module_eval <<~RUBY, __FILE__, 1
      ONE = 1
      module Mod; end
      class Klass; end
    RUBY
    m.const_set(:SET, 1)
    m.autoload(:Lazy, "no/such/file")
    assert_equal [1, 2, 3, __LINE__ - 2, __LINE__ - 1], lines
  end

  def test_a_raise_leaves_the_constant_set
    m = Module.new { def self.const_added(_) = raise("boom") }
    assert_equal "boom", assert_raise(RuntimeError) { m.module_eval("ONE = 1") }.message
    assert_raise(RuntimeError) { m.module_eval("class Klass; BODY = 1; end") }
    assert m.const_defined?(:ONE)
    assert_equal [], m::Klass.constants
  end

  def test_prepended_to_module
    out = IO.popen([RbConfig.ruby, "-e", <<~RUBY], &:read)
      module Hook
        def const_added(name)
          ($log ||= []) << [self, name]
          super
        end
      end
      Module.prepend(Hook)
      class Foo; BAR = 1; end
      p $log
    RUBY
    assert_equal "[[Object, :Foo], [Foo, :BAR]]\n", out
  end

  def test_default_is_private_and_returns_nil
    assert Module.private_method_defined?(:const_added)
    assert_equal nil, Module.new.send(:const_added, :ONE)
  end
end
