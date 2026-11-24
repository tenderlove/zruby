# frozen_string_literal: true

class Hash
  # @rbs!
  #   def size: () -> fix
  #   def keys: () -> Array
  #   def key?: (untyped) -> bool
  #   def clear: () -> Hash
  #   def update: (*untyped) ?{ (untyped, untyped, untyped) -> untyped } -> Hash

  alias length size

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
    if args.length > 1
      raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 0..1)"
    end
    if block
      raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 0)" unless args.empty?
      self.default_proc = block
    elsif args.length == 1
      raise FrozenError, "can't modify frozen #{self.class}" if frozen?
      Primitive.rb_hash_set_default(self, args[0], false)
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
  #: () -> bool
  def empty?
    size.equal? 0
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal? other
    unless other.is_a? Hash
      return false unless other.respond_to? :to_hash
      return other == self
    end
    return false unless size == other.size
    each do |k, v|
      return false unless other.key? k
      return false unless v == other[k]
    end
    true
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
    if key? key
      self[key]
    elsif block_given?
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
    each { |k, v| delete(k) if yield(k, v) }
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
          out << name << ": " << value.inspect
        else
          out << key.inspect << " => " << value.inspect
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
  def merge(...)
    Primitive.rb_hash_dup(self).merge!(...)
  end

  # @frozen
  #: (Hash) -> self
  def replace orig
    return self if equal? orig
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    raise TypeError, "initialize_copy should take same class object" unless self.class.equal? orig.class
    Primitive.rb_hash_initialize_copy self, orig
    self
  end

  private

  alias initialize_copy replace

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
