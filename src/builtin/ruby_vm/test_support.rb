module RubyVM
  module TestSupport
    def self.colliding_keys(hash)
      Primitive.rb_test_colliding_keys(hash)
    end

    def self.home_bin(hash, key)
      Primitive.rb_test_home_bin(hash, key)
    end
  end
end
