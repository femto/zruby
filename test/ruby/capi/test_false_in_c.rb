# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestFalseInC < ZRuby::TestCase
  include ZRuby::ExtHelper

  # Extensions test a VALUE predicate with a bare `if`, which needs false to be 0.
  def test_a_false_value_is_zero_in_c
    res = run_with_extension("falsy", <<~C, 'print Falsy.check(1), " ", Falsy.check("s"), " ", Falsy.pass(false).inspect, " ", Falsy.first_is_zero([false, 1])')
      #include <ruby.h>
      static VALUE falsy_check(VALUE self, VALUE obj) {
        if (!rb_obj_is_kind_of(obj, rb_cString)) return rb_str_new_cstr("not a string");
        return rb_str_new_cstr("a string");
      }
      static VALUE falsy_pass(VALUE self, VALUE obj) { return obj == 0 ? obj : Qnil; }
      static VALUE falsy_first_is_zero(VALUE self, VALUE ary) { return RARRAY_CONST_PTR(ary)[0] == 0 ? Qtrue : Qfalse; }
      void Init_falsy(void) {
        VALUE mod = rb_define_module("Falsy");
        rb_define_singleton_method(mod, "check", falsy_check, 1);
        rb_define_singleton_method(mod, "pass", falsy_pass, 1);
        rb_define_singleton_method(mod, "first_is_zero", falsy_first_is_zero, 1);
      }
    C
    assert_equal "not a string a string false true", res
  end
end
