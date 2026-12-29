# frozen_string_literal: true

class Enumerator
  include Enumerable

  class Yielder
    # @frozen
    #: () { (*untyped) -> untyped } -> void
    def initialize &block
      @block = block
    end

    # @frozen
    #: (*untyped) -> untyped
    def yield *args
      @block.call(*args)
    end

    #: (untyped) -> self
    def << value
      @block.call(value)
      self
    end

    # @frozen
    #: () -> Proc
    def to_proc
      y = self
      proc { |*args| y.yield(*args) }
    end
  end

  class Generator
    include Enumerable

    # @frozen
    #: () { (Yielder, *untyped) -> untyped } -> void
    def initialize &block
      ::Kernel.raise ArgumentError, "no block given" if block.nil?
      @block = block
    end

    # @frozen
    #: (*untyped) { (*untyped) -> untyped } -> untyped
    def each *args, &block
      @block.call(Yielder.new(&block), *args)
    end
  end

  # @frozen
  #: (*untyped, ?size: untyped) { (untyped) -> untyped } -> Enumerator
  def self.produce *args, size: Float::INFINITY, &block
    ::Kernel.raise ArgumentError, "no block given" if block.nil?
    ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    has_init = args.size.equal?(1)
    init = args[0]
    Enumerator.new(size) do |y|
      begin
        if has_init
          val = init
          while true
            y.yield val
            val = block.call(val)
          end
        else
          val = nil
          while true
            val = block.call(val)
            y.yield val
          end
        end
      rescue StopIteration => e
        e.result
      end
    end
  end

  # @frozen
  #: (*untyped, **untyped) ?{ (Array) -> untyped } -> Enumerator::Product?
  def self.product *enums, **kwargs, &block
    prod = Product.new(*enums, **kwargs)
    if block.nil?
      prod
    else
      prod.each(&block)
      nil
    end
  end

  # @frozen
  #: (?untyped) { (Yielder) -> untyped } -> void
  def initialize size = nil, &block
    ::Kernel.raise ArgumentError, "no block given" if block.nil?
    setup Generator.new(&block), :each, [], {}, coerce_enum_size(size)
  end

  # @frozen
  #: (*untyped) ?{ (*untyped) -> untyped } -> untyped
  def each *args, &block
    ::Kernel.raise ArgumentError, "uninitialized enumerator" if @meth.nil?
    return self if args.empty? && block.nil?
    unless args.empty?
      e = clone_with_args(args)
      return block.nil? ? e : e.each(&block)
    end
    @receiver.__send__(@meth, *@args, **@kwargs, &block)
  end

  # @frozen
  #: () -> (Integer | Float)?
  def size
    ::Kernel.raise ArgumentError, "uninitialized enumerator" if @meth.nil?
    s = @size
    s.respond_to?(:call) ? s.call(*@args) : s
  end

  # @frozen
  #: (*untyped) ?{ (untyped, Integer) -> untyped } -> untyped
  def with_index *args
    ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    return self.__send__(:to_enum, :with_index, *args) { self.__send__(:size) } unless block_given?
    offset = args.empty? ? 0 : args[0]
    i = offset.nil? ? 0 : coerce_offset(offset)
    self.__send__(:each) do |item, argc|
      Primitive.pack_args
      r = yield(item, i)
      i += 1
      r
    end
  end

  # @frozen
  #: () ?{ (untyped, Integer) -> untyped } -> untyped
  def each_with_index &block
    return self.__send__(:to_enum, :each_with_index) { self.__send__(:size) } if block.nil?
    self.__send__(:with_index, 0, &block)
  end

  # @frozen
  #: (untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def each_with_object memo
    return self.__send__(:to_enum, :each_with_object, memo) { self.__send__(:size) } unless block_given?
    self.__send__(:each) { |item, argc| Primitive.pack_args; yield(item, memo) }
    memo
  end
  alias with_object each_with_object

  # @frozen
  #: (untyped) -> Enumerator::Chain
  def + other
    Chain.new(self, other)
  end

  # @frozen
  #: (untyped) -> nil
  def feed value
    ::Kernel.raise ArgumentError, "uninitialized enumerator" if @meth.nil?
    ::Kernel.raise TypeError, "feed value already set" if @feed_set
    @feed = value
    @feed_set = true
    nil
  end

  # @frozen
  #: () -> untyped
  def next
    vals = self.__send__(:next_values)
    vals.size <= 1 ? vals[0] : vals
  end

  # Runs `each` on a fiber of its own, one element per call.
  # @frozen
  #: () -> Array
  def next_values
    ::Kernel.raise ArgumentError, "uninitialized enumerator" if @meth.nil?
    if (vals = @lookahead)
      @lookahead = nil
      return vals
    end
    ::Kernel.raise @stop unless @stop.nil?
    if @fiber.nil?
      @fiber = Fiber.new do
        self.__send__(:each) do |item, argc|
          Primitive.pack_args
          Fiber.yield(argc.equal?(1) ? [item] : argc.equal?(0) ? [] : item)
        end
      end
      has_fed = false
    else
      has_fed = true
      fed = nil
      if @feed_set
        fed = @feed
        @feed = nil
        @feed_set = false
      end
    end
    begin
      vals = has_fed ? @fiber.resume(fed) : @fiber.resume
    rescue Exception
      @fiber = nil
      raise
    end
    return vals if @fiber.alive?
    @fiber = nil
    @feed = nil
    @feed_set = false
    @stop = StopIteration.new("iteration reached an end")
    Primitive.send(@stop, :result=, vals)
    ::Kernel.raise @stop
  end

  # @frozen
  #: () -> untyped
  def peek
    vals = self.__send__(:peek_values)
    vals.size <= 1 ? vals[0] : vals
  end

  # @frozen
  #: () -> Array
  def peek_values
    (@lookahead ||= self.__send__(:next_values)).dup
  end

  # @frozen
  #: () -> self
  def rewind
    ::Kernel.raise ArgumentError, "uninitialized enumerator" if @meth.nil?
    @receiver.rewind if @receiver.respond_to?(:rewind)
    @fiber = nil
    @lookahead = nil
    @stop = nil
    @feed = nil
    @feed_set = false
    self
  end

  # @frozen
  #: () -> String
  def inspect
    return "#<#{self.class}: uninitialized>" if @meth.nil?
    return "#<#{self.class}: ...>" unless Primitive.rb_recursion_push(:inspect, self, nil)
    begin
      "#<#{self.class}: #{@receiver.inspect}:#{@meth}#{format_inspect_args}>"
    ensure
      Primitive.rb_recursion_pop(:inspect, self, nil)
    end
  end

  class ArithmeticSequence < Enumerator
    class << self
      undef_method :new

      # @frozen
      #: () -> bot
      def allocate
        ::Kernel.raise TypeError, "allocator undefined for #{self}"
      end

      private

      # @frozen
      #: (untyped, untyped, untyped, ?boolish, ?untyped, ?Symbol, ?Array[untyped]?, ?Hash[Symbol, untyped]?) -> Enumerator::ArithmeticSequence
      def create beg, fin, step, exclude_end = false, receiver = nil, meth = :step, args = nil, kwargs = nil
        seq = Primitive.rb_class_alloc(self)
        Primitive.send seq, :setup_sequence, beg, fin, step, exclude_end, receiver, meth, args, kwargs
      end

      # CRuby's ruby_float_step_size: how many of b, b + s, b + 2s, ... reach e,
      # allowing for the rounding error in (e - b) / s.
      # @frozen
      #: (Float, Float, Float, bool) -> (Integer | Float)
      def float_step_size b, e, s, excl
        return Float::INFINITY if s == 0
        return (s > 0 ? b <= e : b >= e) ? 1 : 0 if s.infinite?
        n = (e - b) / s
        return Float::INFINITY if n == Float::INFINITY
        return n if n.nan?
        err = (b.abs + e.abs + (e - b).abs) / s.abs * Float::EPSILON
        err = 0.5 if err > 0.5
        if excl
          return 0 if n <= 0
          n = n < 1 ? 0 : (n - err).floor
          d = (n + 1) * s + b
          if b < e
            n += 1 if d < e
          elsif b > e
            n += 1 if d > e
          end
        else
          return 0 if n < 0
          n = (n + err).floor
        end
        n + 1
      end

      # CRuby's ruby_float_step: each element computed as b + i * s, so rounding
      # error never accumulates, and clamped to e.
      # @frozen
      #: (Float, Float, Float, bool) { (Float) -> untyped } -> void
      def float_each b, e, s, excl
        return if b.nan? || e.nan? || s.nan?
        n = float_step_size(b, e, s, excl)
        if s.infinite?
          yield b if n > 0
          return
        end
        i = 0
        while i < n
          d = i * s + b
          d = e if s >= 0 ? e < d : d < e
          yield d
          i += 1
        end
      end
    end

    # @frozen
    #: () -> untyped
    def begin
      @begin
    end

    # @frozen
    #: () -> untyped
    def end
      @end
    end

    # @frozen
    #: () -> untyped
    def step
      @step
    end

    # @frozen
    #: () -> bool
    def exclude_end?
      @exclude_end
    end

    # @frozen
    #: (untyped) -> bool
    def == other
      return false unless other.is_a?(ArithmeticSequence)
      @begin == other.begin &&
        @end == other.end &&
        @step == other.step &&
        @exclude_end == other.exclude_end?
    end
    alias === ==
    alias eql? ==

    # @frozen
    #: () -> Integer
    def hash
      excl = @exclude_end ? 1 : 0
      h = Primitive.rb_hash_start(excl)
      h = Primitive.rb_hash_uint(h, @begin.hash)
      h = Primitive.rb_hash_uint(h, @end.hash)
      h = Primitive.rb_hash_uint(h, @step.hash)
      Primitive.rb_hash_uint(h, excl << 24)
    end

    # @frozen
    #: (*untyped) -> untyped
    def first *args
      ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
      if args.empty?
        b = @begin
        return nil if b.nil?
        e = @end
        unless e.nil?
          s = @step
          ::Kernel.raise ArgumentError, "comparison of Float with 0 failed" if s.is_a?(Float) && s.nan?
          if s > 0
            return nil if @exclude_end ? b >= e : b > e
          else
            return nil if @exclude_end ? b <= e : b < e
          end
        end
        return b
      end
      n = coerce_offset(args[0])
      ::Kernel.raise ArgumentError, "negative array size" if n < 0
      super(n)
    end

    # @frozen
    #: (*untyped) -> untyped
    def last *args
      ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
      s = self.__send__(:size)
      if @end.nil? || s == Float::INFINITY
        ::Kernel.raise RangeError, "cannot get the last element of endless arithmetic sequence"
      end
      if args.empty?
        return nil if s == 0
        return element_at(s - 1)
      end
      n = coerce_offset(args[0])
      ::Kernel.raise ArgumentError, "negative array size" if n < 0
      return [] if n == 0 || s == 0
      count = n < s ? n : s
      start = s - count
      out = []
      i = 0
      while i < count
        out << element_at(start + i)
        i += 1
      end
      out
    end

    # @frozen
    #: () ?{ (untyped) -> untyped } -> untyped
    def each &block
      return self if block.nil?
      b = @begin
      e = @end
      s = @step
      ::Kernel.raise ArgumentError, "step can't be 0" if s == 0
      ::Kernel.raise TypeError, "nil can't be coerced into Integer" if b.nil?
      if b.is_a?(Float) || e.is_a?(Float) || s.is_a?(Float)
        sf = coerce_float(s)
        ef = e.nil? ? (sf < 0 ? -Float::INFINITY : Float::INFINITY) : coerce_float(e)
        Primitive.send(ArithmeticSequence, :float_each, coerce_float(b), ef, sf, @exclude_end, &block)
        return self
      end
      i = b
      if s > 0
        while e.nil? || (@exclude_end ? i < e : i <= e)
          yield i
          i += s
        end
      else
        while e.nil? || (@exclude_end ? i > e : i >= e)
          yield i
          i += s
        end
      end
      self
    end

    # @frozen
    #: () -> String
    def inspect
      unless @receiver.nil?
        parts = []
        @args.each { |a| parts << a.inspect } unless @args.nil?
        unless @kwargs.nil? || @kwargs.empty?
          parts << "to: #{@kwargs[:to].inspect}" if @kwargs.key?(:to)
          parts << "by: #{@kwargs[:by].inspect}" if @kwargs.key?(:by)
        end
        arg_str = parts.empty? ? "" : "(#{parts.join(', ')})"
        if @receiver.is_a?(Range)
          return "((#{@receiver.inspect}).#{@meth}#{arg_str})"
        end
        return "(#{@receiver.inspect}.#{@meth}#{arg_str})"
      end
      op = @exclude_end ? "..." : ".."
      "((#{@begin.inspect}#{op}#{@end.inspect}).step(#{@step.inspect}))"
    end

    # CRuby's arith_seq_size.
    # @frozen
    #: () -> (Integer | Float)
    def size
      b = @begin
      e = @end
      s = @step
      ::Kernel.raise TypeError, "nil can't be coerced into Integer" if b.nil?
      ::Kernel.raise FloatDomainError, "NaN" if (b.is_a?(Float) && b.nan?) || (s.is_a?(Float) && s.nan?)
      return Float::INFINITY if e.nil?
      if b.is_a?(Float) || e.is_a?(Float) || s.is_a?(Float)
        n = Primitive.send(ArithmeticSequence, :float_step_size, coerce_float(b), coerce_float(e), coerce_float(s), @exclude_end)
        ::Kernel.raise FloatDomainError, "NaN" if n.is_a?(Float) && n.nan?
        return n
      end
      if s > 0
        return 0 if b > e
        n = (e - b).div(s)
      else
        return 0 if b < e
        n = (b - e).div(-s)
      end
      n -= 1 if @exclude_end && b + n * s == e
      n + 1
    end

    private

    # @frozen
    #: (untyped) -> bot
    def initialize_copy orig
      ::Kernel.raise TypeError, "allocator undefined for #{self.class}"
    end

    # @frozen
    #: (untyped, untyped, untyped, ?boolish, ?untyped, ?Symbol, ?Array[untyped]?, ?Hash[Symbol, untyped]?) -> self
    def setup_sequence beg, fin, step, exclude_end = false, receiver = nil, meth = :step, args = nil, kwargs = nil
      @begin = beg
      @end = fin
      @step = step
      @exclude_end = exclude_end ? true : false
      @receiver = receiver
      @meth = meth
      @args = args
      @kwargs = kwargs
      self
    end

    # @frozen
    #: (untyped) -> Float
    def coerce_float val
      return val if val.is_a?(Float)
      res = Primitive.send(val, :to_f)
      return res if res.is_a?(Float)
      ::Kernel.raise TypeError, "can't convert #{val.class} to Float (#{val.class}#to_f gives #{res.class})"
    end

    # @frozen
    #: (Integer) -> untyped
    def element_at idx
      b = @begin
      e = @end
      s = @step
      if b.is_a?(Float) || e.is_a?(Float) || s.is_a?(Float)
        bf = coerce_float(b)
        ef = coerce_float(e)
        sf = coerce_float(s)
        d = idx * sf + bf
        d = ef if sf >= 0 ? ef < d : d < ef
        d
      else
        b + idx * s
      end
    end
  end

  class Chain < Enumerator
    undef_method :feed, :next, :next_values, :peek, :peek_values

    # @frozen
    #: (*untyped) -> self
    def initialize *enums
      Primitive.rb_check_frozen(self)
      @enums = enums.freeze
      @pos_box = [-1]
      self
    end

    # @frozen
    #: (*untyped) ?{ (*untyped) -> untyped } -> untyped
    def each *args, &block
      return self.__send__(:to_enum, :each, *args) { self.__send__(:size) } if block.nil?
      ::Kernel.raise ArgumentError, "uninitialized chain" if @enums.nil?
      pos_box = @pos_box
      i = 0
      while i < @enums.size
        pos_box[0] = i
        @enums[i].each(*args, &block)
        i += 1
      end
      self
    end

    # @frozen
    #: () -> (Integer | Float)?
    def size
      ::Kernel.raise ArgumentError, "uninitialized chain" if @enums.nil?
      total = 0
      i = 0
      while i < @enums.size
        e = @enums[i]
        return nil unless e.respond_to?(:size)
        s = e.size
        return nil if s.nil?
        return s if s.is_a?(Float) && s.infinite?
        return nil unless s.is_a?(Integer)
        total += s
        i += 1
      end
      total
    end

    # @frozen
    #: () -> self
    def rewind
      ::Kernel.raise ArgumentError, "uninitialized chain" if @enums.nil?
      pos_box = @pos_box
      i = pos_box[0]
      while i >= 0
        e = @enums[i]
        e.rewind if e.respond_to?(:rewind)
        i -= 1
        pos_box[0] = i
      end
      self
    end

    # @frozen
    #: () -> String
    def inspect
      return "#<#{self.class}: uninitialized>" if @enums.nil?
      return "#<#{self.class}: ...>" unless Primitive.rb_recursion_push(:inspect, self, nil)
      begin
        "#<#{self.class}: #{@enums.inspect}>"
      ensure
        Primitive.rb_recursion_pop(:inspect, self, nil)
      end
    end

    private

    # @frozen
    #: (untyped) -> self
    def initialize_copy orig
      return self if equal?(orig)
      Primitive.rb_check_frozen(self)
      ::Kernel.raise TypeError, "initialize_copy should take same class object" unless orig.instance_of?(self.class)
      enums = orig.instance_variable_get(:@enums)
      ::Kernel.raise ArgumentError, "uninitialized chain" if enums.nil?
      @enums = enums
      @pos_box = [orig.instance_variable_get(:@pos_box)[0]]
      self
    end
  end

  class Product < Enumerator
    undef_method :feed, :next, :next_values, :peek, :peek_values

    # @frozen
    #: (*untyped, **untyped) -> self
    def initialize *enums, **kwargs
      unless kwargs.empty?
        keys = kwargs.keys.map(&:inspect).join(", ")
        ::Kernel.raise ArgumentError, "unknown keyword#{kwargs.size > 1 ? 's' : ''}: #{keys}"
      end
      Primitive.rb_check_frozen(self)
      @enums = enums.freeze
      self
    end

    # @frozen
    #: () ?{ (Array) -> untyped } -> untyped
    def each &block
      return self.__send__(:to_enum, :each) { self.__send__(:size) } if block.nil?
      ::Kernel.raise ArgumentError, "uninitialized product" if @enums.nil?
      if @enums.empty?
        yield []
      else
        execute_product(0, Array.new(@enums.size), &block)
      end
      self
    end

    # @frozen
    #: () -> (Integer | Float)?
    def size
      ::Kernel.raise ArgumentError, "uninitialized product" if @enums.nil?
      total = 1
      i = 0
      while i < @enums.size
        e = @enums[i]
        s = e.respond_to?(:size) ? e.size : nil
        if s.is_a?(Integer)
          return 0 if s == 0
          total *= s unless total.nil? || (total.is_a?(Float) && total.infinite?)
        elsif !total.nil? && !(total.is_a?(Float) && total.infinite?)
          total = (s.is_a?(Float) && s.infinite?) ? s : nil
        end
        i += 1
      end
      total
    end

    # @frozen
    #: () -> self
    def rewind
      ::Kernel.raise ArgumentError, "uninitialized product" if @enums.nil?
      i = 0
      while i < @enums.size
        e = @enums[i]
        e.rewind if e.respond_to?(:rewind)
        i += 1
      end
      self
    end

    # @frozen
    #: () -> String
    def inspect
      return "#<#{self.class}: uninitialized>" if @enums.nil?
      return "#<#{self.class}: ...>" unless Primitive.rb_recursion_push(:inspect, self, nil)
      begin
        "#<#{self.class}: #{@enums.inspect}>"
      ensure
        Primitive.rb_recursion_pop(:inspect, self, nil)
      end
    end

    private

    # @frozen
    #: (untyped) -> self
    def initialize_copy orig
      return self if equal?(orig)
      Primitive.rb_check_frozen(self)
      ::Kernel.raise TypeError, "initialize_copy should take same class object" unless orig.instance_of?(self.class)
      enums = orig.instance_variable_get(:@enums)
      ::Kernel.raise ArgumentError, "uninitialized product" if enums.nil?
      @enums = enums
      self
    end

    # @frozen
    #: (Integer, Array) { (Array) -> untyped } -> void
    def execute_product idx, acc, &block
      last = idx == @enums.size - 1
      @enums[idx].each_entry do |val|
        acc[idx] = val
        if last
          yield acc.dup
        else
          execute_product(idx + 1, acc, &block)
        end
      end
    end
  end

  class Lazy < Enumerator
    LAZY_USE_SUPER = {
      select: true, find_all: true, filter: true, reject: true,
      grep: true, grep_v: true, map: true, collect: true,
      flat_map: true, collect_concat: true, take: true, take_while: true,
      drop: true, drop_while: true, uniq: true, compact: true,
      filter_map: true, with_index: true, each_with_index: true
    }.freeze
    private_constant :LAZY_USE_SUPER

    class << self
      private

      # @frozen
      #: (untyped) -> Enumerator::Lazy
      def from_enumerable obj
        e = Primitive.rb_class_alloc(self)
        Primitive.send(
          e,
          :setup_lazy_clone,
          obj,
          :each,
          [],
          {},
          obj.respond_to?(:size) ? proc { obj.size } : nil,
          proc { |yielder, *values| yielder.yield(*values) },
          nil,
          true,
          false
        )
      end
    end

    # @frozen
    #: (untyped, ?untyped) { (*untyped) -> untyped } -> self
    def initialize obj, size = nil, &block
      ::Kernel.raise ArgumentError, "tried to call lazy new without a block" if block.nil?
      Primitive.rb_check_frozen(self)
      setup obj, :each, [], {}, size
      @lazy_block = block
      @lazy_runner = nil
      @lazy_is_root = false
      @lazy_use_super = false
      self
    end

    # @frozen
    #: (*untyped) ?{ (*untyped) -> untyped } -> untyped
    def each *args, &block
      ::Kernel.raise ArgumentError, "uninitialized enumerator" if @meth.nil?
      return self if args.empty? && block.nil?
      unless args.empty?
        e = clone_with_args(args)
        return block.nil? ? e : e.each(&block)
      end
      if !@lazy_runner.nil?
        @lazy_runner.call do |item, argc|
          Primitive.pack_args
          block.call(item)
        end
        nil
      elsif !@lazy_block.nil?
        y = Yielder.new(&block)
        blk = @lazy_block
        @receiver.__send__(@meth, *@args, **@kwargs) do |*values|
          blk.call(y, *values)
        end
      elsif @lazy_use_super
        Enumerator.instance_method(@meth).bind(@receiver).call(*@args, **@kwargs, &block)
      else
        @receiver.__send__(@meth, *@args, **@kwargs, &block)
      end
    end

    # @frozen
    #: (?untyped, *untyped, **untyped) ?{ (*untyped) -> (Integer | Float)? } -> Enumerator::Lazy
    def to_enum meth = :each, *args, **kwargs, &size
      if meth.is_a?(Symbol)
        sym = meth
      elsif meth.is_a?(String)
        sym = meth.to_sym
      else
        str = Primitive.rb_check_funcall(meth, :to_str, COERCE_SENTINEL)
        if COERCE_SENTINEL.equal?(str)
          ::Kernel.raise TypeError, "#{meth.inspect} is not a symbol nor a string"
        elsif str.is_a?(String)
          sym = str.to_sym
        else
          ::Kernel.raise TypeError, "can't convert #{meth.class} to String (#{meth.class}#to_str gives #{str.class})"
        end
      end
      use_super = LAZY_USE_SUPER.key?(sym)
      e = Primitive.rb_class_alloc(Enumerator::Lazy)
      Primitive.send(e, :setup_lazy_clone, self, sym, args, kwargs, size, nil, nil, false, use_super)
    end
    alias enum_for to_enum

    # @frozen
    #: () -> self
    def lazy
      self
    end

    # @frozen
    #: () -> Enumerator
    def eager
      s = self
      e = Primitive.rb_class_alloc(Enumerator)
      Primitive.send(e, :setup, self, :each, [], {}, proc { s.size })
    end

    alias force to_a

    # @frozen
    #: () -> String
    def inspect
      return "#<#{self.class}: uninitialized>" if @meth.nil?
      return "#<#{self.class}: ...>" unless Primitive.rb_recursion_push(:inspect, self, nil)
      begin
        s = "#<#{self.class}: #{@receiver.inspect}"
        arg_str = format_inspect_args
        if !@lazy_is_root || !@meth.equal?(:each) || !arg_str.empty?
          s += ":#{@meth}#{arg_str}"
        end
        s + ">"
      ensure
        Primitive.rb_recursion_pop(:inspect, self, nil)
      end
    end

    # @frozen
    #: () { (*untyped) -> untyped } -> Enumerator::Lazy
    def map &block
      ::Kernel.raise ArgumentError, "tried to call lazy map without a block" if block.nil?
      src = self
      make_lazy(:map, [], proc { src.size }) do |&downstream|
        Primitive.send(src, :lazy_each) do |*values|
          downstream.call(values.empty? ? block.call(nil) : block.call(*values))
        end
      end
    end
    alias collect map

    # @frozen
    #: () { (*untyped) -> untyped } -> Enumerator::Lazy
    def flat_map &block
      ::Kernel.raise ArgumentError, "tried to call lazy flat_map without a block" if block.nil?
      src = self
      make_lazy(:flat_map, [], nil) do |&downstream|
        Primitive.send(src, :lazy_each) do |*values|
          res = values.empty? ? block.call(nil) : block.call(*values)
          if Primitive.rb_builtin_is_array(res)
            res.each { |x| downstream.call(x) }
          elsif res.respond_to?(:force) && res.respond_to?(:each)
            res.each do |*x|
              if x.size <= 1
                downstream.call(x[0])
              else
                downstream.call(*x)
              end
            end
          elsif (ary = Array.try_convert(res))
            ary.each { |x| downstream.call(x) }
          else
            downstream.call(res)
          end
        end
      end
    end
    alias collect_concat flat_map

    # @frozen
    #: () { (untyped) -> boolish } -> Enumerator::Lazy
    def select &block
      ::Kernel.raise ArgumentError, "tried to call lazy select without a block" if block.nil?
      src = self
      make_lazy(:select, [], nil) do |&downstream|
        Primitive.send(src, :lazy_each) do |item, argc|
          Primitive.pack_args
          if block.call(item)
            argc <= 1 ? downstream.call(item) : downstream.call(*item)
          end
        end
      end
    end
    alias find_all select
    alias filter select

    # @frozen
    #: () { (untyped) -> boolish } -> Enumerator::Lazy
    def reject &block
      ::Kernel.raise ArgumentError, "tried to call lazy reject without a block" if block.nil?
      src = self
      make_lazy(:reject, [], nil) do |&downstream|
        Primitive.send(src, :lazy_each) do |item, argc|
          Primitive.pack_args
          unless block.call(item)
            argc <= 1 ? downstream.call(item) : downstream.call(*item)
          end
        end
      end
    end

    # @frozen
    #: () { (*untyped) -> untyped } -> Enumerator::Lazy
    def filter_map &block
      ::Kernel.raise ArgumentError, "tried to call lazy filter_map without a block" if block.nil?
      src = self
      make_lazy(:filter_map, [], nil) do |&downstream|
        Primitive.send(src, :lazy_each) do |*values|
          res = values.empty? ? block.call(nil) : block.call(*values)
          downstream.call(res) if res
        end
      end
    end

    # @frozen
    #: (untyped) ?{ (untyped) -> untyped } -> Enumerator::Lazy
    def grep pattern, &block
      src = self
      make_lazy(:grep, [pattern], nil) do |&downstream|
        Primitive.send(src, :lazy_each) do |item, argc|
          Primitive.pack_args
          if pattern === item
            if block.nil?
              argc <= 1 ? downstream.call(item) : downstream.call(*item)
            else
              downstream.call(block.call(item))
            end
          end
        end
      end
    end

    # @frozen
    #: (untyped) ?{ (untyped) -> untyped } -> Enumerator::Lazy
    def grep_v pattern, &block
      src = self
      make_lazy(:grep_v, [pattern], nil) do |&downstream|
        Primitive.send(src, :lazy_each) do |item, argc|
          Primitive.pack_args
          unless pattern === item
            if block.nil?
              argc <= 1 ? downstream.call(item) : downstream.call(*item)
            else
              downstream.call(block.call(item))
            end
          end
        end
      end
    end

    # @frozen
    #: (untyped) -> Enumerator::Lazy
    def take n
      n = coerce_offset(n)
      ::Kernel.raise ArgumentError, "attempt to take negative size" if n < 0
      src = self
      if n == 0
        return make_lazy(:take, [0], proc { src.size.nil? ? nil : 0 }) { |&_| nil }
      end
      sz = proc {
        s = src.size
        if s.nil?
          nil
        elsif s == Float::INFINITY || s > n
          n
        else
          s
        end
      }
      make_lazy(:take, [n], sz) do |&downstream|
        remain = n
        stop = Object.new
        catch(stop) do
          Primitive.send(src, :lazy_each) do |item, argc|
            Primitive.pack_args
            argc <= 1 ? downstream.call(item) : downstream.call(*item)
            remain -= 1
            throw(stop) if remain <= 0
          end
        end
      end
    end

    # @frozen
    #: () { (*untyped) -> boolish } -> Enumerator::Lazy
    def take_while &block
      ::Kernel.raise ArgumentError, "tried to call lazy take_while without a block" if block.nil?
      src = self
      make_lazy(:take_while, [], nil) do |&downstream|
        stop = Object.new
        catch(stop) do
          Primitive.send(src, :lazy_each) do |*values|
            throw(stop) unless (values.empty? ? block.call(nil) : block.call(*values))
            values.size <= 1 ? downstream.call(values[0]) : downstream.call(*values)
          end
        end
      end
    end

    # @frozen
    #: (untyped) -> Enumerator::Lazy
    def drop n
      n = coerce_offset(n)
      ::Kernel.raise ArgumentError, "attempt to drop negative size" if n < 0
      src = self
      sz = proc {
        s = src.size
        if s.nil?
          nil
        elsif s == Float::INFINITY
          Float::INFINITY
        else
          s > n ? s - n : 0
        end
      }
      make_lazy(:drop, [n], sz) do |&downstream|
        remain = n
        Primitive.send(src, :lazy_each) do |item, argc|
          Primitive.pack_args
          if remain > 0
            remain -= 1
          else
            argc <= 1 ? downstream.call(item) : downstream.call(*item)
          end
        end
      end
    end

    # @frozen
    #: () { (*untyped) -> boolish } -> Enumerator::Lazy
    def drop_while &block
      ::Kernel.raise ArgumentError, "tried to call lazy drop_while without a block" if block.nil?
      src = self
      make_lazy(:drop_while, [], nil) do |&downstream|
        dropping = true
        Primitive.send(src, :lazy_each) do |*values|
          if dropping && (values.empty? ? block.call(nil) : block.call(*values))
            next
          end
          dropping = false
          values.size <= 1 ? downstream.call(values[0]) : downstream.call(*values)
        end
      end
    end

    # @frozen
    #: (*untyped) ?{ (Array) -> untyped } -> untyped
    def zip *others, &block
      return super(*others, &block) unless block.nil?
      specs = zip_convert_args(others)
      src = self
      make_lazy(:zip, others, proc { src.size }) do |&downstream|
        iters = specs.map { |sp| Primitive.rb_builtin_is_array(sp) ? sp : sp.to_enum(:each) }
        i = 0
        Primitive.send(src, :lazy_each) do |item, argc|
          Primitive.pack_args
          downstream.call(zip_build_row(item, iters, i))
          i += 1
        end
      end
    end

    # @frozen
    #: () ?{ (untyped) -> untyped } -> Enumerator::Lazy
    def uniq &block
      src = self
      make_lazy(:uniq, [], nil) do |&downstream|
        seen = {}
        Primitive.send(src, :lazy_each) do |item, argc|
          Primitive.pack_args
          key = block.nil? ? item : block.call(item)
          unless seen.key?(key)
            seen[key] = true
            argc <= 1 ? downstream.call(item) : downstream.call(*item)
          end
        end
      end
    end

    # @frozen
    #: () -> Enumerator::Lazy
    def compact
      src = self
      make_lazy(:compact, [], nil) do |&downstream|
        Primitive.send(src, :lazy_each) do |item, argc|
          Primitive.pack_args
          unless item.nil?
            argc <= 1 ? downstream.call(item) : downstream.call(*item)
          end
        end
      end
    end

    # @frozen
    #: (?untyped) ?{ (untyped, Integer) -> untyped } -> Enumerator::Lazy
    def with_index offset = 0, &block
      make_lazy_with_index(:with_index, offset, &block)
    end

    # @frozen
    #: () ?{ (untyped, Integer) -> untyped } -> untyped
    def each_with_index
      return make_lazy_with_index(:each_with_index, 0) unless block_given?
      i = 0
      self.__send__(:each) do |item, argc|
        Primitive.pack_args
        r = yield(item, i)
        i += 1
        r
      end
    end

    # @frozen
    #: (*untyped) ?{ (*untyped) -> untyped } -> Enumerator::Lazy
    def chunk *args, &block
      super(*args, &block).lazy
    end

    # @frozen
    #: (*untyped) ?{ (*untyped) -> untyped } -> Enumerator::Lazy
    def chunk_while *args, &block
      super(*args, &block).lazy
    end

    # @frozen
    #: (*untyped) ?{ (*untyped) -> untyped } -> Enumerator::Lazy
    def slice_before *args, &block
      super(*args, &block).lazy
    end

    # @frozen
    #: (*untyped) ?{ (*untyped) -> untyped } -> Enumerator::Lazy
    def slice_after *args, &block
      super(*args, &block).lazy
    end

    # @frozen
    #: (*untyped) ?{ (*untyped) -> untyped } -> Enumerator::Lazy
    def slice_when *args, &block
      super(*args, &block).lazy
    end

    private

    # @frozen
    #: (untyped) -> self
    def initialize_copy orig
      return self if equal?(orig)
      super(orig)
      @lazy_block = orig.instance_variable_get(:@lazy_block)
      @lazy_runner = orig.instance_variable_get(:@lazy_runner)
      @lazy_is_root = orig.instance_variable_get(:@lazy_is_root)
      @lazy_use_super = orig.instance_variable_get(:@lazy_use_super)
      self
    end

    # Internal raw yield preserving multi-arg yields between chained Lazy combinators;
    # public #each packs combinator outputs at the external boundary to match CRuby.
    # @frozen
    #: () { (*untyped) -> untyped } -> untyped
    def lazy_each &block
      if !@lazy_runner.nil?
        @lazy_runner.call(&block)
        nil
      else
        self.__send__(:each, &block)
      end
    end

    # @frozen
    #: (Symbol, untyped) ?{ (untyped, Integer) -> untyped } -> Enumerator::Lazy
    def make_lazy_with_index meth, offset, &block
      src = self
      arg = offset.nil? ? 0 : offset
      make_lazy(meth, [arg], proc { src.size }) do |&downstream|
        i = offset.nil? ? 0 : coerce_offset(offset)
        Primitive.send(src, :lazy_each) do |item, argc|
          Primitive.pack_args
          if block.nil?
            downstream.call(item, i)
          else
            block.call(item, i)
            downstream.call(item)
          end
          i += 1
        end
      end
    end

    # @frozen
    #: (Symbol, Array, untyped) { () -> untyped } -> Enumerator::Lazy
    def make_lazy meth, args, sz, &runner
      e = Primitive.rb_class_alloc(Enumerator::Lazy)
      Primitive.send(e, :setup_lazy_clone, self, meth, args, {}, sz, nil, runner, false, false)
    end

    # @frozen
    #: (Array[untyped]) -> self
    def clone_with_args extra_args
      e = Primitive.rb_class_alloc(self.class)
      Primitive.send e, :setup_lazy_clone, @receiver, @meth, @args + extra_args, @kwargs, @size, @lazy_block, @lazy_runner, @lazy_is_root, @lazy_use_super
    end

    # @frozen
    #: (untyped, Symbol, Array, Hash, untyped, untyped, untyped, bool, bool) -> self
    def setup_lazy_clone receiver, meth, args, kwargs, sz, lazy_block, lazy_runner, is_root, use_super
      setup receiver, meth, args, kwargs, sz
      @lazy_block = lazy_block
      @lazy_runner = lazy_runner
      @lazy_is_root = is_root
      @lazy_use_super = use_super
      self
    end
  end

  COERCE_SENTINEL = Object.new.freeze
  private_constant :COERCE_SENTINEL

  private

  # @frozen
  #: (Array[untyped]) -> self
  def clone_with_args extra_args
    e = Primitive.rb_class_alloc(self.class)
    Primitive.send e, :setup, @receiver, @meth, @args + extra_args, @kwargs, @size
  end

  # @frozen
  #: (untyped) -> self
  def initialize_copy orig
    return self if equal?(orig)
    Primitive.rb_check_frozen(self)
    ::Kernel.raise TypeError, "initialize_copy should take same class object" unless orig.instance_of?(self.class)
    meth = orig.instance_variable_get(:@meth)
    ::Kernel.raise ArgumentError, "uninitialized enumerator" if meth.nil?
    ::Kernel.raise TypeError, "can't copy execution context" unless orig.instance_variable_get(:@fiber).nil?
    @receiver = orig.instance_variable_get(:@receiver)
    @meth = meth
    @args = orig.instance_variable_get(:@args)
    @kwargs = orig.instance_variable_get(:@kwargs)
    @size = orig.instance_variable_get(:@size)
    @fiber = nil
    @lookahead = nil
    @stop = nil
    @feed = nil
    @feed_set = false
    self
  end

  # @frozen
  #: (untyped, Symbol, Array[untyped]?, Hash[Symbol, untyped]?, (Proc | Integer | Float)?) -> self
  def setup receiver, meth, args, kwargs, size
    @receiver = receiver
    @meth = meth
    @args = args
    @kwargs = kwargs
    @size = size
    self
  end

  # @frozen
  #: () -> String
  def format_inspect_args
    return "" if (@args.nil? || @args.empty?) && (@kwargs.nil? || @kwargs.empty?)
    parts = []
    @args.each { |a| parts << a.inspect } unless @args.nil?
    @kwargs.each { |k, v| parts << "#{k}: #{v.inspect}" } unless @kwargs.nil?
    "(#{parts.join(', ')})"
  end

  # Validates/coerces an Enumerator size (nil, Float::INFINITY, callable, or Integer via #to_int).
  # @frozen
  #: (untyped) -> untyped
  def coerce_enum_size val
    return val if val.nil? || (val.is_a?(Float) && val == Float::INFINITY) || val.respond_to?(:call)
    coerce_offset(val)
  end

  # Coerces an offset/count to an Integer (supporting Integer and #to_int, including Float#to_int).
  # @frozen
  #: (untyped) -> Integer
  def coerce_offset val
    return val if val.is_a?(Integer)
    res = Primitive.rb_check_funcall(val, :to_int, COERCE_SENTINEL)
    unless COERCE_SENTINEL.equal?(res)
      return res if res.is_a?(Integer)
      ::Kernel.raise TypeError, "can't convert #{val.class} to Integer (#{val.class}#to_int gives #{res.class})"
    end
    desc = val.nil? || true.equal?(val) || false.equal?(val) ? val.inspect : val.class
    ::Kernel.raise TypeError, "no implicit conversion of #{desc} into Integer"
  end
end

class StopIteration
  private

  # @frozen
  #: (untyped) -> untyped
  def result= value
    @result = value
  end
end

module Kernel
  # @frozen
  #: (?Symbol, *untyped, **untyped) ?{ (*untyped) -> (Integer | Float)? } -> Enumerator
  def to_enum meth = :each, *args, **kwargs, &size
    e = Primitive.rb_class_alloc(Enumerator)
    Primitive.send(e, :setup, self, meth, args, kwargs, size)
  end
  alias enum_for to_enum
end
