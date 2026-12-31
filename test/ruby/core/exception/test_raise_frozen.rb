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
end
