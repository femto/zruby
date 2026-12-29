require_relative "../../helper"

# What a TracePoint can't do because the program was optimized. See the README.
class TestTracePointLimits < ZRuby::TestCase
  def in_registers(x)
    y = x + 1
    y * 2
  end

  def in_a_block(x) = [1].map { |n| n + x }

  def bindings(&block)
    seen = []
    TracePoint.new(:return) { |t| seen << t.binding }.enable(&block)
    seen
  end

  def test_local_variables_that_are_only_in_registers
    b, = bindings { in_registers(1) }
    assert_equal %i[x y], b.local_variables
    assert_same self, b.receiver
    assert_raise(NotImplementedError) { b.local_variable_get(:y) }
    assert_raise(NotImplementedError) { b.local_variable_set(:y, 1) }
    assert_raise(NotImplementedError) { b.eval("y") }
    assert_raise(NameError) { b.local_variable_get(:z) }
  end

  def test_a_local_variable_that_a_block_uses
    b, = bindings { in_a_block(5) }
    assert_equal 5, b.local_variable_get(:x)
  end

  def test_events_that_are_not_supported
    %i[rescue fiber_switch].each do |event|
      error = assert_raise(ArgumentError) { TracePoint.new(event) { } }
      assert_equal "ZRuby doesn't support the #{event} event", error.message
    end
  end

  def test_a_line_that_repeats_is_reported_each_time
    i = 0
    seen = []
    TracePoint.new(:line) { |t| seen << t.lineno - __LINE__ }.enable do
      i += 1 while i < 3
      i = 0
    end
    assert_equal [1, 1, 1, 1, 2], seen.first(5)
  end

  def test_another_ractor_traces_nothing
    seen = []
    TracePoint.new(:line) { |t| seen << t.lineno }.enable(target_thread: nil) do
      Array.new(2) { Ractor.new { [1].each { |x| x.to_s } } }.each(&:join)
      GC.start
    end
    assert seen.size > 0
    assert_equal 3, Ractor.new { n = 0; TracePoint.new(:c_call) { n += 1 }.enable { 1.to_s; 2.to_s; 3.to_s }; n }.value
  end
end
