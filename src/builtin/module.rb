class Module
  # @rbs!
  #   def self.nesting: () -> Array
  #   def self.used_refinements: () -> Array
  #   def ===: (untyped) -> bool
  #   def name: () -> String?
  #   def to_s: () -> String
  #   def inspect: () -> String
  #   def set_temporary_name: (string?) -> self
  #   def ancestors: () -> Array
  #   def include: (*Module) -> self
  #   def include?: (Module) -> bool
  #   def append_features: (Module) -> self
  #   def included: (Module) -> nil
  #   def const_defined?: (interned, ?boolish) -> bool
  #   def const_get: (interned, ?boolish) -> untyped
  #   def const_set: (interned, untyped) -> untyped
  #   def const_missing: (interned) -> untyped
  #   def constants: (?boolish) -> Array
  #   def remove_const: (interned) -> untyped
  #   def private_constant: (*interned) -> self
  #   def public_constant: (*interned) -> self
  #   def instance_methods: (?boolish) -> Array
  #   def public_instance_methods: (?boolish) -> Array
  #   def private_instance_methods: (?boolish) -> Array
  #   def protected_instance_methods: (?boolish) -> Array
  #   def method_defined?: (interned, ?boolish, ?boolish) -> bool
  #   def public_method_defined?: (interned, ?boolish) -> bool
  #   def private_method_defined?: (interned, ?boolish) -> bool
  #   def protected_method_defined?: (interned, ?boolish) -> bool
  #   def instance_method: (interned) -> UnboundMethod
  #   def public_instance_method: (interned) -> UnboundMethod
  #   def attr_reader: (*interned) -> Array
  #   def attr_writer: (*interned) -> Array
  #   def attr_accessor: (*interned) -> Array
  #   def alias_method: (interned, interned) -> Symbol
  #   def undef_method: (*interned) -> self
  #   def remove_method: (*interned) -> self
  #   def private: (*untyped) -> untyped
  #   def public: (*untyped) -> untyped
  #   def protected: (*untyped) -> untyped
  #   def module_function: (*untyped) -> untyped
  #   def private_class_method: (*untyped) -> untyped
  #   def public_class_method: (*untyped) -> untyped
  #   def class_variable_get: (interned) -> untyped
  #   def class_variable_set: (interned, untyped) -> untyped
  #   def class_variable_defined?: (interned) -> bool
  #   def remove_class_variable: (interned) -> untyped
  #   def refine: (Module) { () -> void } -> Refinement
  #   def using: (Module) -> self
  #   def refinements: () -> Array

  # @frozen
  #: () -> bool
  def singleton_class?
    Primitive.rb_mod_singleton_class_p(self)
  end

  # A singleton class of a class or module also sees the class variables of what it is attached to.
  # @frozen
  #: (?boolish) -> Array[Symbol]
  def class_variables inherit = true
    return Primitive.rb_mod_cvars(self) unless inherit
    chain = singleton_class? && ::Module === (owner = attached_object) ? [self, *owner.ancestors] : ancestors
    chain.flat_map { |mod| Primitive.rb_mod_cvars(mod) }.uniq
  end

  # @frozen
  #: (?String, ?String?, ?Integer?) ?{ (untyped) -> untyped } -> untyped
  def module_eval *args, &blk
    if blk.nil?
      if args.empty? || args.size > 3
        raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)"
      end
      return Primitive.rb_eval_under(self, args[0], args[1], args[2], true).call
    end
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)" unless args.empty?
    Primitive.rb_module_exec(self, blk).call(self)
  end

  # Not an alias of `module_eval`: the string form reads the locals of the frame
  # that called it, so it can't go through another method.
  # @frozen
  #: (?String, ?String?, ?Integer?) ?{ (untyped) -> untyped } -> untyped
  def class_eval *args, &blk
    if blk.nil?
      if args.empty? || args.size > 3
        raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)"
      end
      return Primitive.rb_eval_under(self, args[0], args[1], args[2], true).call
    end
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)" unless args.empty?
    Primitive.rb_module_exec(self, blk).call(self)
  end

  # @frozen
  #: (*untyped, **untyped) { (*untyped) -> untyped } -> untyped
  def module_exec *args, **kwargs, &blk
    raise LocalJumpError, "no block given" if blk.nil?
    run = Primitive.rb_module_exec(self, blk)
    if kwargs.empty?
      run.call(*args)
    else
      run.call(*args, **kwargs)
    end
  end

  # @frozen
  #: (*untyped, **untyped) { (*untyped) -> untyped } -> untyped
  def class_exec *args, **kwargs, &blk
    raise LocalJumpError, "no block given" if blk.nil?
    run = Primitive.rb_module_exec(self, blk)
    if kwargs.empty?
      run.call(*args)
    else
      run.call(*args, **kwargs)
    end
  end

  # @frozen
  #: (Symbol | String, ?Method | UnboundMethod | Proc) ?{ (*untyped) -> untyped } -> Symbol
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
  # @frozen
  #: (*untyped) -> Array
  def attr *names
    if names.size == 2 && (names[1] == true || names[1] == false)
      return names[1] ? attr_accessor(names[0]) : attr_reader(names[0])
    end
    attr_reader(*names)
  end

  # @frozen
  #: (*untyped) -> self
  def deprecate_constant *names
    Primitive.rb_mod_deprecate_constant(self, names)
  end

  # @frozen
  #: (untyped, untyped) -> nil
  def autoload name, path
    Primitive.rb_autoload(self, name, File.path(path))
  end

  # @frozen
  #: (untyped, untyped) -> nil
  def autoload_relative name, path
    path = File.path(path)
    iseq = Primitive.rb_caller_iseq
    base = iseq&.absolute_path
    if base.nil?
      raise LoadError, "cannot infer basepath (autoload_relative called without file context)"
    end
    abs = File.expand_path(path, File.expand_path(File.dirname(base)))
    Primitive.rb_autoload(self, name, abs)
  end

  # @frozen
  #: (untyped, ?boolish) -> String?
  def autoload? name, inherit = true
    Primitive.rb_autoload_path(self, name, inherit)
  end

  # @frozen
  #: () -> self
  def dup
    d = Primitive.rb_mod_dup self
    Primitive.rb_obj_init_copy d, self
    Primitive.rb_mod_init_copy d, self
    Primitive.send d, :initialize_dup, self
    d
  end

  # @frozen
  #: (?freeze: bool?) -> self
  def clone freeze: nil
    raise ArgumentError, "unexpected value for freeze: #{freeze.class}" unless freeze.nil? || true.equal?(freeze) || false.equal?(freeze)
    d = Primitive.rb_mod_dup self
    Primitive.rb_obj_init_copy d, self
    Primitive.rb_mod_init_copy d, self
    if freeze.nil?
      Primitive.send d, :initialize_clone, self
    else
      Primitive.send d, :initialize_clone, self, freeze: freeze
    end
    d.freeze if true.equal?(freeze) || (freeze.nil? && frozen?)
    d
  end

  # @frozen
  #: (untyped) -> bool?
  def <= other
    raise TypeError, "compared with non class/module" unless other.is_a?(Module)
    return true if equal?(other)
    return true if ancestors.any? { |a| a.equal?(other) }
    return false if other.ancestors.any? { |a| a.equal?(self) }
    nil
  end

  # @frozen
  #: (untyped) -> bool?
  def < other
    return false if equal?(other)
    self <= other
  end

  # @frozen
  #: (untyped) -> bool?
  def >= other
    raise TypeError, "compared with non class/module" unless other.is_a?(Module)
    return true if equal?(other)
    cmp = self <= other
    cmp.nil? ? nil : !cmp
  end

  # @frozen
  #: (untyped) -> bool?
  def > other
    raise TypeError, "compared with non class/module" unless other.is_a?(Module)
    return false if equal?(other)
    cmp = self <= other
    cmp.nil? ? nil : !cmp
  end

  # @frozen
  #: (untyped) -> Integer?
  def <=> other
    return 0 if equal?(other)
    return nil unless other.is_a?(Module)
    cmp = self <= other
    return -1 if cmp == true
    return 1 if cmp == false
    nil
  end

  # @frozen
  #: (*Module) -> self
  def prepend *mods
    raise ArgumentError, "wrong number of arguments (given 0, expected 1+)" if mods.empty?
    i = 0
    while i < mods.length
      m = mods[i]
      if !m.is_a?(Module) || m.is_a?(Class)
        raise TypeError, "wrong argument type #{m.class} (expected Module)"
      end
      raise TypeError, "Cannot prepend refinement" if m.is_a?(Refinement)
      i += 1
    end
    i = mods.length
    while i > 0
      i -= 1
      Primitive.send mods[i], :prepend_features, self
      Primitive.send mods[i], :prepended, self
    end
    self
  end

  private

  # @frozen
  #: () ?{ (Module) -> untyped } -> nil
  def initialize &blk
    module_exec(self, &blk) unless blk.nil?
    nil
  end

  # @frozen
  #: (Module) -> self
  def prepend_features mod
    Primitive.rb_prepend_module mod, self
    self
  end

  # @frozen
  #: (Module) -> nil
  def prepended mod
    nil
  end

  # @frozen
  #: (untyped) -> untyped
  def extend_object obj
    Primitive.rb_mod_include_module obj.singleton_class, self
    obj
  end

  # @frozen
  #: (untyped) -> nil
  def extended obj
    nil
  end

  # @frozen
  #: (Symbol | String, *(Symbol | String)) -> nil
  def ruby2_keywords name, *names
    nil
  end

  # @frozen
  #: (Symbol) -> nil
  def method_added name
    nil
  end

  # @frozen
  #: (Symbol) -> nil
  def method_removed name
    nil
  end

  # @frozen
  #: (Symbol) -> nil
  def method_undefined name
    nil
  end
end

class Class
  undef_method :prepend_features if private_method_defined?(:prepend_features)
  undef_method :extend_object if private_method_defined?(:extend_object)
end

class Refinement
  # @rbs!
  #   def target: () -> Module?
  #   def include: (*Module) -> bot
  #   def prepend: (*Module) -> bot
  #   def import_methods: (*Module) -> self
  #   def to_s: () -> String
  #   def inspect: () -> String

  undef_method :append_features if private_method_defined?(:append_features)
  undef_method :prepend_features if private_method_defined?(:prepend_features)
  undef_method :extend_object if private_method_defined?(:extend_object)
end
