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

  #: () -> Integer
  def abs
    if self < 0
      0 - self
    else
      self
    end
  end

  #: () -> bool
  def negative?
    self < 0
  end

  #: () -> bool
  def positive?
    self > 0
  end

  #: () -> bool
  def zero?
    self.equal? 0
  end

  #: () ?{ (Integer) -> void } -> Integer
  def times
    if block_given?
      i = 0
      while i < self
        yield i
        i = i.saturating_succ
      end
    end
    self
  end

  #: () -> Integer
  def succ
    self + 1
  end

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
  #: () -> fix
  def size
    if Primitive.rb_builtin_is_fixnum(self)
      8
    else
      (abs.bit_length + 7) / 8
    end
  end

  #: () -> Integer
  def to_i
    self
  end

  #: () -> Integer
  def floor
    self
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

  #: (Integer) -> Integer
  #: (Float) -> Float
  def modulo other
    self % other
  end

  #: (Integer | Float) -> Integer
  def div other
    raise ZeroDivisionError, "divided by 0" if other == 0
    (self / other).floor
  end

  #: (Integer | Float) -> Array
  def divmod other
    [div(other), self % other]
  end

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
  #: (untyped) -> bool
  def eql? other
    other.is_a?(Integer) && self == other
  end

  #: (?Integer) -> String
  def to_s base = 10
    Primitive.rb_int2str(self, base)
  end

  #: () -> String
  def inspect
    to_s
  end

  #: () -> Integer
  def magnitude
    abs
  end

  #: (Integer | Float) -> Float
  def fdiv other
    to_f / other
  end

  #: () -> bool
  def even?
    (self & 1).equal? 0
  end

  #: () -> bool
  def odd?
    (self & 1).equal? 1
  end
end

class Float
  #: () -> Integer
  def ceil
    i = to_i
    # `to_i` truncates, which is a step too low for a positive non-integer.
    self > i ? i + 1 : i
  end

  #: () -> Integer
  def floor
    i = to_i
    # `to_i` truncates, which is a step too high for a negative non-integer.
    self < i ? i - 1 : i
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

  # The negation of native `<`, which already takes a Fixnum argument as a double
  # and raises `TypeError` for anything non-numeric — so this needs no coercion of
  # its own, and gets `2.0 >= 2` right where `>` plus an identity check cannot.
  #
  # Exact only because no flonum is NaN: `Value.flonumFromDouble` rejects the
  # out-of-band magnitudes, NaN among them. A boxed `RFloat` would break this —
  # `nan >= x` and `nan < x` are both false — and wants the three-way comparison
  # then rather than a negation.
  #: (Integer | Float) -> bool
  def >= other
    !(self < other)
  end

  # Exact for the same reason `>=` is: a flonum is never NaN, so one of the three
  # always holds.
  #: (untyped) -> fix?
  def <=> other
    if other.is_a?(Integer) || other.is_a?(Float)
      if self < other
        -1
      elsif self > other
        1
      else
        0
      end
    elsif Primitive.rb_respond_to(other, :coerce)
      a, b = other.coerce(self)
      a <=> b
    end
  end

  #: () -> String
  def inspect
    to_s
  end

  #: () -> Float
  def -@
    0.0 - self
  end

  #: () -> Float
  def abs
    self < 0 ? -self : self
  end

  #: () -> Float
  def magnitude
    abs
  end

  #: () -> bool
  def negative?
    self < 0
  end

  #: () -> bool
  def positive?
    self > 0
  end

  #: () -> bool
  def zero?
    self == 0
  end

  #: (Integer | Float) -> Float
  def fdiv other
    self / other
  end

  #: () -> Float
  def to_f
    self
  end
end
