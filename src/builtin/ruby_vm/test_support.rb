module RubyVM
  module TestSupport
    # @frozen
    #: (Hash) -> Array[untyped]
    def self.colliding_keys(hash)
      Primitive.rb_test_colliding_keys(hash)
    end

    # @frozen
    #: (Hash, untyped) -> Integer
    def self.home_bin(hash, key)
      Primitive.rb_test_home_bin(hash, key)
    end

    # @frozen
    #: (Hash) -> Array[Integer]
    def self.bin_counts(hash)
      Primitive.rb_test_bin_counts(hash)
    end

    # @frozen
    #: (untyped) -> Integer
    def self.hash_shortcut(key)
      Primitive.rb_test_hash_shortcut(key)
    end

    # @frozen
    #: (Hash, Integer) -> untyped
    def self.hash_entry_key(hash, index)
      Primitive.rb_hash_entry_key(hash, index)
    end

    # The `eql` instruction, which no user-visible method reaches: `eql?`, `==` and
    # `equal?` are all redefinable, but `equal?` in a builtin folds to it.
    # @frozen
    #: (untyped, untyped) -> bool
    def self.eql(a, b)
      a.equal?(b)
    end

    # @frozen
    #: (Integer, Integer) -> Integer
    def self.fixnum_add(a, b)
      Primitive.coerce_to(a, :int) + Primitive.coerce_to(b, :int)
    end

    # @frozen
    #: (Integer) -> Integer
    def self.fixnum_succ(a)
      Primitive.coerce_to(a, :int).succ
    end
  end
end
