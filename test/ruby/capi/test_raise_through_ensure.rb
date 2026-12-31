# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCRaiseThroughEnsure < ZRuby::TestCase
  include ZRuby::ExtHelper

  # A raise out of rb_ensure's body longjmps past the Zig frames between, which
  # then never release their handles. Enough of them used to overflow the
  # handle stack, which Action View's render tests did.
  def test_raising_through_rb_ensure_many_times
    res = run_with_extension("ensurer", <<~C, <<~RUBY)
      #include <ruby.h>
      static VALUE body(VALUE arg) { rb_raise(rb_eRuntimeError, "body %ld", NUM2LONG(arg)); return Qnil; }
      static VALUE cleanup(VALUE arg) { return Qnil; }
      static VALUE ensurer_run(VALUE self, VALUE n) { return rb_ensure(body, n, cleanup, Qnil); }
      void Init_ensurer(void) {
        VALUE mod = rb_define_module("Ensurer");
        rb_define_singleton_method(mod, "run", ensurer_run, 1);
      }
    C
      count = 0
      2000.times do |i|
        Ensurer.run(i)
      rescue RuntimeError => e
        count += 1 if e.message == "body \#{i}"
      end
      print count
    RUBY
    assert_equal "2000", res
  end
end
