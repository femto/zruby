require_relative "../../helper"

class TestTracePointEvents < ZRuby::TestCase
  # Every event of the kinds given that happens in this file while the block runs, as
  # its name, how many lines after the call to this method it is, and `method_id`.
  def trace(*kinds, &block)
    start = caller_locations(1, 1)[0].lineno
    seen = []
    point = TracePoint.new(*kinds) { |t| seen << [t.event, t.lineno - start, t.method_id] if t.path == __FILE__ }
    point.enable(&block)
    seen
  end

  def test_a_method_and_its_lines
    seen = trace(:call, :return, :line) do
      def self.traced(a)
        b = a + 1
        b.to_s
      end
      traced(1)
    end
    assert_equal [[:line, 1, :test_a_method_and_its_lines], [:line, 5, :test_a_method_and_its_lines],
                  [:call, 1, :traced], [:line, 2, :traced], [:line, 3, :traced], [:return, 4, :traced]], seen
  end

  def test_an_eval_that_starts_on_a_negative_line
    lines = []
    point = TracePoint.new(:line, :raise) { |t| lines << [t.event, t.lineno] if t.path == "negative" }
    point.enable { eval("a = 1\nb = a + 1\nraise 'a' rescue 0\n", binding, "negative", -4) }
    assert_equal [[:line, -4], [:line, -3], [:line, -2], [:raise, -2]], lines
  end

  def test_a_method_and_a_path_named_at_run_time
    name = ["traced", "at", "run", "time"].join("_").to_sym
    path = ["traced", "path"].join("_")
    object = eval("Class.new { define_method(name) { 1 } }.new", binding, path, 1)
    seen = []
    point = TracePoint.new(:call, :return) { |t| seen << [t.event, t.method_id, t.callee_id, t.path] if t.path == path }
    point.enable { object.public_send(name) }
    assert_equal [[:call, name, name, path], [:return, name, name, path]], seen
  end

  def test_a_class_body_has_no_method
    seen = []
    point = TracePoint.new(:class, :end) { |t| seen << [t.event, t.method_id, t.callee_id] if t.path == __FILE__ }
    point.enable { Class.new { class << self; end } }
    assert_equal [[:class, nil, nil], [:end, nil, nil]], seen
  end

  def empty; end
  def constant = 5
  def argument(x) = x

  def test_methods_that_need_no_frame_are_reported_too
    seen = trace(:call, :return) { [empty, constant, argument(1)] }
    assert_equal %i[empty empty constant constant argument argument], seen.map(&:last)
    assert_equal %i[call return] * 3, seen.map(&:first)
  end

  def test_blocks
    seen = trace(:b_call, :b_return) { [1, 2].map { |x| x } }
    assert_equal %i[b_call b_call b_return b_call b_return b_return], seen.map(&:first)
  end

  def test_builtins_are_c_calls
    seen = trace(:c_call, :c_return) { "abc".upcase.length }
    assert_equal [%i[c_call upcase], %i[c_return upcase], %i[c_call length], %i[c_return length]], seen.map { |event, _, name| [event, name] }
  end

  def test_a_class_body
    seen = trace(:class, :end) do
      class << Object.new
        def one = 1
      end
    end
    assert_equal [[:class, 1], [:end, 3]], seen.map { |event, line,| [event, line] }
  end

  def test_a_line_that_repeats
    i = 0
    seen = trace(:line) do
      i += 1 while i < 3
      i = 0
    end
    assert_equal [1, 2], seen.map { |_, line,| line }.uniq
  end

  def leaves_early = [1, 2].each { |x| return x }

  def test_break_and_return_from_a_block
    assert_equal [%i[call leaves_early], %i[c_call each], %i[b_call leaves_early], %i[b_return leaves_early],
                  %i[c_return each], %i[return leaves_early]],
      trace(:call, :return, :c_call, :c_return, :b_call, :b_return) { leaves_early }[1..-2].map { |e, _, m| [e, m] }

    assert_equal %i[b_call b_return], trace(:b_call, :b_return) { [1].each { |x| break x } }[1..-2].map(&:first)
  end

  def cleans_up
    raise ArgumentError, "no"
  ensure
    empty
  end

  def test_an_exception
    seen = []
    point = TracePoint.new(:raise, :return) { |t| seen << [t.event, t.event == :raise ? t.raised_exception.message : t.method_id] }
    point.enable { assert_raise(ArgumentError) { cleans_up } }
    # Going on after the `ensure` isn't another raise.
    assert_equal [[:raise, "no"], %i[return empty], %i[return cleans_up]], seen.first(3)
    assert_equal 1, seen.count { |event,| event == :raise }
  end

  def test_return_values
    seen = []
    TracePoint.new(:return, :c_return) { |t| seen << t.return_value }.enable { [argument("x"), "abc".upcase] }
    assert_equal %w[x ABC], seen
  end

  def yields = yield
  def returns_from_a_block = yields { return 1 }
  def breaks = yields { break 2 }
  def throws = catch(:done) { throw :done, 3 }
  define_method(:defined_by_a_block) { yields { return 4 } }

  def values_returned
    seen = []
    TracePoint.new(:return, :b_return) { |t| seen << [t.event, t.return_value] }.enable(target_thread: Thread.current) { yield }
    seen[0..-2]
  end

  # A `return` gives its value to what it returns from, and a `break` to its block.
  def test_return_values_of_what_is_left_early
    assert_equal [[:b_return, nil], [:return, nil], [:return, 1]], values_returned { returns_from_a_block }[0..2]
    assert_equal [[:b_return, 2], [:return, nil], [:return, 2]], values_returned { breaks }[0..2]
    assert_equal [[:b_return, nil], [:return, 3]], values_returned { throws }[0..1]
    assert_equal [[:b_return, nil], [:return, nil], [:b_return, 4], [:return, 4]], values_returned { defined_by_a_block }[0..3]
  end

  def test_return_values_of_a_lambda
    [-> { return 1 }, -> { break 1 }, -> { next 1 }, -> { begin; return 1; ensure; empty; end }].each do |code|
      assert_equal [:b_return, 1], values_returned { code.call }.find { |event,| event == :b_return }
    end
    nested = -> { yields { return 1 } }
    assert_equal [[:b_return, nil], [:return, nil], [:b_return, 1]], values_returned { nested.call }[0..2]
  end

  def test_what_an_event_knows
    seen = nil
    TracePoint.new(:c_call) { |t| seen = [t.self, t.defined_class, t.method_id, t.callee_id] }.enable { [1].push(2) }
    assert_equal [[1, 2], Array, :push, :push], seen

    TracePoint.new(:call) { |t| seen = [t.self, t.defined_class, t.parameters] }.enable { argument(1) }
    assert_equal [self, self.class, [[:req, :x]]], seen
  end

  # `Array#push` has a body of its own for one argument.
  def test_an_overloaded_builtin
    seen = []
    TracePoint.new(:c_call, :c_return) { |t| seen << [t.method_id, t.callee_id, t.parameters.map(&:first)] }.enable do
      [1].append(2)
      [1].push(2)
    end
    assert_equal [[:push, :append, [:rest]]] * 2 + [[:push, :push, [:rest]]] * 2, seen
  end

  def test_only_the_threads_asked_for
    seen = []
    point = TracePoint.new(:thread_begin, :call, :thread_end) { |t| seen << t.event }
    point.enable { Thread.new { empty }.join }
    assert_equal [], seen
    point.enable(target_thread: nil) { Thread.new { empty }.join }
    assert_equal %i[thread_begin call thread_end], seen
  end

  def test_an_exception_in_the_trace_block
    point = TracePoint.new(:call) { raise "from the block" }
    error = assert_raise(RuntimeError) { point.enable { empty } }
    assert_equal "from the block", error.message
    assert_equal false, point.enabled?
    assert_nil empty
  end

  def test_the_trace_block_leaves_no_mark
    point = TracePoint.new(:line, :call, :c_call) { begin; raise "x"; rescue; [1].map { |x| x.to_s }; end }
    begin
      raise "outer"
    rescue
      point.enable { assert_equal ["outer", 3, "a1"], [$!.message, [1, 2].sum, "a#{argument(1)}"] }
    end
  end

  def test_turning_it_on_and_off_inside_a_call
    seen = []
    point = TracePoint.new(:call, :return) { |t| seen << [t.event, t.method_id] if t.path == __FILE__ }
    turn_on = -> { point.enable }
    turn_on.call
    empty
    point.disable
    empty
    assert_equal [%i[call empty], %i[return empty]], seen
  end

  def test_turning_it_on_in_the_middle_of_a_line
    seen = []
    2.times do
      point = TracePoint.new(:line) { |t| seen << t.lineno if t.path == __FILE__ }
      point.enable; empty
      point.disable
    end
    assert_equal [__LINE__ - 2] * 2, seen
  end

  def test_several
    seen = []
    one = TracePoint.new(:call) { |t| seen << 1 if t.path == __FILE__ }
    two = TracePoint.new(:call) { |t| seen << 2 if t.path == __FILE__ }
    one.enable { two.enable { empty }; empty }
    assert_equal [2, 1, 1], seen
  end

  def test_the_objects_in_flight_survive_a_collection
    point = TracePoint.new(:line, :call, :return, :c_call, :c_return, :b_call, :b_return) { "x" * 100; GC.start }
    out = nil
    point.enable { out = %w[a b].map { |s| argument(s + "1").upcase + { k: s }[:k] } }
    assert_equal %w[A1a B1b], out
  end

  def with_binding(x)
    y = x + 1
    binding
    y
  end

  def test_binding
    seen = nil
    TracePoint.new(:return) { |t| seen = [t.binding.local_variables, t.binding.local_variable_get(:y), t.binding.eval("x")] }
      .enable { with_binding(1) }
    assert_equal [%i[x y], 2, 1], seen
  end

  # A class can have a `raise` of its own.
  class Raiser
    def raise(*) = :mine

    def go
      Kernel.raise ArgumentError, "lost?"
    rescue TypeError
      :wrong
    ensure
      1
    end
  end

  def test_an_ensure_does_not_call_the_raise_of_the_class
    assert_raise(ArgumentError) { Raiser.new.go }
  end

  define_method(:defined_with_a_block) { |x| x }

  def defines_more
    class << self
      def defined_inside
        nil.to_a
      end
    end
  end

  def targeted(target, *events, &block)
    seen = []
    TracePoint.new(*events) { |t| seen << [t.event, t.method_id] }.enable(target: target, &block)
    seen
  end

  def test_the_events_a_target_can_have
    target = method(:defined_with_a_block)
    assert_equal [[:call, :defined_with_a_block]], targeted(target, :call) { defined_with_a_block(1) }
    assert_equal %i[call b_call b_return return],
      targeted(target, :call, :return, :b_call, :b_return) { defined_with_a_block(1) }.map(&:first)
    assert_raise(ArgumentError) { targeted(target, :class) { } }
    assert_raise(ArgumentError) { targeted(method(:empty), :class, :end) { } }
    assert_raise(ArgumentError) { targeted(proc { }, :call) { } }
  end

  def test_a_target_includes_the_code_in_it
    seen = targeted(method(:defines_more), :class, :end, :call) do
      defines_more
      defined_inside
    end
    assert_equal [[:call, :defines_more], [:class, nil], [:end, nil], [:call, :defined_inside]], seen
  end

  def test_the_parameters_of_a_builtin
    seen = []
    TracePoint.new(:c_call, :c_return) { |t| seen << t.parameters if t.method_id == :sub }.enable { "a".sub("a", "b") }
    assert_equal ["".method(:sub).parameters] * 2, seen
  end

  def captured
    x = 1
    block = -> { x }
    x.to_s
    [x, block.call]
  end

  def test_setting_a_local_variable_that_a_block_uses
    line = method(:captured).source_location[1] + 3
    result = TracePoint.new(:line) { |t| t.binding.local_variable_set(:x, 5) if t.lineno == line }
      .enable(target: method(:captured)) { captured }
    assert_equal [5, 5], result
  end

  def test_an_exception_rescued_in_the_block_is_not_an_event
    seen = []
    point = TracePoint.new(:call, :raise) do |t|
      seen << (t.event == :raise ? t.raised_exception.class : t.event)
      begin
        raise "internal"
      rescue
      end
    end
    point.enable do
      captured
      begin
        [].fetch(9)
      rescue IndexError
      end
    end
    assert_equal [:call, IndexError], seen
  end

  def test_an_exception_in_the_block_for_raise_replaces_the_other
    point = TracePoint.new(:raise) { |t| raise TypeError, "replaced" if t.raised_exception.message == "first" }
    [-> { raise ArgumentError, "first" }, -> { [1].each { raise ArgumentError, "first" } }].each do |code|
      result = point.enable do
        code.call
      rescue ArgumentError
        :first
      rescue TypeError => e
        e.message
      end
      assert_equal "replaced", result
    end
  end
end
