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

  class Overrides < StandardError
    def class = Object.new
    def message = Object.new
    def backtrace = Object.new
  end

  def test_ignores_overridden_methods
    assert_equal Overrides.new("a"), Overrides.new("a")
    refute_equal Overrides.new("a"), Overrides.new("b")
    refute_equal RuntimeError.new, RuntimeError.new("RuntimeError")
    refute_equal RuntimeError.new(1), RuntimeError.new(2)
  end

  class Convertible
    def initialize(&block) = @block = block
    def exception = @block.call
  end

  def test_converts_the_other_object
    e = TypeError.new("a")
    assert_equal e, Convertible.new { TypeError.new("a") }
    refute_equal e, Convertible.new { TypeError.new("b") }
    refute_equal e, Convertible.new { ArgumentError.new("a") }
    refute_equal e, Convertible.new { 1 }
    refute_equal e, Convertible.new { raise "boom" }
    assert_nil $!
  end

  def test_dup_and_other_objects
    e = TypeError.new("a")
    assert_equal e, e.dup
    refute_equal e, "a"
    refute_equal e, nil
    assert_equal false, e == BasicObject.new
  end
end
