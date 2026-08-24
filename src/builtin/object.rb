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
end
