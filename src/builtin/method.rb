class Method
  # @frozen
  #: () -> Proc
  def to_proc
    m = self
    pr = lambda { |*args, **kw, &block| m.call(*args, **kw, &block) }
    Primitive.rb_setiv(pr, :__method__, m)
    pr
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
    return [[:req], [:rest]] if Primitive.rb_getiv(self, :__symbol__)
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
    return nil if Primitive.rb_getiv(self, :__symbol__)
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
