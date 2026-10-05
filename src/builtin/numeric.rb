class Integer
  # The natives in `src/numeric.zig`. A Fixnum argument keeps the integer path
  # and a Float argument promotes the whole operation, which is two overloads
  # and not a union return: the lattice meets them, so `a + b` is
  # `{fixnum, flonum}` until something narrows the argument.
  #
  # @rbs!
  #   def +: (Integer) -> Integer
  #        | (Float) -> Float
  #   def -: (Integer) -> Integer
  #        | (Float) -> Float
  #   def *: (Integer) -> Integer
  #        | (Float) -> Float
  #   def /: (Integer) -> Integer
  #        | (Float) -> Float
  #   def %: (Integer) -> Integer
  #        | (Float) -> Float
  #   def modulo: (Integer) -> Integer
  #             | (Float) -> Float
  #   def div: (Integer | Float) -> Integer
  #   def divmod: (Integer | Float) -> Array
  #   def ==: (untyped) -> bool
  #   def eql?: (untyped) -> bool
  #   def hash: () -> fix
  #   def <: (Integer | Float) -> bool
  #   def >: (Integer | Float) -> bool
  #   def <<: (Integer | Float) -> Integer
  #   def >>: (Integer | Float) -> Integer
  #   def &: (Integer) -> Integer
  #   def |: (Integer) -> Integer
  #   def ^: (Integer) -> Integer
  #   def ~: () -> Integer
  #   def -@: () -> Integer
  #   def **: (Integer) -> Integer
  #         | (Float) -> Float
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

  #: (?Integer) -> String
  def to_s base = 10
    Primitive.rb_int2str(self, base)
  end

  #: () -> String
  def inspect
    to_s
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
  # @rbs!
  #   def +: (Integer | Float) -> Float
  #   def -: (Integer | Float) -> Float
  #   def *: (Integer | Float) -> Float
  #   def /: (Integer | Float) -> Float
  #   def ==: (untyped) -> bool
  #   def <: (Integer | Float) -> bool
  #   def >: (Integer | Float) -> bool
  #   def **: (Integer | Float) -> Float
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
    end
  end

  #: () -> String
  def inspect
    to_s
  end
end
