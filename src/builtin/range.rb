class Range
  # @rbs!
  #   def begin: () -> untyped
  #   def end: () -> untyped
  #   def exclude_end?: () -> bool

  # @frozen
  #: (untyped, untyped, ?boolish) -> void
  private def initialize b, e, exclude_end = false
    Primitive.rb_check_frozen(self)
    unless b.nil? || e.nil?
      c = b <=> e
      raise ArgumentError, "bad value for range" if c.nil?
    end
    Primitive.rb_range_init(self, b, e, exclude_end, true)
  end

  # @frozen
  #: (Range) -> self
  private def initialize_copy orig
    Primitive.rb_check_frozen(self)
    Primitive.rb_range_init(self, orig.begin, orig.end, orig.exclude_end?, false)
    self
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal?(other)
    return false unless other.is_a?(Range)
    return true unless Primitive.rb_recursion_push(:==, self, other)
    begin
      b = self.begin
      ob = other.begin
      return false unless b.equal?(ob) || b == ob
      e = self.end
      oe = other.end
      return false unless e.equal?(oe) || e == oe
      exclude_end? == other.exclude_end?
    ensure
      Primitive.rb_recursion_pop(:==, self, other)
    end
  end

  # @frozen
  #: (untyped) -> bool
  def eql? other
    return true if equal?(other)
    return false unless other.is_a?(Range)
    return true unless Primitive.rb_recursion_push(:eql?, self, other)
    begin
      b = self.begin
      ob = other.begin
      return false unless b.equal?(ob) || b.eql?(ob)
      e = self.end
      oe = other.end
      return false unless e.equal?(oe) || e.eql?(oe)
      exclude_end? == other.exclude_end?
    ensure
      Primitive.rb_recursion_pop(:eql?, self, other)
    end
  end

  # @frozen
  #: () -> Integer
  def hash
    excl = exclude_end? ? 1 : 0
    h = Primitive.rb_hash_start(excl)
    h = Primitive.rb_hash_uint(h, self.begin.hash)
    h = Primitive.rb_hash_uint(h, self.end.hash)
    Primitive.rb_hash_uint(h, excl << 24)
  end

  # @frozen
  #: () ?{ (untyped) -> void } -> (Range | Enumerator)
  def each
    return to_enum(:each) { size } unless block_given?
    b = self.begin
    e = self.end
    if b.is_a?(Integer) && (e.nil? || e.is_a?(Numeric))
      i = b
      if e.nil?
        while true
          yield i
          i = i.succ
        end
      elsif exclude_end?
        while i < e
          yield i
          i = i.succ
        end
      else
        while i <= e
          yield i
          i = i.succ
        end
      end
      return self
    end

    if b.is_a?(Symbol) && (e.nil? || e.is_a?(Symbol))
      if e.nil?
        upto_endless(b.to_s) { |s| yield s.to_sym }
      else
        b.to_s.upto(e.to_s, exclude_end?) { |s| yield s.to_sym }
      end
      return self
    end

    if b.is_a?(String)
      if e.nil?
        upto_endless(b) { |s| yield s }
      else
        b.upto(e, exclude_end?) { |s| yield s }
      end
      return self
    end

    raise TypeError, "can't iterate from #{b.class}" unless b.respond_to?(:succ)
    v = b
    if e.nil?
      while true
        yield v
        v = v.succ
      end
    elsif exclude_end?
      while r_less(v, e) < 0
        yield v
        v = v.succ
      end
    else
      while (c = r_less(v, e)) <= 0
        yield v
        break if c == 0
        v = v.succ
      end
    end
    self
  end

  # @frozen
  #: () ?{ (untyped) -> void } -> (Range | Enumerator)
  def reverse_each
    return to_enum(:reverse_each) { reverse_size } unless block_given?
    b = self.begin
    e = self.end
    raise TypeError, "can't iterate from #{e.class}" if e.nil?
    if (b.nil? || b.is_a?(Integer)) && e.is_a?(Integer)
      i = exclude_end? ? e - 1 : e
      if b.nil?
        while true
          yield i
          i -= 1
        end
      end
      while i >= b
        yield i
        i -= 1
      end
      return self
    end
    super
  end

  # @frozen
  #: (*untyped) -> untyped
  def first *args
    raise RangeError, "cannot get the first element of beginless range" if self.begin.nil?
    return self.begin if args.size == 0
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    n = coerce_count(args[0])
    raise ArgumentError, "negative array size (or size too big)" if n < 0
    res = []
    return res if n == 0
    each do |v|
      res << v
      break if res.size >= n
    end
    res
  end

  # @frozen
  #: (*untyped) -> untyped
  def last *args
    e = self.end
    raise RangeError, "cannot get the last element of endless range" if e.nil?
    return e if args.size == 0
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    b = self.begin
    return to_a.last(args[0]) unless (b.nil? || b.is_a?(Integer)) && e.is_a?(Integer)
    e -= 1 if exclude_end?
    len = nil
    unless b.nil?
      len = e - b + 1
      return [] if len <= 0
    end
    n = coerce_count(args[0])
    raise ArgumentError, "negative array size" if n < 0
    n = len if !len.nil? && n > len
    res = Primitive.rb_ary_new_capa(n)
    v = e - n
    while n > 0
      v += 1
      res << v
      n -= 1
    end
    res
  end

  # @frozen
  #: () -> Array
  def to_a
    raise RangeError, "cannot convert endless range to an array" if self.end.nil?
    b = self.begin
    e = self.end
    if self.class.equal?(Range) && b.is_a?(Integer) && e.is_a?(Integer)
      len = e - b + (exclude_end? ? 0 : 1)
      return [] if len <= 0
      out = Primitive.rb_ary_new_capa(len)
      i = b
      limit = exclude_end? ? e : e + 1
      while i < limit
        out << i
        i += 1
      end
      return out
    end
    super
  end
  alias entries to_a

  # @frozen
  #: () ?{ (untyped) -> untyped } -> Set
  def to_set &block
    raise RangeError, "cannot convert endless range to a set" if self.end.nil?
    super
  end

  # @frozen
  #: () -> (Integer | Float)?
  def size
    b = self.begin
    e = self.end
    if b.is_a?(Integer)
      return interval_size(b, e) if e.is_a?(Numeric)
      return Float::INFINITY if e.nil?
    end
    raise TypeError, "can't iterate from #{b.class}" unless b.respond_to?(:succ)
    nil
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> boolish } -> (Integer | Float)
  def count *args, &block
    return super if args.size > 0 || block
    b = self.begin
    e = self.end
    return Float::INFINITY if b.nil? || e.nil?
    if b.is_a?(Integer)
      s = size
      return s unless s.nil?
    end
    super
  end

  # @frozen
  #: (untyped) -> bool
  def cover? val
    return cover_range?(val) if val.is_a?(Range)
    cover_value?(val)
  end

  # Not locked: Active Support defines its own.
  #: (?untyped) ?{ (untyped) -> untyped } -> untyped
  def sum init = 0
    first = self.begin
    last = self.end
    return super if block_given? || init.is_a?(Float) || !first.is_a?(Integer) || !last.is_a?(Integer)
    last -= 1 if exclude_end?
    return init if last < first
    init + (last - first + 1) * (last + first) / 2
  end

  # @overridable
  #: (untyped) -> bool
  def === val
    cover_value?(val)
  end

  # @overridable
  #: (untyped) -> bool
  def include? val
    b = self.begin
    e = self.end
    if linear?(b) || linear?(e) || Primitive.rb_respond_to(b, :to_int) || Primitive.rb_respond_to(e, :to_int)
      return cover_value?(val)
    end
    if b.is_a?(String) && e.is_a?(String)
      return false unless Primitive.rb_respond_to(val, :to_str)
      val = Primitive.coerce_to(val, :str)
      b.upto(e, exclude_end?) { |s| return true if s == val }
      return false
    end
    return true if b.nil? && e.nil? && linear?(val)
    raise TypeError, "cannot determine inclusion in beginless/endless ranges" if b.nil? || e.nil?
    super
  end
  alias member? include?

  # @frozen
  #: (Range) -> bool
  def overlap? other
    raise TypeError, "wrong argument type #{other.class} (expected Range)" unless other.is_a?(Range)
    sb = self.begin
    se = self.end
    ob = other.begin
    oe = other.end
    return false if empty_region?(sb, oe, other.exclude_end?)
    return false if empty_region?(ob, se, exclude_end?)
    if !sb.nil? && !ob.nil?
      c = sb <=> ob
      return false if c.nil?
      return true if r_cmp_result(c, sb, ob) == 0
    elsif sb.nil? && !se.nil? && ob.nil? && !oe.nil?
      return !(se <=> oe).nil?
    end
    return false if empty_region?(sb, se, exclude_end?)
    return false if empty_region?(ob, oe, other.exclude_end?)
    true
  end

  # @frozen
  #: (*untyped) -> Range
  def clamp *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..2)" unless args.size == 1 || args.size == 2
    excl = false
    if args.size == 1
      range = args[0]
      # Anything with begin, end and exclude_end? will do, but not an ArithmeticSequence.
      unless range.is_a?(Range) || (!range.is_a?(Enumerator::ArithmeticSequence) &&
          Primitive.rb_respond_to(range, :begin) && Primitive.rb_respond_to(range, :end) &&
          Primitive.rb_respond_to(range, :exclude_end?))
        name = range.nil? || range.equal?(true) || range.equal?(false) ? range.inspect : range.class.name
        raise TypeError, "wrong argument type #{name} (expected Range)"
      end
      min = range.begin
      max = range.end
      excl = range.exclude_end? ? true : false
    else
      min = args[0]
      max = args[1]
    end
    if !min.nil? && !max.nil? && r_cmp(min, max) > 0
      raise ArgumentError, "min argument must be less than or equal to max argument"
    end

    b = self.begin
    e = self.end
    self_excl = exclude_end?
    clamp_beg = 0
    clamp_end = 0
    unless min.nil?
      if b.nil? || r_cmp(b, min) < 0
        clamp_beg = -1
        b = min
      end
      if !e.nil? && r_cmp(e, min) < 0
        clamp_end = -1
        e = min
      end
    end
    unless max.nil?
      if clamp_beg == 0 && !b.nil? && r_cmp(b, max) > 0
        clamp_beg = 1
        b = max
      end
      if clamp_end == 0
        c = e.nil? ? 1 : r_cmp(e, max)
        if c > 0
          clamp_end = 1
          e = max
          self_excl = excl
        elsif c == 0
          self_excl ||= excl
        end
      end
    end
    # Entirely outside the bounds.
    self_excl = true if clamp_beg != 0 && clamp_beg == clamp_end
    Range.new(b, e, self_excl)
  end

  # @frozen
  #: () -> String
  def inspect
    excl = exclude_end?
    return excl ? "(... ... ...)" : "(... .. ...)" unless Primitive.rb_recursion_push(:inspect, self, nil)
    begin
      b = self.begin
      e = self.end
      # A nil end drops out of the text, unless both are nil: `1..`, `..1`, `nil..nil`.
      out = b.nil? && !e.nil? ? "" : b.inspect
      out = out + (excl ? "..." : "..")
      out = out + e.inspect unless e.nil? && !b.nil?
      out
    ensure
      Primitive.rb_recursion_pop(:inspect, self, nil)
    end
  end

  # @frozen
  #: () -> String
  def to_s
    self.begin.to_s + (exclude_end? ? "..." : "..") + self.end.to_s
  end

  # @frozen
  #: (?Integer?) ?{ (untyped, untyped) -> untyped } -> untyped
  def min n = nil, &blk
    b = self.begin
    e = self.end
    unless n.nil?
      n = coerce_count(n)
      raise ArgumentError, "negative size" if n < 0
      raise RangeError, "cannot get the minimum of beginless range" if b.nil?
      if block_given?
        raise RangeError, "cannot get the minimum of endless range with custom comparison method" if e.nil?
        return to_a.sort(&blk).first(n)
      end
      if b.is_a?(Integer)
        if e.nil?
          res = Primitive.rb_ary_new_capa(n)
          i = 0
          while i < n
            res << b + i
            i += 1
          end
          return res
        end
        c = b <=> e
        return [] if c.nil? || c > 0 || (c == 0 && exclude_end?)
        len = if e.is_a?(Integer)
          e - b + (exclude_end? ? 0 : 1)
        else
          ef = e.floor
          ef - b + (exclude_end? && e == ef ? 0 : 1)
        end
        count = len < n ? len : n
        res = Primitive.rb_ary_new_capa(count)
        i = 0
        while i < count
          res << b + i
          i += 1
        end
        return res
      end
      raise TypeError, "cannot iterate from #{b.class}" unless b.respond_to?(:succ)
      raise TypeError, "cannot iterate from #{b.class}" if e.nil?
      res = []
      each do |item|
        res << item
        break if res.size >= n
      end
      return res
    end

    if block_given?
      raise RangeError, "cannot get the minimum of endless range with custom comparison method" if e.nil?
      raise RangeError, "cannot get the minimum of beginless range" if b.nil?
      return super
    end

    raise RangeError, "cannot get the minimum of beginless range" if b.nil?
    return b if e.nil?
    c = b <=> e
    return nil if c.nil? || c > 0
    return nil if c == 0 && exclude_end?
    b
  end

  # @frozen
  #: (?Integer?) ?{ (untyped, untyped) -> untyped } -> untyped
  def max n = nil, &blk
    b = self.begin
    e = self.end
    unless n.nil?
      n = coerce_count(n)
      raise ArgumentError, "negative size" if n < 0
      raise RangeError, "cannot get the maximum of endless range" if e.nil?
      if block_given?
        raise RangeError, "cannot get the maximum of beginless range with custom comparison method" if b.nil?
        return to_a.sort { |x, y| yield(y, x) }.first(n)
      end
      if b.nil?
        raise TypeError, "cannot iterate from NilClass" unless e.is_a?(Integer)
        start = exclude_end? ? e - 1 : e
        res = Primitive.rb_ary_new_capa(n)
        i = 0
        while i < n
          res << start - i
          i += 1
        end
        return res
      end
      if b.is_a?(Integer) && e.is_a?(Integer)
        last = exclude_end? ? e - 1 : e
        return [] if last < b
        len = last - b + 1
        count = len < n ? len : n
        res = Primitive.rb_ary_new_capa(count)
        i = 0
        while i < count
          res << last - i
          i += 1
        end
        return res
      end
      return to_a.reverse.first(n)
    end

    if block_given?
      raise RangeError, "cannot get the maximum of beginless range with custom comparison method" if b.nil?
      raise RangeError, "cannot get the maximum of endless range" if e.nil?
      return super
    end

    raise RangeError, "cannot get the maximum of endless range" if e.nil?
    if b.nil?
      if exclude_end?
        return e - 1 if e.is_a?(Integer)
        raise TypeError, "cannot exclude non Integer end value"
      end
      return e
    end
    c = b <=> e
    return nil if c.nil? || c > 0
    return nil if c == 0 && exclude_end?
    if exclude_end?
      if b.is_a?(Integer)
        return e - 1 if e.is_a?(Integer)
        raise TypeError, "cannot exclude non Integer end value"
      end
      raise TypeError, "cannot exclude end value with non Integer begin value" if e.is_a?(Integer)
      return super if b.respond_to?(:succ)
      raise TypeError, "cannot exclude non Integer end value"
    end
    e
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> [untyped, untyped]
  def minmax &block
    return super if block
    [min, max]
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> untyped } -> untyped
  def step *args, &block
    step_with(:step, args, &block)
  end

  # @frozen
  #: (untyped) -> Enumerator::ArithmeticSequence
  def % n
    step_with(:%, [n])
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> untyped
  def bsearch &block
    b = self.begin
    e = self.end
    if b.is_a?(Float) || e.is_a?(Float)
      return to_enum(:bsearch) if block.nil?
      low = float_bits(b.nil? ? -Float::INFINITY : Float(b))
      high = float_bits(e.nil? ? Float::INFINITY : Float(e))
      return bsearch_between(low, high, exclude_end?, true, &block)
    end
    if bsearch_integer?(b) && bsearch_integer?(e)
      return to_enum(:bsearch) if block.nil?
      return bsearch_between(Primitive.coerce_to(b, :int), Primitive.coerce_to(e, :int), exclude_end?, false, &block)
    end
    if bsearch_integer?(b) && e.nil?
      return to_enum(:bsearch) if block.nil?
      diff = 1
      while true
        mid = b + diff
        c = bsearch_check(yield(mid))
        return mid if c == 0
        return bsearch_between(Primitive.coerce_to(b, :int), Primitive.coerce_to(mid, :int), false, false, &block) if c < 0
        diff *= 2
        b = mid
      end
    end
    if b.nil? && bsearch_integer?(e)
      return to_enum(:bsearch) if block.nil?
      diff = -1
      while true
        mid = e + diff
        c = bsearch_check(yield(mid))
        return mid if c == 0
        return bsearch_between(Primitive.coerce_to(mid, :int), Primitive.coerce_to(e, :int), false, false, &block) if c > 0
        diff *= 2
        e = mid
      end
    end
    raise TypeError, "can't do binary search for #{b.class}"
  end

  #: (int) -> Integer
  private def coerce_count n
    return n if n.is_a?(Integer)
    unless Primitive.rb_respond_to(n, :to_int)
      raise TypeError, "no implicit conversion of #{n.class} into Integer"
    end
    res = n.to_int
    unless res.is_a?(Integer)
      raise TypeError, "can't convert #{n.class} into Integer (#{n.class}#to_int gives #{res.class})"
    end
    res
  end

  # The sign of a <=> result, raising when a and b don't compare.
  #: (untyped, untyped) -> Integer
  private def r_cmp a, b
    r_cmp_result(a <=> b, a, b)
  end

  #: (untyped, untyped, untyped) -> Integer
  private def r_cmp_result c, a, b
    Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, a, b)
  end

  # Like r_cmp, but values that don't compare give 2: greater than any sign.
  #: (untyped, untyped) -> Integer
  private def r_less a, b
    c = a <=> b
    return 2 if c.nil?
    r_cmp_result(c, a, b)
  end

  #: (untyped) -> bool
  private def linear? v
    v.is_a?(Numeric) || v.is_a?(Time)
  end

  #: (untyped) -> bool
  private def cover_value? val
    b = self.begin
    e = self.end
    return false unless b.nil? || r_less(b, val) <= 0
    e.nil? || r_less(val, e) <= (exclude_end? ? -1 : 0)
  end

  #: (untyped) -> bool
  private def cover_range? val
    b = self.begin
    e = self.end
    vb = val.begin
    ve = val.end
    return false if !e.nil? && ve.nil?
    return false if !b.nil? && vb.nil?
    return false if !vb.nil? && !ve.nil? && r_less(vb, ve) > (val.exclude_end? ? -1 : 0)
    return false if !vb.nil? && !cover_value?(vb)
    if !ve.nil? && !e.nil?
      c = e <=> ve
      return false if c.nil?
      cmp_end = r_cmp_result(c, e, ve)
    else
      cmp_end = r_less(e, ve)
    end
    return cmp_end >= 0 if exclude_end? == val.exclude_end?
    return cmp_end > 0 if exclude_end?
    return true if cmp_end >= 0
    val_max = begin
      val.max
    rescue TypeError
      nil
    end
    return false if val_max.nil?
    r_less(e, val_max) >= 0
  end

  #: (untyped, untyped, bool) -> bool
  private def empty_region? b, e, excl
    return false if b.nil? || e.nil?
    c = r_less(b, e)
    c > 0 || (excl && c == 0)
  end

  #: (untyped, untyped) -> untyped
  private def interval_size b, e
    Primitive.send(Enumerator::ArithmeticSequence, :create, b, e, 1, exclude_end?, nil, :step, nil, {}).size
  end

  #: () -> untyped
  private def reverse_size
    b = self.begin
    e = self.end
    raise TypeError, "can't iterate from #{e.class}" if e.nil?
    if b.is_a?(Integer)
      return interval_size(b, e) if e.is_a?(Numeric)
      raise TypeError, "can't iterate from #{e.class}"
    end
    if b.nil?
      return Float::INFINITY if e.is_a?(Integer)
      raise TypeError, "can't iterate from #{e.class}"
    end
    raise TypeError, "can't iterate from #{e.class}" unless b.respond_to?(:succ)
    nil
  end

  # Yields s and its successors until succ returns an empty String.
  #: (String) { (String) -> void } -> nil
  private def upto_endless s
    cur = s.dup
    while true
      nxt = cur.succ
      yield cur
      cur = nxt
      break if cur.empty?
    end
  end

  #: (Symbol, Array) ?{ (untyped) -> void } -> untyped
  private def step_with meth, args, &block
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    b = self.begin
    e = self.end
    b_num = b.is_a?(Numeric)
    e_num = e.is_a?(Numeric)
    if args.size == 1
      n = args[0]
    elsif b_num || b.is_a?(String) || b.is_a?(Symbol) || (b.nil? && e_num)
      n = 1
    else
      raise ArgumentError, "step is required for non-numeric ranges"
    end
    n_num = n.is_a?(Numeric)
    raise ArgumentError, "step can't be 0" if n_num && b_num && n == 0

    if block.nil?
      if n_num && ((b_num && (e.nil? || e_num)) || (b.nil? && e_num))
        return Primitive.send(Enumerator::ArithmeticSequence, :create, b, e, n, exclude_end?, self, meth, args, {})
      end
      raise ArgumentError, "#step for non-numeric beginless ranges is meaningless" if b.nil?
      return to_enum(meth, *args)
    end

    raise ArgumentError, "#step iteration for beginless ranges is meaningless" if b.nil?
    if b_num && n_num && (e.nil? || e_num)
      Primitive.send(Enumerator::ArithmeticSequence, :create, b, e, n, exclude_end?, nil, :step, nil, {}).each(&block)
    elsif (b.is_a?(String) || b.is_a?(Symbol)) && n.is_a?(Integer)
      # Every nth String from upto, starting with the first.
      sym = b.is_a?(Symbol)
      left = 1
      each_str = proc do |s|
        left -= 1
        if left == 0
          yield(sym ? s.to_sym : s)
          left = n
        end
      end
      if e.nil?
        upto_endless(b.to_s, &each_str)
      else
        b.to_s.upto(sym ? e.to_s : e, exclude_end?, &each_str)
      end
    elsif e.nil?
      v = b
      while true
        yield v
        v += n
      end
    elsif b_num && n_num && r_less(n, 0) < 0
      v = b
      if exclude_end?
        while r_less(e, v) < 0
          yield v
          v += n
        end
      else
        while (c = r_less(e, v)) <= 0
          yield v
          break if c == 0
          v += n
        end
      end
    elsif (dir = r_less(b, e)) == 0
      yield b unless exclude_end?
    elsif dir == r_less(b, b + n)
      # Walk while v stays on the same side of e that b started on.
      v = b
      if exclude_end?
        while r_less(v, e) == dir
          yield v
          v += n
        end
      else
        while (c = r_less(v, e)) == dir || c == 0
          yield v
          break if c == 0
          v += n
        end
      end
    end
    self
  end

  #: (untyped) -> bool
  private def bsearch_integer? v
    return true if v.is_a?(Integer)
    Primitive.rb_check_funcall(v, :integer?, false) ? true : false
  end

  # 0 when the block found its target, -1 to search lower (also for true),
  # 1 to search higher.
  #: (untyped) -> Integer
  private def bsearch_check v
    if Primitive.rb_builtin_is_fixnum(v)
      return Primitive.rb_builtin_fixsign(v)
    elsif v.equal?(true)
      return -1
    elsif !v
      return 1
    elsif v.is_a?(Numeric)
      return r_cmp(v, 0)
    end
    raise TypeError, "wrong argument type #{v.class} (must be numeric, true, false or nil)"
  end

  # Searches the half-open interval (low - 1, high], or (low - 1, high) when excl.
  # With float, low and high are float_bits of the ends.
  #: (Integer, Integer, bool, bool) { (untyped) -> untyped } -> untyped
  private def bsearch_between low, high, excl, float
    satisfied = nil
    high += 1 unless excl
    low -= 1
    while low + 1 < high
      mid = (low + high) >> 1
      val = float ? bits_float(mid) : mid
      r = yield(val)
      c = bsearch_check(r)
      return val if c == 0
      if c < 0
        satisfied = val if r.equal?(true)
        high = mid
      else
        low = mid
      end
    end
    satisfied
  end

  # A Float's bits as a signed Integer, ordered like the Floats. -0.0 maps to 0.
  #: (Float) -> Integer
  private def float_bits f
    i = [f.abs].pack("D").unpack1("q")
    f < 0 ? -i : i
  end

  #: (Integer) -> Float
  private def bits_float i
    return -[-i].pack("q").unpack1("D") if i < 0
    [i].pack("q").unpack1("D")
  end
end
