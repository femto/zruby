# frozen_string_literal: true

require_relative "../helper"
require_relative "ext_helper"

class TestCHandleLifetime < ZRuby::TestCase
  include ZRuby::ExtHelper

  # A C extension can keep a VALUE in memory no collector sees, while the object
  # stays alive some other way (nokogiri keeps each node's in node->_private and the
  # node in a Ruby Array). The VALUE must stay valid as long as the object does.
  def test_a_value_kept_in_c_memory_lives_as_long_as_its_object
    res = run_with_extension("keeper", <<~C, <<~RUBY)
      #include <ruby.h>
      static VALUE *stash;
      static VALUE keeper_remember(VALUE self, VALUE obj) { *stash = obj; return obj; }
      static VALUE keeper_recall(VALUE self) { return *stash; }
      void Init_keeper(void) {
        stash = malloc(sizeof(VALUE));
        VALUE mod = rb_define_module("Keeper");
        rb_define_singleton_method(mod, "remember", keeper_remember, 1);
        rb_define_singleton_method(mod, "recall", keeper_recall, 0);
      }
    C
      keep = []
      obj = +"still alive"
      keep << obj
      Keeper.remember(obj)
      obj = nil
      3.times { GC.start }
      print Keeper.recall.equal?(keep[0]), " ", Keeper.recall
    RUBY
    assert_equal "true still alive", res
  end
end
