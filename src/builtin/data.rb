# frozen_string_literal: true

class Data
  Primitive.rb_struct_define(self, nil, false)

  class << self
    undef_method :new

    # @frozen
    #: (*untyped) ?{ (Class) -> untyped } -> Class
    def define *args, &blk
      members = []
      args.each do |arg|
        coerced = coerce_name(arg)
        mem = coerced.is_a?(Symbol) ? coerced : coerced.to_sym
        raise ArgumentError, "invalid data member: #{mem}" if /\A(?:[A-Za-z_][A-Za-z0-9_]*|\[\])=\z/.match?(mem.to_s)
        raise ArgumentError, "duplicate member: #{mem}" if members.include?(mem)
        members << mem
      end
      members.freeze

      klass = Primitive.rb_class_new(self)
      Primitive.send(self, :inherited, klass)
      Primitive.rb_setiv(klass, :__members__, members)
      Primitive.rb_struct_define(klass, members, false)

      class << klass
        undef_method :define if method_defined?(:define)

        def new *args, **kw, &init_blk
          Primitive.send(Data, :construct, self, args, kw, init_blk)
        end
        alias [] new

        def members
          [].concat(Primitive.rb_getiv(Primitive.send(Data, :data_root, self), :__members__))
        end

        def inspect
          super
        end
      end

      klass.class_exec(klass, &blk) unless blk.nil?
      klass
    end

    private

    # The nearest class in `klass`'s ancestry that `Data.define` made, or nil.
    # @frozen
    #: (Class) -> Class?
    def data_root klass
      until klass.nil?
        return klass unless Primitive.rb_getiv(klass, :__members__).nil?
        klass = klass.superclass
      end
      nil
    end

    # @frozen
    #: (Class, Array, Hash, Proc?) -> Data
    def construct klass, args, kw, blk
      if kw.empty?
        members = Primitive.rb_getiv(data_root(klass), :__members__)
        num_members = members.size
        if args.size > num_members
          expected = num_members == 0 ? "0" : "0..#{num_members}"
          raise ArgumentError, "wrong number of arguments (given #{args.size}, expected #{expected})"
        end
        arg_hash = {}
        i = 0
        until i >= args.size
          arg_hash[members[i]] = args[i]
          i = i.saturating_succ
        end
        obj = Primitive.rb_class_alloc(klass)
        if arg_hash.empty?
          Primitive.send(obj, :initialize, &blk)
        else
          Primitive.send(obj, :initialize, **arg_hash, &blk)
        end
        obj
      else
        unless args.empty?
          raise ArgumentError, "wrong number of arguments (given #{args.size + 1}, expected 0)"
        end
        obj = Primitive.rb_class_alloc(klass)
        Primitive.send(obj, :initialize, **kw, &blk)
        obj
      end
    end

    # @frozen
    #: (untyped) -> (Symbol | String)
    def coerce_name key
      return key if key.is_a?(Symbol) || key.is_a?(String)
      if Primitive.rb_check_respond_to(key, :to_str)
        res = Primitive.send(key, :to_str)
        return res if Primitive.rb_builtin_is_string(res)
        raise TypeError, "can't convert #{key.class} into String (#{key.class}#to_str gives #{res.class})" unless res.nil?
      end
      raise TypeError, "#{key.inspect} is not a symbol nor a string"
    end
  end

  # @frozen
  #: (*untyped, **untyped) -> nil
  def initialize *args, **kw
    Primitive.rb_check_frozen(self)
    members = data_members
    num_members = Primitive.rb_struct_size(self)

    if args.empty? && kw.empty?
      if num_members > 0
        raise ArgumentError, format_keyword_error("missing", members)
      end
      freeze
      return nil
    end

    unless args.empty?
      if args.size == 1 && kw.empty? && args[0].is_a?(Hash)
        kw = args[0]
      else
        given = args.size + (kw.empty? ? 0 : 1)
        raise ArgumentError, "wrong number of arguments (given #{given}, expected 0)"
      end
    end

    found = Array.new(num_members, false)
    missing_count = num_members
    unknown = []

    i = 0
    until i >= num_members
      Primitive.rb_struct_aset(self, i, nil)
      i = i.saturating_succ
    end

    kw.each do |key, value|
      coerced = Primitive.send(Data, :coerce_name, key)
      idx = member_index(members, coerced)
      if idx.nil?
        unknown << coerced
      else
        Primitive.rb_struct_aset(self, idx, value)
        unless found[idx]
          found[idx] = true
          missing_count -= 1
        end
      end
    end

    freeze

    if missing_count > 0
      missing = []
      i = 0
      until i >= num_members
        missing << members[i] unless found[i]
        i = i.saturating_succ
      end
      raise ArgumentError, format_keyword_error("missing", missing)
    end

    unless unknown.empty?
      raise ArgumentError, format_keyword_error("unknown", unknown)
    end

    nil
  end

  # @frozen
  #: () -> Array[Symbol]
  def members
    [].concat(data_members)
  end

  # @frozen
  #: () -> Array
  def deconstruct
    len = Primitive.rb_struct_size(self)
    out = Primitive.rb_ary_new_capa(len)
    i = 0
    until i >= len
      out << Primitive.rb_struct_aref(self, i)
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: (Array[untyped]?) -> Hash
  def deconstruct_keys keys
    return to_h if keys.nil?
    raise TypeError, "wrong argument type #{keys.class} (expected Array or nil)" unless keys.is_a?(Array)
    h = {}
    return h if Primitive.rb_struct_size(self) < keys.size
    members = data_members
    keys.each do |key|
      coerced = Primitive.send(Data, :coerce_name, key)
      i = member_index(members, coerced)
      return h if i.nil?
      h[coerced] = Primitive.rb_struct_aref(self, i)
    end
    h
  end

  # @frozen
  #: () ?{ (Symbol, untyped) -> untyped } -> Hash
  def to_h
    members = data_members
    h = {}
    i = 0
    until i >= Primitive.rb_struct_size(self)
      value = Primitive.rb_struct_aref(self, i)
      if block_given?
        pair = yield members[i], value
        ary = Array.try_convert(pair)
        raise TypeError, "wrong element type #{pair.class} (expected array)" if ary.nil?
        raise ArgumentError, "element has wrong array length (expected 2, was #{ary.length})" unless ary.length.equal?(2)
        h[ary[0]] = ary[1]
      else
        h[members[i]] = value
      end
      i = i.saturating_succ
    end
    h
  end

  # @frozen
  #: (*untyped, **untyped) -> self
  def with *args, **kw
    unless args.empty?
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)"
    end
    return self if kw.empty?
    h = to_h
    h.merge!(kw)
    obj = Primitive.rb_class_alloc(self.class)
    Primitive.send(obj, :initialize, **h)
    obj
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal?(other)
    return false unless other.class.equal?(self.class)
    return true unless Primitive.rb_recursion_push(:==, self, other)
    begin
      i = 0
      until i >= Primitive.rb_struct_size(self)
        a = Primitive.rb_struct_aref(self, i)
        b = Primitive.rb_struct_aref(other, i)
        return false unless a.equal?(b) || a == b
        i = i.saturating_succ
      end
      true
    ensure
      Primitive.rb_recursion_pop(:==, self, other)
    end
  end

  # @frozen
  #: (untyped) -> bool
  def eql? other
    return true if equal?(other)
    return false unless other.class.equal?(self.class)
    return true unless Primitive.rb_recursion_push(:eql?, self, other)
    begin
      i = 0
      until i >= Primitive.rb_struct_size(self)
        a = Primitive.rb_struct_aref(self, i)
        b = Primitive.rb_struct_aref(other, i)
        return false unless a.equal?(b) || a.eql?(b)
        i = i.saturating_succ
      end
      true
    ensure
      Primitive.rb_recursion_pop(:eql?, self, other)
    end
  end

  # @frozen
  #: () -> fix
  def hash
    outer = Primitive.rb_recursion_outer(:hash)
    unless Primitive.rb_recursion_push(:hash, self, nil)
      Primitive.rb_throw(:__recursive_hash__, 0) unless outer
      return 0
    end
    Primitive.rb_catch_push(:__recursive_hash__) if outer
    begin
      h = Primitive.rb_hash_start(self.class.hash)
      i = 0
      until i >= Primitive.rb_struct_size(self)
        h = Primitive.rb_hash_uint(h, Primitive.rb_struct_aref(self, i).hash)
        i = i.saturating_succ
      end
      h
    ensure
      Primitive.rb_catch_pop if outer
      Primitive.rb_recursion_pop(:hash, self, nil)
    end
  end

  # @frozen
  #: () -> String
  def inspect
    cname = self.class.to_s
    named = !cname.start_with?("#")
    return "#<data #{cname}:...>" unless Primitive.rb_recursion_push(:inspect, self, nil)
    begin
      out = named ? "#<data #{cname}" : "#<data"
      members = data_members
      i = 0
      until i >= Primitive.rb_struct_size(self)
        out += i > 0 ? ", " : " "
        name = members[i].to_s
        out += /\A[A-Za-z_][A-Za-z0-9_]*\z/.match?(name) ? name : members[i].inspect
        out += "=" + Primitive.rb_struct_aref(self, i).inspect
        i = i.saturating_succ
      end
      out + ">"
    ensure
      Primitive.rb_recursion_pop(:inspect, self, nil)
    end
  end
  alias to_s inspect

  private

  # @frozen
  #: () -> Array[Symbol]
  def data_members
    Primitive.rb_getiv(Primitive.send(Data, :data_root, self.class), :__members__)
  end

  # @frozen
  #: (Data) -> self
  def initialize_copy orig
    return self if equal?(orig)
    i = 0
    until i >= Primitive.rb_struct_size(self)
      Primitive.rb_struct_aset(self, i, Primitive.rb_struct_aref(orig, i))
      i = i.saturating_succ
    end
    freeze
    self
  end

  # @frozen
  #: (Array[Symbol], Symbol | String) -> Integer?
  def member_index members, key
    return members.index(key) if key.is_a?(Symbol)
    i = 0
    until i >= members.size
      return i if members[i].to_s == key
      i = i.saturating_succ
    end
    nil
  end

  # @frozen
  #: (String, Array) -> String
  def format_keyword_error kind, keys
    if keys.size == 1
      "#{kind} keyword: #{keys[0].inspect}"
    else
      "#{kind} keywords: #{keys.map(&:inspect).join(", ")}"
    end
  end
end
