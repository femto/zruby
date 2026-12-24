# frozen_string_literal: true

module GC
  # @frozen
  #: () -> nil
  def self.start
    Primitive.rb_gc_start
  end

  # No collector here has a stress mode to switch, so this only remembers the flag.
  # @frozen
  #: () -> untyped
  def self.stress
    @stress || false
  end

  # @frozen
  #: (untyped) -> untyped
  def self.stress= flag
    @stress = flag
  end

  # @frozen
  #: () -> Integer
  def self.total_time
    Primitive.rb_gc_total_time
  end

  # @frozen
  #: () -> bool
  def self.enable
    Primitive.rb_gc_enable
  end

  # @frozen
  #: () -> bool
  def self.disable
    Primitive.rb_gc_disable
  end

  # @frozen
  #: () -> Integer
  def self.count
    Primitive.rb_gc_count
  end

  # Collector statistics: +:count+ (collections run), +:time+ (milliseconds spent
  # collecting) and +:total_allocated_objects+ (heap cells allocated, the
  # collector's own included). With a Symbol, that one value; with a Hash, fills
  # it in and returns it.
  # @frozen
  #: (?(Symbol | Hash[Symbol, Integer])) -> (Integer | Hash[Symbol, Integer])
  def self.stat key = nil
    stats = {
      count: Primitive.rb_gc_count,
      time: Primitive.rb_gc_total_time / 1_000_000,
      total_allocated_objects: Primitive.rb_gc_total_allocated,
    }
    case key
    when nil then stats
    when Symbol then stats.fetch(key) { raise ArgumentError, "unknown key: #{key}" }
    when Hash then ::Hash.instance_method(:merge!).bind_call(key, stats)
    else raise TypeError, "non-hash or symbol given"
    end
  end
end

module ObjectSpace
  # @frozen
  #: (untyped, ?untyped) ?{ () -> untyped } -> Array[untyped]
  def self.define_finalizer obj, action = nil, &block
    if action.nil?
      raise ArgumentError, "wrong number of arguments (given 1, expected 2)" unless block
      action = block
    end
    raise ArgumentError, "wrong type argument #{action.class} (should be callable)" unless action.respond_to?(:call)
    Primitive.rb_define_finalizer(obj, action)
  end

  # @frozen
  #: (untyped) -> untyped
  def self.undefine_finalizer obj
    Primitive.rb_undefine_finalizer(obj)
  end
end

module ObjectSpace
  # A map whose keys and values are both held weakly: an entry goes away once
  # either its key or its value is garbage collected. Keys compare by identity.
  class WeakMap
    include Enumerable

    Primitive.rb_weakmap_setup(self)

    # @frozen
    #: (untyped) -> untyped
    def [] key
      Primitive.rb_weakmap_aref(self, key)
    end

    # @frozen
    #: (untyped, untyped) -> untyped
    def []= key, value
      Primitive.rb_weakmap_aset(self, key, value)
    end

    # @frozen
    #: (untyped) ?{ (untyped) -> untyped } -> untyped
    def delete key
      if Primitive.rb_weakmap_key_p(self, key)
        Primitive.rb_weakmap_delete(self, key)
      elsif block_given?
        yield key
      end
    end

    # @frozen
    #: (untyped) -> bool
    def key? key
      Primitive.rb_weakmap_key_p(self, key)
    end
    alias include? key?
    alias member? key?

    # @frozen
    #: () -> Integer
    def size
      Primitive.rb_weakmap_size(self)
    end
    alias length size

    # Walks a snapshot, so a collection or a change mid-walk cannot disturb it.
    # @frozen
    #: () { (untyped, untyped) -> void } -> self
    def each
      entries = Primitive.rb_weakmap_entries(self)
      i = 0
      while i < entries.size
        yield entries[i], entries[i + 1]
        i += 2
      end
      self
    end
    alias each_pair each

    # @frozen
    #: () { (untyped) -> void } -> self
    def each_key
      each { |k, _| yield k }
    end

    # @frozen
    #: () { (untyped) -> void } -> self
    def each_value
      each { |_, v| yield v }
    end

    # @frozen
    #: () -> Array[untyped]
    def keys
      out = []
      each { |k, _| out << k }
      out
    end

    # @frozen
    #: () -> Array[untyped]
    def values
      out = []
      each { |_, v| out << v }
      out
    end

    # Each key and value shows only its class and address, so neither needs to
    # respond to `inspect` (a BasicObject does not).
    # @frozen
    #: () -> String
    def inspect
      cls = ::Kernel.instance_method(:class).bind_call(self)
      out = "#<" + (cls.name || cls.to_s) + ":0x" + ::Kernel.sprintf("%016x", Primitive.address_of(self))
      sep = ": "
      each do |k, v|
        out << sep << __inspect_entry(k) << " => " << __inspect_entry(v)
        sep = ", "
      end
      out << ">"
    end

    private

    #: (untyped) -> String
    def __inspect_entry obj
      case obj
      when nil, true, false, Integer, Symbol, Float
        obj.inspect
      else
        cls = ::Kernel.instance_method(:class).bind_call(obj)
        "#<" + (cls.name || cls.to_s) + ":0x" + ::Kernel.sprintf("%016x", Primitive.address_of(obj)) + ">"
      end
    end
  end
end
