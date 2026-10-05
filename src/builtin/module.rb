class Module
  def define_method name, method = nil, &blk
    body = method
    if body.nil?
      body = blk
    end
    if body.nil?
      raise ArgumentError, "tried to create Proc object without a block"
    end
    Primitive.rb_define_method self, name, body, Primitive.rb_caller_cref
  end

  # FIXME: doesn't actually warn yet
  def deprecate_constant *names
    names.each do |name|
      unless const_defined?(name, false)
        raise NameError, "constant #{self}::#{name} not defined"
      end
    end
    self
  end
end
