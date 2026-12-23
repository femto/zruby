# frozen_string_literal: true

require_relative "../../helper"

class TestExceptionFullMessage < ZRuby::TestCase
  def exc message, backtrace, klass = RuntimeError
    klass.new(message).tap { |e| e.set_backtrace(backtrace) }
  end

  def with_cause exception, cause
    backtrace = exception.backtrace
    begin
      raise exception, cause: cause
    rescue exception.class
      exception.set_backtrace(backtrace)
    end
    exception
  end

  def test_top
    e = exc("msg", ["a:1", "b:2", "c:3"])
    assert_equal "a:1: msg (RuntimeError)\n\tfrom b:2\n\tfrom c:3\n", e.full_message(highlight: false)
    assert_equal e.full_message(highlight: false), e.full_message(highlight: false, order: :top)
    assert_equal "a:1: \e[1mmsg (\e[1;4mRuntimeError\e[m\e[1m)\e[m\n\tfrom b:2\n\tfrom c:3\n", e.full_message(highlight: true)
  end

  def test_bottom
    e = exc("msg", ["a:1", "b:2", "c:3"])
    assert_equal "Traceback (most recent call last):\n\t2: from c:3\n\t1: from b:2\na:1: msg (RuntimeError)\n",
      e.full_message(highlight: false, order: :bottom)
    assert e.full_message(highlight: true, order: :bottom).start_with?("\e[1mTraceback\e[m (most recent call last):\n")
  end

  def test_bottom_aligns_the_numbers
    e = exc("msg", (1..12).map { |i| "f:#{i}" })
    lines = e.full_message(highlight: false, order: :bottom).lines
    assert_equal "\t11: from f:12\n", lines[1]
    assert_equal "\t 1: from f:2\n", lines[-2]
  end

  def test_causes
    e = with_cause(exc("a", ["a:1"]), with_cause(exc("b", ["b:1", "b:2"], TypeError), exc("c", ["c:1"], KeyError)))
    assert_equal "a:1: a (RuntimeError)\nb:1: b (TypeError)\n\tfrom b:2\nc:1: c (KeyError)\n", e.full_message(highlight: false)
    assert_equal "Traceback (most recent call last):\nc:1: c (KeyError)\n\t1: from b:2\nb:1: b (TypeError)\na:1: a (RuntimeError)\n",
      e.full_message(highlight: false, order: :bottom)
  end

  def test_ractor_error_has_its_cause
    warned, Warning[:experimental] = Warning[:experimental], false
    ractor = Ractor.new do
      Thread.current.report_on_exception = false
      raise ArgumentError, "inner"
    end
    e = assert_raise(Ractor::RemoteError) { ractor.value }
    assert_match(/thrown by remote Ractor\. \(Ractor::RemoteError\)$.*: inner \(ArgumentError\)$/m, e.full_message(highlight: false))
  ensure
    Warning[:experimental] = warned
  end

  def test_ignores_an_overridden_cause
    e = exc("msg", ["a:1"])
    e.define_singleton_method(:cause) { ArgumentError.new("other") }
    assert_equal "a:1: msg (RuntimeError)\n", e.full_message(highlight: false)
  end

  def test_does_not_highlight_when_stderr_is_replaced
    stderr, $stderr = $stderr, STDERR.dup
    refute Exception.to_tty?
    assert_equal "a:1: msg (RuntimeError)\n", exc("msg", ["a:1"]).full_message
  ensure
    $stderr = stderr
  end

  def test_without_a_backtrace
    message = RuntimeError.new("msg").full_message(highlight: false)
    assert_equal "#{__FILE__}:#{__LINE__ - 1}:in 'full_message': msg (RuntimeError)\n", message
  end

  def test_uses_detailed_message
    e = exc("msg", ["a:1"])
    seen = nil
    e.define_singleton_method(:detailed_message) { |**opts| seen = opts; "detailed" }
    assert_equal "a:1: detailed\n", e.full_message(highlight: false, extra: 1)
    assert_equal({highlight: false, extra: 1}, seen)

    e.define_singleton_method(:detailed_message) { |**| nil }
    assert_equal "a:1: RuntimeError\n", e.full_message(highlight: false)
    assert_equal "a:1: \e[1;4mRuntimeError\e[m\n", e.full_message(highlight: true)
  end

  def test_bad_arguments
    e = exc("msg", ["a:1"])
    assert_equal "expected true or false as highlight: 0", assert_raise(ArgumentError) { e.full_message(highlight: 0) }.message
    assert_equal "expected :top or :bottom as order: :up", assert_raise(ArgumentError) { e.full_message(order: :up) }.message
  end
end
