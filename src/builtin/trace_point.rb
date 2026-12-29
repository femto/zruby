# frozen_string_literal: true

# Runs a block when something happens in the program. The interpreter finds the events
# and calls `fire` for them: see `src/trace.zig`.
class TracePoint
  # As in `trace.Event`.
  EVENTS = {
    line: 1 << 0, class: 1 << 1, end: 1 << 2, call: 1 << 3, return: 1 << 4, c_call: 1 << 5, c_return: 1 << 6,
    raise: 1 << 7, b_call: 1 << 8, b_return: 1 << 9, thread_begin: 1 << 10, thread_end: 1 << 11,
    script_compiled: 1 << 12,
    a_call: 1 << 3 | 1 << 5 | 1 << 8, a_return: 1 << 4 | 1 << 6 | 1 << 9
  }.freeze
  # The names of single events, by bit.
  NAMES = EVENTS.first(13).to_h { |name, bit| [bit, name] }.freeze
  UNSUPPORTED = %i[rescue fiber_switch].freeze

  # What a trace block can ask about the event it runs for.
  class Event
    # @rbs!
    #   def point: () -> TracePoint?
    #   def point=: (TracePoint?) -> TracePoint?
    #   def event: () -> Symbol
    #   def path: () -> String?
    #   def lineno: () -> Integer
    #   def receiver: () -> untyped
    #   def method_id: () -> Symbol?
    #   def callee_id: () -> Symbol?
    #   def defined_class: () -> Module?
    #   def value: () -> untyped
    attr_accessor :point
    attr_reader :event, :path, :lineno, :receiver, :method_id, :callee_id, :defined_class, :value

    #: (Symbol, String?, Integer, untyped, Symbol?, Symbol?, Module?, untyped) -> void
    def initialize event, path, lineno, receiver, method_id, callee_id, defined_class, value
      @point = nil
      @event = event
      @path = path
      @lineno = lineno
      @receiver = receiver
      @method_id = method_id
      @callee_id = callee_id
      @defined_class = defined_class
      @value = value
    end
  end
  private_constant :EVENTS, :NAMES, :UNSUPPORTED, :Event

  #: (*untyped) { (TracePoint) -> untyped } -> TracePoint
  def self.trace(*events, &block)
    point = new(*events, &block)
    point.enable
    point
  end

  #: () { () -> untyped } -> untyped
  def self.allow_reentry
    raise ArgumentError, "no block given" unless block_given?
    raise "No need to allow reentrance." unless Primitive.rb_trace_set_busy(false)
    begin
      yield
    ensure
      Primitive.rb_trace_set_busy(true)
    end
  end

  # Every point that wants an event, those for the whole program first.
  #: (Integer, Symbol?, Integer, untyped, Symbol?, Symbol?, Module?, untyped) -> void
  def self.fire bit, path, lineno, receiver, method_id, callee_id, defined_class, value
    data = Event.new(NAMES[bit], path&.name, lineno, receiver, method_id, callee_id, defined_class, value)
    Primitive.rb_trace_set_event(data)
    points = Primitive.rb_trace_points
    code = Primitive.rb_trace_code
    points.each { |point| Primitive.send(point, :call_for, bit, data, nil) }
    points.each { |point| Primitive.send(point, :call_for, bit, data, code) } if code
  end
  private_class_method :fire

  #: (*untyped) { (TracePoint) -> untyped } -> void
  def initialize(*events, &block)
    @events = events.empty? ? (1 << 13) - 1 : 0
    events.each { |event| @events |= event_bits(event) }
    raise ArgumentError, "must be called with a block" unless block
    @block = block
    @enabled = false
    @codes = nil
    @line = nil
    @thread = nil
  end

  #: () -> bool
  def enabled? = @enabled

  #: (?target: untyped, ?target_line: untyped, ?target_thread: untyped) ?{ () -> untyped } -> untyped
  def enable target: nil, target_line: nil, target_thread: (any_thread = true; nil)
    # A block is taken to be about what it runs itself.
    target_thread = Thread.current if any_thread && block_given? && target.nil? && target_line.nil?

    was_enabled = @enabled
    if target.nil?
      raise ArgumentError, "only target_line is specified" unless target_line.nil?
      raise ArgumentError, "can't nest-enable a targeting TracePoint" if @enabled && @codes
      codes = nil
    else
      raise ArgumentError, "can't nest-enable a targeting TracePoint" if @enabled
      codes, target_line = find_target(target, target_line)
    end

    old_thread = @thread
    @codes = codes
    @line = target_line
    @thread = target_thread
    listen true
    return was_enabled unless block_given?

    begin
      yield
    ensure
      @thread = old_thread
      listen was_enabled
    end
  end

  #: () ?{ () -> untyped } -> untyped
  def disable
    was_enabled = @enabled
    unless block_given?
      listen false
      return was_enabled
    end
    raise ArgumentError, "can't disable a targeting TracePoint in a block" if @enabled && @codes

    listen false
    begin
      yield
    ensure
      listen was_enabled
    end
  end

  #: () -> Symbol
  def event = current.event

  #: () -> String?
  def path = current.path

  #: () -> Integer
  def lineno = current.lineno

  #: () -> untyped
  def self = current.receiver

  #: () -> Symbol?
  def method_id = current.method_id

  #: () -> Symbol?
  def callee_id = current.callee_id

  #: () -> Module?
  def defined_class = current.defined_class

  # CRuby has none for a method written in C either.
  #: () -> Binding?
  def binding
    event = current.event
    event == :c_call || event == :c_return ? nil : Primitive.rb_trace_binding
  end

  #: () -> Array[untyped]
  def parameters
    current_for(:call, :return, :c_call, :c_return, :b_call, :b_return)
    Primitive.rb_trace_parameters
  end

  #: () -> untyped
  def return_value = current_for(:return, :c_return, :b_return).value

  #: () -> untyped
  def raised_exception = current_for(:raise).value

  #: () -> String
  def eval_script = current_for(:script_compiled).value

  #: () -> String
  def inspect
    data = Primitive.rb_trace_event
    return "#<TracePoint:#{@enabled ? "enabled" : "disabled"}>" unless data && data.point.equal?(self)

    case data.event
    when :call, :c_call, :return, :c_return
      "#<TracePoint:#{data.event} '#{data.method_id}' #{data.path}:#{data.lineno}>"
    when :thread_begin, :thread_end
      "#<TracePoint:#{data.event} #{Thread.current.inspect}>"
    else
      "#<TracePoint:#{data.event} #{data.path}:#{data.lineno}>"
    end
  end

  private

  #: (untyped) -> Integer
  def event_bits event
    name = event.is_a?(Symbol) || !event.respond_to?(:to_sym) ? event : event.to_sym
    raise TypeError, "wrong argument type #{event.class} (expected symbol)" unless name.is_a?(Symbol)
    raise ArgumentError, "ZRuby doesn't support the #{name} event" if UNSUPPORTED.include?(name)
    EVENTS[name] or raise ArgumentError, "unknown event: #{name}"
  end

  # The code `target` runs, and the line in it.
  #: (untyped, untyped) -> [Array[untyped], Integer?]
  def find_target target, line
    codes = case target
    when Method, UnboundMethod, Proc then Primitive.rb_trace_target(target)
    end
    raise ArgumentError, "specified target is not supported" unless codes

    unless line.nil?
      raise ArgumentError, "target_line is specified, but line event is not specified" if @events & EVENTS[:line] == 0
      line = line.respond_to?(:to_int) ? line.to_int : Primitive.coerce_to(line, :int)
      raise ArgumentError, "can not enable any hooks" unless Primitive.rb_trace_line_p(codes, line)
    end
    raise ArgumentError, "can not enable any hooks" if @events & Primitive.rb_trace_events(target, codes) == 0
    [codes, line]
  end

  #: (bool) -> void
  def listen on
    @enabled = on
    @codes = @line = nil unless on
    points = Primitive.rb_trace_points.to_a.reject { |point| point.equal?(self) }
    points.unshift(self) if on
    events = 0
    points.each { |point| events |= Primitive.rb_getiv(point, :@events) }
    Primitive.rb_trace_set(points, events)
    # The interpreter only changes to the loop that looks for events when it goes back
    # to an earlier instruction.
    turn = 0
    turn += 1 while turn < 2
  end

  # Runs the block if this point wants `bit`. `code` is nil in the pass for points with
  # no target, and otherwise is where the event happened.
  #: (Integer, Event, untyped) -> void
  def call_for bit, data, code
    return if @events & bit == 0 || @codes.nil? != code.nil?
    return if @thread && !@thread.equal?(Thread.current)
    if code
      return unless @codes.any? { |target| target.equal?(code) }
      return if @line && (bit != 1 || data.lineno != @line)
    end
    data.point = self
    @block.call(self)
  end

  #: () -> Event
  def current
    data = Primitive.rb_trace_event
    raise "access from outside" unless data && data.point.equal?(self)
    data
  end

  #: (*Symbol) -> Event
  def current_for *events
    data = current
    raise "not supported by this event" unless events.include?(data.event)
    data
  end
end
