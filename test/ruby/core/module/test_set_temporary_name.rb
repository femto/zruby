# frozen_string_literal: true

require_relative "../../helper"

class TestSetTemporaryName < ZRuby::TestCase
  def temporary(name) = Module.new.set_temporary_name(name)

  def test_names_what_the_class_appears_in
    klass = Class.new.set_temporary_name("fake")
    assert_equal "fake", klass.name
    assert_equal "#<Class:fake>", klass.singleton_class.inspect
    assert_match(/\A#<fake:0x\h+>\z/, klass.new.inspect)
    err = assert_raise(NoMethodError) { klass.new.foo }
    assert_equal "undefined method 'foo' for an instance of fake", err.message
  end

  def test_nil_takes_the_name_away
    mod = temporary("fake")
    assert_same mod, mod.set_temporary_name(nil)
    assert_nil mod.name
    assert_match(/\A#<Module:0x\h+>\z/, mod.inspect)
  end

  def test_the_name_is_a_frozen_copy
    name = +"fake"
    mod = temporary(name)
    name << "r"
    assert_equal "fake", mod.name
    assert mod.name.frozen?
    refute mod.to_s.frozen?
  end

  def test_rejects_constant_paths
    ["A", "A::B", "::A", "É"].each do |name|
      err = assert_raise(ArgumentError) { temporary(name) }
      assert_equal "the temporary name must not be a constant path to avoid confusion", err.message
    end
    ["a::B", "A::", "A::::B", "A:B", "A b", "::"].each { |name| assert_equal name, temporary(name).name }
  end

  def test_rejects_other_arguments
    assert_raise(TypeError) { temporary(:sym) }
    assert_raise(ArgumentError) { temporary("") }
    assert_raise(RuntimeError) { String.set_temporary_name("fake") }
  end

  def test_renames_what_is_nested
    outer = Module.new
    outer.module_eval("module N; class P; end; end", __FILE__, __LINE__)
    outer.set_temporary_name("outer")
    assert_equal ["outer::N", "outer::N::P"], [outer::N.name, outer::N::P.name]
    outer.set_temporary_name(nil)
    assert_equal [nil, nil], [outer::N.name, outer::N::P.name]
  end

  def test_a_module_that_holds_itself
    mod = Module.new
    other = Module.new
    mod.const_set(:Other, other)
    other.const_set(:Back, mod)
    mod.set_temporary_name("cycle")
    assert_equal ["cycle", "cycle::Other"], [mod.name, other.name]
    self.class.const_set(:Cycle, mod)
    assert_equal ["#{self.class}::Cycle", "#{self.class}::Cycle::Other"], [mod.name, other.name]
  end

  def test_a_constant_path_replaces_it_for_good
    outer = temporary("outer")
    inner = temporary("inner")
    outer.const_set(:Inner, inner)
    assert_equal "inner", inner.name
    self.class.const_set(:Outer, outer)
    assert_equal ["#{self.class}::Outer", "#{self.class}::Outer::Inner"], [outer.name, inner.name]
    assert_raise(RuntimeError) { inner.set_temporary_name("fake") }
  end

  def test_a_long_name_keeps_its_nesting
    outer = temporary("a" * 400)
    outer.const_set(:Inner, Module.new)
    assert_equal "#{"a" * 400}::Inner", outer::Inner.name
  end

  def test_many_nested_modules_while_collecting
    outer = Module.new
    100.times { |i| outer.const_set(:"M#{i}", Module.new) }
    outer.set_temporary_name("outer")
    GC.start
    assert_equal (0...100).map { |i| "outer::M#{i}" }, outer.constants.map { |c| outer.const_get(c).name }.sort_by { |n| n[/\d+/].to_i }
  end

  def test_marshal_rejects_it
    klass = Class.new.set_temporary_name("fake")
    err = assert_raise(ArgumentError) { Marshal.dump(klass.new) }
    assert_equal "undefined class/module fake", err.message
  end
end
