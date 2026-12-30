# frozen_string_literal: true

module Enumerable
  # @frozen
  #: (*untyped, **untyped) -> Array
  def to_a *args, **kwargs
    out = []
    each(*args, **kwargs) { |item, argc| Primitive.pack_args; out << item; nil }
    out
  end

  # @frozen
  #: () -> Hash[untyped, untyped]
  #: () { (untyped) -> [untyped, untyped] } -> Hash[untyped, untyped]
  def to_h
    h = {}
    has_block = block_given?
    each do |item, argc|
      Primitive.pack_args
      item = yield item if has_block
      pair = Array.try_convert(item)
      raise TypeError, "wrong element type #{item.class} (expected array)" unless pair
      raise ArgumentError, "element has wrong array length (expected 2, was #{pair.length})" unless pair.length.equal?(2)
      h[pair[0]] = pair[1]
    end
    h
  end

  # @frozen
  #: () ?{ (untyped) -> void } -> (self | Enumerator)
  def reverse_each
    return to_enum(:reverse_each) { enum_size } unless block_given?
    to_a.reverse_each { |item| yield item }
    self
  end

  # @frozen
  #: () ?{ (untyped, Integer) -> void } -> untyped
  def each_with_index
    return to_enum(:each_with_index) { enum_size } unless block_given?
    i = 0
    each do |item, argc|
      Primitive.pack_args
      yield item, i
      i = i.saturating_succ
    end
    self
  end

  # @frozen
  #: (untyped) ?{ (untyped, untyped) -> void } -> untyped
  def each_with_object memo
    return to_enum(:each_with_object, memo) { enum_size } unless block_given?
    each { |item, argc| Primitive.pack_args; yield item, memo }
    memo
  end

  # @frozen
  #: (untyped) ?{ (untyped) -> untyped } -> Array
  def grep pattern
    out = []
    each do |item, argc|
      Primitive.pack_args
      out << (block_given? ? yield(item) : item) if pattern === item
    end
    out
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> boolish } -> fix
  def count *args
    n = 0
    if args.length > 0
      warn "warning: given block not used" if block_given?
      each { |item, argc| Primitive.pack_args; n = n.saturating_succ if item == args[0] }
    elsif block_given?
      each { |item, argc| Primitive.pack_args; n = n.saturating_succ if (argc.equal?(1) ? yield(item) : yield(*item)) }
    else
      each { |_, argc| Primitive.pack_args; n = n.saturating_succ }
    end
    n
  end

  # @frozen
  #: (untyped) -> bool
  def include? item
    each { |elem, argc| Primitive.pack_args; return true if elem == item }
    false
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> untyped
  def find ifnone = (no_ifnone = true; nil)
    return no_ifnone ? to_enum(:find) : to_enum(:find, ifnone) unless block_given?
    each { |item, argc| Primitive.pack_args; return item if yield item }
    nil.equal?(ifnone) ? nil : ifnone.call
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> boolish } -> untyped
  def find_index *args
    i = 0
    if args.length > 0
      each do |item, argc|
        Primitive.pack_args
        return i if item == args[0]
        i = i.saturating_succ
      end
    else
      each do |item, argc|
        Primitive.pack_args
        return i if (argc.equal?(1) ? yield(item) : yield(*item))
        i = i.saturating_succ
      end
    end
    nil
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def map
    return to_enum(:map) { enum_size } unless block_given?
    out = []
    each { |item, argc| Primitive.pack_args; out << (argc.equal?(1) ? yield(item) : yield(*item)) }
    out
  end

  # One level of flattening, as in CRuby: an Array the block answers spreads,
  # anything else is pushed whole.
  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def flat_map
    return to_enum(:flat_map) { enum_size } unless block_given?
    out = []
    each do |item, argc|
      Primitive.pack_args
      result = (argc.equal?(1) ? yield(item) : yield(*item))
      if (ary = Array.try_convert(result))
        ary.each { |elem| out << elem }
      else
        out << result
      end
    end
    out
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def select
    return to_enum(:select) { enum_size } unless block_given?
    out = []
    each { |item, argc| Primitive.pack_args; out << item if yield item }
    out
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def reject
    return to_enum(:reject) { enum_size } unless block_given?
    out = []
    each { |item, argc| Primitive.pack_args; out << item unless yield item }
    out
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def filter_map
    return to_enum(:filter_map) { enum_size } unless block_given?
    out = []
    each do |item, argc|
      Primitive.pack_args
      result = (argc.equal?(1) ? yield(item) : yield(*item))
      out << result if result
    end
    out
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> bool
  def any? pattern = no_pat = true
    if !no_pat
      warn "given block not used" if block_given?
      each { |item, argc| Primitive.pack_args; return true if pattern === item }
    elsif block_given?
      each { |item, argc| Primitive.pack_args; return true if (argc.equal?(1) ? yield(item) : yield(*item)) }
    else
      # Without a block an element stands for itself, so the test is truthiness.
      each { |item, argc| Primitive.pack_args; return true if item }
    end
    false
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> bool
  def all? pattern = no_pat = true
    if !no_pat
      warn "given block not used" if block_given?
      each { |item, argc| Primitive.pack_args; return false unless pattern === item }
    elsif block_given?
      each { |item, argc| Primitive.pack_args; return false unless (argc.equal?(1) ? yield(item) : yield(*item)) }
    else
      each { |item, argc| Primitive.pack_args; return false unless item }
    end
    true
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> bool
  def none? pattern = no_pat = true
    if !no_pat
      warn "given block not used" if block_given?
      each { |item, argc| Primitive.pack_args; return false if pattern === item }
    elsif block_given?
      each { |item, argc| Primitive.pack_args; return false if (argc.equal?(1) ? yield(item) : yield(*item)) }
    else
      each { |item, argc| Primitive.pack_args; return false if item }
    end
    true
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> boolish } -> bool
  def one? pattern = no_pat = true
    n = 0
    if !no_pat
      warn "given block not used" if block_given?
      each do |item, argc|
        Primitive.pack_args
        next unless pattern === item
        n = n.saturating_succ
        return false if n > 1
      end
    elsif block_given?
      each do |item, argc|
        Primitive.pack_args
        next unless (argc.equal?(1) ? yield(item) : yield(*item))
        n = n.saturating_succ
        return false if n > 1
      end
    else
      each do |item, argc|
        Primitive.pack_args
        next unless item
        n = n.saturating_succ
        return false if n > 1
      end
    end
    n.equal? 1
  end

  # `inject`, `inject(init)`, `inject(sym)` and `inject(init, sym)`. A lone
  # argument is the initial value when there is a block and the operator symbol
  # when there is not, which is how CRuby's `enum_inject` reads its arguments.
  # @frozen
  #: (*untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def inject *args
    if args.length > 1
      memo = args[0]
      sym = args[1]
    elsif args.length.equal? 1
      if block_given?
        memo = args[0]
        sym = nil
      else
        memo = nil
        sym = args[0]
      end
    else
      memo = nil
      sym = nil
    end

    # No initial value means the first element becomes one rather than being
    # folded in, so the fold has to know whether it has seen anything yet.
    started = args.length > 1 || (args.length.equal?(1) && block_given?)
    each do |item, argc|
      Primitive.pack_args
      if started
        memo = sym.nil? ? yield(memo, item) : memo.send(sym, item)
      else
        memo = item
        started = true
      end
    end
    memo
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> untyped } -> untyped
  def sum init = 0
    # CRuby's enum_sum, the same as Array#sum: exact for Integers and
    # Rationals, Kahan-Babuska compensated from the first Float on.
    v = init
    float = v.is_a?(Float)
    f = float ? v : 0.0
    c = 0.0
    has_block = block_given?
    each do |item, argc|
      Primitive.pack_args
      e = has_block ? yield(item) : item
      if !float && e.is_a?(Float) && (v.is_a?(Integer) || v.is_a?(Rational))
        float = true
        f = v.to_f
      end
      if !float
        v = v + e
      elsif e.is_a?(Float) || e.is_a?(Integer) || e.is_a?(Rational)
        x = e.to_f
        if f.nan?
        elsif x.nan?
          f = x
        elsif x.infinite?
          f = f.infinite? && (x > 0) != (f > 0) ? Float::NAN : x
        elsif !f.infinite?
          t = f + x
          c += f.abs >= x.abs ? (f - t) + x : (x - t) + f
          f = t
        end
      else
        float = false
        v = f + e
      end
    end
    float ? f + c : v
  end

  # @frozen
  #: (?untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def max n = nil
    unless n.nil?
      n = Primitive.coerce_to(n, :long)
      ::Kernel.raise ArgumentError, "negative size (#{n})" if n < 0
      return [] if n == 0
      sorted = block_given? ? __sort_items { |a, b| yield a, b } : __sort_items
      return sorted.reverse.first(n)
    end
    best = nil
    seen = false
    if block_given?
      each do |item, argc|
        Primitive.pack_args
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(yield(item, best), item, best), item, best)
          best = item if c > 0
        else
          best = item
          seen = true
        end
      end
    else
      each do |item, argc|
        Primitive.pack_args
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(item <=> best, item, best), item, best)
          best = item if c > 0
        else
          best = item
          seen = true
        end
      end
    end
    best
  end

  # @frozen
  #: (?untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def min n = nil
    unless n.nil?
      n = Primitive.coerce_to(n, :long)
      ::Kernel.raise ArgumentError, "negative size (#{n})" if n < 0
      return [] if n == 0
      sorted = block_given? ? __sort_items { |a, b| yield a, b } : __sort_items
      return sorted.first(n)
    end
    best = nil
    seen = false
    if block_given?
      each do |item, argc|
        Primitive.pack_args
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(yield(item, best), item, best), item, best)
          best = item if c < 0
        else
          best = item
          seen = true
        end
      end
    else
      each do |item, argc|
        Primitive.pack_args
        if seen
          c = Primitive.rb_cmpint(Primitive.rb_ensure_cmp(item <=> best, item, best), item, best)
          best = item if c < 0
        else
          best = item
          seen = true
        end
      end
    end
    best
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> [untyped, untyped]
  def minmax
    lo = nil
    hi = nil
    seen = false
    if block_given?
      each do |item, argc|
        Primitive.pack_args
        if seen
          lo = item if Primitive.rb_cmpint(Primitive.rb_ensure_cmp(yield(item, lo), item, lo), item, lo) < 0
          hi = item if Primitive.rb_cmpint(Primitive.rb_ensure_cmp(yield(item, hi), item, hi), item, hi) > 0
        else
          lo = item
          hi = item
          seen = true
        end
      end
    else
      each do |item, argc|
        Primitive.pack_args
        if seen
          lo = item if Primitive.rb_cmpint(Primitive.rb_ensure_cmp(item <=> lo, item, lo), item, lo) < 0
          hi = item if Primitive.rb_cmpint(Primitive.rb_ensure_cmp(item <=> hi, item, hi), item, hi) > 0
        else
          lo = item
          hi = item
          seen = true
        end
      end
    end
    [lo, hi]
  end

  # @frozen
  #: (?Integer?) ?{ (untyped) -> untyped } -> (untyped | Enumerator)
  def min_by n = nil
    return to_enum(:min_by, n) { enum_size } unless block_given?
    return __sort_items_by { |x| yield x }.first(n) unless n.nil?
    best = nil
    best_key = nil
    seen = false
    each do |item, argc|
      Primitive.pack_args
      key = yield(item)
      if !seen || Primitive.rb_cmpint(Primitive.rb_ensure_cmp(key <=> best_key, key, best_key), key, best_key) < 0
        best = item
        best_key = key
        seen = true
      end
    end
    best
  end

  # @frozen
  #: (?Integer?) ?{ (untyped) -> untyped } -> (untyped | Enumerator)
  def max_by n = nil
    return to_enum(:max_by, n) { enum_size } unless block_given?
    return __sort_items_by { |x| yield x }.reverse.first(n) unless n.nil?
    best = nil
    best_key = nil
    seen = false
    each do |item, argc|
      Primitive.pack_args
      key = yield(item)
      if !seen || Primitive.rb_cmpint(Primitive.rb_ensure_cmp(key <=> best_key, key, best_key), key, best_key) > 0
        best = item
        best_key = key
        seen = true
      end
    end
    best
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> ([untyped, untyped] | Enumerator)
  def minmax_by
    return to_enum(:minmax_by) { enum_size } unless block_given?
    lo = nil
    hi = nil
    lo_key = nil
    hi_key = nil
    seen = false
    each do |item, argc|
      Primitive.pack_args
      key = yield(item)
      if seen
        if Primitive.rb_cmpint(Primitive.rb_ensure_cmp(key <=> lo_key, key, lo_key), key, lo_key) < 0
          lo = item
          lo_key = key
        end
        if Primitive.rb_cmpint(Primitive.rb_ensure_cmp(key <=> hi_key, key, hi_key), key, hi_key) > 0
          hi = item
          hi_key = key
        end
      else
        lo = item
        hi = item
        lo_key = key
        hi_key = key
        seen = true
      end
    end
    [lo, hi]
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Array | Enumerator)
  def sort_by &block
    return to_enum(:sort_by) { enum_size } unless block_given?
    __sort_items_by(&block)
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> Integer } -> Array
  def sort &block
    __sort_items(&block)
  end

  # @frozen
  #: (*untyped) -> untyped
  def first *args
    if args.length.equal? 0
      each { |item, argc| Primitive.pack_args; return item }
      return nil
    end

    n = args[0]
    out = []
    return out if n <= 0
    each do |item, argc|
      Primitive.pack_args
      out << item
      return out if out.length >= n
    end
    out
  end

  # @frozen
  #: (Integer) -> Array
  def take n
    n = Primitive.coerce_to(n, :int)
    ::Kernel.raise ArgumentError, "attempt to take negative size" if n < 0
    first(n)
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def partition
    return to_enum(:partition) { enum_size } unless block_given?
    yes = []
    no = []
    each do |item, argc|
      Primitive.pack_args
      if yield item
        yes << item
      else
        no << item
      end
    end
    [yes, no]
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Hash | Enumerator)
  def group_by
    return to_enum(:group_by) { enum_size } unless block_given?
    out = {}
    each do |item, argc|
      Primitive.pack_args
      key = yield item
      out[key] ||= []
      out[key] << item
    end
    out
  end

  # @frozen
  #: (?untyped) -> Hash
  def tally hash = no_hash = true
    if no_hash
      out = {}
    else
      out = Primitive.coerce_to(hash, :hash)
      Primitive.rb_check_frozen(out)
    end
    each do |item, argc|
      Primitive.pack_args
      # Not `out[item]`, which would count from the Hash's default. A subclass's own
      # `[]=` isn't called either.
      count = Primitive.rb_hash_aref_raw(out, item, 0)
      unless ::Integer === count
        raise TypeError, "wrong argument type #{count.nil? ? "nil" : count.class} (expected Integer)"
      end
      Primitive.rb_hash_aset_raw(out, item, count.succ)
    end
    out
  end

  # @frozen
  #: (untyped) ?{ (Array) -> void } -> untyped
  def each_slice n
    n = Primitive.coerce_to(n, :long)
    raise ArgumentError, "invalid slice size" if n <= 0
    return to_enum(:each_slice, n) { (s = enum_size) && (s + n - 1) / n } unless block_given?
    group = []
    each do |item, argc|
      Primitive.pack_args
      Primitive.static(Array, group) << item
      if Primitive.static(Array, group).length >= n
        yield group
        group = []
      end
    end
    yield group if group.length > 0
    self
  end

  # @frozen
  #: (untyped) ?{ (Array) -> void } -> untyped
  def each_cons n
    n = Primitive.coerce_to(n, :long)
    raise ArgumentError, "invalid size" if n <= 0
    return to_enum(:each_cons, n) { (s = enum_size) && [s - n + 1, 0].max } unless block_given?
    window = []
    each do |item, argc|
      Primitive.pack_args
      window << item
      window.shift if window.length > n
      yield window.dup if window.length.equal? n
    end
    self
  end

  alias collect map
  alias collect_concat flat_map
  alias detect find
  alias entries to_a
  alias filter select
  alias find_all select
  alias member? include?
  alias reduce inject
  private

  # What a blockless call's Enumerator reports as its size.
  # @frozen
  #: () -> Integer?
  def enum_size
    respond_to?(:size) ? size : nil
  end

  # `sort` for the methods here that sort, so a class's own `sort` doesn't change them.
  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> Array
  def __sort_items &block
    vals = []
    each do |item, argc|
      Primitive.pack_args
      vals << item
    end
    Primitive.rb_ary_sort(vals, block)
  end

  # The same for `sort_by`.
  # @frozen
  #: () { (untyped) -> untyped } -> Array
  def __sort_items_by
    if Primitive.rb_builtin_is_array(self) && Primitive.rb_builtin_method_p(self, ::Array, :each)
      a_keys = []
      a_vals = []
      i = 0
      while i < length
        item = self[i]
        a_keys << yield(item)
        a_vals << item
        i = i.saturating_succ
      end
      return Primitive.rb_ary_sort_by(a_keys, a_vals)
    end
    keys = []
    vals = []
    each do |item, argc|
      Primitive.pack_args
      keys << yield(item)
      vals << item
    end
    Primitive.rb_ary_sort_by(keys, vals)
  end
end

# `each` plus this module is the whole contract, and all of these have `each`.
# Hash's pairs ride on `Hash#each` packing them for a one-parameter block.
class Array
  include Enumerable
end

class Set
  include Enumerable
end

module Enumerable
  # @frozen
  #: (?Class, *untyped) ?{ (untyped) -> untyped } -> Set
  def to_set klass = Set, *args, &block
    klass.new(self, *args, &block)
  end

  # @frozen
  #: () -> Array
  def compact
    out = []
    each do |item, argc|
      Primitive.pack_args
      out << item unless item.nil?
    end
    out
  end

  # @frozen
  #: (untyped) ?{ (untyped) -> untyped } -> Array
  def grep_v pattern
    out = []
    each do |item, argc|
      Primitive.pack_args
      out << (block_given? ? yield(item) : item) unless pattern === item
    end
    out
  end

  # @frozen
  #: (untyped) -> Array
  def drop n
    n = Primitive.coerce_to(n, :long)
    ::Kernel.raise ArgumentError, "attempt to drop negative size" if n < 0
    out = []
    each do |item, argc|
      Primitive.pack_args
      if n > 0
        n -= 1
      else
        out << item
      end
    end
    out
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def drop_while
    return to_enum(:drop_while) unless block_given?
    out = []
    dropping = true
    each do |item, argc|
      Primitive.pack_args
      if dropping && (argc.equal?(1) ? yield(item) : yield(*item))
        next
      end
      dropping = false
      out << item
    end
    out
  end

  # @frozen
  #: () ?{ (untyped) -> boolish } -> (Array | Enumerator)
  def take_while
    return to_enum(:take_while) unless block_given?
    out = []
    each do |item, argc|
      Primitive.pack_args
      break unless (argc.equal?(1) ? yield(item) : yield(*item))
      out << item
    end
    out
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> Array
  def uniq
    seen = {}
    out = []
    has_block = block_given?
    each do |item, argc|
      Primitive.pack_args
      key = has_block ? (argc.equal?(1) ? yield(item) : yield(*item)) : item
      unless seen.key?(key)
        seen[key] = true
        out << item
      end
    end
    out
  end

  # @frozen
  #: (*untyped) ?{ (Array) -> untyped } -> Array?
  def zip *others
    iters = zip_convert_args(others).map { |sp| Primitive.rb_builtin_is_array(sp) ? sp : sp.to_enum(:each) }
    has_block = block_given?
    out = has_block ? nil : []
    i = 0
    each do |item, argc|
      Primitive.pack_args
      row = zip_build_row(item, iters, i)
      i += 1
      if has_block
        yield row
      else
        out << row
      end
    end
    out
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> untyped } -> untyped
  def cycle *args
    ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    unless block_given?
      return to_enum(:cycle, *args) do
        infinite = args.empty? || args[0].nil?
        c = infinite ? 0 : Primitive.coerce_to(args[0], :long)
        s = enum_size
        if s.nil?
          nil
        elsif infinite
          s == 0 ? 0 : Float::INFINITY
        else
          c <= 0 ? 0 : s * c
        end
      end
    end
    infinite = args.empty? || args[0].nil?
    unless infinite
      count = Primitive.coerce_to(args[0], :long)
      return nil if count <= 0
    end
    cache = []
    each do |item, argc|
      Primitive.pack_args
      cache << item
      yield item
    end
    return nil if cache.empty?
    if infinite
      while true
        cache.each { |item| yield item }
      end
    else
      (count - 1).times { cache.each { |item| yield item } }
    end
    nil
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> void } -> untyped
  def each_entry *args
    return to_enum(:each_entry, *args) { enum_size } unless block_given?
    each(*args) { |item, argc| Primitive.pack_args; yield item }
    self
  end

  # @frozen
  #: () -> Enumerator::Lazy
  def lazy
    Primitive.send Enumerator::Lazy, :from_enumerable, self
  end

  # @frozen
  #: (*untyped) -> Enumerator::Chain
  def chain *enums
    Enumerator::Chain.new(self, *enums)
  end

  # @frozen
  #: () { (untyped, untyped) -> boolish } -> Enumerator
  def chunk_while &block
    ::Kernel.raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    enumerable = self
    Enumerator.new do |yielder|
      chunk = nil
      prev = nil
      enumerable.each do |item, argc|
        Primitive.pack_args
        if chunk.nil?
          chunk = [item]
        elsif block.call(prev, item)
          chunk << item
        else
          yielder << chunk
          chunk = [item]
        end
        prev = item
      end
      yielder << chunk unless chunk.nil?
    end
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> boolish } -> Enumerator
  def slice_before *args, &block
    if block.nil?
      ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1)" unless args.size.equal?(1)
      pattern = args[0]
      has_pattern = true
    else
      ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)" unless args.empty?
      has_pattern = false
    end
    enumerable = self
    Enumerator.new do |yielder|
      chunk = nil
      enumerable.each do |item, argc|
        Primitive.pack_args
        matched = has_pattern ? (pattern === item) : block.call(item)
        if chunk.nil?
          chunk = [item]
        elsif matched
          yielder << chunk
          chunk = [item]
        else
          chunk << item
        end
      end
      yielder << chunk unless chunk.nil?
    end
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> boolish } -> Enumerator
  def slice_after *args, &block
    if block.nil?
      ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1)" unless args.size.equal?(1)
      pattern = args[0]
      has_pattern = true
    else
      ::Kernel.raise ArgumentError, "both pattern and block are given" unless args.empty?
      has_pattern = false
    end
    enumerable = self
    Enumerator.new do |yielder|
      chunk = []
      enumerable.each do |item, argc|
        Primitive.pack_args
        chunk << item
        if (has_pattern ? (pattern === item) : block.call(item))
          yielder << chunk
          chunk = []
        end
      end
      yielder << chunk unless chunk.empty?
    end
  end

  # @frozen
  #: () { (untyped, untyped) -> boolish } -> Enumerator
  def slice_when &block
    ::Kernel.raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    enumerable = self
    Enumerator.new do |yielder|
      chunk = nil
      prev = nil
      enumerable.each do |item, argc|
        Primitive.pack_args
        if chunk.nil?
          chunk = [item]
        elsif block.call(prev, item)
          yielder << chunk
          chunk = [item]
        else
          chunk << item
        end
        prev = item
      end
      yielder << chunk unless chunk.nil?
    end
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> Enumerator
  def chunk &block
    return to_enum(:chunk) { enum_size } if block.nil?
    enumerable = self
    Enumerator.new do |yielder|
      prev_value = nil
      prev_elts = nil
      enumerable.each do |item, argc|
        Primitive.pack_args
        v = block.call(item)
        if v.equal?(:_alone)
          unless prev_elts.nil?
            yielder << [prev_value, prev_elts]
            prev_value = nil
            prev_elts = nil
          end
          yielder << [v, [item]]
        elsif v.nil? || v.equal?(:_separator)
          unless prev_elts.nil?
            yielder << [prev_value, prev_elts]
            prev_value = nil
            prev_elts = nil
          end
        elsif v.is_a?(Symbol) && v.name.getbyte(0) == 95
          raise RuntimeError, "symbols beginning with an underscore are reserved"
        elsif prev_elts.nil?
          prev_value = v
          prev_elts = [item]
        elsif prev_value == v
          prev_elts << item
        else
          yielder << [prev_value, prev_elts]
          prev_value = v
          prev_elts = [item]
        end
      end
      yielder << [prev_value, prev_elts] unless prev_elts.nil?
    end
  end

  private

  # @frozen
  #: (Array) -> Array
  def zip_convert_args others
    others.map do |o|
      if (ary = Array.try_convert(o))
        ary
      elsif o.respond_to?(:each)
        o
      else
        ::Kernel.raise TypeError, "wrong argument type #{o.class} (must respond to :each)"
      end
    end
  end

  # @frozen
  #: (untyped, Array, Integer) -> Array
  def zip_build_row item, iters, idx
    row = [item]
    j = 0
    while j < iters.size
      it = iters[j]
      if Primitive.rb_builtin_is_array(it)
        row << it[idx]
      else
        begin
          row << it.next
        rescue StopIteration
          row << nil
        end
      end
      j += 1
    end
    row
  end
end

class Range
  include Enumerable
end

class Hash
  include Enumerable
end
