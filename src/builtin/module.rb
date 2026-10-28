class Module
  #: () ?{ (Module) -> untyped } -> Module
  def self.new &blk
    mod = Primitive.rb_module_new(self)
    mod.module_exec(mod, &blk) unless blk.nil?
    mod
  end

  #: (?String, ?String?, ?Integer?) ?{ (untyped) -> untyped } -> untyped
  def module_eval *args, &blk
    if blk.nil?
      if args.empty? || args.size > 3
        raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)"
      end
      return Primitive.rb_eval_under(self, args[0], args[1], args[2], true).call
    end
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)" unless args.empty?
    Primitive.rb_module_exec(self, blk, [self])
  end

  # Not an alias of `module_eval`: the string form reads the locals of the frame
  # that called it, so it can't go through another method.
  #: (?String, ?String?, ?Integer?) ?{ (untyped) -> untyped } -> untyped
  def class_eval *args, &blk
    if blk.nil?
      if args.empty? || args.size > 3
        raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)"
      end
      return Primitive.rb_eval_under(self, args[0], args[1], args[2], true).call
    end
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)" unless args.empty?
    Primitive.rb_module_exec(self, blk, [self])
  end

  #: (*untyped) { (*untyped) -> untyped } -> untyped
  def module_exec *args, &blk
    raise LocalJumpError, "no block given" if blk.nil?
    Primitive.rb_module_exec(self, blk, args)
  end

  #: (*untyped) { (*untyped) -> untyped } -> untyped
  def class_exec *args, &blk
    raise LocalJumpError, "no block given" if blk.nil?
    Primitive.rb_module_exec(self, blk, args)
  end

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

  # `attr :x, true` is the old spelling of `attr_accessor :x`.
  #: (*untyped) -> Array
  def attr *names
    if names.size == 2 && (names[1] == true || names[1] == false)
      return names[1] ? attr_accessor(names[0]) : attr_reader(names[0])
    end
    attr_reader(*names)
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

  #: (Symbol | String, String) -> nil
  def autoload name, path
    Primitive.rb_autoload(self, name, path)
  end

  #: (Symbol | String, ?boolish) -> String?
  def autoload? name, inherit = true
    Primitive.rb_autoload_path(self, name, inherit)
  end
end
