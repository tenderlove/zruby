class RubyVM::FrozenCore
  # @rbs!
  #   def raise: (*untyped, **untyped) -> bot
  #   def ary_concat: (Array, untyped) -> Array
  #   def ary_push: (Array, untyped) -> Array
  #   def ary_rest: (Array, Integer, Integer) -> Array
  #   def ary_post: (Array, Integer, Integer) -> Array
  #   def undefine_method: (untyped, Symbol) -> nil

  # @frozen
  #: (untyped) -> Array
  def coerce_to_ary obj
    if Primitive.rb_check_respond_to(obj, :to_ary)
      res = Primitive.send(obj, :to_ary)
      if nil.equal?(res)
        [obj]
      elsif Primitive.rb_builtin_is_array(res)
        res
      else
        raise TypeError, "can't convert #{obj.class} to Array (#{obj.class}#to_ary gives #{res.class})"
      end
    else
      [obj]
    end
  end

  # Coerce a splat argument (`foo(*obj)`) to an Array, following the `to_a`
  # rules: an object with `to_a` must return an Array or nil; invalid results
  # raise TypeError, while objects without `to_a` are wrapped. `*nil` is empty
  # without asking `nil.to_a`.
  # @frozen
  #: (untyped) -> Array
  def coerce_to_a obj
    if nil.equal?(obj)
      []
    elsif Primitive.rb_check_respond_to(obj, :to_a)
      res = Primitive.send(obj, :to_a)
      if Primitive.rb_builtin_is_array(res)
        res
      elsif nil.equal?(res)
        [obj]
      else
        raise TypeError, "can't convert #{obj.class} to Array (#{obj.class}#to_a gives #{res.class})"
      end
    else
      [obj]
    end
  end

  COERCE_SENTINEL = ::Object.new.freeze
  private_constant :COERCE_SENTINEL

  # @frozen
  #: (untyped) -> String
  def coerce_to_str obj
    res = Primitive.rb_check_funcall(obj, :to_str, COERCE_SENTINEL)
    if COERCE_SENTINEL.equal?(res)
      desc = nil.equal?(obj) || true.equal?(obj) || false.equal?(obj) ? obj.inspect : ::Kernel.instance_method(:class).bind_call(obj)
      raise TypeError, "no implicit conversion of #{desc} into String"
    end
    unless Primitive.rb_builtin_is_string(res)
      cls = ::Kernel.instance_method(:class).bind_call(obj)
      res_cls = ::Kernel.instance_method(:class).bind_call(res)
      raise TypeError, "can't convert #{cls} into String (#{cls}#to_str gives #{res_cls})"
    end
    res
  end

  # @frozen
  #: (untyped) -> Array
  def coerce_to_array obj
    unless Primitive.rb_check_respond_to(obj, :to_ary)
      desc = obj.nil? || obj == true || obj == false ? obj.inspect : obj.class
      raise TypeError, "no implicit conversion of #{desc} into Array"
    end
    res = Primitive.send(obj, :to_ary)
    unless Primitive.rb_builtin_is_array(res)
      raise TypeError, "can't convert #{obj.class} into Array (#{obj.class}#to_ary gives #{res.class})"
    end
    res
  end

  # @frozen
  #: (untyped) -> Hash
  def coerce_to_hash obj
    unless Primitive.rb_check_respond_to(obj, :to_hash)
      desc = obj.nil? || obj == true || obj == false ? obj.inspect : obj.class
      raise TypeError, "no implicit conversion of #{desc} into Hash"
    end
    res = Primitive.send(obj, :to_hash)
    unless res.is_a?(Hash)
      raise TypeError, "can't convert #{obj.class} into Hash (#{obj.class}#to_hash gives #{res.class})"
    end
    res
  end

  # @frozen
  #: (untyped) -> Hash
  def coerce_to_kwsplat obj
    return {} if nil.equal?(obj)
    coerce_to_hash(obj)
  end

  # A named capture's value for `/(?<name>...)/ =~ s`, nil when nothing matched.
  # @frozen
  #: (MatchData?, Symbol) -> String?
  def named_capture md, name
    nil.equal?(md) ? nil : md[name]
  end

  # `**other` in a Hash literal. `**nil` adds nothing.
  # @frozen
  #: (Hash, untyped) -> Hash
  def hash_merge_kwd hash, other
    nil.equal?(other) ? hash : hash.merge!(other)
  end

  # A last Array literal element made only of `**`s is left out when empty.
  # @frozen
  #: (Array, Hash) -> Array
  def ary_push_kwsplat ary, hash
    hash.empty? ? ary : ary_push(ary, hash)
  end

  # A range literal's ends have to compare, as in `Range.new`.
  # @frozen
  #: (untyped, untyped) -> nil
  def check_range b, e
    return nil if nil.equal?(b) || nil.equal?(e)
    raise ArgumentError, "bad value for range" if (b <=> e).nil?
    nil
  end

  # @frozen
  #: (untyped) -> fix
  def coerce_to_long obj
    if obj.is_a?(Float)
      i = obj.to_i
      raise RangeError, "float #{obj} out of range of integer" unless Primitive.rb_builtin_is_fixnum(i)
      return i
    end
    raise RangeError, "bignum too big to convert into 'long'" if obj.is_a?(Integer)
    unless Primitive.rb_check_respond_to(obj, :to_int)
      desc = obj.nil? || obj == true || obj == false ? obj.inspect : obj.class
      raise TypeError, "no implicit conversion of #{desc} into Integer"
    end
    res = Primitive.send(obj, :to_int)
    unless Primitive.rb_builtin_is_fixnum(res)
      raise TypeError, "can't convert #{obj.class} into Integer (#{obj.class}#to_int gives #{res.class})"
    end
    res
  end

  # @frozen
  #: (untyped) -> Proc
  def coerce_to_block obj
    cref = Primitive.rb_caller_cref
    if Primitive.rb_cref_has_refinements(cref)
      unless Primitive.rb_respond_to_with_cref(obj, :to_proc, cref)
        raise TypeError, "no implicit conversion of #{obj.class} into Proc"
      end
      res = Primitive.rb_call_with_cref(obj, :to_proc, cref)
      unless Primitive.rb_builtin_is_proc(res)
        raise TypeError, "can't convert #{obj.class} into Proc (#{obj.class}#to_proc gives #{res.class})"
      end
      if Primitive.rb_is_symbol_proc(res)
        res = Primitive.rb_block_inherit_refinements(res, cref)
      end
      return res
    end
    unless Primitive.rb_respond_to(obj, :to_proc)
      raise TypeError, "no implicit conversion of #{obj.class} into Proc"
    end
    res = obj.to_proc
    unless Primitive.rb_builtin_is_proc(res)
      raise TypeError, "can't convert #{obj.class} into Proc (#{obj.class}#to_proc gives #{res.class})"
    end
    res
  end

  # @frozen
  #: (untyped, untyped) -> bool
  def case_splat_eqq ary, target
    ary = coerce_to_a(ary)
    i = 0
    while i < ary.length
      return true if ary[i] === target
      i += 1
    end
    false
  end

  # Pattern matching (`case/in`, `=>`, `in`). The compiler emits the tests and
  # branches; these do the parts that need a Ruby-level check or error.

  # Holds the `case` subject's #deconstruct, which every array or find pattern
  # in the `case` shares.
  # @frozen
  #: () -> Array
  def pm_cache
    []
  end

  # @frozen
  #: (Array) -> bool
  def pm_cached cache
    cache.length > 0
  end

  # @frozen
  #: (untyped) -> Array
  def pm_check_deconstruct ary
    raise TypeError, "deconstruct must return Array" unless Primitive.rb_builtin_is_array(ary)
    ary
  end

  # @frozen
  #: (untyped) -> Hash
  def pm_check_deconstruct_keys hash
    raise TypeError, "deconstruct_keys must return Hash" unless Hash === hash
    hash
  end

  # @frozen
  #: (*Symbol) -> Array
  def pm_keys *keys
    keys
  end

  # @frozen
  #: (Array, Integer, bool) -> bool
  def pm_length_ok ary, count, rest
    rest ? ary.length >= count : ary.length == count
  end

  # What `*rest` binds: everything between the leading and trailing patterns.
  # @frozen
  #: (Array, Integer, Integer) -> Array
  def pm_slice ary, from, post
    ary[from, ary.length - from - post]
  end

  # @frozen
  #: (Array, Integer) -> Integer
  def pm_find_limit ary, count
    ary.length - count
  end

  # @frozen
  #: (Array, Integer, Integer) -> Array
  def pm_find_post ary, at, count
    ary[(at + count)..]
  end

  # A `=>` (or lone `in` clause) whose hash pattern names a missing key says
  # which key it was.
  # @frozen
  #: (Hash, Symbol) -> true
  def pm_key_required hash, key
    return true if hash.key?(key)
    raise NoMatchingPatternKeyError.new("key not found: #{key.inspect}", matchee: hash, key: key)
  end

  # What `**rest` binds: the pairs the pattern didn't name.
  # @frozen
  #: (Hash, Array) -> Hash
  def pm_hash_rest hash, keys
    rest = hash.dup
    keys.each { |k| rest.delete(k) }
    rest
  end

  # @frozen
  #: (Hash, Array) -> bool
  def pm_hash_rest_empty hash, keys
    hash.each_key { |k| return false unless keys.include?(k) }
    true
  end

  # @frozen
  #: (untyped) -> bot
  def pm_no_match value
    raise NoMatchingPatternError, value.inspect
  end

  # `rescue *list`: each element has to be a class or module.
  # @frozen
  #: (untyped, untyped) -> bool
  def rescue_splat_eqq ary, exc
    ary = coerce_to_a(ary)
    i = 0
    while i < ary.length
      klass = ary[i]
      raise TypeError, "class or module required for rescue clause" unless Module === klass
      return true if klass === exc
      i += 1
    end
    false
  end

  # @frozen
  #: (untyped) -> bool
  def case_splat_test ary
    ary = coerce_to_a(ary)
    i = 0
    while i < ary.length
      return true if ary[i]
      i += 1
    end
    false
  end

  # @frozen
  #: () { () -> untyped } -> untyped
  def eval_inline
    yield
  end

  # @frozen
  #: (Binding) -> nil
  def binding_extend b
    Primitive.rb_binding_extend(b)
  end

  # @frozen
  #: (String) -> bot
  def raise_syntax_error msg
    raise SyntaxError, msg
  end

  # @frozen
  #: (String) -> bot
  def raise_local_jump_error msg
    raise LocalJumpError, msg
  end
end

class RubyVM::InstructionSequence
  # @rbs!
  #   def self.of: (untyped) -> InstructionSequence?
  #   def path: () -> String
  #   def absolute_path: () -> String?
  #   def disasm: () -> String
end

class RubyVM::CRef
  # @rbs!
  #   def visibility: () -> Symbol
  #   def outer: () -> untyped
  #   def klass: () -> untyped
end
