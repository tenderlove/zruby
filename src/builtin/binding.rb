class Binding
  # @frozen
  #: (String, ?String?, ?Integer?) -> untyped
  def eval src, file = nil, line = nil
    Primitive.rb_eval_compile(nil, src, self, file, line).call(self)
  end

  # @frozen
  #: (Symbol | String) -> untyped
  def local_variable_get name
    Primitive.rb_binding_local_get(self, name)
  end

  # Writing a local the frame already has goes through to the frame, as in CRuby,
  # but that isn't promised: the compiler may stop keeping the frame's locals in
  # the env the binding sees.
  # @frozen
  #: (Symbol | String, untyped) -> untyped
  def local_variable_set name, value
    unless Primitive.rb_binding_local_set(self, name, value)
      Primitive.rb_eval_compile(nil, "#{name} = nil", self, nil, nil).call(self)
      Primitive.rb_binding_local_set(self, name, value)
    end
    value
  end

  # @frozen
  #: (Symbol | String) -> bool
  def local_variable_defined? name
    Primitive.rb_binding_local_defined(self, name)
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
  #: (Symbol | String) -> untyped
  def implicit_parameter_get name
    unless name.is_a?(Symbol) || Primitive.rb_builtin_is_string(name)
      if Primitive.rb_respond_to(name, :to_str)
        name = Primitive.coerce_to(name, :str)
      else
        raise TypeError, "#{name.inspect} is not a symbol nor a string"
      end
    end
    Primitive.rb_binding_implicit_parameter_get(self, name)
  end

  # @frozen
  #: (Symbol | String) -> bool
  def implicit_parameter_defined? name
    unless name.is_a?(Symbol) || Primitive.rb_builtin_is_string(name)
      if Primitive.rb_respond_to(name, :to_str)
        name = Primitive.coerce_to(name, :str)
      else
        raise TypeError, "#{name.inspect} is not a symbol nor a string"
      end
    end
    Primitive.rb_binding_implicit_parameter_defined(self, name)
  end

  # @frozen
  #: () -> untyped
  def receiver
    Primitive.rb_binding_receiver(self)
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
end
