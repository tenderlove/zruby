# frozen_string_literal: true

class Random
  # @frozen
  #: (Integer) -> String
  def self.urandom n
    Primitive.rb_random_urandom(n)
  end

  # @frozen
  #: () -> Integer
  def self.new_seed
    Random.urandom(16).bytes.inject(0) { |seed, b| (seed << 8) | b }
  end

  # @frozen
  #: (?untyped) -> Integer
  def self.srand seed = new_seed
    unless seed.is_a?(Integer)
      unless Primitive.rb_respond_to(seed, :to_int)
        desc = seed.nil? || seed == true || seed == false ? seed.inspect : seed.class
        raise TypeError, "no implicit conversion of #{desc} into Integer"
      end
      converted = seed.to_int
      unless converted.is_a?(Integer)
        raise TypeError, "can't convert #{seed.class} into Integer (#{seed.class}#to_int gives #{converted.class})"
      end
      seed = converted
    end
    Primitive.rb_random_seed_set(Random, seed)
  end

  # @frozen
  #: (?Integer) -> (Integer | Float)
  def self.rand max = 0
    if max == 0
      Primitive.rb_random_real(Random, true)
    elsif max.is_a?(Float)
      Primitive.rb_random_real(Random, true) * max
    else
      raise ArgumentError, "invalid argument - #{max}" if max < 0
      Primitive.rb_random_ulong_limited(Random, max - 1)
    end
  end
end

module Kernel
  # @frozen
  #: (?Integer) -> (Integer | Float)
  def rand max = 0
    Random.rand max
  end

  # @frozen
  #: (?untyped) -> Integer
  def srand seed = Random.new_seed
    Random.srand seed
  end
end
