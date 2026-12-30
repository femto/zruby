# frozen_string_literal: true

require_relative "../../helper"
require "rbconfig"

class TestBinding < ZRuby::TestCase
  class MyString < String; end

  class PrivateToStr
    private

    def to_str = "x"
  end

  class BasicToStr < BasicObject
    def to_str = "x"
  end

  class BadBasicToStr < BasicObject
    def to_str = 123
  end

  def make_binding_at_known_line
    x = 123
    _ = x
    [binding, __FILE__, __LINE__]
  end

  def make_block_binding_at_known_line
    y = 456
    _ = y
    proc { [binding, __FILE__, __LINE__] }.call
  end

  def run_subruby code
    out = IO.popen([RbConfig.ruby, "-e", code], &:read)
    assert $?.success?, "subprocess failed with status #{$?.exitstatus}: #{out.inspect}"
    out
  end

  def test_source_location_for_toplevel_method_block_and_eval
    top_loc = TOPLEVEL_BINDING.source_location
    assert_equal ["<main>", 0], top_loc
    assert top_loc[0].frozen?

    b, file, line = make_binding_at_known_line
    loc = b.source_location
    assert_equal [file, line], loc
    assert loc[0].frozen?

    bb, bfile, bline = make_block_binding_at_known_line
    bloc = bb.source_location
    assert_equal [bfile, bline], bloc
    assert bloc[0].frozen?

    eb = eval("binding", nil, "custom_eval.rb", 42)
    eloc = eb.source_location
    assert_equal ["custom_eval.rb", 42], eloc
    assert eloc[0].frozen?

    nested = eb.eval("binding", "inner_eval.rb", 77)
    assert_equal ["inner_eval.rb", 77], nested.source_location
  end

  def test_source_location_preserved_across_copy_and_extend
    b, file, line = make_binding_at_known_line
    assert_equal [file, line], b.dup.source_location
    assert_equal [file, line], b.clone.source_location

    b.local_variable_set :added_later, :ok
    assert_equal [file, line], b.source_location

    b.eval "eval_var = 99"
    assert_equal [file, line], b.source_location
  end

  def test_local_variable_name_coercion_and_errors
    b, = make_binding_at_known_line

    assert_equal 123, b.local_variable_get(MyString.new("x"))
    assert_equal true, b.local_variable_defined?(PrivateToStr.new)
    assert_equal 123, b.local_variable_get(PrivateToStr.new)
    assert_equal true, b.local_variable_defined?(BasicToStr.new)
    assert_equal 123, b.local_variable_get(BasicToStr.new)

    calls = 0
    to_str_existing = Object.new
    to_str_existing.define_singleton_method :to_str do
      calls += 1
      "x"
    end

    assert_equal true, b.local_variable_defined?(to_str_existing)
    assert_equal 123, b.local_variable_get(to_str_existing)
    assert_equal 2, calls

    set_calls = 0
    to_str_new = Object.new
    to_str_new.define_singleton_method :to_str do
      set_calls += 1
      "new_var"
    end
    assert_equal :val, b.local_variable_set(to_str_new, :val)
    assert_equal 1, set_calls
    assert_equal :val, b.local_variable_get(:new_var)

    bad_tostr = Object.new
    def bad_tostr.to_str = 123
    assert_raise(TypeError) { b.local_variable_get bad_tostr }
    assert_raise(TypeError) { b.local_variable_set bad_tostr, 1 }
    assert_raise(TypeError) { b.local_variable_defined? bad_tostr }
    assert_raise(TypeError) { b.local_variable_get BadBasicToStr.new }

    nil_tostr = Object.new
    def nil_tostr.to_str = nil
    err_nil = assert_raise(TypeError) { b.local_variable_get nil_tostr }
    assert_match(/is not a symbol nor a string\z/, err_nil.message)

    [1, nil, Object.new].each do |bad|
      err = assert_raise(TypeError) { b.local_variable_get bad }
      assert_match(/is not a symbol nor a string\z/, err.message)
      err2 = assert_raise(TypeError) { b.local_variable_set bad, 1 }
      assert_match(/is not a symbol nor a string\z/, err2.message)
      err3 = assert_raise(TypeError) { b.local_variable_defined? bad }
      assert_match(/is not a symbol nor a string\z/, err3.message)
    end

    ["1bad", "@ivar", "_1", "a; raise 'boom'"].each do |invalid|
      assert_raise(NameError) { b.local_variable_get invalid }
      assert_raise(NameError) { b.local_variable_set invalid, 1 }
      assert_raise(NameError) { b.local_variable_defined? invalid }
    end
  end

  def test_implicit_parameter_name_coercion
    b = proc do
      _ = _1
      binding
    end.call(:first)
    to_str_name = Object.new
    def to_str_name.to_str = "_1"
    assert_equal true, b.implicit_parameter_defined?(to_str_name)
    assert_equal :first, b.implicit_parameter_get(to_str_name)

    priv = Object.new
    priv.singleton_class.class_eval {
      private

      def to_str = "_1"
    }
    assert_equal :first, b.implicit_parameter_get(priv)

    err = assert_raise(TypeError) { b.implicit_parameter_get 1 }
    assert_equal "1 is not a symbol nor a string", err.message
    err2 = assert_raise(TypeError) { b.implicit_parameter_defined? 1 }
    assert_equal "1 is not a symbol nor a string", err2.message
  end

  def test_clone_and_dup_copy_finalizers_independently
    out = run_subruby(<<~'RUBY')
      b = binding
      orig_id = b.object_id
      ObjectSpace.define_finalizer(b, proc { |id| STDOUT.write(id == orig_id ? "orig\n" : "copy\n") })
      c = b.clone
      d = b.dup
      raise "same object_id" if c.object_id == orig_id || d.object_id == orig_id || c.object_id == d.object_id
      # Defining another finalizer on orig after clone/dup must not affect copies.
      ObjectSpace.define_finalizer(b, proc { STDOUT.write "orig_only\n" })
      ObjectSpace.undefine_finalizer(b)
      exit 0
    RUBY
    assert_equal ["copy\n", "copy\n"], out.lines.sort
  end

  def test_clone_copies_finalizers_for_complex_frozen_and_module
    out = run_subruby(<<~'RUBY')
      # Complex ivar table via remove_instance_variable + multiple finalizers + frozen clone.
      o = Object.new
      o.instance_variable_set(:@keep, 42)
      o.instance_variable_set(:@tmp, 1)
      o.remove_instance_variable(:@tmp)
      ObjectSpace.define_finalizer(o, proc { STDOUT.write "f1\n" })
      ObjectSpace.define_finalizer(o, proc { STDOUT.write "f2\n" })
      orig_oid = o.object_id
      o.freeze
      c = o.clone
      raise "not frozen" unless c.frozen?
      raise "same oid" if c.object_id == orig_oid
      raise "missing ivar" unless c.instance_variable_get(:@keep) == 42

      # Zero-ivar Module (count == 0 path in objInitCopy).
      m = Module.new
      ObjectSpace.define_finalizer(m, proc { STDOUT.write "mod\n" })
      m.dup

      # Singleton class finalizer is not copied by Object#clone.
      s = Object.new
      ObjectSpace.define_finalizer(s.singleton_class, proc { STDOUT.write "sclass\n" })
      s.clone

      exit 0
    RUBY
    assert_equal ["f1\n", "f1\n", "f2\n", "f2\n", "mod\n", "mod\n", "sclass\n"], out.lines.sort
  end

  def test_chained_dup_with_finalizer_reuses_object_id_slot
    out = run_subruby(<<~'RUBY')
      o = Object.new
      o.instance_variable_set(:@a, 1)
      seen = {}
      ObjectSpace.define_finalizer(o, proc { STDOUT.write "x\n" })
      seen[o.object_id] = true
      cur = o
      260.times do
        cur = cur.dup
        oid = cur.object_id
        raise "duplicate object_id" if seen[oid]
        seen[oid] = true
        raise "lost ivar" unless cur.instance_variable_get(:@a) == 1
      end
      exit 0
    RUBY
    assert_equal 261, out.lines.size
  end

  def test_source_location_initialize_filename
    b = eval("binding", nil, "initialize", 5)
    assert_equal ["initialize", 5], b.source_location
  end

  def test_to_str_boolean_error_message
    b = binding
    for val, cls_name in [[true, "TrueClass"], [false, "FalseClass"]]
      o = Object.new
      o.define_singleton_method(:to_str) { val }
      err = assert_raise(TypeError) { b.local_variable_get o }
      assert_equal "can't convert Object to String (Object#to_str gives #{cls_name})", err.message
    end
  end

  def test_local_variable_set_string_subclass_to_s_override
    evil_cls = Class.new(String) do
      def to_s
        "a; raise 'injected'"
      end
    end
    b = binding
    name = evil_cls.new("good_var")
    assert_equal 123, b.local_variable_set(name, 123)
    assert_equal 123, b.local_variable_get(:good_var)
  end

  def test_eval_visibility_and_receiver_eval_before_binding
    assert Kernel.private_method_defined?(:eval)
    refute Kernel.public_method_defined?(:eval)
    assert Kernel.respond_to?(:eval)

    err = assert_raise(NoMethodError) { nil.eval("y+@x") }
    assert_match(/private method 'eval'/, err.message)

    res = Kernel.eval("y.to_s")
    y = binding
    assert_equal "", res
    assert_instance_of Binding, y

    k = Kernel
    res2 = k.eval("z.to_s")
    z = binding
    assert_equal "", res2
    assert_instance_of Binding, z

    b = k.binding
    w = binding
    assert_equal w, b.local_variable_get(:w)
  end

  def test_binding_not_shareable_or_copyable_for_ractor
    b = binding
    refute Ractor.shareable?(b)

    err = assert_raise(Ractor::Error) { Ractor.make_shareable([1, "".freeze, b].freeze) }
    assert_match(/can not make shareable object for #<Binding:/, err.message)

    copy_err = assert_raise(Ractor::Error) { Ractor::Port.new << b }
    assert_match(/can not copy Binding/, copy_err.message)
  end

  def take_proc_binding blk
    blk.binding
  end

  def test_proc_binding_sees_the_defining_scope
    count = 41
    blk = proc { |count2| count2 }
    b = take_proc_binding(blk)
    assert_instance_of Binding, b
    assert_equal 41, eval("count", b)
    assert_equal self, b.receiver
    refute b.local_variable_defined?(:count2)
  end

  def test_proc_binding_of_builtin_procs_raises
    assert_raise(ArgumentError) { :upcase.to_proc.binding }
    assert_raise(ArgumentError) { proc { |a, b| a + b }.curry.binding }
    assert_raise(ArgumentError) { (proc { 1 } >> proc { 2 }).binding }
  end

  class DefinedMethods
    outer = 10
    define_method(:add) { |a| binding.eval("outer + a") }
    define_method(:locals) { binding.local_variables.sort }
    define_method(:get) { binding.local_variable_get(:outer) }

    # ActiveSupport::SafeBuffer sets $~ for a block through the block's binding.
    define_method(:backref) do
      blk = proc { $~ && $~[0] }
      blk.binding.eval("proc { |m| $~ = m }").call("x1".match(/x/))
      [blk.call, binding.eval("$~ && $~[0]")]
    end
  end

  # A define_method body runs in a method frame, but a binding taken in it still
  # sees the scope that made the block.
  def test_binding_in_a_define_method_body_sees_the_outer_scope
    obj = DefinedMethods.new
    assert_equal 15, obj.add(5)
    assert_equal [:outer], obj.locals
    assert_equal 10, obj.get
    assert_equal ["x", "x"], obj.backref
  end
end
