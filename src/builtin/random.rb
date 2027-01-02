# frozen_string_literal: true

class Random
  module Formatter
    # @frozen
    #: (*untyped) -> untyped
    def random_number *args
      Random.__send__(:rand_random_number, self, args)
    end

    # @frozen
    #: (*untyped) -> untyped
    def rand *args
      Random.__send__(:rand_random_number, self, args)
    end
  end

  include Formatter
  extend Formatter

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
  #: (*untyped) -> untyped
  def self.rand *args
    rand_strict(Random, args)
  end

  class << self
    private

    # @frozen
    #: (untyped, Integer) -> String
    def obj_random_bytes rng, n
      v = rng.bytes(n)
      raise TypeError, "wrong argument type #{v.class} (expected String)" unless v.is_a?(String)
      len = v.bytesize
      raise RangeError, "random data too short #{len}" if len < n
      raise RangeError, "random data too long #{len}" if len > n
      v
    end

    # @frozen
    #: (untyped, bool) -> Float
    def random_real rng, excl
      return Primitive.rb_random_real(rng, excl) if rng.equal?(Random) || rng.is_a?(Random)
      a, b = obj_random_bytes(rng, 8).unpack("LL")
      scale = 1.0 / 9007199254740992.0
      if excl
        ((a >> 5) * 67108864.0 + (b >> 6)) * scale
      else
        ((((a << 32) | b) * 9007199254740993) >> 64) * scale
      end
    end

    # @frozen
    #: (untyped, Integer) -> Integer
    def random_ulong_limited rng, limit
      return Primitive.rb_random_ulong_limited(rng, limit) if rng.equal?(Random) || rng.is_a?(Random)
      return 0 if limit == 0
      w = limit.bit_length
      if w <= 62
        n = w > 32 ? 8 : 4
        fmt = w > 32 ? "Q" : "L"
        mask = (1 << w) - 1
        full = (1 << (n * 8)) - 1
        bits = 0
        rest = 0
        while true
          if (mask & ~rest) != 0
            bits = obj_random_bytes(rng, n).unpack1(fmt)
            rest = full
          end
          val = bits & mask
          bits >>= w
          rest >>= w
          return val if val <= limit
        end
      else
        nwords = (w + 31) / 32
        top_bits = w % 32
        mask = top_bits == 0 ? 0xffffffff : (1 << top_bits) - 1
        while true
          words = obj_random_bytes(rng, nwords * 4).unpack("L*")
          words[0] &= mask
          val = 0
          words.each { |word| val = (val << 32) | word }
          return val if val <= limit
        end
      end
    end

    # @frozen
    #: (untyped) -> Integer?
    def check_to_int v
      return v if v.is_a?(Integer)
      return nil unless Primitive.rb_respond_to(v, :to_int)
      res = v.to_int
      raise TypeError, "can't convert #{v.class} to Integer (#{v.class}#to_int gives #{res.class})" unless res.is_a?(Integer)
      res
    end

    # @frozen
    #: (untyped) -> Float?
    def check_to_float v
      return v if v.is_a?(Float)
      return nil unless v.is_a?(Numeric)
      return nil unless Primitive.rb_respond_to(v, :to_f)
      res = v.to_f
      raise TypeError, "can't convert #{v.class} to Float (#{v.class}#to_f gives #{res.class})" unless res.is_a?(Float)
      res
    end

    # @frozen
    #: (untyped, Integer, bool) -> Integer?
    def rand_int rng, vmax, restrictive
      return nil if vmax == 0
      if vmax < 0
        return nil if restrictive
        vmax = -vmax
      end
      random_ulong_limited(rng, vmax - 1)
    end

    # @frozen
    #: (untyped, untyped) -> untyped
    def rand_range rng, range
      return false unless range.is_a?(Range)
      beg = range.begin
      fin = range.end
      excl = range.exclude_end?
      raise Errno::EDOM if beg.nil? || fin.nil?
      return false unless Primitive.rb_respond_to(fin, :-)
      vmax = fin - beg
      v = nil

      int_v = vmax.is_a?(Float) ? nil : check_to_int(vmax)
      if !int_v.nil?
        max = excl ? int_v - 1 : int_v
        v = random_ulong_limited(rng, max) if max >= 0
      else
        float_v = check_to_float(vmax)
        if !float_v.nil?
          raise Errno::EDOM if float_v.nan?
          if float_v.infinite?
            min_h = beg.to_f / 2.0
            max_h = fin.to_f / 2.0
            raise Errno::EDOM unless min_h.finite? && max_h.finite?
            mid = max_h + min_h
            span = max_h - min_h
            if span > 0.0
              r = random_real(rng, excl)
              return ((r - 0.5) * span) * 2.0 + mid
            end
          elsif float_v > 0.0
            v = random_real(rng, excl) * float_v
          elsif float_v == 0.0 && !excl
            v = 0.0
          end
        end
      end

      return nil if v.nil?
      return beg + v if beg.is_a?(Integer) && v.is_a?(Integer)
      if v.is_a?(Float)
        f = check_to_float(beg)
        return f + v unless f.nil?
      end
      beg + v
    end

    # @frozen
    #: (untyped, Array) -> untyped
    def rand_random rng, args
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
      return random_real(rng, true) if args.empty?
      vmax = args[0]
      return nil if vmax.nil?

      unless vmax.is_a?(Float)
        int_v = check_to_int(vmax)
        return rand_int(rng, int_v, true) unless int_v.nil?
      end

      float_v = check_to_float(vmax)
      unless float_v.nil?
        raise Errno::EDOM unless float_v.finite?
        return nil if float_v < 0.0
        r = random_real(rng, true)
        return float_v > 0.0 ? r * float_v : r
      end

      rand_range(rng, vmax)
    end

    # @frozen
    #: (untyped, Array) -> untyped
    def rand_strict rng, args
      v = rand_random(rng, args)
      if v.equal?(false)
        to_seed(args[0])
      elsif v.nil?
        raise ArgumentError, "invalid argument - #{args[0]}"
      end
      v
    end

    # @frozen
    #: (untyped, Array) -> untyped
    def rand_random_number rng, args
      v = rand_random(rng, args)
      return random_real(rng, true) if v.nil?
      raise ArgumentError, "invalid argument - #{args[0]}" if v.equal?(false)
      v
    end

    # @frozen
    #: (Array) -> untyped
    def kernel_rand args
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
      if !args.empty? && !args[0].nil?
        vmax = args[0]
        v = rand_range(Random, vmax)
        return v unless v.equal?(false)
        int_v = to_seed(vmax)
        if int_v != 0
          v = rand_int(Random, int_v, false)
          return v unless v.nil?
        end
      end
      Primitive.rb_random_real(Random, true)
    end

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
    Primitive.rb_check_frozen(self)
    Primitive.rb_random_seed_set(self, args.empty? ? nil : Random.__send__(:to_seed, args[0]))
    self
  end

  # @frozen
  #: () -> Integer
  def seed
    Primitive.rb_random_seed(self)
  end

  # @frozen
  #: (*untyped) -> untyped
  def rand *args
    Random.__send__(:rand_strict, self, args)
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
    Primitive.rb_check_frozen(self)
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

  # @frozen
  #: () -> Array[Integer]
  def marshal_dump
    # First, because it seeds a generator that hasn't been.
    seed = Primitive.rb_random_seed(self)
    [Primitive.rb_random_state(self), Primitive.rb_random_left(self), seed]
  end

  # @frozen
  #: (untyped) -> self
  def marshal_load dump
    Primitive.rb_check_frozen(self)
    raise TypeError, "wrong argument type #{dump.nil? ? "nil" : dump.class} (expected Array)" unless dump.is_a?(Array)
    raise ArgumentError, "wrong dump data" unless dump.size.between?(1, 3)
    state = Random.__send__(:to_seed, dump[0])
    left = dump.size > 1 ? Random.__send__(:to_seed, dump[1]) : 1
    seed = dump.size > 2 ? Random.__send__(:to_seed, dump[2]) : 0
    raise ArgumentError, "wrong value" unless left.between?(1, 624)
    Primitive.rb_random_restore(self, state, left, seed)
  end
end

module Kernel
  # @frozen
  #: (*untyped) -> untyped
  def rand *args
    Random.__send__(:kernel_rand, args)
  end

  # @frozen
  #: (?untyped) -> Integer
  def srand seed = Random.new_seed
    Random.srand seed
  end

  module_function :rand, :srand
end
