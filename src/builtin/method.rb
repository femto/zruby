class Method
  # @rbs!
  #   def call: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def `()`: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def []: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def ===: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def arity: () -> Integer
  #   def name: () -> Symbol
  #   def owner: () -> Module
  #   def receiver: () -> untyped
  #   def parameters: () -> Array
  #   def source_location: () -> Array?
  #   def ==: (untyped) -> bool
  #   def eql?: (untyped) -> bool
  #   def hash: () -> Integer
  #   def unbind: () -> UnboundMethod

  # @frozen
  #: () -> Proc
  def to_proc
    m = self
    pr = lambda { |*args, **kw, &block| m.call(*args, **kw, &block) }
    Primitive.rb_setiv(pr, :__method__, m)
    pr
  end

  # @frozen
  #: (untyped) -> Proc
  def >> callable
    to_proc >> callable
  end

  # @frozen
  #: (untyped) -> Proc
  def << callable
    to_proc << callable
  end

  # @frozen
  #: (?untyped) -> Proc
  def curry arity = nil
    to_proc.curry(arity)
  end

  # @frozen
  #: () -> String
  def to_s
    klass = Primitive.rb_method_klass(self)
    owner = Primitive.rb_method_body_owner(self)
    origin = klass.name
    if !klass.equal?(owner)
      origin = origin + "(" + owner.name + ")"
    end
    "#<Method: " + origin + "#" + name.to_s + ">"
  end

  # @frozen
  #: () -> String
  def inspect
    to_s
  end
end

class Proc
  # @rbs!
  #   def call: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def `()`: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def []: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def yield: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def ===: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def lambda?: () -> bool
  #   def ==: (untyped) -> bool
  #   def eql?: (untyped) -> bool
  #   def hash: () -> Integer
  #   def refined: (*Module) -> Proc

  # @frozen
  #: () -> self
  def to_proc
    self
  end

  # @frozen
  #: () -> self
  def dup
    d = Primitive.rb_proc_dup self
    Primitive.rb_obj_init_copy d, self
    Primitive.send d, :initialize_dup, self
    d
  end

  # @frozen
  #: (?freeze: bool?) -> self
  def clone freeze: nil
    raise ArgumentError, "unexpected value for freeze: #{freeze.class}" unless freeze.nil? || freeze == true || freeze == false
    d = Primitive.rb_proc_dup self
    Primitive.rb_obj_init_copy d, self
    Primitive.rb_obj_clone_singleton_class d, self
    if freeze.nil?
      Primitive.send d, :initialize_clone, self
    else
      Primitive.send d, :initialize_clone, self, freeze: freeze
    end
    d.freeze if freeze == true || (freeze.nil? && frozen?)
    d
  end

  # @frozen
  #: (untyped) -> Proc
  def >> callable
    Primitive.send(Proc, :check_callable, callable)
    Primitive.send(Proc, :compose, self, callable, lambda?)
  end

  # Only a non-lambda Proc on the right makes the result a non-lambda.
  # @frozen
  #: (untyped) -> Proc
  def << callable
    Primitive.send(Proc, :check_callable, callable)
    Primitive.send(Proc, :compose, callable, self, !(::Proc === callable) || callable.lambda?)
  end

  class << self
    private

    # @frozen
    #: (untyped) -> void
    def check_callable obj
      raise TypeError, "callable object is expected" unless Primitive.rb_check_respond_to(obj, :call)
    end

    # As in CRuby, `second` may have a private `call`, but `first` may not.
    # @frozen
    #: (untyped, untyped, bool) -> Proc
    def compose first, second, is_lambda
      if is_lambda
        lambda { |*args, **kw, &block| Primitive.send(second, :call, first.call(*args, **kw, &block)) }
      else
        proc { |*args, **kw, &block| Primitive.send(second, :call, first.call(*args, **kw, &block)) }
      end
    end

    # What `curry` returns: takes arguments until there are `arity` of them, then calls `callee`.
    # @frozen
    #: (Proc, Integer, Array) -> Proc
    def make_curry callee, arity, passed
      step = lambda do |args, block|
        all = passed + args
        all.length >= arity ? callee.call(*all, &block) : make_curry(callee, arity, all)
      end
      if callee.lambda?
        lambda { |*args, &block| step.call(args, block) }
      else
        proc { |*args, &block| step.call(args, block) }
      end
    end
  end
end

class UnboundMethod
  # @rbs!
  #   def arity: () -> Integer
  #   def name: () -> Symbol
  #   def owner: () -> Module
  #   def parameters: () -> Array
  #   def source_location: () -> Array?
  #   def bind: (untyped) -> Method
  #   def bind_call: (untyped, *untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def ==: (untyped) -> bool
  #   def eql?: (untyped) -> bool
  #   def hash: () -> Integer

  # @frozen
  #: () -> String
  def to_s
    owner = Primitive.rb_method_body_owner self
    origin = owner.name || owner.to_s
    "#<UnboundMethod: " + origin + "#" + name.to_s + ">"
  end

  # @frozen
  #: () -> String
  def inspect
    to_s
  end
end

class Proc
  # @frozen
  #: (*untyped) { (*untyped) -> untyped } -> Proc
  def self.new *args, &block
    raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    obj = Primitive.rb_proc_new(self, block)
    Primitive.send(obj, :initialize, *args)
    obj
  end

  # @frozen
  #: (?lambda: bool?) -> Array
  def parameters lambda: nil
    m = Primitive.rb_getiv(self, :__method__)
    return m.parameters unless m.nil?
    return [[:req], [:rest]] if Primitive.rb_is_symbol_proc(self)
    Primitive.rb_proc_parameters(self, lambda.nil? ? lambda? : lambda)
  end

  # @frozen
  #: () -> Integer
  def arity
    m = Primitive.rb_getiv(self, :__method__)
    m.nil? ? Primitive.rb_proc_arity(self) : m.arity
  end

  # @frozen
  #: () -> Array?
  def source_location
    m = Primitive.rb_getiv(self, :__method__)
    return m.source_location unless m.nil?
    return nil if Primitive.rb_is_symbol_proc(self)
    Primitive.rb_proc_source_location(self)
  end

  # @frozen
  #: (?untyped) -> Proc
  def curry arity = nil
    variadic = self.arity < 0
    required = variadic ? -self.arity - 1 : self.arity

    if arity.nil?
      arity = required
    else
      arity = Primitive.coerce_to(arity, :long)
      if lambda?
        params = parameters
        max = nil
        if params.none? { |type, _| type == :rest }
          max = params.count { |type, _| type == :req || type == :opt }
          max += 1 if params.any? { |type, _| type == :key || type == :keyreq || type == :keyrest }
        end
        if arity < required || (max && arity > max)
          expected = max.nil? ? "#{required}+" : (max == required ? required.to_s : "#{required}..#{max}")
          raise ArgumentError, "wrong number of arguments (given #{arity}, expected #{expected})"
        end
      end
    end

    Primitive.send(Proc, :make_curry, self, arity, [])
  end
end
