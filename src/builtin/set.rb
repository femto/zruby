#: [Elem]
class Set
  # @rbs!
  #   def add: (untyped) -> self
  #   def add?: (untyped) -> self?
  #   def include?: (untyped) -> bool
  #   def delete: (untyped) -> self
  #   def delete?: (untyped) -> self?
  #   def size: () -> Integer
  #   def empty?: () -> bool
  #   def clear: () -> self
  #   def to_a: () -> Array
  #   def compare_by_identity?: () -> bool

  # @frozen
  #: (*untyped) -> instance
  def self.[] *ary
    new ary
  end

  alias << add
  alias member? include?
  alias === include?
  alias length size

  # @frozen
  #: (?untyped) ?{ (untyped) -> untyped } -> void
  def initialize enum = nil, &block
    return if enum.nil?
    if block
      do_with_enum(enum) { |o| add(block.call(o)) }
    else
      merge(enum)
    end
  end

  # @frozen
  #: (*untyped) -> self
  def merge *enums
    modify_check "cannot add to set during iteration"
    enums.each do |enum|
      if enum.is_a?(Set)
        enum.each { |o| add(o) }
      else
        do_with_enum(enum) { |o| add(o) }
      end
    end
    self
  end

  # @frozen
  #: (untyped) -> self
  def subtract enum
    do_with_enum(enum) { |o| delete(o) }
    self
  end

  # @frozen
  #: (Set) -> self
  def initialize_copy orig
    raise TypeError, "initialize_copy should take same class object" unless self.class.equal?(orig.class)
    modify_check "cannot replace set during iteration"
    Primitive.rb_hash_initialize_copy(self, orig)
  end

  # @frozen
  #: (untyped) -> self
  def replace enum
    modify_check "cannot replace set during iteration"
    if enum.is_a?(Set)
      Primitive.rb_hash_initialize_copy(self, enum)
    else
      ary = []
      do_with_enum(enum) { |o| ary << o }
      clear
      ary.each { |o| add(o) }
    end
    self
  end

  # @frozen
  #: () ?{ (untyped) -> void } -> self
  def each
    return size_enum(:each) unless block_given?
    Primitive.rb_set_iter_lev(self, 1)
    begin
      bound = Primitive.rb_hash_entry_bound(self)
      rebuilds = Primitive.rb_hash_rebuilds(self)
      i = 0
      while (at = Primitive.rb_hash_entry_next(self, i, bound, rebuilds))
        i = at.saturating_succ
        yield Primitive.rb_hash_entry_key(self, at)
      end
    ensure
      Primitive.rb_set_iter_lev(self, -1)
    end
    self
  end

  # @frozen
  #: () -> self
  def compare_by_identity
    modify_check "compare_by_identity during iteration"
    return self if compare_by_identity?
    Primitive.rb_set_compare_by_identity(self)
  end

  # @frozen
  #: () { (untyped) -> untyped } -> self
  def map!
    return size_enum(:map!) unless block_given?
    set = self.class.new
    each { |o| set.add(yield(o)) }
    replace(set)
  end

  alias collect! map!

  # @frozen
  #: () { (untyped) -> boolish } -> self
  def delete_if
    return size_enum(:delete_if) unless block_given?
    select { |o| yield(o) }.each { |o| delete(o) }
    self
  end

  # @frozen
  #: () { (untyped) -> boolish } -> self?
  def reject!
    return size_enum(:reject!) unless block_given?
    n = size
    delete_if { |o| yield(o) }
    size == n ? nil : self
  end

  # @frozen
  #: () { (untyped) -> boolish } -> self
  def keep_if
    return size_enum(:keep_if) unless block_given?
    reject { |o| yield(o) }.each { |o| delete(o) }
    self
  end

  # @frozen
  #: () { (untyped) -> boolish } -> self?
  def select!
    return size_enum(:select!) unless block_given?
    n = size
    keep_if { |o| yield(o) }
    size == n ? nil : self
  end

  alias filter! select!

  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal?(other)
    return false unless other.is_a?(Set)
    return false unless size == other.size
    return false unless compare_by_identity? == other.compare_by_identity?
    all? { |o| other.include?(o) }
  end

  alias eql? ==

  # @frozen
  #: () -> Integer
  def hash
    h = size
    each { |o| h ^= o.hash }
    h
  end

  # @frozen
  #: (Set) -> bool
  def subset? set
    raise ArgumentError, "value must be a set" unless set.is_a?(Set)
    return false if size > set.size
    all? { |o| set.include?(o) }
  end

  alias <= subset?

  # @frozen
  #: (Set) -> bool
  def proper_subset? set
    raise ArgumentError, "value must be a set" unless set.is_a?(Set)
    return false if size >= set.size
    all? { |o| set.include?(o) }
  end

  alias < proper_subset?

  # @frozen
  #: (Set) -> bool
  def superset? set
    raise ArgumentError, "value must be a set" unless set.is_a?(Set)
    set.subset?(self)
  end

  alias >= superset?

  # @frozen
  #: (Set) -> bool
  def proper_superset? set
    raise ArgumentError, "value must be a set" unless set.is_a?(Set)
    set.proper_subset?(self)
  end

  alias > proper_superset?

  # @frozen
  #: (untyped) -> Integer?
  def <=> set
    return nil unless set.is_a?(Set)
    case size <=> set.size
    when -1 then return -1 if proper_subset?(set)
    when 0 then return 0 if subset?(set)
    when 1 then return 1 if proper_superset?(set)
    end
    nil
  end

  # @frozen
  #: (untyped) -> bool
  def intersect? set
    case set
    when Set
      if size < set.size
        any? { |o| set.include?(o) }
      else
        set.any? { |o| include?(o) }
      end
    when Enumerable
      set.any? { |o| include?(o) }
    else
      raise ArgumentError, "value must be enumerable"
    end
  end

  # @frozen
  #: (untyped) -> bool
  def disjoint? set
    !intersect?(set)
  end

  # @frozen
  #: (untyped) -> Set
  def | enum
    # `enum` can hold anything, whatever this set is bound with.
    Primitive.rb_set_drop_type(dup).merge(enum)
  end

  alias + |
  alias union |

  # @frozen
  #: (untyped) -> Set
  def & enum
    n = self.class.new
    if enum.is_a?(Set)
      if enum.size < size
        enum.each { |o| n.add(o) if include?(o) }
      else
        each { |o| n.add(o) if enum.include?(o) }
      end
    else
      do_with_enum(enum) { |o| n.add(o) if include?(o) }
    end
    n
  end

  alias intersection &

  # @frozen
  #: (untyped) -> Set
  def - enum
    dup.subtract(enum)
  end

  alias difference -

  # @frozen
  #: (untyped) -> Set
  def ^ enum
    n = self.class.new
    n.compare_by_identity if compare_by_identity?
    seen = Set.new
    seen.compare_by_identity if compare_by_identity?
    do_with_enum(enum) { |o| seen.add(o) }
    each { |o| n.add(o) unless seen.include?(o) }
    seen.each { |o| n.add(o) unless include?(o) }
    n
  end

  # @frozen
  #: () { (untyped) -> untyped } -> Hash[untyped, Set]
  def classify
    return size_enum(:classify) unless block_given?
    h = {}
    each do |i|
      k = yield(i)
      (h[k] ||= self.class.new).add(i)
    end
    h
  end

  # @frozen
  #: () { (untyped) -> untyped } -> Set
  def divide &func
    return size_enum(:divide) unless func
    if func.arity == 2
      items = to_a
      n = items.size
      parent = Array.new(n) { |i| i }
      find = ->(x) {
        while parent[x] != x
          parent[x] = parent[parent[x]]
          x = parent[x]
        end
        x
      }
      i = 0
      while i < n
        j = 0
        while j < n
          if i != j && func.call(items[i], items[j])
            ri = find.call(i)
            rj = find.call(j)
            parent[ri] = rj if ri != rj
          end
          j += 1
        end
        i += 1
      end
      groups = {}
      i = 0
      while i < n
        r = find.call(i)
        unless groups.key?(r)
          s = self.class.new
          s.compare_by_identity if compare_by_identity?
          groups[r] = s
        end
        groups[r].add(items[i])
        i += 1
      end
      set = self.class.new
      groups.each_value { |v| set.add(v) }
      return set
    end
    set = self.class.new
    classify(&func).each_value { |v| set.add(v) }
    set
  end

  # @frozen
  #: () -> Set
  def flatten
    n = self.class.new
    flatten_merge(n)
    n
  end

  # @frozen
  #: () -> self?
  def flatten!
    replace(flatten) if any? { |o| o.is_a?(Set) }
  end

  # @frozen
  #: (?String?) -> String
  def join separator = nil
    to_a.join(separator)
  end

  # @frozen
  #: () -> String
  def inspect
    return "Set[...]" unless Primitive.rb_recursion_push(:inspect, self, nil)
    begin
      out = "Set["
      first = true
      each do |item|
        out = out + ", " unless first
        out = out + item.inspect
        first = false
      end
      out + "]"
    ensure
      Primitive.rb_recursion_pop(:inspect, self, nil)
    end
  end

  alias to_s inspect

  private

  #: (String) -> void
  def modify_check iterating_message
    Primitive.rb_check_frozen(self)
    raise RuntimeError, iterating_message if Primitive.rb_set_iter_lev(self, 0) > 0
  end

  #: (untyped) { (untyped) -> void } -> void
  def do_with_enum enum, &block
    if enum.respond_to?(:each_entry)
      enum.each_entry(&block)
    elsif enum.respond_to?(:each)
      enum.each { |*o| block.call(o.size == 1 ? o[0] : o) }
    else
      raise ArgumentError, "value must be enumerable"
    end
  end

  # @frozen
  #: (Symbol) -> Enumerator
  def size_enum name
    to_enum(name) { size }
  end

  protected

  #: (Set, ?Set) -> Set
  def flatten_merge set, seen = Set.new
    each do |e|
      if e.is_a?(Set)
        raise ArgumentError, "tried to flatten recursive Set" if seen.include?(e.object_id)
        seen.add(e.object_id)
        e.flatten_merge(set, seen)
        seen.delete(e.object_id)
      else
        set.add(e)
      end
    end
    set
  end
end
