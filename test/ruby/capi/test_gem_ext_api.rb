# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

# The C API that the native extensions of date, erb, json and io-console lean on.
class TestCGemExtAPI < ZRuby::TestCase
  include ZRuby::ExtHelper

  def test_gem_ext_api
    res = run_with_extension("gemapi", <<~C, <<~'RUBY')
      #include <ruby.h>
      #include <ruby/encoding.h>
      #include <ruby/re.h>
      #include <ruby/util.h>
      static VALUE g_cmpint(VALUE self, VALUE a, VALUE b) { return INT2FIX(rb_cmpint(rb_funcall(a, rb_intern("<=>"), 1, b), a, b)); }
      static VALUE g_format(VALUE self, VALUE fmt, VALUE a, VALUE b) { VALUE args[2] = {a, b}; return rb_str_format(2, args, fmt); }
      static VALUE g_nth(VALUE self, VALUE m, VALUE n) { return rb_reg_nth_match(NUM2INT(n), m); }
      static VALUE g_icase(VALUE self) { return rb_reg_new("abc", 3, ONIG_OPTION_IGNORECASE); }
      static VALUE g_inum(VALUE self, VALUE s, VALUE base, VALUE bad) { return rb_str_to_inum(s, NUM2INT(base), RTEST(bad)); }
      static VALUE g_hash(VALUE self, VALUE o) { return rb_hash(o); }
      static VALUE g_marshal(VALUE self, VALUE o) { return rb_marshal_load(rb_marshal_dump(o, Qnil)); }
      static VALUE g_copy_ivars(VALUE self, VALUE to, VALUE from) { rb_copy_generic_ivar(to, from); return to; }
      static VALUE g_asciicompat(VALUE self, VALUE s) { return rb_enc_str_asciicompat_p(s) ? Qtrue : Qfalse; }
      static VALUE g_casecmp(VALUE self, VALUE a, VALUE b) { return INT2FIX(STRNCASECMP(RSTRING_PTR(a), RSTRING_PTR(b), RSTRING_LEN(a))); }
      static VALUE g_strlen(VALUE self, VALUE s) { return LONG2NUM(rb_enc_strlen(RSTRING_PTR(s), RSTRING_END(s), rb_enc_get(s))); }
      static VALUE g_dbl(VALUE self, VALUE s) { return DBL2NUM(rb_cstr_to_dbl(StringValueCStr(s), 0)); }
      static VALUE g_struct(VALUE self, VALUE st) { RSTRUCT_SET(st, 1, INT2FIX(9)); return RSTRUCT_GET(st, 0); }
      static VALUE g_proc(VALUE self, VALUE pr, VALUE blk) { VALUE a = INT2FIX(2); return rb_proc_call_with_block(pr, 1, &a, blk); }
      static VALUE g_replace(VALUE self, VALUE s, VALUE o) { return rb_str_replace(s, o); }
      static VALUE g_lit(VALUE self) { return LONG2NUM(rb_strlen_lit("four")); }
      void Init_gemapi(void) {
        VALUE m = rb_define_module("GemAPI");
        rb_define_module_function(m, "cmpint", g_cmpint, 2);
        rb_define_module_function(m, "format", g_format, 3);
        rb_define_module_function(m, "nth", g_nth, 2);
        rb_define_module_function(m, "icase", g_icase, 0);
        rb_define_module_function(m, "inum", g_inum, 3);
        rb_define_module_function(m, "hash", g_hash, 1);
        rb_define_module_function(m, "marshal", g_marshal, 1);
        rb_define_module_function(m, "copy_ivars", g_copy_ivars, 2);
        rb_define_module_function(m, "asciicompat", g_asciicompat, 1);
        rb_define_module_function(m, "casecmp", g_casecmp, 2);
        rb_define_module_function(m, "strlen", g_strlen, 1);
        rb_define_module_function(m, "dbl", g_dbl, 1);
        rb_define_module_function(m, "struct", g_struct, 1);
        rb_define_module_function(m, "proc", g_proc, 2);
        rb_define_module_function(m, "replace", g_replace, 2);
        rb_define_module_function(m, "lit", g_lit, 0);
      }
    C
      p [GemAPI.cmpint(1, 2), GemAPI.cmpint(2**70, 1), GemAPI.cmpint("a", "a")]
      p((GemAPI.cmpint(1, "a") rescue $!.class))
      p GemAPI.format("%02d-%s", 7, "x")
      m = /(a)(b)?/.match("ac")
      p [GemAPI.nth(m, 1), GemAPI.nth(m, 2), GemAPI.nth(nil, 1)]
      p GemAPI.icase.match?("ABC")
      p [GemAPI.inum("0x1f", 16, false), GemAPI.inum("12z", 10, false), (GemAPI.inum("12z", 10, true) rescue $!.class)]
      p GemAPI.hash("k") == "k".hash
      p GemAPI.marshal([1, "two", :three])
      from = Object.new
      from.instance_variable_set(:@a, 1)
      p GemAPI.copy_ivars(Object.new, from).instance_variable_get(:@a)
      p [GemAPI.asciicompat("x"), GemAPI.asciicompat("x".b)]
      p [GemAPI.casecmp("GMT", "gmt"), GemAPI.casecmp("abc", "abd")]
      p GemAPI.strlen("héllo")
      p [GemAPI.dbl("1.5e3"), GemAPI.dbl("junk")]
      st = Struct.new(:a, :b) { def [](i) = :overridden; def []=(i, v); :overridden; end }.new(1, 2)
      p [GemAPI.struct(st), st.b]
      p GemAPI.proc(proc { |x, &b| b.call(x) }, proc { |x| x * 10 })
      class Integer; def gem_api_twice = yield(self * 2); end
      p GemAPI.proc(:gem_api_twice.to_proc, proc { |x| x * 3 })
      p((GemAPI.proc(:gem_api_twice.to_proc, nil) rescue $!.class))
      s = +"old"
      GemAPI.replace(s, "new")
      p [s, GemAPI.lit]
    RUBY
    assert_equal <<~OUT, res
      [-1, 1, 0]
      ArgumentError
      "07-x"
      ["a", nil, nil]
      true
      [31, 12, ArgumentError]
      true
      [1, "two", :three]
      1
      [true, true]
      [0, -1]
      5
      [1500.0, 0.0]
      [1, 9]
      20
      12
      LocalJumpError
      ["new", 4]
    OUT
  end

  def test_io_ext_api
    res = run_with_extension("ioapi", <<~C, <<~'RUBY')
      #include <ruby.h>
      #include <ruby/io.h>
      #include <sys/time.h>
      static VALUE i_getbyte(VALUE self, VALUE io) { return rb_io_getbyte(io); }
      static VALUE i_gets(VALUE self, VALUE io) { return rb_io_gets(io); }
      static VALUE i_closed(VALUE self, VALUE io) { return rb_io_closed_p(io); }
      static VALUE i_close(VALUE self, VALUE io) { return rb_io_close(io); }
      static VALUE i_ready(VALUE self, VALUE io) {
        struct timeval tv = {0, 0};
        return INT2FIX(rb_wait_for_single_fd(rb_io_descriptor(io), RB_WAITFD_IN, &tv));
      }
      static VALUE i_reopen(VALUE self, VALUE io) {
        int fd = rb_cloexec_open("/dev/null", O_RDWR, 0);
        return rb_io_open_descriptor(rb_cFile, fd, FMODE_READWRITE | FMODE_SYNC, Qnil, Qnil, NULL);
      }
      static VALUE i_check_id(VALUE self, VALUE name) { ID id = rb_check_id(&name); return id ? ID2SYM(id) : Qnil; }
      static VALUE i_append(VALUE self, VALUE path) {
        int fd = rb_cloexec_open(StringValueCStr(path), O_WRONLY | O_APPEND, 0);
        return rb_io_open_descriptor(rb_cFile, fd, FMODE_WRITABLE | FMODE_APPEND, Qnil, Qnil, NULL);
      }
      static VALUE i_resize(VALUE self, VALUE ary, VALUE len) { return rb_ary_resize(ary, NUM2LONG(len)); }
      static VALUE i_remove(VALUE self, VALUE mod, VALUE name) { return rb_const_remove(mod, rb_intern_str(name)); }
      static VALUE i_interned(VALUE self, VALUE s) { return rb_str_to_interned_str(s); }
      static VALUE i_std(VALUE self) { return rb_ary_new_from_args(3, rb_stdin, rb_stdout, rb_stderr); }
      void Init_ioapi(void) {
        VALUE m = rb_define_module("IOAPI");
        rb_define_module_function(m, "getbyte", i_getbyte, 1);
        rb_define_module_function(m, "gets", i_gets, 1);
        rb_define_module_function(m, "closed", i_closed, 1);
        rb_define_module_function(m, "close", i_close, 1);
        rb_define_module_function(m, "ready", i_ready, 1);
        rb_define_module_function(m, "reopen", i_reopen, 1);
        rb_define_module_function(m, "check_id", i_check_id, 1);
        rb_define_module_function(m, "append", i_append, 1);
        rb_define_module_function(m, "resize", i_resize, 2);
        rb_define_module_function(m, "remove", i_remove, 2);
        rb_define_module_function(m, "interned", i_interned, 1);
        rb_define_module_function(m, "std", i_std, 0);
      }
    C
      r, w = IO.pipe
      p IOAPI.ready(r)
      w.write("ab\ncd\n")
      p [IOAPI.ready(r), IOAPI.getbyte(r), IOAPI.gets(r)]
      p [IOAPI.closed(r), IOAPI.close(r), IOAPI.closed(r)]
      io = IOAPI.reopen(nil)
      p [io.class, io.sync, io.closed?]
      p [IOAPI.check_id("name"), IOAPI.check_id(:sym), IOAPI.check_id("never_interned_#{rand(1 << 30)}")]
      to_str = Object.new.tap { def _1.to_str = "to_str" }
      to_s = Object.new.tap { def _1.to_s = "to_s" }
      p [IOAPI.check_id(to_str), (IOAPI.check_id(to_s) rescue $!.class)]
      p [IOAPI.resize([1, 2, 3], 1), IOAPI.resize([1], 3), (IOAPI.resize([1], -1) rescue $!.class)]
      require "tmpdir"
      Dir.mktmpdir do |dir|
        path = File.join(dir, "log")
        File.write(path, "one\n")
        a = IOAPI.append(path)
        a.write("two\n")
        a.close
        p File.read(path)
      end
      module Holder; X = 1; end
      p [IOAPI.remove(Holder, "X"), Holder.const_defined?(:X)]
      s = IOAPI.interned(+"abc")
      p [s, s.frozen?]
      p IOAPI.std == [STDIN, STDOUT, STDERR]
    RUBY
    assert_equal <<~OUT, res
      0
      [1, 97, "b\\n"]
      [false, nil, true]
      [File, true, false]
      [:name, :sym, nil]
      [:to_str, TypeError]
      [[1], [1, nil, nil], ArgumentError]
      "one\\ntwo\\n"
      [1, false]
      ["abc", true]
      true
    OUT
  end

  # What msgpack's extension adds on top.
  def test_msgpack_ext_api
    res = run_with_extension("msgpackapi", <<~C, <<~'RUBY')
      #include <ruby.h>
      #include <ruby/encoding.h>
      static VALUE g_ascii(VALUE self, VALUE s) { return ENC_CODERANGE_ASCIIONLY(s) ? Qtrue : Qfalse; }
      static VALUE g_enc(VALUE self, VALUE s) { ENCODING_SET(s, rb_utf8_encindex()); return INT2FIX(ENCODING_GET_INLINED(s) == rb_utf8_encindex()); }
      static VALUE g_hfreeze(VALUE self, VALUE h) { return rb_hash_freeze(h); }
      static VALUE g_big(VALUE self, VALUE s, VALUE u) {
        return rb_ary_new_from_args(2, rb_str_new_cstr(rb_big2ll(s) == -9223372036854775807LL - 1 ? "min" : "?"),
                                    rb_str_new_cstr(rb_big2ull(u) == 18446744073709551615ULL ? "max" : "?"));
      }
      static VALUE g_inherited(VALUE self, VALUE a, VALUE b) { return rb_class_inherited_p(a, b); }
      static VALUE g_struct(VALUE self) {
        VALUE k = rb_struct_define(NULL, "type", "payload", NULL);
        return rb_ary_new_from_args(2, rb_funcall(k, rb_intern("members"), 0), rb_struct_new(k, INT2FIX(1), rb_str_new_cstr("x")));
      }
      static VALUE g_named(VALUE self) { return rb_struct_define("MsgpackAPIPair", "a", "b", NULL); }
      RUBY_EXTERN VALUE rb_int_positive_pow(long x, unsigned long y);
      static VALUE g_pow(VALUE self) { return rb_ary_new_from_args(2, rb_int_positive_pow(10, 3), rb_int_positive_pow(10, 30)); }
      void Init_msgpackapi(void) {
        VALUE m = rb_define_module("MsgpackAPI");
        rb_define_module_function(m, "ascii", g_ascii, 1);
        rb_define_module_function(m, "enc", g_enc, 1);
        rb_define_module_function(m, "hfreeze", g_hfreeze, 1);
        rb_define_module_function(m, "big", g_big, 2);
        rb_define_module_function(m, "inherited", g_inherited, 2);
        rb_define_module_function(m, "struct", g_struct, 0);
        rb_define_module_function(m, "named", g_named, 0);
        rb_define_module_function(m, "pow", g_pow, 0);
      }
    C
      p [MsgpackAPI.ascii("abc"), MsgpackAPI.ascii("h\u00e9")]
      p MsgpackAPI.enc("x".b)
      p MsgpackAPI.hfreeze({ a: 1 }).frozen?
      p MsgpackAPI.big(-2**63, 2**64 - 1)
      p [MsgpackAPI.inherited(Integer, Numeric), MsgpackAPI.inherited(Numeric, Integer), MsgpackAPI.inherited(Integer, String)]
      members, st = MsgpackAPI.struct
      p [members, st.type, st.payload]
      pair = MsgpackAPI.named
      p [pair, pair.members]
      p MsgpackAPI.pow
    RUBY
    assert_equal <<~OUT, res
      [true, false]
      1
      true
      ["min", "max"]
      [true, false, nil]
      [[:type, :payload], 1, "x"]
      [Struct::MsgpackAPIPair, [:a, :b]]
      [1000, 1000000000000000000000000000000]
    OUT
  end

  # json marks its generator state RUBY_TYPED_FROZEN_SHAREABLE, under
  # HAVE_RB_EXT_RACTOR_SAFE, so Active Support can share its encoders.
  def test_frozen_shareable_typed_data
    res = run_with_extension("shareabledata", <<~C, <<~'RUBY')
      #include <ruby.h>
      #ifndef HAVE_RB_EXT_RACTOR_SAFE
      #error "HAVE_RB_EXT_RACTOR_SAFE"
      #endif
      static const rb_data_type_t shareable_type = {
        .wrap_struct_name = "shareable",
        .function = { .dfree = RUBY_DEFAULT_FREE },
        .flags = RUBY_TYPED_FROZEN_SHAREABLE,
      };
      static const rb_data_type_t plain_type = {
        .wrap_struct_name = "plain",
        .function = { .dfree = RUBY_DEFAULT_FREE },
      };
      static VALUE s_shareable(VALUE self) { return TypedData_Wrap_Struct(rb_cObject, &shareable_type, NULL); }
      static VALUE s_plain(VALUE self) { return TypedData_Wrap_Struct(rb_cObject, &plain_type, NULL); }
      void Init_shareabledata(void) {
        rb_ext_ractor_safe(true);
        VALUE m = rb_define_module("ShareableData");
        rb_define_module_function(m, "shareable", s_shareable, 0);
        rb_define_module_function(m, "plain", s_plain, 0);
      }
    C
      s = ShareableData.shareable
      p [Ractor.shareable?(s), Ractor.shareable?(s.freeze)]
      t = ShareableData.shareable
      p [Ractor.make_shareable(t).equal?(t), t.frozen?]
      u = ShareableData.shareable
      u.instance_variable_set(:@x, +"mutable")
      p Ractor.shareable?(u.freeze)
      v = ShareableData.shareable
      v.instance_variable_set(:@x, 1)
      v.instance_variable_set(:@y, "frozen".freeze)
      p [Ractor.make_shareable(v).equal?(v), Ractor.shareable?(v)]
      p [Ractor.shareable?(ShareableData.plain.freeze), (Ractor.make_shareable(ShareableData.plain) rescue $!.class)]
    RUBY
    assert_equal <<~OUT, res
      [false, true]
      [true, true]
      false
      [true, true]
      [false, Ractor::Error]
    OUT
  end

  # The C entry points take the class's real structure, not methods it overrides.
  def test_struct_and_class_api_ignore_overrides
    res = run_with_extension("overrideapi", <<~C, <<~'RUBY')
      #include <ruby.h>
      #include <ruby/encoding.h>
      static VALUE o_new(VALUE self, VALUE klass) { return rb_struct_new(klass, INT2FIX(1), INT2FIX(2)); }
      static VALUE o_wide(VALUE self) {
        VALUE k = rb_struct_define(NULL,
          "m00","m01","m02","m03","m04","m05","m06","m07","m08","m09","m10","m11","m12","m13","m14","m15",
          "m16","m17","m18","m19","m20","m21","m22","m23","m24","m25","m26","m27","m28","m29","m30","m31",
          "m32","m33","m34","m35","m36","m37","m38","m39","m40","m41","m42","m43","m44","m45","m46","m47",
          "m48","m49","m50","m51","m52","m53","m54","m55","m56","m57","m58","m59","m60","m61","m62","m63",
          "m64","m65", NULL);
        return rb_struct_new(k,
          INT2FIX(0),INT2FIX(1),INT2FIX(2),INT2FIX(3),INT2FIX(4),INT2FIX(5),INT2FIX(6),INT2FIX(7),
          INT2FIX(8),INT2FIX(9),INT2FIX(10),INT2FIX(11),INT2FIX(12),INT2FIX(13),INT2FIX(14),INT2FIX(15),
          INT2FIX(16),INT2FIX(17),INT2FIX(18),INT2FIX(19),INT2FIX(20),INT2FIX(21),INT2FIX(22),INT2FIX(23),
          INT2FIX(24),INT2FIX(25),INT2FIX(26),INT2FIX(27),INT2FIX(28),INT2FIX(29),INT2FIX(30),INT2FIX(31),
          INT2FIX(32),INT2FIX(33),INT2FIX(34),INT2FIX(35),INT2FIX(36),INT2FIX(37),INT2FIX(38),INT2FIX(39),
          INT2FIX(40),INT2FIX(41),INT2FIX(42),INT2FIX(43),INT2FIX(44),INT2FIX(45),INT2FIX(46),INT2FIX(47),
          INT2FIX(48),INT2FIX(49),INT2FIX(50),INT2FIX(51),INT2FIX(52),INT2FIX(53),INT2FIX(54),INT2FIX(55),
          INT2FIX(56),INT2FIX(57),INT2FIX(58),INT2FIX(59),INT2FIX(60),INT2FIX(61),INT2FIX(62),INT2FIX(63),
          INT2FIX(64),INT2FIX(65));
      }
      static VALUE o_inherited(VALUE self, VALUE a, VALUE b) { return rb_class_inherited_p(a, b); }
      static VALUE o_encset(VALUE self, VALUE s, VALUE i) { ENCODING_SET(s, NIL_P(i) ? rb_utf8_encindex() : NUM2INT(i)); return rb_enc_from_encoding(rb_enc_get(s)); }
      void Init_overrideapi(void) {
        VALUE m = rb_define_module("OverrideAPI");
        rb_define_module_function(m, "new", o_new, 1);
        rb_define_module_function(m, "wide", o_wide, 0);
        rb_define_module_function(m, "inherited", o_inherited, 2);
        rb_define_module_function(m, "encset", o_encset, 2);
      }
    C
      Pair = Struct.new(:a, :b) do
        def self.members = [:only]
        def self.new(*) = :replaced
      end
      p OverrideAPI.new(Pair).to_a
      w = OverrideAPI.wide
      p [w.size, w.m00, w.m65]
      class Sneaky; def self.<=(other) = :spoofed; end
      p [OverrideAPI.inherited(Sneaky, Object), OverrideAPI.inherited(Object, Sneaky), (OverrideAPI.inherited(Sneaky, 1) rescue $!.class)]
      p OverrideAPI.encset("x".b, nil)
      p((OverrideAPI.encset(+"x", 9999) rescue $!.class))
    RUBY
    assert_equal <<~OUT, res
      [1, 2]
      [66, 0, 65]
      [true, false, TypeError]
      #<Encoding:UTF-8>
      EncodingError
    OUT
  end

  # rb_call_super from a C method in a module that sits in the ancestors twice
  # moves on past the second copy, as a Ruby super does.
  def test_call_super_through_a_module_twice
    res = run_with_extension("supertwice", <<~C, <<~'RUBY')
      #include <ruby.h>
      static VALUE t_hi(int argc, VALUE *argv, VALUE self) {
        long d = argc > 0 ? NUM2LONG(argv[0]) : 0;
        if (d > 5) return ID2SYM(rb_intern("loop"));
        VALUE next = LONG2NUM(d + 1);
        return rb_ary_unshift(rb_call_super(1, &next), ID2SYM(rb_intern("twice")));
      }
      void Init_supertwice(void) {
        VALUE m = rb_define_module("SuperTwice");
        rb_define_method(m, "hi", t_hi, -1);
      }
    C
      module SuperBase; def hi(d = 0) = [:base, d]; end
      class Top; include SuperBase; end
      class Bottom < Top; include SuperTwice; end
      Top.include(SuperTwice)
      p Bottom.new.hi
    RUBY
    assert_equal "[:twice, :twice, :base, 2]\n", res
  end

  # What a frozen-shareable object's C struct holds, as its mark function reports
  # it, has to be shareable too.
  def test_frozen_shareable_data_checks_what_it_marks
    res = run_with_extension("markeddata", <<~C, <<~'RUBY')
      #include <ruby.h>
      static void holder_mark(void *p) { rb_gc_mark(*(VALUE *)p); }
      static const rb_data_type_t holder_type = {
        .wrap_struct_name = "holder",
        .function = { .dmark = holder_mark, .dfree = RUBY_DEFAULT_FREE },
        .flags = RUBY_TYPED_FROZEN_SHAREABLE,
      };
      static VALUE h_new(VALUE self, VALUE held) {
        VALUE *slot;
        VALUE obj = TypedData_Make_Struct(rb_cObject, VALUE, &holder_type, slot);
        RB_OBJ_WRITE(obj, slot, held);
        return obj;
      }
      /* A mark function that reads through the C API while it marks. */
      static void reader_mark(void *p) {
        VALUE ary = *(VALUE *)p;
        rb_gc_mark(ary);
        if (RB_TYPE_P(ary, T_ARRAY) && RARRAY_LEN(ary) > 0) rb_gc_mark(rb_ary_entry(ary, 0));
      }
      static const rb_data_type_t reader_type = {
        .wrap_struct_name = "reader",
        .function = { .dmark = reader_mark, .dfree = RUBY_DEFAULT_FREE },
        .flags = RUBY_TYPED_FROZEN_SHAREABLE,
      };
      static VALUE r_new(VALUE self, VALUE held) {
        VALUE *slot;
        VALUE obj = TypedData_Make_Struct(rb_cObject, VALUE, &reader_type, slot);
        RB_OBJ_WRITE(obj, slot, held);
        return obj;
      }
      void Init_markeddata(void) {
        VALUE m = rb_define_module("MarkedData");
        rb_define_module_function(m, "new", h_new, 1);
        rb_define_module_function(m, "reader", r_new, 1);
      }
    C
      p Ractor.shareable?(MarkedData.new(+"mutable").freeze)
      p Ractor.shareable?(MarkedData.new("frozen".freeze).freeze)
      held = +"made shareable"
      Ractor.make_shareable(MarkedData.new(held))
      p held.frozen?
      p Ractor.shareable?(MarkedData.reader([+"x"].freeze).freeze)
      p Ractor.shareable?(MarkedData.reader(["x".freeze].freeze).freeze)
    RUBY
    assert_equal "false\ntrue\ntrue\nfalse\ntrue\n", res
  end
end
