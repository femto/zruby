require_relative "../../helper"

# Active Model keeps a frozen MissingAttributeError and raises it from rescue
# clauses; each raise gets a copy, so causes don't leak between them.
class TestRaiseFrozen < ZRuby::TestCase
  SHARED = RuntimeError.new("shared").tap { |e| e.set_backtrace([].freeze) }.freeze

  def raise_from(message)
    raise ArgumentError, message
  rescue ArgumentError
    begin
      raise SHARED
    rescue => e
      e
    end
  end

  def test_a_frozen_exception_is_raised_as_a_copy
    a = raise_from("first")
    b = raise_from("second")
    refute_same SHARED, a
    refute_same a, b
    assert_equal ["first", "second"], [a.cause.message, b.cause.message]
    refute_predicate a, :frozen?
    assert_equal "shared", a.message
    assert_nil SHARED.cause
  end

  class Sneaky < RuntimeError
    def frozen? = false
    def dup = self
  end

  def test_a_class_overriding_frozen_and_dup_still_raises_a_copy
    shared = Sneaky.new("sneaky")
    shared.set_backtrace([])
    shared.freeze
    raised = begin
      raise shared
    rescue => e
      e
    end
    refute_same shared, raised
    assert_instance_of Sneaky, raised
    assert_equal "sneaky", raised.message
  end

  # One never raised has no backtrace to share, so it goes out as it is.
  def test_a_frozen_exception_without_a_backtrace_is_raised_itself
    fresh = RuntimeError.new("fresh").freeze
    raised = begin
      begin
        raise "outer"
      rescue
        raise fresh
      end
    rescue => e
      e
    end
    assert_same fresh, raised
    assert_nil raised.cause
    assert_nil raised.backtrace
  end

  def test_a_frozen_exception_still_checks_its_cause
    fresh = RuntimeError.new("fresh").freeze
    assert_raise(TypeError) { raise fresh, cause: 1 }
  end
end
