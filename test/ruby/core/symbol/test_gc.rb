# frozen_string_literal: true

require_relative "../../helper"
require "json"

class TestSymbolGC < ZRuby::TestCase
  def test_unreferenced_dynamic_symbols_are_collected
    make = -> do
      500.times { |i| "gc_dyn_sym_to_sym_#{i}".to_sym }
      500.times { |i| :"gc_dyn_sym_interp_#{i}" }
      JSON.parse('{"gc_dyn_sym_json_key": 1}', symbolize_names: true)
      Marshal.load(Marshal.dump(("gc_dyn_sym_marshal_" + "0").to_sym))
      nil
    end
    make.call
    3.times { GC.start }

    all = Symbol.all_symbols.map(&:to_s)
    refute all.include?("gc_dyn_sym_to_sym_0")
    refute all.include?("gc_dyn_sym_to_sym_499")
    refute all.include?("gc_dyn_sym_interp_0")
    refute all.include?("gc_dyn_sym_json_key")
    refute all.include?("gc_dyn_sym_marshal_0")
  end

  def test_referenced_dynamic_symbols_survive_gc
    syms = (0...300).map { |i| "gc_dyn_keep_#{i}".to_sym }
    hashes = syms.map(&:hash)
    oids = syms.map(&:object_id)
    table = {}
    syms.each_with_index { |s, i| table[s] = i }

    3.times { GC.start }

    syms.each_with_index do |s, i|
      assert_equal "gc_dyn_keep_#{i}", s.to_s
      assert_same s, "gc_dyn_keep_#{i}".to_sym
      assert_equal hashes[i], s.hash
      assert_equal oids[i], s.object_id
      assert_equal i, table[s]
      assert s.frozen?
      assert Ractor.shareable?(s)
    end
  end

  def test_weak_map_collects_dynamic_symbols_and_weak_key_map_rejects_them
    wm = ObjectSpace::WeakMap.new
    1.times { wm["gc_dyn_wm_only".to_sym] = 42 }
    3.times { GC.start }
    assert_equal 0, wm.size

    wkm = ObjectSpace::WeakKeyMap.new
    assert_raise(ArgumentError) { wkm["gc_dyn_wkm_key".to_sym] = 1 }
  end

  def test_pinning_dynamic_symbol_preserves_identity_and_roots_it
    s1 = ("gc_dyn_pin_" + "eval").to_sym
    oid = s1.object_id
    s2 = eval(":gc_dyn_pin_" + "eval")
    assert_same s1, s2
    assert_equal oid, s2.object_id

    s3 = ("gc_dyn_pin_" + "ivar").to_sym
    o = Object.new
    o.instance_variable_set(:"@#{s3}", 7)
    assert_equal 7, o.instance_variable_get(:"@#{s3}")

    m_sym = ("gc_dyn_pin_" + "meth").to_sym
    c = Class.new
    c.define_method(m_sym) { 99 }
    assert_equal 99, c.new.send(m_sym)
    assert_same m_sym, c.instance_method(m_sym).name
  end

  def test_lookup_only_operations_do_not_pin_dynamic_symbols
    check = -> do
      s = ("gc_dyn_nopin_" + "lookup").to_sym
      o = Object.new
      refute o.respond_to?(s)
      refute o.instance_variable_defined?(:"@#{s}")
      assert_nil o.instance_variable_get(:"@#{s}")
      nil
    end
    check.call
    3.times { GC.start }

    all = Symbol.all_symbols.map(&:to_s)
    refute all.include?("gc_dyn_nopin_lookup")
    refute all.include?("@gc_dyn_nopin_lookup")
  end

  def test_dynamic_symbol_cannot_have_singleton_class
    s = ("gc_dyn_no_singleton_" + "1").to_sym
    assert_raise(TypeError) { s.singleton_class }
  end

  def test_dynamic_symbol_dup_and_clone
    s = ("gc_dyn_dup_clone_" + "1").to_sym
    assert_same s, s.dup
    assert_same s, s.clone
    assert_same s, s.clone(freeze: true)
    assert_raise(ArgumentError) { s.clone(freeze: false) }
  end

  def test_pinned_dynamic_symbol_in_method_missing_callee_and_defined
    mm_sym = ("gc_dyn_mm_" + "target").to_sym
    klass = Class.new do
      define_method(:method_missing) { |name, *| [:mm, name] }
      define_method(:respond_to_missing?) { |name, _| name == mm_sym }
    end
    obj = klass.new
    assert_equal [:mm, mm_sym], eval("obj.gc_dyn_mm_target")
    assert_equal "method", eval("defined?(obj.gc_dyn_mm_target)")

    dyn_meth = ("gc_dyn_callee_" + "name").to_sym
    c = Class.new
    c.define_method(dyn_meth) { __method__ }
    assert_same dyn_meth, c.new.send(dyn_meth)
  end

  def test_sprintf_many_named_references
    assert_equal "1" * 300, format("%{a}" * 300, a: 1)
  end

  def test_regexp_matching_dynamic_symbol
    s = ("gc_dyn_regexp_" + "hello_world").to_sym
    assert(/hello_world/ === s)
    assert_equal "hello_world", (/hello_world/.match(s))[0]
    assert_equal 14, (s =~ /hello_world/)
  end

  def test_method_parameters_with_previously_dynamic_symbol
    p_sym = ("gc_dyn_param_" + "x").to_sym
    c = Class.new
    c.class_eval("def foo #{p_sym}, #{p_sym}_kw: 1; end")
    params = c.instance_method(:foo).parameters
    assert_equal [[:req, p_sym], [:key, :"#{p_sym}_kw"]], params
    assert_same p_sym, params[0][1]
  end

  def test_lazy_builtin_load_with_existing_dynamic_symbols
    # Pre-create dynamic symbols matching names used by zlib without compiling them as static literals
    z_name = "Zli" + "b"
    d_cls = "De" + "flate"
    i_cls = "In" + "flate"
    d_meth = "de" + "flate"
    i_meth = "in" + "flate"
    _keep = [z_name, d_cls, i_cls, d_meth, i_meth].map(&:to_sym)
    require "zli" + "b"
    zlib_mod = Object.const_get(z_name)
    compressed = zlib_mod.const_get(d_cls).send(d_meth, "hi")
    assert_equal "hi", zlib_mod.const_get(i_cls).send(i_meth, compressed)
  end

  def test_dir_scan_with_existing_dynamic_type_symbols
    dir_name = "dir" + "ectory"
    file_name = "fi" + "le"
    fifo_name = "fi" + "fo"
    _keep = [dir_name, file_name, fifo_name].map(&:to_sym)
    entries = Dir.open(".") { |d| d.scan }
    assert entries.any? { |_, kind| kind.to_s == file_name || kind.to_s == dir_name }
  end

  def test_comparison_error_describes_dynamic_symbol_by_name
    s = ("gc_dyn_cmp_" + "name").to_sym
    err = assert_raise(ArgumentError) { 1 < s }
    assert_match(/:gc_dyn_cmp_name/, err.message)
  end
end
