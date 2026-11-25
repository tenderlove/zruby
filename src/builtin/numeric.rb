class Integer
  # The natives in `src/numeric.zig`. A Fixnum argument keeps the integer path
  # and a Float argument promotes the whole operation, which is two overloads
  # and not a union return: the lattice meets them, so `a + b` is
  # `{fixnum, flonum}` until something narrows the argument.
  #
  #
  # Anything else is asked to `coerce` (CRuby's `rb_num_coerce_bin`), and the
  # Rational and Complex overloads are those. A user class's `coerce` can answer
  # anything at all, which these leave out.
  #
  # @rbs!
  #   def +: (Integer) -> Integer
  #        | (Float) -> Float
  #        | (Rational) -> Rational
  #        | (Complex) -> Complex
  #   def -: (Integer) -> Integer
  #        | (Float) -> Float
  #        | (Rational) -> Rational
  #        | (Complex) -> Complex
  #   def *: (Integer) -> Integer
  #        | (Float) -> Float
  #        | (Rational) -> Rational
  #        | (Complex) -> Complex
  #   def /: (Integer) -> Integer
  #        | (Float) -> Float
  #        | (Rational) -> Rational
  #        | (Complex) -> Complex
  #   def %: (Integer) -> Integer
  #        | (Float) -> Float
  #        | (Rational) -> Rational
  #   def ==: (untyped) -> bool
  #   def hash: () -> fix
  #   def <: (Integer | Float) -> bool
  #   def >: (Integer | Float) -> bool
  #   def <<: (Integer | Float) -> Integer
  #   def &: (Integer) -> Integer
  #   def |: (Integer) -> Integer
  #   def ^: (Integer) -> Integer
  #   def **: (Integer) -> (Integer | Rational)
  #         | (Float) -> Float
  #         | (Rational) -> (Rational | Float | Complex)
  #         | (Complex) -> Complex
  #   def to_f: () -> Float
  #   def bit_length: () -> fix

  # @frozen
  #: () -> Integer
  def abs
    if self < 0
      0 - self
    else
      self
    end
  end

  # @frozen
  #: () -> bool
  def negative?
    self < 0
  end

  # @frozen
  #: () -> bool
  def positive?
    self > 0
  end

  # @frozen
  #: () -> bool
  def zero?
    self.equal? 0
  end

  # @frozen
  #: () ?{ (Integer) -> void } -> (Integer | Enumerator)
  def times
    return to_enum(:times) { self < 0 ? 0 : self } unless block_given?
    i = 0
    while i < self
      yield i
      i = i.saturating_succ
    end
    self
  end

  # @frozen
  #: (Integer) ?{ (Integer) -> void } -> (Integer | Enumerator)
  def upto limit
    return to_enum(:upto, limit) { self > limit ? 0 : limit - self + 1 } unless block_given?
    i = self
    while i <= limit
      yield i
      i += 1
    end
    self
  end

  # @frozen
  #: (Integer) ?{ (Integer) -> void } -> (Integer | Enumerator)
  def downto limit
    return to_enum(:downto, limit) { self < limit ? 0 : self - limit + 1 } unless block_given?
    i = self
    while i >= limit
      yield i
      i -= 1
    end
    self
  end

  # @frozen
  #: () -> Integer
  def succ
    self + 1
  end

  # @frozen
  #: () -> Integer
  def pred
    self - 1
  end

  #: (Integer) -> bool
  def >= other
    if Primitive.rb_builtin_is_fixnum(self) && Primitive.rb_builtin_is_fixnum(other)
      # Both casts, not just `other`'s: a proven Fixnum on each side is what folds
      # this `>=` to a native compare instead of calling back into this method.
      Primitive.coerce_to(self, :int) >= Primitive.coerce_to(other, :int)
    else
      # Native `>` and `==` take bignums and Floats, and `>` raises for anything
      # else. Float NaN is neither.
      self > other || self == other
    end
  end

  #: (Integer) -> bool
  def <= other
    if Primitive.rb_builtin_is_fixnum(self) && Primitive.rb_builtin_is_fixnum(other)
      Primitive.coerce_to(self, :int) <= Primitive.coerce_to(other, :int)
    else
      self < other || self == other
    end
  end

  #: (untyped) -> fix?
  def <=> other
    if other.is_a?(Integer) || other.is_a?(Float)
      # Float NaN is none of the three, which leaves nil.
      if self < other
        -1
      elsif self > other
        1
      elsif self == other
        0
      end
    elsif Primitive.rb_respond_to(other, :coerce)
      a, b = other.coerce(self)
      a <=> b
    end
  end

  # Bytes in the machine representation: a C long for a Fixnum, the magnitude's
  # bytes for a bignum.
  # @frozen
  #: () -> fix
  def size
    if Primitive.rb_builtin_is_fixnum(self)
      8
    else
      (abs.bit_length + 7) / 8
    end
  end

  # @frozen
  #: () -> Integer
  def to_i
    self
  end

  # @frozen
  #: () -> Integer
  def to_int
    self
  end

  # @frozen
  #: () -> Integer
  def floor
    self
  end

  # @frozen
  #: (?Integer, ?half: (Symbol | String)?) -> Integer
  def round ndigits = 0, half: nil
    ndigits = Primitive.coerce_to(ndigits, :long)
    mode = rounding_mode half
    return self if ndigits >= 0
    # 10**-ndigits / 2 is past anything this many bytes holds.
    return 0 if -0.415241 * ndigits - 0.125 > size

    f = 10 ** -ndigits
    r = self % f
    n = self - r
    c = r <=> f / 2
    if c > 0 || (c == 0 && (mode == 0 ? self > 0 : mode == 2 ? self < 0 : (n / f).odd?))
      n += f
    end
    n
  end

  #: () -> Integer
  def -@
    0 - self
  end

  #: () -> Integer
  def ~
    -1 - self
  end

  #: (Integer | Float) -> Integer
  def >> width
    if width.is_a?(Integer) || width.is_a?(Float)
      self << -width.to_i
    else
      # Nothing to negate, and `<<` raises the same TypeError for it.
      self << width
    end
  end

  # @frozen
  #: (Integer) -> Integer
  #: (Float) -> Float
  def modulo other
    self % other
  end

  # @frozen
  #: (Integer | Float) -> Integer
  def div other
    raise ZeroDivisionError, "divided by 0" if other == 0
    (self / other).floor
  end

  # @frozen
  #: (Integer | Float) -> Array
  def divmod other
    [div(other), self % other]
  end

  # @frozen
  #: (Integer) -> Integer
  def self.sqrt n
    unless n.is_a?(Integer)
      if n.is_a?(Float)
        n = n.to_i
      else
        desc = n.nil? || n == true || n == false ? n.inspect : n.class
        raise TypeError, "no implicit conversion of #{desc} into Integer"
      end
    end
    raise Math::DomainError, "Numerical argument is out of domain - \"isqrt\"" if n < 0
    return n if n < 2

    x = 1 << ((n.bit_length + 1) / 2)
    while true
      y = (x + n / x) >> 1
      return x if y >= x
      x = y
    end
  end

  # @frozen
  #: (Integer, ?Integer) -> Integer
  def pow b, m = nil
    return self ** b if m.nil?
    raise TypeError, "Integer#pow() 2nd argument not allowed unless a 1st argument is integer" unless b.is_a?(Integer)
    raise RangeError, "Integer#pow() 1st argument cannot be negative when 2nd argument specified" if b < 0
    raise TypeError, "Integer#pow() 2nd argument not allowed unless all arguments are integers" unless m.is_a?(Integer)
    raise ZeroDivisionError, "divided by 0" if m == 0

    result = 1 % m
    base = self % m
    while b > 0
      result = (result * base) % m if b.odd?
      base = (base * base) % m
      b = b >> 1
    end
    result
  end

  # Unlike `==`, a Float is never `eql?` to an Integer.
  # @frozen
  #: (untyped) -> bool
  def eql? other
    other.is_a?(Integer) && self == other
  end

  # @frozen
  #: (?Integer) -> String
  def to_s base = 10
    Primitive.rb_int2str(self, base)
  end

  # @frozen
  #: () -> String
  def inspect
    to_s
  end

  # @frozen
  #: () -> Integer
  def magnitude
    abs
  end

  # @frozen
  #: (Integer | Float) -> Float
  def fdiv other
    to_f / other
  end

  # @frozen
  #: () -> bool
  def even?
    (self & 1).equal? 0
  end

  # @frozen
  #: () -> bool
  def odd?
    (self & 1).equal? 1
  end
end

class Float
  RADIX = 2
  MANT_DIG = 53
  DIG = 15
  MIN_EXP = -1021
  MAX_EXP = 1024
  MIN_10_EXP = -307
  MAX_10_EXP = 308
  MIN = 2.2250738585072014e-308
  MAX = 1.7976931348623157e+308
  EPSILON = 2.220446049250313e-16
  INFINITY = 1.0 / 0.0
  NAN = 0.0 / 0.0

  # @frozen
  #: () -> Integer
  def ceil
    i = to_i
    # `to_i` truncates, which is a step too low for a positive non-integer.
    self > i ? i + 1 : i
  end

  # @frozen
  #: () -> Integer
  def floor
    i = to_i
    # `to_i` truncates, which is a step too high for a negative non-integer.
    self < i ? i - 1 : i
  end

  # @frozen
  #: (?Integer, ?half: (Symbol | String)?) -> (Integer | Float)
  def round ndigits = 0, half: nil
    ndigits = Primitive.coerce_to(ndigits, :long)
    mode = rounding_mode half
    return ndigits > 0 ? self : 0 if self == 0.0
    return to_i.round(ndigits, half: half) if ndigits < 0
    return Primitive.rb_float_round(self, 0, mode).to_i if ndigits == 0
    return self unless finite?
    Primitive.rb_float_round(self, ndigits, mode) || to_r.round(ndigits, half: half).to_f
  end

  # @rbs!
  #   def +: (Integer | Float | Rational) -> Float
  #        | (Complex) -> Complex
  #   def -: (Integer | Float | Rational) -> Float
  #        | (Complex) -> Complex
  #   def *: (Integer | Float | Rational) -> Float
  #        | (Complex) -> Complex
  #   def /: (Integer | Float | Rational) -> Float
  #        | (Complex) -> Complex
  #   def ==: (untyped) -> bool
  #   def <: (Integer | Float) -> bool
  #   def >: (Integer | Float) -> bool
  #   def **: (Integer | Float | Rational) -> Float
  #         | (Complex) -> Complex
  #   def to_s: () -> String
  #   def to_i: () -> Integer
  #   def to_int: () -> Integer
  #   def >=: (Integer | Float) -> bool
  #   def <=: (Integer | Float) -> bool
  #   def %: (Integer | Float) -> Float
  #   def modulo: (Integer | Float) -> Float
  #   def -@: () -> Float
  #   def abs: () -> Float
  #   def magnitude: () -> Float
  #   def next_float: () -> Float
  #   def prev_float: () -> Float
  #   def nan?: () -> bool
  #   def infinite?: () -> fix?
  #   def finite?: () -> bool
  #   def hash: () -> fix
  #   def eql?: (untyped) -> bool

  alias to_int to_i

  # NaN is none of the three, which leaves nil.
  #: (untyped) -> fix?
  def <=> other
    if other.is_a?(Integer) || other.is_a?(Float)
      if self < other
        -1
      elsif self > other
        1
      elsif self == other
        0
      end
    elsif Primitive.rb_respond_to(other, :coerce)
      a, b = other.coerce(self)
      a <=> b
    end
  end

  # @frozen
  #: () -> String
  def inspect
    to_s
  end

  # @frozen
  #: () -> bool
  def negative?
    self < 0
  end

  # @frozen
  #: () -> bool
  def positive?
    self > 0
  end

  # @frozen
  #: () -> bool
  def zero?
    self == 0
  end

  # @frozen
  #: (Integer | Float) -> Float
  def fdiv other
    self / other
  end

  # @frozen
  #: () -> Float
  def to_f
    self
  end
end

class Numeric
  # @frozen
  #: () -> self
  def dup
    self
  end

  # @frozen
  #: (untyped) -> [Numeric, Numeric]
  def coerce other
    return [other, self] if instance_of?(other.class)
    [Float(other), Float(self)]
  end

  # @frozen
  #: () -> Integer
  def to_int
    Primitive.send(self, :to_i)
  end

  private

  # 0, 1 or 2 for half up, even or down, from `round`'s `half:`.
  # @frozen
  #: ((Symbol | String)?) -> Integer
  def rounding_mode half
    return 0 if half.nil?
    s = half.is_a?(Symbol) ? half.to_s : String.try_convert(half)
    case s&.downcase
    when "up" then 0
    when "even" then 1
    when "down" then 2
    else raise ArgumentError, "invalid rounding mode: #{half}"
    end
  end
end
