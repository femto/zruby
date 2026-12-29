# frozen_string_literal: true

module GC
  # @frozen
  #: (?full_mark: untyped, ?immediate_mark: untyped, ?immediate_sweep: untyped, ?global: untyped) -> nil
  def self.start full_mark: true, immediate_mark: true, immediate_sweep: true, global: true
    Primitive.rb_gc_start
  end

  # @frozen
  #: () -> untyped
  def self.stress
    Primitive.rb_gc_stress(nil) && (@stress || true)
  end

  # @frozen
  #: (untyped) -> untyped
  def self.stress= flag
    @stress = flag
    Primitive.rb_gc_stress(flag ? true : false)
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

  # The collector's settings. The only one is the name of the implementation,
  # +"zig"+ or +"mmtk"+, which can't be changed. Any other key is ignored.
  # @frozen
  #: (?Hash[Symbol, untyped]?) -> Hash[Symbol, untyped]
  def self.config hash = nil
    if Hash === hash
      raise ArgumentError, 'Attempting to set read-only key "Implementation"' if hash.include?(:implementation)
    elsif !hash.nil?
      raise ArgumentError
    end
    { implementation: Primitive.rb_gc_implementation.name }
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

  # A map whose keys are held weakly and compared by +eql?+: an entry goes away once
  # its key is garbage collected. Values are held strongly while their key lives.
  class WeakKeyMap
    Primitive.rb_wkmap_setup(self)

    # @frozen
    #: (untyped) -> untyped
    def [] key
      __find(key)&.at(1)
    end

    # @frozen
    #: (untyped, untyped) -> untyped
    def []= key, value
      Primitive.rb_check_frozen(self)
      raise ArgumentError, "WeakKeyMap keys must be garbage collectable" unless Primitive.rb_wkmap_collectable(key)
      hash = __hash(key)
      found = __find_hashed(key, hash)
      Primitive.rb_wkmap_store(self, hash, found ? found[0] : key, value)
      value
    end

    # The key stored for an +eql?+ +key+, or nil.
    # @frozen
    #: (untyped) -> untyped
    def getkey key
      __find(key)&.at(0)
    end

    # @frozen
    #: (untyped) -> bool
    def key? key
      !__find(key).nil?
    end

    # @frozen
    #: (untyped) ?{ (untyped) -> untyped } -> untyped
    def delete key
      found = __find(key)
      if found
        Primitive.rb_wkmap_delete(self, found[2], found[0])
      elsif block_given?
        yield key
      end
    end

    # @frozen
    #: () -> self
    def clear
      Primitive.rb_wkmap_clear(self)
      self
    end

    # @frozen
    #: () -> String
    def inspect
      cls = ::Kernel.instance_method(:class).bind_call(self)
      "#<#{cls}:0x" + ::Kernel.sprintf("%016x", Primitive.address_of(self)) + " size=#{Primitive.rb_weakmap_size(self)}>"
    end

    private

    #: (untyped) -> Integer
    def __hash key
      hash = Primitive.send(key, :hash)
      raise TypeError, "can't convert #{hash.class} into Integer" unless ::Integer === hash
      hash & 0x3fff_ffff_ffff_ffff
    end

    # [stored key, value, hash] for the entry +key+ names, or nil.
    #: (untyped) -> Array[untyped]?
    def __find key
      return nil unless Primitive.rb_wkmap_collectable(key)
      hash = __hash(key)
      found = __find_hashed(key, hash)
      found && found << hash
    end

    # An identical key needs no +eql?+; otherwise +key+'s own +eql?+ decides, and
    # only for keys whose hash matched.
    #: (untyped, Integer) -> Array[untyped]?
    def __find_hashed key, hash
      candidates = Primitive.rb_wkmap_candidates(self, hash)
      i = 0
      while i < candidates.size
        return [candidates[i], candidates[i + 1]] if candidates[i].equal?(key)
        i += 2
      end
      i = 0
      while i < candidates.size
        return [candidates[i], candidates[i + 1]] if Primitive.send(key, :eql?, candidates[i])
        i += 2
      end
      nil
    end
  end
end
