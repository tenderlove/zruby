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
    Primitive.rb_random_seed_set(Random, to_seed(seed))
  end

  # @frozen
  #: () -> Integer
  def self.seed
    Primitive.rb_random_seed(Random)
  end

  # @frozen
  #: (untyped) -> String
  def self.bytes n
    Primitive.rb_random_bytes(Random, Primitive.coerce_to(n, :long))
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

  class << self
    private

    # @frozen
    #: () -> Integer
    def state
      Primitive.rb_random_state(Random)
    end

    # @frozen
    #: () -> Integer
    def left
      Primitive.rb_random_left(Random)
    end

    # @frozen
    #: (untyped) -> Integer
    def to_seed seed
      return seed if seed.is_a?(Integer)
      unless Primitive.rb_respond_to(seed, :to_int)
        desc = seed.nil? || seed == true || seed == false ? seed.inspect : seed.class
        raise TypeError, "no implicit conversion of #{desc} into Integer"
      end
      converted = seed.to_int
      unless converted.is_a?(Integer)
        raise TypeError, "can't convert #{seed.class} into Integer (#{seed.class}#to_int gives #{converted.class})"
      end
      converted
    end
  end

  # @frozen
  #: (*untyped) -> self
  def initialize *args
    raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 0..1)" if args.length > 1
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    Primitive.rb_random_seed_set(self, args.empty? ? nil : Random.__send__(:to_seed, args[0]))
    self
  end

  # @frozen
  #: () -> Integer
  def seed
    Primitive.rb_random_seed(self)
  end

  # @frozen
  #: (untyped) -> String
  def bytes n
    Primitive.rb_random_bytes(self, Primitive.coerce_to(n, :long))
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    Primitive.rb_random_equal(self, other) && seed == other.seed
  end

  private

  # @frozen
  #: (Random) -> self
  def initialize_copy orig
    return self if equal?(orig)
    raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
    raise TypeError, "initialize_copy should take same class object" unless self.class.equal?(orig.class)
    Primitive.rb_random_copy(self, orig)
  end

  # @frozen
  #: () -> Integer
  def state
    Primitive.rb_random_state(self)
  end

  # @frozen
  #: () -> Integer
  def left
    Primitive.rb_random_left(self)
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
