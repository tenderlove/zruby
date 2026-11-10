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
  #: () -> untyped
  def receiver
    Primitive.rb_binding_receiver(self)
  end
end
