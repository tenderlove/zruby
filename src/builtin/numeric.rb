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
  #   def <: (Integer | Float) -> bool
  #   def >: (Integer | Float) -> bool
  #   def <<: (Integer | Float) -> Integer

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
        i = i.succ
      end
    end
    self
  end

  #: (Integer) -> bool
  def >= other
    self > other || self.equal?(other)
  end

  #: (Integer) -> bool
  def <= other
    other = Primitive.coerce_to(other, :int)
    self < other || self.equal?(other)
  end

  #: () -> Integer
  def succ
    self + 1
  end

  #: () -> Integer
  def pred
    self - 1
  end

  #: () -> String
  def to_s
    sprintf("%d", self)
  end

  #: () -> String
  def inspect
    to_s
  end
end

class Float
  # @rbs!
  #   def +: (Integer | Float) -> Float
  #   def -: (Integer | Float) -> Float
  #   def *: (Integer | Float) -> Float
  #   def /: (Integer | Float) -> Float
  #   def <: (Integer | Float) -> bool
  #   def >: (Integer | Float) -> bool
  #   def to_s: () -> String

  #: () -> String
  def inspect
    to_s
  end
end
