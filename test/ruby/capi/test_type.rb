# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCType < ZRuby::TestCase
  include ZRuby::ExtHelper

  def test_type_of_rational_and_complex_with_a_singleton_class
    res = run_with_extension("types", <<~C, <<~RUBY)
      #include <ruby.h>
      static VALUE types_get(VALUE self, VALUE obj) {
        return rb_ary_new_from_args(2, RB_TYPE_P(obj, T_RATIONAL) ? Qtrue : Qfalse, RB_TYPE_P(obj, T_COMPLEX) ? Qtrue : Qfalse);
      }
      void Init_types(void) { rb_define_singleton_method(rb_define_module("Types"), "get", types_get, 1); }
    C
      objs = [Rational(1, 2), Complex(1, 2), Object.new]
      before = objs.map { |obj| Types.get(obj) }
      objs.each(&:singleton_class)
      print before, objs.map { |obj| Types.get(obj) } == before
    RUBY
    assert_equal "[[true, false], [false, true], [false, false]]true", res
  end
end
