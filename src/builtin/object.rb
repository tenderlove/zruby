class BasicObject
  #: (untyped) -> bool
  def != other
    !Primitive.send(self, :==, other)
  end

  #: (*untyped) { (*untyped) -> untyped } -> untyped
  def instance_exec *args, &blk
    # A BasicObject has no Kernel of its own.
    ::Kernel.raise LocalJumpError, "no block given" if blk.nil?
    Primitive.rb_instance_exec(self, blk, args)
  end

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
  def !
    if self
      false
    else
      true
    end
  end

  def === other
    equal?(other) || Primitive.send(self, :==, other)
  end

  def inspect
    "#<" + self.class.name + ":0x" + sprintf("%016x", Primitive.address_of(self)) + ">"
  end
end

module Kernel
  #: (*untyped) -> self
  def extend *mods
    singleton_class.include *mods
    self
  end

  #: () { (*untyped) -> untyped } -> untyped
  def proc(&block)
    raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    block
  end

  # No `&block` parameter: binding one would turn a literal block into a Proc
  # before the primitive could tell the two apart.
  #: () { (*untyped) -> untyped } -> untyped
  def lambda
    Primitive.rb_block_lambda
  end

  #: () { (untyped) -> void } -> untyped
  def tap
    yield self
    self
  end

  #: () { () -> untyped } -> untyped
  def loop
    while true
      yield
    end
  rescue StopIteration => e
    e.result
  end

  def to_s
    "#<" + self.class.name + ":0x" + sprintf("%016x", Primitive.address_of(self)) + ">"
  end

  #: (String, ?Binding?, ?String?, ?Integer?) -> untyped
  def eval src, binding = nil, file = nil, line = nil
    if binding.nil?
      Primitive.rb_eval_compile(self, src, nil, file, line).call
    else
      Primitive.rb_eval_compile(self, src, binding, file, line).call(binding)
    end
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

  #: (*untyped) -> bot
  def throw *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..2)" if args.empty? || args.size > 2
    Primitive.rb_throw args[0], args[1]
  end

  #: (?(Integer | Range[Integer]), ?Integer?) -> Array[Thread::Backtrace::Location]?
  def caller_locations start = 1, length = nil
    Primitive.send(Thread::Backtrace, :locations, start, length)
  end

  #: (?(Integer | Range[Integer]), ?Integer?) -> Array[String]?
  def caller start = 1, length = nil
    locations = Primitive.send(Thread::Backtrace, :locations, start, length)
    locations&.map { |loc| loc.to_s }
  end

  module_function :catch, :throw, :caller_locations, :caller
  private :at_exit, :lambda, :proc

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

    n = Primitive.rb_str_to_inum_strict(arg, base)
    raise ArgumentError, "invalid value for Integer(): #{arg.inspect}" if n.nil?
    n
  end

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
