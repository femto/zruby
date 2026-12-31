# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCHashUpdateBy < ZRuby::TestCase
  include ZRuby::ExtHelper

  def test_a_large_hash
    res = run_with_extension("update_by", <<~C, <<~RUBY)
      #include <ruby.h>
      static VALUE keep_old(VALUE key, VALUE old, VALUE new) { return old; }
      static VALUE update(VALUE self, VALUE a, VALUE b) { return rb_hash_update_by(a, b, keep_old); }
      void Init_update_by(void) { rb_define_global_function("update_by", update, 2); }
    C
      a = { 1 => "old" }
      update_by(a, (1..1_000).to_h { |i| [i, i.to_s] })
      print a.size, " ", a[1], " ", a[1_000]
    RUBY
    assert_equal "1000 old 1000", res
  end
end
