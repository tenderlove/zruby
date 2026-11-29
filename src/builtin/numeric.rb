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
  #   def bit_count: () -> fix
  #   def ===: (untyped) -> bool
  #   def inspect: () -> String
  #   def magnitude: () -> Integer
  #   def next: () -> Integer
  #   def modulo: (Integer) -> Integer
  #             | (Float) -> Float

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

  alias next succ

  # @frozen
  #: () -> Integer
  def pred
    self - 1
  end

  # @frozen
  #: () -> Integer
  def ord
    self
  end

  alias === ==

  # @frozen
  #: (Integer) -> bool
  def allbits? mask
    mask = to_integer(mask)
    (self & mask) == mask
  end

  # @frozen
  #: (Integer) -> bool
  def anybits? mask
    mask = to_integer(mask)
    (self & mask) != 0
  end

  # @frozen
  #: (Integer) -> bool
  def nobits? mask
    mask = to_integer(mask)
    (self & mask) == 0
  end

  # @frozen
  #: (Integer | Float | Range) -> Integer
  #: (Integer, Integer) -> Integer
  def [] i, len = (one = true; nil)
    return (self >> i) & ((1 << len) - 1) unless one

    if i.is_a?(Range)
      b = i.begin
      e = i.end
      if b.nil?
        return 0 if e.negative?
        e += 1 unless i.exclude_end?
        return 0 if (self & ((1 << e) - 1)) == 0
        raise ArgumentError, "The beginless range for Integer#[] results in infinity"
      end
      c = b <=> e
      if !e.nil? && !c.nil? && c < 0
        len = e - b
        len += 1 unless i.exclude_end?
        return (self >> b) & ((1 << len) - 1)
      elsif c == 0
        return 0 if i.exclude_end?
        i = b
      else
        return self >> b
      end
    end

    i = to_integer(i)
    return 0 if i < 0
    return negative? ? 1 : 0 unless Primitive.rb_builtin_is_fixnum(i)
    (self >> i) & 1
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
      pair = other.coerce(self)
      return nil unless Primitive.rb_builtin_is_array(pair) && pair.size == 2
      pair[0] <=> pair[1]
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
  #: (?Integer) -> Integer
  def floor ndigits = 0
    ndigits = ndigits_arg ndigits
    return self if ndigits >= 0
    f = 10 ** -ndigits
    self - self % f
  end

  # @frozen
  #: (?Integer) -> Integer
  def ceil ndigits = 0
    ndigits = ndigits_arg ndigits
    return self if ndigits >= 0
    f = 10 ** -ndigits
    self + -self % f
  end

  # @frozen
  #: (?Integer) -> Integer
  def truncate ndigits = 0
    ndigits = ndigits_arg ndigits
    return self if ndigits >= 0
    return 0 if round_to_zero? ndigits
    f = 10 ** -ndigits
    m = self % f
    m == 0 || self > 0 ? self - m : self - m + f
  end

  # @frozen
  #: (?Integer, ?half: (Symbol | String)?) -> Integer
  def round ndigits = 0, half: nil
    ndigits = ndigits_arg ndigits
    mode = rounding_mode half
    return self if ndigits >= 0
    return 0 if round_to_zero? ndigits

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
    self << -to_integer(width)
  end

  alias modulo %

  # @frozen
  #: (Integer | Float) -> Integer
  def div other
    unless other.is_a?(Integer) || other.is_a?(Float)
      x, y = coerce_pair other
      return x.div(y)
    end
    raise ZeroDivisionError, "divided by 0" if other == 0
    (self / other).floor
  end

  # @frozen
  #: (Integer | Float) -> Integer
  def ceildiv other
    -div(0 - other)
  end

  # The remainder takes the receiver's sign, where `%` takes the divisor's.
  # @frozen
  #: (Integer) -> Integer
  #: (Float) -> Float
  def remainder other
    x = self
    y = other
    x, y = coerce_pair other unless other.is_a?(Numeric)
    z = x % y
    if z != 0 && (x.negative? ? y.positive? : x.positive? && y.negative?)
      return x if y.is_a?(Float) && y.infinite?
      z -= y
    end
    z
  end

  # @frozen
  #: (?Integer) -> Array[Integer]
  def digits base = 10
    raise Math::DomainError, "out of domain" if negative?
    base = to_integer(base)
    raise ArgumentError, "negative radix" if base.negative?
    raise ArgumentError, "invalid radix #{base}" if base < 2
    return [0] if zero?

    out = []
    n = self
    while n > 0
      n, d = n.divmod(base)
      out << d
    end
    out
  end

  # @frozen
  #: (Integer | Float) -> Array
  def divmod other
    [div(other), self % other]
  end

  # @frozen
  #: (untyped) -> Integer?
  def self.try_convert obj
    return obj if obj.is_a?(Integer)
    return nil unless Primitive.rb_respond_to(obj, :to_int)
    res = obj.to_int
    return res if res.nil? || res.is_a?(Integer)
    raise TypeError, "can't convert #{obj.class} into Integer (#{obj.class}#to_int gives #{res.class})"
  end

  # @frozen
  #: (Integer) -> Integer
  def self.sqrt n
    unless n.is_a?(Integer)
      if n.is_a?(Float)
        n = n.to_i
      else
        n = Primitive.send(0, :to_integer, n)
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
  def pow b, m = (one = true; nil)
    return self ** b if one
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

  alias inspect to_s
  alias magnitude abs

  # @frozen
  #: (Integer | Float) -> Float
  def fdiv other
    if other.is_a?(Integer)
      return to_f / other if other == 0
      exact_fdiv other
    elsif other.is_a?(Float)
      to_f / other
    else
      x, y = coerce_pair other
      x.fdiv(y)
    end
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

  private

  # `self / other` rounded once: the quotient scaled to 55 bits or more, with the
  # remainder folded into its lowest bit, then scaled back. A subnormal result
  # keeps fewer bits so `ldexp` does the only rounding.
  # @frozen
  #: (Integer) -> Float
  def exact_fdiv other
    x = abs
    y = other.abs
    return to_f / other if x == 0
    s = 55 - (x.bit_length - y.bit_length)
    s = 1076 if s > 1076
    q, r = s >= 0 ? (x << s).divmod(y) : x.divmod(y << -s)
    q |= 1 if r != 0
    f = Primitive.rb_float_ldexp(q.to_f, -s)
    negative? == other.negative? ? f : -f
  end

  # 10**-ndigits / 2 is past anything this many bytes holds.
  # @frozen
  #: (Integer) -> bool
  def round_to_zero? ndigits
    -0.415241 * ndigits - 0.125 > size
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

  # `rb_to_int`: an Integer as it is, else whatever `to_int` returns, which
  # must be an Integer.
  # @frozen
  #: (untyped) -> Integer
  def to_integer obj
    return obj if obj.is_a?(Integer)
    unless Primitive.rb_respond_to(obj, :to_int)
      desc = obj.nil? || obj == true || obj == false ? obj.inspect : obj.class
      raise TypeError, "no implicit conversion of #{desc} into Integer"
    end
    res = obj.to_int
    return res if res.is_a?(Integer)
    raise TypeError, "can't convert #{obj.class} into Integer (#{obj.class}#to_int gives #{res.class})"
  end

  # A digit count, which has to fit a C int.
  # @frozen
  #: (untyped) -> Integer
  def ndigits_arg n
    n = Primitive.coerce_to(n, :long)
    raise RangeError, "integer #{n} too big to convert to 'int'" if n > 2147483647
    raise RangeError, "integer #{n} too small to convert to 'int'" if n < -2147483648
    n
  end

  # `other.coerce(self)`, which must return a pair.
  # @frozen
  #: (untyped) -> [Numeric, Numeric]
  def coerce_pair other
    unless Primitive.rb_respond_to(other, :coerce)
      desc = other.nil? || other == true || other == false ? other.inspect : other.class
      raise TypeError, "#{desc} can't be coerced into #{self.class}"
    end
    pair = other.coerce(self)
    raise TypeError, "coerce must return [x, y]" unless Primitive.rb_builtin_is_array(pair) && pair.size == 2
    pair
  end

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
