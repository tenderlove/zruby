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
  end
end
