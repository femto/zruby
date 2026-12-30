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

  def test_a_message_that_is_not_a_string_is_converted
    { sym: "sym", 5 => "5", 1.5 => "1.5", true => "true", false => "false", 2**70 => "1180591620717411303424",
      [1] => "[1]", { a: 1 } => "{a: 1}", Object => "Object" }.each do |message, text|
      error = RuntimeError.new(message)
      assert_equal text, error.message
      assert_equal text, error.to_s
      assert_equal "#<RuntimeError: #{text}>", error.inspect
      assert_equal "#{text} (RuntimeError)", error.detailed_message
    end
    assert_equal "RuntimeError", RuntimeError.new(nil).message
    assert_equal "sym", assert_raise(ArgumentError) { raise ArgumentError, :sym }.message
  end

  class Convertible
    def to_str = "from to_str"
    def to_s = "from to_s"
  end

  class Inconvertible
    def to_s = 5
  end

  def test_the_conversion_is_that_of_kernel_string
    assert_equal "from to_str", RuntimeError.new(Convertible.new).message
    error = assert_raise(TypeError) { RuntimeError.new(Inconvertible.new).message }
    assert_match(/Inconvertible#to_s gives Integer/, error.message)
  end

  def test_the_message_itself_is_kept
    assert_equal RuntimeError.new(:a), RuntimeError.new(:a)
    refute_equal RuntimeError.new(:a), RuntimeError.new("a")
    text = "text"
    assert_same text, RuntimeError.new(text).message
  end

  def test_an_uncaught_throw_names_its_tag
    error = assert_raise(UncaughtThrowError) { throw :tag, 1 }
    assert_equal ["uncaught throw :tag"] * 2, [error.message, error.to_s]
    assert_equal "tag: 5", UncaughtThrowError.new(5, nil, "tag: %p").message
  end

  class OwnToS < StandardError
    def to_s = "own"
  end

  def test_message_calls_to_s
    assert_equal "own", OwnToS.new("given").message
    assert_equal "own (#{OwnToS})", OwnToS.new("given").detailed_message
  end
end
