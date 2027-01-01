class Method
  # @rbs!
  #   def call: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def `()`: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def []: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def ===: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def arity: () -> Integer
  #   def name: () -> Symbol
  #   def original_name: () -> Symbol
  #   def owner: () -> Module
  #   def receiver: () -> untyped
  #   def parameters: () -> Array
  #   def source_location: () -> Array?
  #   def source_range: () -> Ruby::SourceRange?
  #   def ==: (untyped) -> bool
  #   def eql?: (untyped) -> bool
  #   def hash: () -> Integer
  #   def unbind: () -> UnboundMethod
  #   def super_method: () -> Method?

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
    obj = receiver
    owner = Primitive.rb_method_body_owner(self)
    out = "#<Method: ".b
    if owner.singleton_class?
      attached = owner.attached_object
      out << obj.inspect
      out << "(" << attached.inspect << ")" unless obj.equal?(attached)
      out << "."
    else
      klass = Primitive.rb_method_klass(self)
      # A class's own methods come from its singleton class, so name that.
      out << (::Module === obj ? "#<Class:#{obj.inspect}>" : klass.inspect)
      out << "(" << owner.to_s << ")" unless klass.equal?(owner) && !(::Module === obj)
      out << "#"
    end
    out << Method.__send__(:__signature, self) << ">"
  end
  alias inspect to_s

  class << self
    private

    # What `to_s` shows after the owner: the name, the parameters and the location.
    # @frozen
    #: (Method | UnboundMethod) -> String
    def __signature method
      out = method.name.name.dup
      out << "(" << method.original_name.name << ")" unless method.name.equal?(method.original_name)
      out << "(" << __parameters(method.parameters) << ")"
      loc = method.source_location
      out << " " << loc[0] << ":" << loc[1].to_s unless loc.nil?
      out
    end

    # Like CRuby, shows an anonymous `**` only when nothing comes before it, and an
    # anonymous `&` as `...`.
    # @frozen
    #: (Array) -> String
    def __parameters params
      return "..." if params == [[:rest, :*], [:keyrest, :**], [:block, :&]]
      shown = []
      params.each do |kind, name|
        case kind
        when :req then shown << (name || "_").to_s
        when :opt then shown << "#{name || "_"}=..."
        when :rest then shown << (name.nil? || name.equal?(:*) ? "*" : "*#{name}")
        when :keyreq then shown << "#{name}:"
        when :key then shown << "#{name}: ..."
        when :keyrest
          if !(name.nil? || name.equal?(:**))
            shown << "**#{name}"
          elsif shown.empty? || name.nil?
            shown << "**"
          end
        when :nokey then shown << "**nil"
        when :noblock then shown << "&nil"
        when :block then shown << (name.equal?(:&) ? "..." : "&#{name || "block"}")
        end
      end
      shown.join(", ")
    end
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
  #   def original_name: () -> Symbol
  #   def owner: () -> Module
  #   def parameters: () -> Array
  #   def source_location: () -> Array?
  #   def source_range: () -> Ruby::SourceRange?
  #   def bind: (untyped) -> Method
  #   def super_method: () -> UnboundMethod?
  #   def bind_call: (untyped, *untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  #   def ==: (untyped) -> bool
  #   def eql?: (untyped) -> bool
  #   def hash: () -> Integer

  # @frozen
  #: () -> String
  def to_s
    owner = Primitive.rb_method_body_owner(self)
    "#<UnboundMethod: ".b << owner.inspect << "#" << Method.__send__(:__signature, self) << ">"
  end
  alias inspect to_s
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
  #: () -> String
  def to_s
    out = "#<#{self.class}:0x#{sprintf("%016x", Primitive.address_of(self))}".b
    if Primitive.rb_is_symbol_proc(self)
      out << "(&" << Primitive.rb_symbol_proc_name(self).inspect << ")"
    else
      loc = source_location
      out << " " << loc[0] << ":" << loc[1].to_s unless loc.nil?
    end
    out << " (lambda)" if lambda?
    out << ">"
  end
  alias inspect to_s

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
  #: () -> Ruby::SourceRange?
  def source_range
    m = Primitive.rb_getiv(self, :__method__)
    return m.source_range unless m.nil?
    return nil if Primitive.rb_is_symbol_proc(self)
    Primitive.rb_proc_source_range(self)
  end

  # @frozen
  #: () -> Binding
  def binding
    if Primitive.rb_is_symbol_proc(self) || !Primitive.rb_getiv(self, :__method__).nil?
      raise ArgumentError, "Can't create Binding from C level Proc"
    end
    Primitive.rb_proc_binding(self)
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

# Made by `source_range`, which keeps these where `instance_variables` doesn't look.
class Ruby::SourceRange
  class << self
    undef_method :new
  end

  # @frozen
  #: () -> String
  def path
    Primitive.rb_getiv(self, :path)
  end

  # @frozen
  #: () -> String?
  def absolute_path
    Primitive.rb_getiv(self, :absolute_path)
  end

  # @frozen
  #: () -> Integer
  def start_line
    Primitive.rb_getiv(self, :start_line)
  end

  # @frozen
  #: () -> Integer
  def start_column
    Primitive.rb_getiv(self, :start_column)
  end

  # @frozen
  #: () -> Integer
  def end_line
    Primitive.rb_getiv(self, :end_line)
  end

  # @frozen
  #: () -> Integer
  def end_column
    Primitive.rb_getiv(self, :end_column)
  end

  # @frozen
  #: () -> String
  def inspect
    "#<#{self.class} #{absolute_path || path}:(#{start_line},#{start_column})-(#{end_line},#{end_column})>"
  end
end

class Method
  # @frozen
  #: () -> self
  def dup
    d = Primitive.rb_method_dup self
    Primitive.rb_obj_init_copy d, self
    Primitive.send d, :initialize_dup, self
    d
  end

  # @frozen
  #: (?freeze: bool?) -> self
  def clone freeze: nil
    raise ArgumentError, "unexpected value for freeze: #{freeze.class}" unless freeze.nil? || true.equal?(freeze) || false.equal?(freeze)
    d = Primitive.rb_method_dup self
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
end

class UnboundMethod
  # @frozen
  #: () -> self
  def dup
    d = Primitive.rb_method_dup self
    Primitive.rb_obj_init_copy d, self
    Primitive.send d, :initialize_dup, self
    d
  end

  # @frozen
  #: (?freeze: bool?) -> self
  def clone freeze: nil
    raise ArgumentError, "unexpected value for freeze: #{freeze.class}" unless freeze.nil? || true.equal?(freeze) || false.equal?(freeze)
    d = Primitive.rb_method_dup self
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
end
