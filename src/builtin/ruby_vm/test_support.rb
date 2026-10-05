module RubyVM
  module TestSupport
    def self.colliding_keys(hash)
      Primitive.rb_test_colliding_keys(hash)
    end

    def self.home_bin(hash, key)
      Primitive.rb_test_home_bin(hash, key)
    end

    def self.bin_counts(hash)
      Primitive.rb_test_bin_counts(hash)
    end

    def self.hash_shortcut(key)
      Primitive.rb_test_hash_shortcut(key)
    end

    def self.hash_entry_key(hash, index)
      Primitive.rb_hash_entry_key(hash, index)
    end

    # The `eql` instruction, which no user-visible method reaches: `eql?`, `==` and
    # `equal?` are all redefinable and this is not.
    def self.eql(a, b)
      Primitive.rb_builtin_eql(a, b)
    end

    def self.fixnum_add(a, b)
      Primitive.coerce_to(a, :int) + Primitive.coerce_to(b, :int)
    end

    def self.fixnum_succ(a)
      Primitive.coerce_to(a, :int).succ
    end
  end
end
