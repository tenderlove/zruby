# frozen_string_literal: true

class Hash
  # @rbs!
  #   def size: () -> fix
  #   def keys: () -> Array
  #   def key?: (untyped) -> bool
  #   def clear: () -> Hash
  #   def update: (*untyped) ?{ (untyped, untyped, untyped) -> untyped } -> Hash

  alias length size

  #: () -> bool
  def empty?
    size.equal? 0
  end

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
      raise KeyError, "key not found: #{key.inspect}"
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
  #: () ?{ (untyped, untyped) -> void } -> Hash
  def each
    # `yield` raises this on its own, with the same message — but not for an empty
    # hash, where the loop body never runs. Native `each` refused either way.
    raise LocalJumpError, "no block given (yield)" unless block_given?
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

  #: () ?{ (untyped, untyped) -> untyped } -> Hash
  def select
    raise NotImplementedError, "Hash#select without a block needs Enumerator" unless block_given?
    out = {}
    out.compare_by_identity if compare_by_identity?
    each { |k, v| out[k] = v if yield(k, v) }
    out
  end
  alias filter select

  #: () ?{ (untyped, untyped) -> untyped } -> Hash
  def reject
    raise NotImplementedError, "Hash#reject without a block needs Enumerator" unless block_given?
    out = {}
    out.compare_by_identity if compare_by_identity?
    each { |k, v| out[k] = v unless yield(k, v) }
    out
  end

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

  private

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
