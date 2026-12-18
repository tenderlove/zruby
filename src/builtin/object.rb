class BasicObject
  # @frozen
  #: () -> void
  def initialize
  end

  # @frozen
  #: () -> bool
  def !
    if self
      false
    else
      true
    end
  end

  # @frozen
  #: (untyped) -> bool
  def != other
    !Primitive.send(self, :==, other)
  end

  # @frozen
  #: (*untyped, **untyped) { (*untyped) -> untyped } -> untyped
  def instance_exec *args, **kwargs, &blk
    # A BasicObject has no Kernel of its own.
    ::Kernel.raise ::LocalJumpError, "no block given" if blk.nil?
    run = Primitive.rb_instance_exec(self, blk)
    if kwargs.empty?
      run.call(*args)
    else
      run.call(*args, **kwargs)
    end
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> untyped } -> untyped
  def instance_eval *args, &blk
    if blk.nil?
      if args.empty? || args.size > 3
        ::Kernel.raise ::ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)"
      end
      code = Primitive.coerce_to(args[0], :str)
      file = args.size >= 2 && !nil.equal?(args[1]) ? Primitive.coerce_to(args[1], :str) : nil
      line = args.size >= 3 ? Primitive.coerce_to(args[2], :long) : nil
      return Primitive.rb_eval_under(self, code, file, line, false).call
    end
    ::Kernel.raise ::ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)" unless args.empty?
    Primitive.rb_instance_exec(self, blk).call(self)
  end

  #: (untyped) -> nil
  def singleton_method_added _name
    nil
  end

  #: (untyped) -> nil
  def singleton_method_removed _name
    nil
  end

  #: (untyped) -> nil
  def singleton_method_undefined _name
    nil
  end

  private :singleton_method_added, :singleton_method_removed, :singleton_method_undefined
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
  #: () -> self
  def itself
    self
  end

  # @frozen
  #: () { (self) -> untyped } -> untyped
  def yield_self
    return to_enum(:yield_self) { 1 } unless block_given?
    yield self
  end
  alias then yield_self

  # @frozen
  #: () { () -> untyped } -> untyped
  def loop
    return to_enum(:loop) { Float::INFINITY } unless block_given?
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
  #: (untyped) -> untyped
  def instance_variable_get name
    Primitive.rb_getiv self, name
  end

  # @frozen
  #: (untyped) -> bool
  def instance_variable_defined? name
    Primitive.rb_ivar_defined_p self, name
  end

  # @frozen
  #: (untyped) -> untyped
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
  #: () -> Array[Symbol]
  def local_variables
    Primitive.rb_binding_local_variables(nil)
  end

  # @frozen
  #: () -> Array[Symbol]
  def global_variables
    Primitive.rb_global_variables
  end

  # @frozen
  #: () -> Symbol?
  def __method__
    Primitive.rb_caller_method(false)
  end

  # @frozen
  #: () -> Symbol?
  def __callee__
    Primitive.rb_caller_method(true)
  end

  # @frozen
  #: (Symbol | String, ?bool) -> bool
  def respond_to_missing? method_name, include_all = false
    false
  end

  module_function :at_exit, :catch, :throw, :caller_locations, :caller, :loop, :proc, :lambda, :local_variables, :global_variables, :__method__, :__callee__
  private :initialize_clone, :initialize_dup, :initialize_copy, :respond_to_missing?

  # @frozen
  #: (untyped, ?Integer, ?exception: bool) -> Integer?
  def Integer arg, base = 0, exception: true
    unless exception == true || exception == false
      raise ArgumentError, "expected true or false as exception: #{exception.inspect}"
    end
    sentinel = Object.new
    unless base.equal?(0)
      unless Primitive.rb_builtin_is_string(arg)
        tmp = Primitive.rb_check_funcall(arg, :to_str, sentinel)
        if !sentinel.equal?(tmp) && Primitive.rb_builtin_is_string(tmp)
          arg = tmp
        elsif !sentinel.equal?(tmp) && !tmp.nil?
          return nil unless exception
          desc = tmp == true || tmp == false ? tmp.inspect : tmp.class
          raise TypeError, "can't convert #{arg.class} into String (#{arg.class}#to_str gives #{desc})"
        else
          return nil unless exception
          raise ArgumentError, "base specified for non string value"
        end
      end
    end
    if arg.is_a?(Float)
      return nil if !exception && !arg.finite?
      return arg.to_i
    end
    return arg if arg.is_a?(Integer)
    if Primitive.rb_builtin_is_string(arg)
      n = Primitive.rb_str_to_inum(arg, base, true)
      if n.nil?
        return nil unless exception
        raise ArgumentError, "invalid value for Integer(): #{arg.inspect}"
      end
      return n
    end
    if arg.nil?
      return nil unless exception
      raise TypeError, "can't convert nil into Integer"
    end

    n = begin
      tmp = Primitive.rb_check_funcall(arg, :to_int, sentinel)
      !sentinel.equal?(tmp) && tmp.is_a?(Integer) ? tmp : nil
    rescue StandardError
      nil
    end
    return n unless n.nil?

    tmp = Primitive.rb_check_funcall(arg, :to_str, sentinel)
    unless sentinel.equal?(tmp)
      if Primitive.rb_builtin_is_string(tmp)
        n = Primitive.rb_str_to_inum(tmp, base, true)
        if n.nil?
          return nil unless exception
          raise ArgumentError, "invalid value for Integer(): #{tmp.inspect}"
        end
        return n
      elsif !tmp.nil?
        return nil unless exception
        desc = tmp == true || tmp == false ? tmp.inspect : tmp.class
        raise TypeError, "can't convert #{arg.class} into String (#{arg.class}#to_str gives #{desc})"
      end
    end

    if exception
      n = Primitive.rb_check_funcall(arg, :to_i, sentinel)
      if sentinel.equal?(n)
        desc = arg == true || arg == false ? arg.inspect : arg.class
        raise TypeError, "can't convert #{desc} into Integer"
      end
      return n if n.is_a?(Integer)
      desc = n.nil? || n == true || n == false ? n.inspect : n.class
      raise TypeError, "can't convert #{arg.class} into Integer (#{arg.class}#to_i gives #{desc})"
    else
      begin
        n = Primitive.rb_check_funcall(arg, :to_i, sentinel)
        return n if !sentinel.equal?(n) && n.is_a?(Integer)
      rescue StandardError
      end
      nil
    end
  end

  # @frozen
  #: (untyped, ?exception: bool) -> Float?
  def Float arg, exception: true
    unless exception == true || exception == false
      raise ArgumentError, "expected true or false as exception: #{exception.inspect}"
    end
    return arg if arg.is_a?(Float)
    return arg.to_f if arg.is_a?(Integer)
    if arg.nil?
      return nil unless exception
      raise TypeError, "can't convert nil into Float"
    end

    if Primitive.rb_builtin_is_string(arg)
      f = Primitive.rb_str_to_dbl(arg, true)
      if f.nil?
        return nil unless exception
        raise ArgumentError, "invalid value for Float(): #{arg.inspect}"
      end
      return f
    end

    sentinel = Object.new
    if exception
      f = Primitive.rb_check_funcall(arg, :to_f, sentinel)
      if sentinel.equal?(f)
        desc = arg == true || arg == false ? arg.inspect : arg.class
        raise TypeError, "can't convert #{desc} into Float"
      end
      return f if f.is_a?(Float)
      desc = f.nil? || f == true || f == false ? f.inspect : f.class
      raise TypeError, "can't convert #{arg.class} into Float (#{arg.class}#to_f gives #{desc})"
    else
      begin
        f = Primitive.rb_check_funcall(arg, :to_f, sentinel)
        return f if !sentinel.equal?(f) && f.is_a?(Float)
      rescue StandardError
      end
      nil
    end
  end

  # @frozen
  #: (untyped) -> Array
  def Array arg
    return arg if Primitive.rb_builtin_is_array(arg)
    sentinel = Object.new
    res = Primitive.rb_check_funcall(arg, :to_ary, sentinel)
    unless sentinel.equal?(res)
      return res if Primitive.rb_builtin_is_array(res)
      unless res.nil?
        desc = res == true || res == false ? res.inspect : res.class
        raise TypeError, "can't convert #{arg.class} into Array (#{arg.class}#to_ary gives #{desc})"
      end
    end
    res = Primitive.rb_check_funcall(arg, :to_a, sentinel)
    unless sentinel.equal?(res)
      return res if Primitive.rb_builtin_is_array(res)
      unless res.nil?
        desc = res == true || res == false ? res.inspect : res.class
        raise TypeError, "can't convert #{arg.class} into Array (#{arg.class}#to_a gives #{desc})"
      end
    end
    [arg]
  end

  # @frozen
  #: (untyped) -> Hash
  def Hash arg
    return {} if arg.nil?
    return arg if arg.is_a?(Hash)
    sentinel = Object.new
    res = Primitive.rb_check_funcall(arg, :to_hash, sentinel)
    unless sentinel.equal?(res)
      return res if res.is_a?(Hash)
      unless res.nil?
        desc = res == true || res == false ? res.inspect : res.class
        raise TypeError, "can't convert #{arg.class} into Hash (#{arg.class}#to_hash gives #{desc})"
      end
    end
    return {} if Primitive.rb_builtin_is_array(arg) && arg.empty?
    desc = arg == true || arg == false ? arg.inspect : arg.class
    raise TypeError, "can't convert #{desc} into Hash"
  end

  # @frozen
  #: (untyped) -> String
  def String arg
    return arg if Primitive.rb_builtin_is_string(arg)
    sentinel = Object.new
    res = Primitive.rb_check_funcall(arg, :to_str, sentinel)
    unless sentinel.equal?(res)
      return res if Primitive.rb_builtin_is_string(res)
      unless res.nil?
        desc = res == true || res == false ? res.inspect : res.class
        raise TypeError, "can't convert #{arg.class} into String (#{arg.class}#to_str gives #{desc})"
      end
    end
    res = Primitive.rb_check_funcall(arg, :to_s, sentinel)
    unless sentinel.equal?(res)
      return res if Primitive.rb_builtin_is_string(res)
      desc = res.nil? || res == true || res == false ? res.inspect : res.class
      raise TypeError, "can't convert #{arg.class} into String (#{arg.class}#to_s gives #{desc})"
    end
    desc = arg.nil? || arg == true || arg == false ? arg.inspect : arg.class
    raise TypeError, "can't convert #{desc} into String"
  end

  module_function :Integer, :Float, :Array, :Hash, :String
end
