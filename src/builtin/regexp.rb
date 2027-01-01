class Regexp
  # @rbs!
  #   def self.quote: (string | Symbol) -> String
  #   def self.escape: (string | Symbol) -> String
  #   def source: () -> String
  #   def to_s: () -> String
  #   def inspect: () -> String
  #   def options: () -> Integer
  #   def named_captures: () -> Hash
  #   def match?: (untyped, ?int) -> bool
  #   def match: (untyped, ?int) ?{ (MatchData) -> untyped } -> untyped
  #   def ===: (untyped) -> bool
  #   def =~: (untyped) -> Integer?

  # @frozen
  #: (Regexp | String, ?untyped, ?timeout: Numeric?) -> void
  private def initialize pattern, options = nil, timeout: nil
    Primitive.rb_check_frozen(self)
    if ::Regexp === pattern
      warn "flags ignored", uplevel: 0 unless nil.equal?(options)
      options = nil
    else
      pattern = Primitive.send(Regexp, :to_str, pattern)
      options = Primitive.send(Regexp, :__options, options)
    end
    timeout = Primitive.send(Regexp, :__timeout, timeout)
    Primitive.rb_reg_initialize(self, pattern, options)
    Primitive.rb_reg_set_timeout(self, timeout) unless nil.equal?(timeout)
  end

  # A plain Regexp is always frozen, so like an Integer it is its own copy.
  # @frozen
  #: () -> self
  def dup
    return self if ::Regexp.equal?(self.class)
    d = __copy
    Primitive.rb_obj_init_copy d, self
    Primitive.send d, :initialize_dup, self
    d
  end

  # @frozen
  #: (?freeze: bool?) -> self
  def clone freeze: nil
    raise ArgumentError, "unexpected value for freeze: #{freeze.class}" unless freeze.nil? || true.equal?(freeze) || false.equal?(freeze)
    return self if ::Regexp.equal?(self.class)
    d = __copy
    Primitive.rb_obj_init_copy d, self
    Primitive.rb_obj_clone_singleton_class d, self
    if freeze.nil?
      Primitive.send d, :initialize_clone, self
    else
      Primitive.send d, :initialize_clone, self, freeze: freeze
    end
    d.freeze if true.equal?(freeze) || (freeze.nil? && frozen?)
    d
  end

  # The same pattern, options and timeout in a new Regexp of this one's class.
  #: () -> Regexp
  private def __copy
    d = Primitive.rb_reg_initialize(Primitive.rb_class_alloc(self.class), self, nil)
    t = Primitive.rb_reg_timeout(self)
    Primitive.rb_reg_set_timeout(d, t) unless t.nil?
    d
  end

  # @frozen
  #: (*untyped, **untyped) -> untyped
  def self.compile(...)
    new(...)
  end

  # @frozen
  #: (Regexp | String, ?untyped, ?timeout: Numeric?) -> bool
  def self.linear_time? re, options = nil, timeout: nil
    if re.is_a?(Regexp)
      warn "flags ignored", uplevel: 0 unless options.nil?
    else
      re = Primitive.rb_reg_initialize(Primitive.rb_class_alloc(Regexp), to_str(re), __options(options))
    end
    Primitive.rb_reg_linear_time_p(re)
  end

  # `obj`, or what its `to_regexp` returns, or nil if it isn't a Regexp.
  # @frozen
  #: (untyped) -> Regexp?
  def self.try_convert obj
    return obj if ::Regexp === obj
    return nil unless Primitive.rb_respond_to(obj, :to_regexp)
    re = obj.to_regexp
    unless nil.equal?(re) || ::Regexp === re
      raise TypeError, "can't convert #{obj.class} into Regexp (#{obj.class}#to_regexp gives #{re.class})"
    end
    re
  end

  # @frozen
  #: () -> Float?
  def self.timeout
    Primitive.rb_reg_timeout(nil)
  end

  # @frozen
  #: (Numeric?) -> Numeric?
  def self.timeout= timeout
    raise Ractor::IsolationError, "can not access Regexp.timeout from non-main Ractors" unless Ractor.main?
    Primitive.rb_reg_set_timeout(nil, __timeout(timeout))
    timeout
  end

  # @frozen
  #: () -> Float?
  def timeout
    Primitive.rb_reg_timeout(self)
  end

  # `/n` alone does not distinguish two Regexps; a fixed encoding does.
  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal?(other)
    return false unless ::Regexp === other
    mask = IGNORECASE | EXTENDED | MULTILINE | FIXEDENCODING
    source == other.source &&
      (options & mask) == (other.options & mask) &&
      (!fixed_encoding? || encoding == other.encoding)
  end
  alias eql? ==

  # @frozen
  #: () -> Integer
  def hash
    [source, options & (IGNORECASE | EXTENDED | MULTILINE)].hash
  end

  # @frozen
  #: () -> bool
  def casefold?
    (options & IGNORECASE) != 0
  end

  # @frozen
  #: () -> bool
  def fixed_encoding?
    (options & FIXEDENCODING) != 0
  end

  # An ASCII-only pattern without a fixed encoding matches either kind of String.
  # @frozen
  #: () -> Encoding
  def encoding
    if fixed_encoding? || !source.ascii_only?
      source.encoding
    else
      Encoding::US_ASCII
    end
  end

  # In source order: the name table's own order is not.
  # @frozen
  #: () -> Array[String]
  def names
    named_captures.sort_by { |_, groups| groups.min }.map!(&:first)
  end

  # @frozen
  #: (untyped, ?Integer, ?start: Integer?, ?anchored: bool) -> MatchData?
  def match_at str, pos = 0, start: nil, anchored: true
    if str.nil?
      Primitive.rb_backref_set(nil)
      return nil
    end
    s = str.is_a?(Symbol) ? str.name : Primitive.coerce_to(str, :str)
    bs = s.bytesize
    p = Primitive.coerce_to(pos, :long)
    p += bs if p < 0
    st = start.nil? ? p : Primitive.coerce_to(start, :long)
    if p < 0 || p > bs
      Primitive.rb_backref_set(nil)
      return nil
    end
    raise ArgumentError, "start offset out of range" if st < 0 || st > p
    Primitive.rb_str_check_byte_boundary(s, p)
    Primitive.rb_str_check_byte_boundary(s, st) if st != p
    m = Primitive.rb_reg_match_at(self, s, p, st, anchored, true)
    return yield m if m && block_given?
    m
  end

  # @frozen
  #: (untyped, ?Integer, ?start: Integer?, ?anchored: bool) -> Integer?
  def match_at? str, pos = 0, start: nil, anchored: true
    return nil if str.nil?
    s = str.is_a?(Symbol) ? str.name : Primitive.coerce_to(str, :str)
    bs = s.bytesize
    p = Primitive.coerce_to(pos, :long)
    p += bs if p < 0
    st = start.nil? ? p : Primitive.coerce_to(start, :long)
    return nil if p < 0 || p > bs
    raise ArgumentError, "start offset out of range" if st < 0 || st > p
    Primitive.rb_str_check_byte_boundary(s, p)
    Primitive.rb_str_check_byte_boundary(s, st) if st != p
    Primitive.rb_reg_match_at(self, s, p, st, anchored, false)
  end

  # @frozen
  #: (?untyped) -> (MatchData | String)?
  def self.last_match n = (no_arg = true; nil)
    m = Primitive.rb_backref_get
    return m if no_arg || m.nil?
    if Primitive.rb_builtin_is_fixnum(n) || Primitive.rb_builtin_is_string(n) || ::Symbol === n
      Primitive.rb_match_aref(m, n)
    else
      Primitive.rb_match_aref(m, Primitive.coerce_to(n, :long))
    end
  end

  # @frozen
  #: (*(Regexp | String | Array[Regexp | String])) -> Regexp
  def self.union *args
    if args.size == 1
      first = args[0]
      if Primitive.rb_builtin_is_array(first)
        args = first
      elsif Primitive.rb_respond_to(first, :to_ary)
        args = first.to_ary
      end
    end

    case args.size
    when 0
      /(?!)/
    when 1
      Regexp.try_convert(args[0]) || Regexp.new(Regexp.quote(args[0]))
    else
      fixed = nil
      patterns = args.map do |arg|
        re = Regexp.try_convert(arg)
        part = re ? re.to_s : Regexp.quote(to_str(arg))
        if re ? re.fixed_encoding? : !part.ascii_only?
          enc = (re || part).encoding
          raise ArgumentError, "incompatible encodings: #{fixed} and #{enc}" if fixed && !fixed.equal?(enc)
          fixed = enc
        end
        part
      end
      source = patterns.join("|")
      source.force_encoding(fixed) if fixed
      Regexp.new(source)
    end
  end

  class << self
    alias escape quote

    private

    # `Regexp.new`'s second argument as an Integer, or nil: flags, a String of
    # their letters, or whether to ignore case.
    # @frozen
    #: (untyped) -> Integer?
    def __options options
      return options if nil.equal?(options) || Primitive.rb_builtin_is_fixnum(options)
      str = String.try_convert(options)
      if str
        flags = 0
        # A plain String, since a subclass can override `each_char`.
        String.new(str).each_char do |c|
          case c
          when "i" then flags |= IGNORECASE
          when "m" then flags |= MULTILINE
          when "x" then flags |= EXTENDED
          else raise ArgumentError, "unknown regexp option: #{str}"
          end
        end
        return flags
      end
      if $VERBOSE && !(true.equal?(options) || false.equal?(options))
        warn "expected true or false as ignorecase: #{options.inspect}", uplevel: 0
      end
      options ? IGNORECASE : 0
    end

    # A timeout in seconds as a positive Float, or nil.
    # @frozen
    #: (untyped) -> Float?
    def __timeout timeout
      return nil if timeout.nil?
      f = case timeout
      when Float then timeout
      when String, true, false
        desc = timeout.is_a?(String) ? "String" : timeout.inspect
        raise TypeError, "no implicit conversion of #{desc} into Float"
      else
        raise TypeError, "can't convert #{timeout.class} into Float" unless timeout.respond_to?(:to_f)
        timeout.to_f
      end
      raise ArgumentError, "invalid timeout: #{timeout}" unless f > 0
      f
    end

    # @frozen
    #: (untyped) -> String
    def to_str obj
      return obj if Primitive.rb_builtin_is_string(obj)
      unless Primitive.rb_respond_to(obj, :to_str)
        desc = obj.nil? || obj == true || obj == false ? obj.inspect : obj.class
        raise TypeError, "no implicit conversion of #{desc} into String"
      end
      res = obj.to_str
      unless Primitive.rb_builtin_is_string(res)
        raise TypeError, "can't convert #{obj.class} into String (#{obj.class}#to_str gives #{res.class})"
      end
      res
    end
  end
end

class MatchData
  # @rbs!
  #   def size: () -> Integer
  #   def length: () -> Integer
  #   def to_a: () -> Array
  #   def captures: () -> Array
  #   def to_s: () -> String
  #   def pre_match: () -> String
  #   def post_match: () -> String
  #   def begin: (MatchData::capture) -> Integer?
  #   def end: (MatchData::capture) -> Integer?
  #   def bytebegin: (MatchData::capture) -> Integer?
  #   def byteend: (MatchData::capture) -> Integer?
  #   def offset: (MatchData::capture) -> Array
  #   def byteoffset: (MatchData::capture) -> Array
  #   def match: (MatchData::capture) -> String?
  #   def match_length: (MatchData::capture) -> Integer?
  #   def string: () -> String
  #   def regexp: () -> Regexp

  alias deconstruct captures

  # @frozen
  #: (*untyped) -> Array[String?]
  def values_at *indexes
    ary = to_a
    result = []
    indexes.each do |i|
      if Primitive.rb_builtin_is_string(i) || ::Symbol === i
        result << Primitive.rb_match_aref(self, i)
      else
        result.concat ary.values_at(i)
      end
    end
    result
  end

  # @frozen
  #: (untyped, ?Integer) -> Integer?
  def integer_at index, base = 10
    named = !Primitive.rb_builtin_is_fixnum(index)
    if named
      raise IndexError, "undefined group name reference: #{index}" unless Primitive.rb_builtin_is_string(index) || ::Symbol === index
      s = self[index]
    end
    base = ::Float === base ? base.to_i : Primitive.coerce_to(base, :int)
    raise ArgumentError, "invalid radix #{base}" if base < 0
    unless named
      n = size
      return nil if index >= n
      if index < 0
        index += n
        return nil if index <= 0
      end
      s = self[index]
    end
    return nil if nil.equal?(s)
    Primitive.rb_int_parse_lenient(s, base)
  end

  # @frozen
  #: () -> Array[String]
  def names
    regexp.names
  end

  # A name used more than once maps to its last group that matched.
  # @frozen
  #: (?symbolize_names: untyped) -> Hash[untyped, String?]
  def named_captures symbolize_names: false
    h = {}
    regexp.named_captures.sort_by { |_, groups| groups.min }.each do |name, groups|
      value = nil
      groups.reverse_each do |i|
        value = self[i]
        break unless nil.equal?(value)
      end
      h[symbolize_names ? name.to_sym : name] = value
    end
    h
  end

  # @frozen
  #: (Array[Symbol]?) -> Hash[Symbol, String?]
  def deconstruct_keys keys
    return named_captures(symbolize_names: true) if nil.equal?(keys)
    raise TypeError, "wrong argument type #{keys.class} (expected Array)" unless ::Array === keys
    all = names
    h = {}
    return h if all.size < keys.size
    keys.each do |key|
      raise TypeError, "wrong argument type #{key.class} (expected Symbol)" unless ::Symbol === key
      return h unless all.include?(key.name)
      h[key] = self[key]
    end
    h
  end

  # @frozen
  #: (untyped, ?untyped) -> (String | Array[String?])?
  def [] index, length = nil
    if nil.equal?(length)
      if Primitive.rb_builtin_is_fixnum(index) || Primitive.rb_builtin_is_string(index) || ::Symbol === index
        return Primitive.rb_match_aref(self, index)
      end
      if ::Range === index
        b = index.begin
        e = index.end
        first = nil.equal?(b) ? 0 : Primitive.coerce_to(b, :long)
        last = nil.equal?(e) ? -1 : Primitive.coerce_to(e, :long)
        n = size
        first += n if first < 0
        return nil if first < 0 || first > n
        last += n if last < 0
        last += 1 if nil.equal?(e) || !index.exclude_end?
        count = last - first
        max = n - first
        count = max if count > max
        return [] if count <= 0
        return Primitive.rb_match_slice(self, first, count)
      end
      Primitive.rb_match_aref(self, Primitive.coerce_to(index, :long))
    else
      Primitive.rb_match_slice(self, Primitive.coerce_to(index, :long), Primitive.coerce_to(length, :long))
    end
  end

  # @frozen
  #: () -> String
  def inspect
    group_names = []
    regexp.named_captures.each { |name, groups| groups.each { |g| group_names[g] = name } }
    out = +"#<MatchData "
    out << self[0].inspect
    i = 1
    n = size
    while i < n
      out << " " << (group_names[i] || i.to_s) << ":" << self[i].inspect
      i += 1
    end
    out << ">"
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal?(other)
    return false unless ::MatchData === other
    return false unless string == other.string && regexp == other.regexp
    n = size
    return false unless n == other.size
    i = 0
    while i < n
      return false unless byteoffset(i) == other.byteoffset(i)
      i += 1
    end
    true
  end
  alias eql? ==

  # @frozen
  #: () -> Integer
  def hash
    [regexp, string, byteoffset(0)].hash
  end
end
