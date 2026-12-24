# frozen_string_literal: true

require_relative "../../helper"

class TestExceptionEqual < ZRuby::TestCase
  def test_compares_the_class_message_and_backtrace
    assert_equal RuntimeError.new, RuntimeError.new
    assert_equal TypeError.new("a"), TypeError.new("a")
    refute_equal TypeError.new("a"), TypeError.new("b")
    refute_equal TypeError.new("a"), ArgumentError.new("a")
    refute_equal StandardError.new("a"), RuntimeError.new("a")

    one, two = TypeError.new("a"), TypeError.new("a")
    one.set_backtrace(["x:1"])
    refute_equal one, two
    two.set_backtrace(["x:1"])
    assert_equal one, two
  end

  def test_dup_and_other_objects
    e = TypeError.new("a")
    assert_equal e, e.dup
    refute_equal e, "a"
    refute_equal e, nil
    assert_equal false, e == BasicObject.new
  end
end
