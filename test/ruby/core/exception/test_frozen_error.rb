# frozen_string_literal: true

require_relative "../../helper"
require "stringio"

class TestFrozenErrorMessage < ZRuby::TestCase
  # Runs the block on `object`, which is frozen first.
  def error_for object
    assert_raise(FrozenError) { yield object.freeze }
  end

  def assert_frozen_error text, object, &block
    error = error_for(object, &block)
    assert_equal "can't modify frozen #{text}", error.message
    assert_same object, error.receiver
  end

  Point = Struct.new(:x)
  Pair = Data.define(:left)

  class Named
    attr_writer :value
    def inspect = "<named>"
  end

  class Plain
    attr_writer :value
    def initialize = @value = 1
  end

  def test_it_shows_the_object
    assert_frozen_error('String: "a\n"', "a\n") { |s| s << "b" }
    assert_frozen_error('String: "a\n"', "a\n") { |s| s.chomp! }
    assert_frozen_error('String: "a"', "a") { |s| s.force_encoding("BINARY") }
    assert_frozen_error('String: "a"', "a") { |s| s[0] = "b" }
    assert_frozen_error("Array: [3, [1]]", [3, [1]]) { |a| a << 1 }
    assert_frozen_error("Array: [3, 1]", [3, 1]) { |a| a.sort! }
    assert_frozen_error("Hash: {a: 1}", { a: 1 }) { |h| h[:b] = 1 }
    assert_frozen_error("Hash: {a: 1}", { a: 1 }) { |h| h.default = 1 }
    assert_frozen_error("Set: Set[1]", Set[1]) { |s| s << 2 }
    assert_frozen_error("#{Point}: #<struct #{Point} x=1>", Point.new(1)) { |s| s.x = 2 }
    assert_frozen_error("#{Pair}: #<data #{Pair} left=1>", Pair.new(1)) { |d| d.instance_variable_set(:@a, 1) }
    assert_frozen_error("Symbol: :a", :a) { |s| s.instance_variable_set(:@a, 1) }
    assert_frozen_error("Range: 1..2", 1..2) { |r| r.instance_variable_set(:@a, 1) }
    assert_frozen_error("#{Named}: <named>", Named.new) { |n| n.value = 1 }
    assert_frozen_error("RuntimeError: #<RuntimeError: x>", RuntimeError.new("x")) { |e| e.set_backtrace([]) }
  end

  def test_it_shows_instance_variables
    error = error_for(Plain.new) { |o| o.value = 2 }
    assert_match(/\Acan't modify frozen #{Plain}: #<#{Plain}:0x\h+ @value=1>\z/, error.message)
  end

  def test_a_long_or_recursive_object
    assert_equal 330, error_for("é" * 300) { |s| s << "a" }.message.size
    loop_array = []
    loop_array << loop_array
    assert_frozen_error("Array: [[...]]", loop_array) { |a| a << 1 }
  end

  def test_a_class_without_a_name
    error = error_for(Class.new(Array).new([1])) { |a| a << 2 }
    assert_match(/\Acan't modify frozen #<Class:0x\h+>: \[1\]\z/, error.message)
  end

  class Renamed
    attr_writer :value
    def self.to_s = "Other"
    def inspect = [1]
  end

  # Ruby asks the class for its to_s, and converts what inspect returns.
  def test_a_class_with_its_own_to_s
    assert_frozen_error("Other: [1]", Renamed.new) { |o| o.value = 1 }
  end

  class Modifying
    attr_writer :value
    def inspect = (self.value = 1)
  end

  class Failing
    attr_writer :value
    def inspect = raise(IOError, "no")
  end

  def test_an_inspect_that_raises
    assert_equal "can't modify frozen #{Modifying}:  ...", error_for(Modifying.new) { |o| o.value = 1 }.message
    assert_raise(IOError) { Failing.new.freeze.value = 1 }
  end

  # The locals of a method are still there after `inspect` has run.
  def test_rescuing_it
    first, second = 1, [2]
    object = Named.new.freeze
    begin
      object.value = first
    rescue FrozenError => e
      assert_equal [1, [2], object], [first, second, e.receiver]
    end
  end

  def test_stringio
    error = error_for(StringIO.new(+"abc")) { |io| io.write("d") }
    assert_match(/\Acan't modify frozen StringIO: #<StringIO:0x\h+/, error.message)
    assert_frozen_error('String: "z"', "z") { |buffer| StringIO.new("abc").read(1, buffer) }
  end
end
