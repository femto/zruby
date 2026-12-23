# frozen_string_literal: true

require_relative "../../helper"

class TestExceptionMessage < ZRuby::TestCase
  # With no message, it is the class name, which the class keeps and must not share.
  def test_the_class_name_is_a_copy
    message = RuntimeError.new.message
    message << "x"
    assert_equal "RuntimeErrorx", message
    assert_equal "RuntimeError", RuntimeError.name
    assert_equal "RuntimeError", RuntimeError.new.message
  end
end
