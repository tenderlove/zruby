class Object
  def !
    if self
      false
    else
      true
    end
  end

  def === other
    equal?(other) || self == other
  end

  def inspect
    "#<" + self.class.name + ":0x" + sprintf("%016x", Primitive.address_of(self)) + ">"
  end
end

module Kernel
  def to_s
    "#<" + self.class.name + ":0x" + sprintf("%016x", Primitive.address_of(self)) + ">"
  end

  def instance_variable_get name
    Primitive.rb_getiv self, name
  end

  def define_singleton_method name, method = nil, &blk
    body = method
    if body.nil?
      body = blk
    end
    if body.nil?
      raise ArgumentError, "tried to create Proc object without a block"
    end
    Primitive.rb_define_method singleton_class, name, body, nil
  end

  #: () { () -> void } -> Proc
  def at_exit(&blk)
    raise ArgumentError, "called without a block" if blk.nil?
    Primitive.rb_set_end_proc(blk)
  end

  private :at_exit
end
