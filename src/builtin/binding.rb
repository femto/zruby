class Binding
  # @frozen
  #: (String, ?String?, ?Integer?) -> untyped
  def eval src, file = nil, line = nil
    Primitive.rb_eval_compile(nil, src, self, file, line).call(self)
  end

  # @frozen
  #: (untyped) -> untyped
  def local_variable_get name
    Primitive.rb_binding_local_get(self, coerce_var_name(name))
  end

  # Writing a local the frame already has goes through to the frame, as in CRuby,
  # but that isn't promised: the compiler may stop keeping the frame's locals in
  # the env the binding sees.
  # @frozen
  #: (untyped, untyped) -> untyped
  def local_variable_set name, value
    name = coerce_var_name(name)
    unless Primitive.rb_binding_local_set(self, name, value)
      ident = (::Symbol === name) ? name.name : Primitive.static(String, name).to_s
      Primitive.rb_eval_compile(nil, "#{ident} = nil", self, nil, nil).call self
      Primitive.rb_binding_local_set self, name, value
    end
    value
  end

  # @frozen
  #: (untyped) -> bool
  def local_variable_defined? name
    Primitive.rb_binding_local_defined(self, coerce_var_name(name))
  end

  # @frozen
  #: () -> Array
  def local_variables
    Primitive.rb_binding_local_variables(self)
  end

  # @frozen
  #: () -> Array
  def implicit_parameters
    Primitive.rb_binding_implicit_parameters(self)
  end

  # @frozen
  #: (untyped) -> untyped
  def implicit_parameter_get name
    Primitive.rb_binding_implicit_parameter_get(self, coerce_var_name(name))
  end

  # @frozen
  #: (untyped) -> bool
  def implicit_parameter_defined? name
    Primitive.rb_binding_implicit_parameter_defined(self, coerce_var_name(name))
  end

  # @frozen
  #: () -> untyped
  def receiver
    Primitive.rb_binding_receiver(self)
  end

  # @frozen
  #: () -> Array
  def source_location
    Primitive.rb_binding_source_location(self)
  end

  # @frozen
  #: () -> self
  def dup
    d = Primitive.rb_binding_alloc
    Primitive.rb_obj_init_copy d, self
    Primitive.send d, :initialize_dup, self
    d
  end

  # @frozen
  #: () -> self
  def clone
    d = Primitive.rb_binding_alloc
    Primitive.rb_obj_init_copy d, self
    Primitive.rb_obj_clone_singleton_class d, self
    Primitive.send d, :initialize_clone, self
    d.freeze if frozen?
    d
  end

  COERCE_SENTINEL = ::Object.new.freeze
  private_constant :COERCE_SENTINEL

  private

  # @frozen
  #: (untyped) -> (Symbol | String)
  def coerce_var_name name
    return name if ::Symbol === name || Primitive.rb_builtin_is_string(name)
    res = Primitive.rb_check_funcall(name, :to_str, COERCE_SENTINEL)
    unless COERCE_SENTINEL.equal?(res)
      return res if Primitive.rb_builtin_is_string(res)
      unless res.nil?
        cls = Primitive.rb_obj_class(name)
        desc = Primitive.rb_obj_class(res)
        raise ::TypeError, "can't convert #{cls} to String (#{cls}#to_str gives #{desc})"
      end
    end
    raise ::TypeError, "#{name.inspect} is not a symbol nor a string"
  end
end
