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

  # @frozen
  #: (?lambda: bool?) -> Array
  def parameters lambda: nil
    Primitive.rb_proc_parameters(self, lambda.nil? ? lambda? : lambda)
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
      if lambda? && (variadic ? arity < required : arity != required)
        raise ArgumentError, "wrong number of arguments (given #{arity}, expected #{required}#{"+" if variadic})"
      end
    end

    make = lambda do |passed|
      lambda do |*args, &block|
        all = passed + args
        if all.length >= arity
          call(*all, &block)
        else
          make.call(all)
        end
      end
    end
    make.call([])
  end
end
