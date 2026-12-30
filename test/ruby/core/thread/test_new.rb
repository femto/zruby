# frozen_string_literal: true

require_relative "../../helper"

class TestThreadNew < ZRuby::TestCase
  def test_keywords
    %i[new start fork].each do |name|
      assert_equal [1, 2], Thread.public_send(name, 1, k: 2) { |a, k:| [a, k] }.value
      assert_equal [0, {k: 2}], Thread.public_send(name, k: 2) { |a = 0, **kw| [a, kw] }.value
    end
    assert_equal [{k: 2}], Thread.new(k: 2) { |*a| a }.value
  end

  def test_a_hash_is_not_keywords
    assert_equal [{k: 2}, 0], Thread.new({k: 2}) { |a, k: 0| [a, k] }.value
  end

  def test_more_arguments_than_registers
    assert_equal (0..99).to_a, Thread.new(*0..99) { |*a| a }.value
  end

  def test_arguments_to_a_builtin_block
    threaded = Class.new do
      include Enumerable
      def each(&) = Thread.new("a" * 3, "b" * 3, &).join
    end
    assert_equal [["aaa", "bbb"]], threaded.new.to_a
  end

  def test_arguments_add_no_frames
    assert_equal 0, Thread.new(1) { caller.size }.value
  end
end
