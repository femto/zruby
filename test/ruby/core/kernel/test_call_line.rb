require_relative "../../helper"

# A call whose receiver starts on an earlier line is reported on the line of its
# method name, as ActiveSupport::BacktraceCleaner's tests expect of `end.call`.
class TestCallLine < ZRuby::TestCase
  def test_multiline_receiver
    line = __LINE__ + 3
    lines = -> do
      caller_locations(0, 2).map(&:lineno)
    end.call
    assert_equal line, lines[1]
  end

  def test_leading_dot
    line = __LINE__ + 2
    err = assert_raise(NoMethodError) do
      nil
        .definitely_missing
    end
    assert_equal line + 1, err.backtrace_locations[0].lineno
  end
end
