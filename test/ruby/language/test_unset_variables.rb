# frozen_string_literal: true

require_relative "../helper"

class TestUnsetVariables < ZRuby::TestCase
  class Base
    @@name = "base"

    class << self
      def name_from_singleton_class = @@name
    end
  end

  def verbose
    old, $VERBOSE = $VERBOSE, true
    yield
  ensure
    $VERBOSE = old
  end

  def test_unset_special_globals_do_not_warn
    verbose do
      assert_warning { [$DEBUG, $,, $;, $\, $-W, $-i, $-a, $-l] }
    end
  end

  alias $test_unset_alias $test_unset_target

  def test_unset_alias_warns_with_the_name_used
    verbose do
      assert_warning(/global variable '\$test_unset_alias' not initialized/) { $test_unset_alias }
    end
  end

  def test_singleton_class_body_sees_the_class_variables_of_the_class_around_it
    assert_equal "base", Base.name_from_singleton_class
  end
end
