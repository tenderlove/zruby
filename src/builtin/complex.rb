class Complex
  I = Primitive.rb_complex_raw(0, 1)

  class << self
    def rectangular real, imag = 0
      raise TypeError, "not a real" unless real?(real) && real?(imag)
      Primitive.rb_complex_raw(real, imag)
    end

    def rect real, imag = 0
      rectangular real, imag
    end

    def real? x
      x.is_a?(Numeric) && !x.is_a?(Complex)
    end
    private :real?
  end

  def real
    @real
  end

  def imaginary
    @imaginary
  end

  def imag
    @imaginary
  end

  def rectangular
    [@real, @imaginary]
  end

  def rect
    rectangular
  end

  def + other
    if other.is_a?(Complex)
      Primitive.rb_complex_raw(@real + other.real, @imaginary + other.imaginary)
    elsif other.is_a?(Numeric)
      Primitive.rb_complex_raw(@real + other, @imaginary)
    else
      coerce_bin other, :+
    end
  end

  def - other
    if other.is_a?(Complex)
      Primitive.rb_complex_raw(@real - other.real, @imaginary - other.imaginary)
    elsif other.is_a?(Numeric)
      Primitive.rb_complex_raw(@real - other, @imaginary)
    else
      coerce_bin other, :-
    end
  end

  def * other
    if other.is_a?(Complex)
      a = @real
      b = @imaginary
      c = other.real
      d = other.imaginary
      Primitive.rb_complex_raw(a * c - b * d, a * d + b * c)
    elsif other.is_a?(Numeric)
      Primitive.rb_complex_raw(@real * other, @imaginary * other)
    else
      coerce_bin other, :*
    end
  end

  def / other
    if other.is_a?(Complex)
      a = @real
      b = @imaginary
      c = other.real
      d = other.imaginary
      flo = a.is_a?(Float) || b.is_a?(Float) || c.is_a?(Float) || d.is_a?(Float)
      if c.abs > d.abs
        r = d.quo(c)
        n = c * (1 + r * r)
        x = (a + b * r).quo(n)
        y = (b - a * r).quo(n)
      else
        r = c.quo(d)
        n = d * (1 + r * r)
        x = (a * r + b).quo(n)
        y = (b * r - a).quo(n)
      end
      x, y = canonical(x), canonical(y) unless flo
      Primitive.rb_complex_raw(x, y)
    elsif other.is_a?(Numeric)
      Primitive.rb_complex_raw(canonical(@real.quo(other)), canonical(@imaginary.quo(other)))
    else
      coerce_bin other, :/
    end
  end

  def quo other
    self / other
  end

  def fdiv other
    raise NotImplementedError, "Complex#fdiv with a Complex" if other.is_a?(Complex)
    Primitive.rb_complex_raw(@real.fdiv(other), @imaginary.fdiv(other))
  end

  def ** other
    if other.is_a?(Rational) && other.denominator == 1
      other = other.numerator
    end
    if other.is_a?(Complex) && !other.imaginary.is_a?(Float) && other.imaginary == 0
      other = other.real
    end

    if other.is_a?(Integer)
      base = other < 0 ? Primitive.rb_complex_raw(1, 0) / self : self
      n = other.abs
      result = Primitive.rb_complex_raw(1, 0)
      while n > 0
        result *= base if n.odd?
        n >>= 1
        base *= base if n > 0
      end
      result
    elsif other.is_a?(Numeric)
      # The polar form wants Math.atan2, exp and log.
      raise NotImplementedError, "Complex#** with a non-integer exponent"
    else
      coerce_bin other, :**
    end
  end

  def == other
    if other.is_a?(Complex)
      @real == other.real && @imaginary == other.imaginary
    elsif other.is_a?(Numeric)
      @real == other && @imaginary == 0
    else
      other == self
    end
  end

  # Only a Complex on the real line orders, against another real.
  def <=> other
    return nil unless @imaginary.is_a?(Integer) && @imaginary == 0
    if other.is_a?(Complex)
      @real <=> other.real if other.imaginary.is_a?(Integer) && other.imaginary == 0
    elsif other.is_a?(Numeric)
      @real <=> other
    end
  end

  def coerce other
    if other.is_a?(Complex)
      [other, self]
    elsif other.is_a?(Numeric)
      [Primitive.rb_complex_raw(other, 0), self]
    else
      raise TypeError, "#{other.class} can't be coerced into Complex"
    end
  end

  def hash
    [@real, @imaginary].hash
  end

  def eql? other
    other.is_a?(Complex) && @real.eql?(other.real) && @imaginary.eql?(other.imaginary)
  end

  def -@
    Primitive.rb_complex_raw(-@real, -@imaginary)
  end

  def conjugate
    Primitive.rb_complex_raw(@real, -@imaginary)
  end

  def conj
    conjugate
  end

  # Exact when a part is zero, as CRuby's `rb_complex_abs`.
  def abs
    if @real == 0
      a = @imaginary.abs
      @real.is_a?(Float) ? a.to_f : a
    elsif @imaginary == 0
      a = @real.abs
      @imaginary.is_a?(Float) ? a.to_f : a
    else
      Math.sqrt((@real * @real + @imaginary * @imaginary).to_f)
    end
  end

  def magnitude
    abs
  end

  def abs2
    @real * @real + @imaginary * @imaginary
  end

  def real?
    false
  end

  def finite?
    @real.finite? && @imaginary.finite?
  end

  def infinite?
    finite? ? nil : 1
  end

  def numerator
    self * denominator
  end

  def denominator
    @real.denominator.lcm(@imaginary.denominator)
  end

  def to_c
    self
  end

  def to_i
    real_part("Integer").to_i
  end

  def to_f
    real_part("Float").to_f
  end

  def to_r
    real_part("Rational").to_r
  end

  def rationalize eps = nil
    real_part("Rational").rationalize(eps)
  end

  def to_s
    format_parts @real.to_s, @imaginary.abs.to_s
  end

  def inspect
    "(#{format_parts @real.inspect, @imaginary.abs.inspect})"
  end

  private

  def coerce_bin other, op
    unless Primitive.rb_respond_to(other, :coerce)
      desc = other.nil? || other == true || other == false ? other.inspect : other.class
      raise TypeError, "#{desc} can't be coerced into Complex"
    end
    a, b = other.coerce(self)
    a.__send__(op, b)
  end

  # CRuby's `rb_rational_canonicalize`: a whole Rational is an Integer.
  def canonical x
    x.is_a?(Rational) && x.denominator == 1 ? x.numerator : x
  end

  # CRuby's `f_format`: a `*` before the `i` when the imaginary part does not
  # end in a digit, which is how `(1+(2/1)*i)` reads.
  def format_parts re, im
    sign = @imaginary.negative? ? "-" : "+"
    star = im.end_with?("0", "1", "2", "3", "4", "5", "6", "7", "8", "9") ? "" : "*"
    "#{re}#{sign}#{im}#{star}i"
  end

  # Only an exact zero imaginary part converts; `Complex(1, 0.0)` is still off
  # the real line as far as CRuby is concerned.
  def real_part into
    if @imaginary.is_a?(Float) || @imaginary != 0
      raise RangeError, "can't convert #{self} into #{into}"
    end
    @real
  end

  #: () -> Array[Numeric]
  def marshal_dump
    [@real, @imaginary]
  end

  #: (Array[Numeric]) -> Complex
  def marshal_load a
    raise FrozenError, "can't modify frozen Complex: #{self}" if frozen?
    raise ArgumentError, "wrong number of arguments" unless a.is_a?(Array) && a.size == 2
    @real = canonical(a[0])
    @imaginary = canonical(a[1])
    freeze
  end
end

class Numeric
  def real?
    true
  end

  def real
    self
  end

  def imaginary
    0
  end

  def imag
    0
  end

  def rectangular
    [self, 0]
  end

  def rect
    rectangular
  end

  def i
    Primitive.rb_complex_raw(0, self)
  end

  def to_c
    Primitive.rb_complex_raw(self, 0)
  end

  def conjugate
    self
  end

  def conj
    self
  end

  def abs2
    Primitive.send(self, :*, self)
  end

  def integer?
    false
  end

  def finite?
    true
  end

  def infinite?
    nil
  end
end

class Integer
  def integer?
    true
  end
end

module Kernel
  def Complex real, imag = nil
    raise TypeError, "can't convert nil into Complex" if real.nil?
    raise TypeError, "can't convert #{real.class} into Complex" unless real.is_a?(Numeric)
    return (real.is_a?(Complex) ? real : Primitive.rb_complex_raw(real, 0)) if imag.nil?
    raise TypeError, "can't convert #{imag.class} into Complex" unless imag.is_a?(Numeric)

    if real.is_a?(Complex) || imag.is_a?(Complex)
      real + imag * Complex::I
    else
      Primitive.rb_complex_raw(real, imag)
    end
  end
end
