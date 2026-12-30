# frozen_string_literal: true

require "tempfile"
require_relative "../helper"

class TestReturnInClassBody < ZRuby::TestCase
  class Body
    define_method(:from_class) { return 5 }

    class << self
      define_method(:from_singleton_class) { return 6 }
    end
  end

  def test_a_method_defined_with_a_block_can_return
    assert_equal 5, Body.new.from_class
    assert_equal 6, Body.from_singleton_class
  end

  def lambdas_in_a_singleton_class
    class << self
      define_method(:from_block) { return 7 }
      lambda { return 8 }.call
    end
  end

  def test_a_lambda_in_a_methods_singleton_class_can_return
    assert_equal 8, lambdas_in_a_singleton_class
    assert_equal 7, from_block
  end

  def load_source source
    Tempfile.create(["return", ".rb"]) do |f|
      f.write source
      f.close
      load f.path
    end
  end

  def test_does_not_leave_a_lambda_from_another_finished_file
    load_source "$return_in_class = proc { class ReturnInClass; proc { return 1 }.call; end }"
    load_source "$other_lambda = lambda { $return_in_class.call }"
    assert_raise(LocalJumpError) { $other_lambda.call }
  end
end
