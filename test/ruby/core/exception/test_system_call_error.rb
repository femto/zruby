# frozen_string_literal: true

require_relative "../../helper"

class TestSystemCallError < ZRuby::TestCase
  def test_a_lone_integer_is_the_errno
    e = SystemCallError.new(Errno::ENOENT::Errno)
    assert_equal Errno::ENOENT, e.class
    assert_equal Errno::ENOENT.new.message, e.message
    assert_equal Errno::ENOENT, assert_raise(SystemCallError) { raise SystemCallError, Errno::ENOENT::Errno }.class
  end

  def test_an_unknown_errno
    e = SystemCallError.new(99_999)
    assert_equal [SystemCallError, 99_999], [e.class, e.errno]
    assert_equal(-1, SystemCallError.new(-1).errno)
  end

  def test_message_and_errno
    e = SystemCallError.new("custom", Errno::ENOENT::Errno, "open")
    assert_equal Errno::ENOENT.new("custom", "open").message, e.message
    assert_equal "unknown error - custom", SystemCallError.new("custom").message
    assert_equal "unknown error", SystemCallError.new(nil).message
  end

  def test_errno_is_converted
    [2.9, 5r / 2, Complex(2, 0)].each { |n| assert_equal Errno::ENOENT, SystemCallError.new("x", n).class }
    assert_raise(TypeError) { SystemCallError.new("x", "2") }
    e = assert_raise(RangeError) { SystemCallError.new(2**40) }
    assert_equal "integer 1099511627776 too big to convert to 'int'", e.message
  end

  def test_argument_count
    e = assert_raise(ArgumentError) { SystemCallError.new }
    assert_equal "wrong number of arguments (given 0, expected 1..3)", e.message
    assert_raise(ArgumentError) { SystemCallError.new("a", 1, "b", 2) }
  end

  def test_errno_classes_still_take_a_message
    assert_raise(TypeError) { Errno::ENOENT.new(2) }
  end
end
