# frozen_string_literal: true

class Hash
  # @rbs!
  #   def size: () -> Integer
  #   def keys: () -> Array
  #   def key?: (untyped) -> bool
  #   def clear: () -> Hash
  #   def each: () ?{ (untyped, untyped) -> void } -> Hash
  #   def update: (*untyped) ?{ (untyped, untyped, untyped) -> untyped } -> Hash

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
