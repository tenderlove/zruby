class BasicObject
  # @frozen
  #: () -> void
  def initialize
  end

  # @frozen
  #: (untyped) -> bool
  def != other
    !Primitive.send(self, :==, other)
  end

  # @frozen
  #: (*untyped) { (*untyped) -> untyped } -> untyped
  def instance_exec *args, &blk
    # A BasicObject has no Kernel of its own.
    ::Kernel.raise LocalJumpError, "no block given" if blk.nil?
    Primitive.rb_instance_exec(self, blk, args)
  end

  # @frozen
  #: (?String, ?String?, ?Integer?) ?{ (untyped) -> untyped } -> untyped
  def instance_eval *args, &blk
    if blk.nil?
      if args.empty? || args.size > 3
        ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)"
      end
      return Primitive.rb_eval_under(self, args[0], args[1], args[2], false).call
    end
    ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)" unless args.empty?
    Primitive.rb_instance_exec(self, blk, [self])
  end
end

class Object
  # @frozen
  #: () -> bool
  def !
    if self
      false
    else
      true
    end
  end
end

module Kernel
  # @frozen
  #: (untyped) -> bool
  def === other
    equal?(other) || Primitive.send(self, :==, other)
  end

  # @frozen
  #: (untyped) -> bool
  def !~ other
    Primitive.send(self, :=~, other) ? false : true
  end

  # @frozen
  #: (untyped) -> Integer?
  def <=> other
    equal?(other) || self == other ? 0 : nil
  end

  # @frozen
  #: () -> String
  def inspect
    cls = ::Kernel.instance_method(:class).bind_call(self)
    cls_name = cls.name || cls.to_s
    prefix = "#<" + cls_name + ":0x" + ::Kernel.sprintf("%016x", Primitive.address_of(self))
    all_ivars = Primitive.rb_obj_ivars(self)
    return prefix + ">" if all_ivars.empty?
    return prefix + " ...>" unless Primitive.rb_recursion_push(:inspect, self, nil)
    begin
      ivars = begin
        __send__(:instance_variables_to_inspect)
      rescue NoMethodError
        nil
      end
      if ivars.nil?
        ivars = all_ivars
      elsif Primitive.rb_builtin_is_array(ivars)
        ivars = ivars.select { |iv| iv.is_a?(Symbol) && all_ivars.include?(iv) }
      else
        ::Kernel.raise TypeError, "Expected #instance_variables_to_inspect to return an Array or nil, but it returned #{ivars.class}"
      end
      return prefix + ">" if ivars.empty?
      parts = ivars.map { |iv| "#{iv}=#{Primitive.rb_getiv(self, iv).inspect}" }
      prefix + " " + parts.join(", ") + ">"
    ensure
      Primitive.rb_recursion_pop(:inspect, self, nil)
    end
  end

  # @frozen
  #: (Module) -> bool
  def instance_of? mod
    raise TypeError, "class or module required" unless mod.is_a?(Module)
    self.class.equal?(mod)
  end

  # @frozen
  #: () -> self
  def dup
    return self unless Primitive.rb_builtin_is_heap_object self
    d = Primitive.rb_class_alloc self.class
    Primitive.rb_obj_init_copy d, self
    Primitive.send d, :initialize_dup, self
    d
  end

  # @frozen
  #: (?freeze: bool?) -> self
  def clone freeze: nil
    raise ArgumentError, "unexpected value for freeze: #{freeze.class}" unless freeze.nil? || freeze == true || freeze == false
    if !Primitive.rb_builtin_is_heap_object(self) || is_a?(Numeric)
      raise ArgumentError, "can't unfreeze #{self.class}" if freeze == false
      return self
    end
    d = Primitive.rb_class_alloc self.class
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
  #: (untyped, ?freeze: bool?) -> self
  def initialize_clone orig, freeze: nil
    initialize_copy orig
    self
  end

  # @frozen
  #: (untyped) -> self
  def initialize_dup orig
    initialize_copy orig
    self
  end

  # @frozen
  #: (untyped) -> self
  def initialize_copy orig
    return self if equal? orig
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    raise TypeError, "initialize_copy should take same class object" unless self.class.equal? orig.class
    self
  end

  # @frozen
  #: (*Module) -> self
  def extend *mods
    raise ArgumentError, "wrong number of arguments (given 0, expected 1+)" if mods.empty?
    i = 0
    while i < mods.length
      m = mods[i]
      if !m.is_a?(Module) || m.is_a?(Class)
        raise TypeError, "wrong argument type #{m.class} (expected Module)"
      end
      raise TypeError, "Cannot extend refinement" if m.is_a?(Refinement)
      i += 1
    end
    i = mods.length
    while i > 0
      i -= 1
      Primitive.send mods[i], :extend_object, self
      Primitive.send mods[i], :extended, self
    end
    self
  end

  # @frozen
  #: () { (*untyped) -> untyped } -> untyped
  def proc(&block)
    raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    block
  end

  # No `&block` parameter: binding one would turn a literal block into a Proc
  # before the primitive could tell the two apart.
  # @frozen
  #: () { (*untyped) -> untyped } -> untyped
  def lambda
    Primitive.rb_block_lambda true
  end

  # @frozen
  #: () { (untyped) -> void } -> untyped
  def tap
    yield self
    self
  end

  # @frozen
  #: () { () -> untyped } -> untyped
  def loop
    while true
      yield
    end
  rescue StopIteration => e
    e.result
  end

  # @frozen
  #: () -> String
  def to_s
    "#<" + self.class.name + ":0x" + sprintf("%016x", Primitive.address_of(self)) + ">"
  end

  # @frozen
  #: (String, ?Binding?, ?String?, ?Integer?) -> untyped
  def eval src, binding = nil, file = nil, line = nil
    if binding.nil?
      Primitive.rb_eval_compile(self, src, nil, file, line).call
    else
      Primitive.rb_eval_compile(self, src, binding, file, line).call(binding)
    end
  end

  # @frozen
  #: (Symbol | String) -> untyped
  def instance_variable_get name
    Primitive.rb_getiv self, name
  end

  # @frozen
  #: (Symbol | String) -> bool
  def instance_variable_defined? name
    Primitive.rb_ivar_defined_p self, name
  end

  # @frozen
  #: (Symbol | String) -> untyped
  def remove_instance_variable name
    Primitive.rb_remove_ivar self, name
  end

  # @frozen
  #: (Symbol | String, ?Method | UnboundMethod | Proc) ?{ (*untyped) -> untyped } -> Symbol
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

  # @frozen
  #: () { () -> void } -> Proc
  def at_exit(&blk)
    raise ArgumentError, "called without a block" if blk.nil?
    raise Ractor::IsolationError, "can not call at_exit from non-main Ractors" unless Ractor.main?
    Primitive.rb_set_end_proc(blk)
  end

  # @frozen
  #: (*untyped) { (untyped) -> untyped } -> untyped
  def catch *args
    raise LocalJumpError, "no block given" unless block_given?
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    tag = args.empty? ? Object.new : args[0]
    Primitive.rb_catch_push tag
    begin
      yield tag
    ensure
      Primitive.rb_catch_pop
    end
  end

  # @frozen
  #: (*untyped) -> bot
  def throw *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..2)" if args.empty? || args.size > 2
    Primitive.rb_throw args[0], args[1]
  end

  # @frozen
  #: (?(Integer | Range[Integer]), ?Integer?) -> Array[Thread::Backtrace::Location]?
  def caller_locations start = 1, length = nil
    Primitive.send(Thread::Backtrace, :locations, start, length)
  end

  # @frozen
  #: (?(Integer | Range[Integer]), ?Integer?) -> Array[String]?
  def caller start = 1, length = nil
    locations = Primitive.send(Thread::Backtrace, :locations, start, length)
    locations&.map { |loc| loc.to_s }
  end

  # @frozen
  #: (Symbol | String, ?bool) -> bool
  def respond_to_missing? method_name, include_all = false
    false
  end

  module_function :catch, :throw, :caller_locations, :caller
  private :at_exit, :lambda, :proc, :initialize_dup, :initialize_copy, :respond_to_missing?

  # @frozen
  #: (untyped, ?Integer) -> Integer
  def Integer(arg, base = 0)
    unless base.equal?(0) || Primitive.rb_builtin_is_string(arg)
      raise ArgumentError, "base specified for non string value" unless Primitive.rb_respond_to(arg, :to_str)
      arg = arg.to_str
    end
    return arg.to_i if arg.is_a?(Float)
    return arg if arg.is_a?(Integer)
    raise TypeError, "can't convert nil into Integer" if arg.nil?

    unless Primitive.rb_builtin_is_string(arg)
      if Primitive.rb_respond_to(arg, :to_int)
        n = arg.to_int
        return n if n.is_a?(Integer)
      end
      unless Primitive.rb_respond_to(arg, :to_str)
        raise TypeError, "can't convert #{arg.class} into Integer" unless Primitive.rb_respond_to(arg, :to_i)
        n = arg.to_i
        return n if n.is_a?(Integer)
        raise TypeError, "can't convert #{arg.class} into Integer (#{arg.class}#to_i gives #{n.class})"
      end
      arg = arg.to_str
    end

    n = Primitive.rb_str_to_inum(arg, base, true)
    raise ArgumentError, "invalid value for Integer(): #{arg.inspect}" if n.nil?
    n
  end

  # @frozen
  #: (untyped) -> Float
  def Float arg
    return arg if arg.is_a?(Float)
    return arg.to_f if arg.is_a?(Integer)
    raise TypeError, "can't convert nil into Float" if arg.nil?

    if Primitive.rb_builtin_is_string(arg)
      f = Primitive.rb_str_to_dbl(arg, true)
      raise ArgumentError, "invalid value for Float(): #{arg.inspect}" if f.nil?
      return f
    end

    if Primitive.rb_respond_to(arg, :to_f)
      f = arg.to_f
      return f if f.is_a?(Float)
      raise TypeError, "can't convert #{arg.class} into Float (#{arg.class}#to_f gives #{f.class})"
    end
    raise TypeError, "can't convert #{arg.class} into Float"
  end

  # @frozen
  #: (untyped) -> Array
  def Array arg
    return arg if Primitive.rb_builtin_is_array(arg)
    if Primitive.rb_respond_to(arg, :to_ary)
      res = arg.to_ary
      return res if Primitive.rb_builtin_is_array(res)
      unless res.nil?
        raise TypeError, "can't convert #{arg.class} into Array (#{arg.class}#to_ary gives #{res.class})"
      end
    end
    if Primitive.rb_respond_to(arg, :to_a)
      res = arg.to_a
      return res if Primitive.rb_builtin_is_array(res)
      unless res.nil?
        raise TypeError, "can't convert #{arg.class} into Array (#{arg.class}#to_a gives #{res.class})"
      end
    end
    [arg]
  end

  private :Integer, :Array
end
