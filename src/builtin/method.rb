class Method
  # @frozen
  #: () -> Proc
  def to_proc
    m = self
    proc { |*args, &block| m.call(*args, &block) }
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

class UnboundMethod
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
end
