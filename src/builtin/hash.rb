# frozen_string_literal: true

#: [K, V]
class Hash
  # @rbs!
  #   def size: () -> fix
  #   def keys: () -> Array
  #   def include?: (untyped) -> bool
  #   def clear: () -> Hash
  #   def update: (*untyped) ?{ (untyped, untyped, untyped) -> untyped } -> Hash

  alias length size
  alias store []=
  alias member? include?
  alias key? include?
  alias has_key? include?

  # @frozen
  #: (*untyped) -> Hash
  def self.[] *args
    if args.length.equal? 1
      arg = args[0]
      h = try_convert(arg)
      if h
        out = allocate
        h.each { |k, v| out[k] = v }
        return out
      end
      ary = Array.try_convert(arg)
      if ary
        out = allocate
        i = 0
        while i < ary.length
          e = ary[i]
          v = Array.try_convert(e)
          if v.nil?
            name = e.nil? || e.equal?(true) || e.equal?(false) ? e.inspect : e.class
            raise ArgumentError, "wrong element type #{name} at #{i} (expected array)"
          end
          unless v.length.equal?(1) || v.length.equal?(2)
            raise ArgumentError, "invalid number of elements (#{v.length} for 1..2)"
          end
          out[v[0]] = v[1]
          i = i.saturating_succ
        end
        return out
      end
    end
    raise ArgumentError, "odd number of arguments for Hash" unless (args.length & 1).equal? 0
    out = allocate
    i = 0
    while i < args.length
      out[args[i]] = args[i + 1]
      i += 2
    end
    out
  end

  # @frozen
  #: (untyped) -> Hash?
  def self.try_convert obj
    return obj if obj.is_a?(Hash)
    return nil unless Primitive.rb_respond_to(obj, :to_hash)
    res = obj.to_hash
    unless res.nil? || res.is_a?(Hash)
      raise TypeError, "can't convert #{obj.class} into Hash (#{obj.class}#to_hash gives #{res.class})"
    end
    res
  end

  # @frozen
  #: (*untyped, ?capacity: Integer?) ?{ (Hash, untyped) -> untyped } -> self
  def initialize *args, capacity: nil, &block
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    if args.length > 1
      raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 0..1)"
    end
    if block
      raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 0)" unless args.empty?
      self.default_proc = block
    elsif args.length == 1
      Primitive.rb_hash_set_default(self, args[0], false)
    else
      Primitive.rb_hash_set_default(self, nil, false)
    end
    self
  end

  # @frozen
  #: (*untyped) -> untyped
  def default *args
    if args.length > 1
      raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 0..1)"
    end
    if (p = Primitive.rb_hash_get_default(self, true))
      return nil if args.empty?
      p.call(self, args[0])
    else
      Primitive.rb_hash_get_default(self, false)
    end
  end

  # @frozen
  #: (untyped) -> untyped
  def default= value
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    Primitive.rb_hash_set_default(self, value, false)
  end

  # @frozen
  #: () -> Proc?
  def default_proc
    Primitive.rb_hash_get_default(self, true)
  end

  # @frozen
  #: (untyped) -> untyped
  def default_proc= proc_or_nil
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    if proc_or_nil.nil?
      Primitive.rb_hash_set_default(self, nil, false)
      return nil
    end

    p = if proc_or_nil.is_a?(Proc)
      proc_or_nil
    elsif Primitive.rb_respond_to(proc_or_nil, :to_proc)
      converted = proc_or_nil.to_proc
      unless converted.is_a?(Proc)
        raise TypeError, "can't convert #{proc_or_nil.class} to Proc (#{proc_or_nil.class}#to_proc gives #{converted.class})"
      end
      converted
    else
      raise TypeError, "wrong default_proc type #{proc_or_nil.class} (expected Proc)"
    end

    if p.lambda?
      arity = p.arity
      if arity >= 0 && arity != 2
        raise TypeError, "default_proc takes two arguments (2 for #{arity})"
      elsif arity < 0 && (-arity - 1) > 2
        raise TypeError, "default_proc takes two arguments (2 for #{-arity - 1})"
      end
    end

    Primitive.rb_hash_set_default(self, p, true)
    proc_or_nil
  end

  # @frozen
  #: (untyped) ?{ (untyped) -> untyped } -> untyped
  def delete key
    sentinel = Object.new
    val = Primitive.rb_hash_delete(self, key, sentinel)
    if val.equal? sentinel
      block_given? ? yield(key) : nil
    else
      val
    end
  end

  # @frozen
  #: (untyped) -> Array?
  def assoc key
    each do |k, v|
      return [k, v] if k == key
    end
    nil
  end

  # @frozen
  #: (untyped) -> Array?
  def rassoc value
    each do |k, v|
      return [k, v] if v == value
    end
    nil
  end

  # @frozen
  #: (untyped) -> untyped
  def deconstruct_keys keys
    self
  end

  # @frozen
  #: () ?{ (untyped) -> void } -> (Hash | Enumerator)
  def each_key
    return to_enum(:each_key) { size } unless block_given?
    bound = Primitive.rb_hash_entry_bound(self)
    rebuilds = Primitive.rb_hash_rebuilds(self)
    i = 0
    while (at = Primitive.rb_hash_entry_next(self, i, bound, rebuilds))
      i = at.saturating_succ
      yield Primitive.rb_hash_entry_key(self, at)
    end
    self
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> untyped } -> Array
  def fetch_values *keys
    out = []
    i = 0
    while i < keys.length
      k = keys[i]
      if key? k
        out << self[k]
      elsif block_given?
        out << yield(k)
      else
        raise KeyError.new("key not found: #{k.inspect}", receiver: self, key: k)
      end
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: (?Integer) -> Array
  def flatten level = 1
    level = Primitive.coerce_to(level, :int)
    to_a.flatten(level)
  end

  # @frozen
  #: () -> Hash
  def invert
    out = {}
    each { |k, v| out[v] = k }
    out
  end

  # @frozen
  #: (untyped) -> untyped
  def key value
    each do |k, v|
      return k if v == value
    end
    nil
  end

  # @frozen
  #: (untyped) -> bool
  def value? value
    each_value do |v|
      return true if v == value
    end
    false
  end
  alias has_value? value?

  # @frozen
  #: (*untyped) -> Array
  def values_at *keys
    out = []
    i = 0
    while i < keys.length
      out << self[keys[i]]
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: () -> self
  def to_hash
    self
  end

  # @frozen
  #: () -> bool
  def empty?
    size.equal? 0
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal? other
    unless other.is_a? Hash
      return false unless Primitive.rb_respond_to(other, :to_hash)
      return other == self ? true : false
    end
    return false unless size == other.size
    return true if size.equal? 0
    return false unless compare_by_identity? == other.compare_by_identity?
    return true unless Primitive.rb_recursion_push(:==, self, other)
    begin
      sentinel = Object.new
      each do |k, v|
        ov = Primitive.rb_hash_aref_raw(other, k, sentinel)
        return false if ov.equal? sentinel
        return false unless v.equal?(ov) || v == ov
      end
      true
    ensure
      Primitive.rb_recursion_pop(:==, self, other)
    end
  end

  # @frozen
  #: (untyped) -> bool
  def eql? other
    return true if equal? other
    unless other.is_a? Hash
      return false unless Primitive.rb_respond_to(other, :to_hash)
      return other.eql?(self) ? true : false
    end
    return false unless size == other.size
    return true if size.equal? 0
    return false unless compare_by_identity? == other.compare_by_identity?
    return true unless Primitive.rb_recursion_push(:eql?, self, other)
    begin
      sentinel = Object.new
      each do |k, v|
        ov = Primitive.rb_hash_aref_raw(other, k, sentinel)
        return false if ov.equal? sentinel
        return false unless v.equal?(ov) || v.eql?(ov)
      end
      true
    ensure
      Primitive.rb_recursion_pop(:eql?, self, other)
    end
  end

  # @frozen
  #: () -> fix
  def hash
    outer = Primitive.rb_recursion_outer(:hash)
    unless Primitive.rb_recursion_push(:hash, self, nil)
      Primitive.rb_throw(:__recursive_hash__, 0) unless outer
      return 0
    end
    Primitive.rb_catch_push(:__recursive_hash__) if outer
    begin
      h = Primitive.rb_hash_start(size)
      each do |k, v|
        pair_h = Primitive.rb_hash_start(k.hash)
        pair_h = Primitive.rb_hash_uint(pair_h, v.hash)
        h ^= pair_h
      end
      h
    ensure
      Primitive.rb_catch_pop if outer
      Primitive.rb_recursion_pop(:hash, self, nil)
    end
  end

  # @frozen
  #: (untyped) -> bool
  def < other
    other = coerce_to_hash(other)
    return false if equal?(other) || size >= other.size
    subset_of?(other)
  end

  # @frozen
  #: (untyped) -> bool
  def <= other
    other = coerce_to_hash(other)
    return true if equal?(other)
    return false if size > other.size
    subset_of?(other)
  end

  # @frozen
  #: (untyped) -> bool
  def > other
    other = coerce_to_hash(other)
    return false if equal?(other) || size <= other.size
    other < self
  end

  # @frozen
  #: (untyped) -> bool
  def >= other
    other = coerce_to_hash(other)
    return true if equal?(other)
    return false if size < other.size
    other <= self
  end

  # @frozen
  #: (untyped, *untyped) -> untyped
  def dig key, *rest
    value = self[key]
    return value if rest.empty? || value.nil?
    raise TypeError, "#{value.class} does not have #dig method" unless Primitive.rb_respond_to(value, :dig)
    value.dig(*rest)
  end

  # @frozen
  #: (untyped key, ?untyped default) ?{ (untyped) -> untyped } -> untyped
  def fetch key, *default
    if default.length > 1
      raise ArgumentError, "wrong number of arguments (given #{default.length + 1}, expected 1..2)"
    end
    warn "warning: block supersedes default value argument" if block_given? && default.length > 0
    sentinel = Object.new
    val = Primitive.rb_hash_aref_raw(self, key, sentinel)
    unless val.equal? sentinel
      return val
    end
    if block_given?
      yield key
    elsif default.length > 0
      default[0]
    else
      raise KeyError.new("key not found: #{key.inspect}", receiver: self, key: key)
    end
  end

  # Every live entry in insertion order. The cursor is `RHash.Iterator` with its
  # state — index, entry bound, rebuild count — in the three locals below, so a
  # collection during the block moves nothing this loop is holding.
  #
  # `yield_pair` leaves the packing to the yield: a block binding two halves gets
  # two values, anything else gets one `[key, value]`, decided from an arity the
  # VM is already reading. Asking here instead would put a second copy of that
  # rule in Ruby, and a branch an inliner would have to fold back out.
  # @frozen
  #: () ?{ (untyped, untyped) -> void } -> (Hash | Enumerator)
  def each
    return to_enum(:each) { size } unless block_given?
    bound = Primitive.rb_hash_entry_bound(self)
    rebuilds = Primitive.rb_hash_rebuilds(self)
    i = 0
    while (at = Primitive.rb_hash_entry_next(self, i, bound, rebuilds))
      i = at.saturating_succ
      Primitive.yield_pair(
        Primitive.rb_hash_entry_key(self, at),
        Primitive.rb_hash_entry_value(self, at),
      )
    end
    self
  end
  alias each_pair each

  # @frozen
  #: () ?{ (untyped) -> void } -> (Hash | Enumerator)
  def each_value
    return to_enum(:each_value) { size } unless block_given?
    bound = Primitive.rb_hash_entry_bound(self)
    rebuilds = Primitive.rb_hash_rebuilds(self)
    i = 0
    while (at = Primitive.rb_hash_entry_next(self, i, bound, rebuilds))
      i = at.saturating_succ
      yield Primitive.rb_hash_entry_value(self, at)
    end
    self
  end

  # @frozen
  #: () -> Array
  def values
    out = []
    each_value { |v| out << v }
    out
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> (Hash | Enumerator)
  def select
    return to_enum(:select) { size } unless block_given?
    out = {}
    out.compare_by_identity if compare_by_identity?
    each { |k, v| out[k] = v if yield(k, v) }
    out
  end
  alias filter select

  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> (Hash | Enumerator)
  def reject
    return to_enum(:reject) { size } unless block_given?
    out = {}
    out.compare_by_identity if compare_by_identity?
    each { |k, v| out[k] = v unless yield(k, v) }
    out
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> (Hash | Enumerator)
  def delete_if
    return to_enum(:delete_if) { size } unless block_given?
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    bound = Primitive.rb_hash_entry_bound(self)
    rebuilds = Primitive.rb_hash_rebuilds(self)
    i = 0
    while (at = Primitive.rb_hash_entry_next(self, i, bound, rebuilds))
      i = at.saturating_succ
      k = Primitive.rb_hash_entry_key(self, at)
      v = Primitive.rb_hash_entry_value(self, at)
      Primitive.rb_hash_entry_delete(self, at) if yield(k, v)
    end
    self
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> (Hash | Enumerator | nil)
  def reject!
    return to_enum(:reject!) { size } unless block_given?
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    n = size
    delete_if { |k, v| yield(k, v) }
    size == n ? nil : self
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> (Hash | Enumerator)
  def keep_if
    return to_enum(:keep_if) { size } unless block_given?
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    bound = Primitive.rb_hash_entry_bound(self)
    rebuilds = Primitive.rb_hash_rebuilds(self)
    i = 0
    while (at = Primitive.rb_hash_entry_next(self, i, bound, rebuilds))
      i = at.saturating_succ
      k = Primitive.rb_hash_entry_key(self, at)
      v = Primitive.rb_hash_entry_value(self, at)
      Primitive.rb_hash_entry_delete(self, at) unless yield(k, v)
    end
    self
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> (Hash | Enumerator | nil)
  def select!
    return to_enum(:select!) { size } unless block_given?
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    n = size
    keep_if { |k, v| yield(k, v) }
    size == n ? nil : self
  end
  alias filter! select!

  # @frozen
  #: () -> Hash
  def compact
    out = Primitive.rb_hash_dup(self)
    out.compact!
    out
  end

  # @frozen
  #: () -> Hash?
  def compact!
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    n = size
    bound = Primitive.rb_hash_entry_bound(self)
    rebuilds = Primitive.rb_hash_rebuilds(self)
    i = 0
    while (at = Primitive.rb_hash_entry_next(self, i, bound, rebuilds))
      i = at.saturating_succ
      v = Primitive.rb_hash_entry_value(self, at)
      Primitive.rb_hash_entry_delete(self, at) if v.nil?
    end
    size == n ? nil : self
  end

  # @frozen
  #: (*untyped) -> Hash
  def slice *keys
    out = {}
    out.compare_by_identity if compare_by_identity?
    return out if keys.empty?
    sentinel = Object.new
    i = 0
    while i < keys.length
      k = keys[i]
      v = Primitive.rb_hash_aref_raw(self, k, sentinel)
      out[k] = v unless v.equal? sentinel
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: (*untyped) -> Hash
  def except *keys
    out = Primitive.rb_hash_dup(self)
    Primitive.rb_hash_set_default(out, nil, false)
    i = 0
    while i < keys.length
      out.delete(keys[i])
      i = i.saturating_succ
    end
    out
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> untyped } -> (Hash | Enumerator)
  def transform_keys *args
    if args.length > 1
      raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 0..1)"
    end
    if args.empty?
      return to_enum(:transform_keys) { size } unless block_given?
      out = {}
      each { |k, v| out[yield(k)] = v }
      return out
    end
    trans = coerce_to_hash(args[0])
    out = {}
    return out if empty?
    sentinel = Object.new
    with_block = block_given?
    each do |k, v|
      nk = Primitive.rb_hash_aref_raw(trans, k, sentinel)
      if nk.equal? sentinel
        nk = with_block ? yield(k) : k
      end
      out[nk] = v
    end
    out
  end

  # @frozen
  #: (*untyped) ?{ (untyped) -> untyped } -> (self | Enumerator)
  def transform_keys! *args
    if args.length > 1
      raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 0..1)"
    end
    if args.empty?
      return to_enum(:transform_keys!) { size } unless block_given?
      trans = nil
    else
      trans = coerce_to_hash(args[0])
    end
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    return self if empty?
    pairs = []
    each { |k, v| pairs << k << v }
    new_keys = {}
    new_keys.compare_by_identity if compare_by_identity?
    sentinel = Object.new
    with_block = block_given?
    i = 0
    while i < pairs.length
      k = pairs[i]
      v = pairs[i + 1]
      if trans.nil?
        nk = yield(k)
      else
        nk = Primitive.rb_hash_aref_raw(trans, k, sentinel)
        if nk.equal? sentinel
          nk = with_block ? yield(k) : k
        end
      end
      Primitive.rb_hash_delete(self, k, sentinel) unless new_keys.key?(k)
      self[nk] = v
      new_keys[nk] = true
      i += 2
    end
    self
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (Hash | Enumerator)
  def transform_values
    return to_enum(:transform_values) { size } unless block_given?
    out = {}
    out.compare_by_identity if compare_by_identity?
    each { |k, v| out[k] = yield(v) }
    out
  end

  # @frozen
  #: () ?{ (untyped) -> untyped } -> (self | Enumerator)
  def transform_values!
    return to_enum(:transform_values!) { size } unless block_given?
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?
    bound = Primitive.rb_hash_entry_bound(self)
    rebuilds = Primitive.rb_hash_rebuilds(self)
    i = 0
    while (at = Primitive.rb_hash_entry_next(self, i, bound, rebuilds))
      i = at.saturating_succ
      v = Primitive.rb_hash_entry_value(self, at)
      Primitive.rb_hash_entry_set_value(self, at, yield(v))
    end
    self
  end

  # @frozen
  #: () -> self
  def rehash
    Primitive.rb_hash_rehash(self)
  end

  # @frozen
  #: () ?{ (untyped, untyped) -> untyped } -> Hash
  def to_h
    if block_given?
      out = {}
      each do |k, v|
        pair = yield(k, v)
        ary = Array.try_convert(pair)
        raise TypeError, "wrong element type #{pair.class} (expected array)" if ary.nil?
        raise ArgumentError, "element has wrong array length (expected 2, was #{ary.length})" unless ary.length.equal? 2
        out[ary[0]] = ary[1]
      end
      return out
    end
    return self if self.class.equal? Hash
    out = {}
    Primitive.rb_hash_initialize_copy(out, self)
    out
  end

  # @frozen
  #: () -> Proc
  def to_proc
    h = self
    lambda { |k| h[k] }
  end

  # @frozen
  #: () -> String
  def inspect
    return "{}" if size.equal? 0
    return "{...}" unless Primitive.rb_recursion_push(:inspect, self, nil)
    begin
      out = +"{"
      first = true
      each do |key, value|
        out << ", " unless first
        first = false
        if key.is_a?(Symbol)
          name = key.to_s
          name = name.inspect if Primitive.rb_sym_key_needs_quote(key)
          out << name << ": " << inspect_str(value)
        else
          out << inspect_str(key) << " => " << inspect_str(value)
        end
      end
      out << "}"
    ensure
      Primitive.rb_recursion_pop(:inspect, self, nil)
    end
  end

  alias to_s inspect

  # @frozen
  #: (*untyped) ?{ (untyped, untyped, untyped) -> untyped } -> Hash
  def merge! *others
    # CRuby checks the receiver before it looks at the arguments, so a frozen
    # hash raises even when there is nothing to copy in.
    raise FrozenError, "can't modify frozen #{self.class}" if frozen?

    resolve = block_given?
    others.each do |other|
      other = coerce_to_hash(other)
      other.each do |key, value|
        # An existing key keeps its position, so this is an assignment either
        # way — only the value the block picks differs.
        self[key] = resolve && key?(key) ? yield(key, self[key], value) : value
      end
    end
    self
  end

  alias update merge!

  # @frozen
  #: (*untyped) ?{ (untyped, untyped, untyped) -> untyped } -> Hash
  def merge *others, &block
    others = others.map { |other| coerce_to_hash(other) }
    out = dup
    others.each { |other| Primitive.rb_hash_drop_type_unless_fits(out, other) }
    out.merge!(*others, &block)
  end

  # @frozen
  #: (untyped) -> self
  def replace orig
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    orig = coerce_to_hash(orig)
    return self if equal? orig
    Primitive.rb_hash_initialize_copy self, orig
    self
  end

  private

  # @frozen
  #: (untyped) -> self
  def initialize_copy orig
    return self if equal? orig
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    raise TypeError, "initialize_copy should take same class object" unless self.class.equal? orig.class
    Primitive.rb_hash_initialize_copy self, orig
    self
  end

  # @frozen
  #: (untyped) -> String
  def inspect_str obj
    s = obj.inspect
    return s if Primitive.rb_builtin_is_string(s)
    s = s.to_s
    return s if Primitive.rb_builtin_is_string(s)
    ::Kernel.instance_method(:to_s).bind_call(obj)
  end

  # @frozen
  #: (Hash) -> bool
  def subset_of? other
    sentinel = Object.new
    each do |k, v|
      ov = Primitive.rb_hash_aref_raw(other, k, sentinel)
      return false if ov.equal? sentinel
      return false unless v.equal?(ov) || v == ov
    end
    true
  end

  # @frozen
  #: (untyped) -> Hash
  def coerce_to_hash other
    return other if other.is_a?(Hash)

    unless Primitive.rb_respond_to(other, :to_hash)
      raise TypeError, "no implicit conversion of #{other.class} into Hash"
    end

    converted = other.to_hash
    unless converted.is_a?(Hash)
      raise TypeError, "can't convert #{other.class} into Hash (#{other.class}#to_hash gives #{converted.class})"
    end
    converted
  end
end
