class Rational
  class << self
    # @frozen
    #: (Integer, Integer) -> (Rational | Integer)
    def reduce num, den
      raise ZeroDivisionError, "divided by 0" if den == 0
      if den < 0
        num = -num
        den = -den
      end
      g = num.gcd(den)
      unless g == 1
        num /= g
        den /= g
      end
      Primitive.rb_rational_raw(num, den)
    end

    # @frozen
    #: (untyped) -> (Rational | Integer)
    def convert x
      if x.is_a?(Integer) || x.is_a?(Rational)
        x
      elsif x.is_a?(Float)
        x.to_r
      elsif x.is_a?(String)
        parse x
      elsif x.nil?
        raise TypeError, "can't convert nil into Rational"
      elsif x.is_a?(Complex)
        raise RangeError, "can't convert #{x} into Rational" if x.imaginary.is_a?(Float) || x.imaginary != 0
        x.real.to_r
      elsif Primitive.rb_respond_to(x, :to_r)
        x.to_r
      else
        raise TypeError, "can't convert #{x.class} into Rational"
      end
    end

    # @frozen
    #: (String) -> Rational
    def parse str
      v = scan str.sub(/\A\s*/, "")
      # A trailing point with nothing after it is accepted, as in "5."
      raise ArgumentError, "invalid value for convert(): #{str.inspect}" if v.nil? || !v[1].match?(/\A\.?\s*\z/)
      v[0]
    end

    # Reads the rational at the front of str, returning it with the rest of str.
    # @frozen
    #: (String) -> [Rational, String]?
    def scan str
      n = scan_decimal str, true
      return nil if n.nil?
      num, den, rest = n
      if rest.start_with?("/") && (d = scan_decimal(rest[1..], false))
        num *= d[1]
        den *= d[0]
        rest = d[2]
      end
      [reduce(num, den), rest]
    end

    # @frozen
    #: (String, bool) -> [Integer, Integer, String]?
    def scan_decimal str, signed
      m = /\A([-+])?(\d+(?:_\d+)*)?(?:\.(\d+(?:_\d+)*))?(?:[eE]([-+]?\d+(?:_\d+)*))?/.match(str)
      return nil if m[2].nil? && m[3].nil?
      return nil if !signed && !m[1].nil?

      frac = m[3].nil? ? "" : m[3].delete("_")
      num = ((m[2] || "") + frac).delete("_").to_i
      den = 10 ** frac.length
      exp = m[4].nil? ? 0 : m[4].delete("_").to_i
      if exp > 0
        num *= 10 ** exp
      elsif exp < 0
        den *= 10 ** -exp
      end
      num = -num if m[1] == "-"
      [num, den, m.post_match]
    end

    private :reduce, :convert, :parse, :scan, :scan_decimal
  end

  # @frozen
  #: () -> Integer
  def numerator
    @numerator
  end

  # @frozen
  #: () -> Integer
  def denominator
    @denominator
  end

  #: (Numeric) -> Numeric
  def + other
    if other.is_a?(Rational)
      Primitive.send(Rational, :reduce, @numerator * other.denominator + other.numerator * @denominator, @denominator * other.denominator)
    elsif other.is_a?(Integer)
      # Adding a multiple of the denominator leaves the gcd alone.
      Primitive.rb_rational_raw(@numerator + other * @denominator, @denominator)
    elsif other.is_a?(Float)
      to_f + other
    else
      coerce_bin other, :+
    end
  end

  #: (Numeric) -> Numeric
  def - other
    if other.is_a?(Rational)
      Primitive.send(Rational, :reduce, @numerator * other.denominator - other.numerator * @denominator, @denominator * other.denominator)
    elsif other.is_a?(Integer)
      Primitive.rb_rational_raw(@numerator - other * @denominator, @denominator)
    elsif other.is_a?(Float)
      to_f - other
    else
      coerce_bin other, :-
    end
  end

  #: (Numeric) -> Numeric
  def * other
    if other.is_a?(Rational)
      Primitive.send(Rational, :reduce, @numerator * other.numerator, @denominator * other.denominator)
    elsif other.is_a?(Integer)
      Primitive.send(Rational, :reduce, @numerator * other, @denominator)
    elsif other.is_a?(Float)
      to_f * other
    else
      coerce_bin other, :*
    end
  end

  #: (Numeric) -> Numeric
  def / other
    if other.is_a?(Rational)
      raise ZeroDivisionError, "divided by 0" if other.numerator == 0
      Primitive.send(Rational, :reduce, @numerator * other.denominator, @denominator * other.numerator)
    elsif other.is_a?(Integer)
      Primitive.send(Rational, :reduce, @numerator, @denominator * other)
    elsif other.is_a?(Float)
      to_f / other
    else
      coerce_bin other, :/
    end
  end

  # @frozen
  #: (Numeric) -> Numeric
  def quo other
    self / other
  end

  #: (Numeric) -> Numeric
  def ** other
    if other.is_a?(Rational) && other.denominator == 1
      other = other.numerator
    end

    if other.is_a?(Integer)
      if other >= 0
        # Powers of coprime parts stay coprime.
        Primitive.rb_rational_raw(@numerator ** other, @denominator ** other)
      else
        raise ZeroDivisionError, "divided by 0" if @numerator == 0
        Primitive.send(Rational, :reduce, @denominator ** -other, @numerator ** -other)
      end
    elsif other.is_a?(Float) || other.is_a?(Rational)
      to_f ** other.to_f
    else
      coerce_bin other, :**
    end
  end

  # @frozen
  #: (untyped) -> bool
  def == other
    if other.is_a?(Rational)
      @numerator == other.numerator && @denominator == other.denominator
    elsif other.is_a?(Integer)
      @denominator == 1 && @numerator == other
    elsif other.is_a?(Float)
      to_f == other
    else
      other == self
    end
  end

  #: (untyped) -> Integer?
  def <=> other
    if other.is_a?(Rational)
      (@numerator * other.denominator) <=> (other.numerator * @denominator)
    elsif other.is_a?(Integer)
      @numerator <=> other * @denominator
    elsif other.is_a?(Float)
      to_f <=> other
    elsif Primitive.rb_respond_to(other, :coerce)
      a, b = other.coerce(self)
      a <=> b
    end
  end

  # @frozen
  #: (untyped) -> [Numeric, Numeric]
  def coerce other
    if other.is_a?(Integer)
      [Primitive.rb_rational_raw(other, 1), self]
    elsif other.is_a?(Float)
      [other, to_f]
    elsif other.is_a?(Rational)
      [other, self]
    elsif other.is_a?(Complex)
      if other.imaginary.is_a?(Float) || other.imaginary != 0
        [other, Primitive.rb_complex_raw(self, 0)]
      else
        [Rational(other.real), self]
      end
    else
      raise TypeError, "#{other.class} can't be coerced into Rational"
    end
  end

  # @frozen
  #: () -> Integer
  def hash
    [@numerator, @denominator].hash
  end

  # @frozen
  #: (untyped) -> bool
  def eql? other
    other.is_a?(Rational) && self == other
  end

  #: () -> Rational
  def -@
    Primitive.rb_rational_raw(-@numerator, @denominator)
  end

  # @frozen
  #: () -> Rational
  def abs
    @numerator < 0 ? -self : self
  end

  # @frozen
  #: () -> Rational
  def magnitude
    abs
  end

  # @frozen
  #: () -> bool
  def zero?
    @numerator == 0
  end

  # @frozen
  #: () -> bool
  def positive?
    @numerator > 0
  end

  # @frozen
  #: () -> bool
  def negative?
    @numerator < 0
  end

  # @frozen
  #: (?Integer) -> (Integer | Rational)
  def floor ndigits = 0
    round_to ndigits, :floor
  end

  # @frozen
  #: (?Integer) -> (Integer | Rational)
  def ceil ndigits = 0
    round_to ndigits, :ceil
  end

  # @frozen
  #: (?Integer) -> (Integer | Rational)
  def truncate ndigits = 0
    round_to ndigits, :truncate
  end

  # @frozen
  #: (?Integer, ?Hash[Symbol, untyped]?) -> (Integer | Rational)
  def round ndigits = 0, opts = nil
    if ndigits.is_a?(Hash)
      opts = ndigits
      ndigits = 0
    end
    half = opts.nil? ? nil : opts[:half]
    mode = if half.nil? || half == :up
      :round_up
    elsif half == :even
      :round_even
    elsif half == :down
      :round_down
    else
      raise ArgumentError, "invalid rounding mode: #{half}"
    end
    round_to ndigits, mode
  end

  # @frozen
  #: () -> Integer
  def to_i
    truncate
  end

  # @frozen
  #: () -> Float
  def to_f
    n = @numerator
    d = @denominator
    # Both exact as doubles, so one division rounds once.
    return n.to_f / d.to_f if n.abs < 9007199254740992 && d < 9007199254740992

    # Otherwise the quotient in units of the result's last bit, rounded once,
    # half to even. The last bit is 52 below the leading one, but never below
    # 2**-1074, where the subnormals end.
    mag = n.abs
    e = mag.bit_length - d.bit_length
    e -= 1 if e >= 0 ? mag < (d << e) : (mag << -e) < d
    # Now 2**e <= mag / d < 2**(e + 1).
    return n < 0 ? -Float::INFINITY : Float::INFINITY if e > 1023
    lsb = e - 52
    lsb = -1074 if lsb < -1074
    num = lsb < 0 ? mag << -lsb : mag
    den = lsb < 0 ? d : d << lsb
    q, r = num.divmod(den)
    q += 1 if r * 2 > den || (r * 2 == den && q.odd?)
    # q fits in 53 bits, so both conversions are exact, and so is the product
    # unless it overflows, which rounds to Infinity as it should.
    f = q.to_f * 2.0 ** lsb
    n < 0 ? -f : f
  end

  # @frozen
  #: () -> Rational
  def to_r
    self
  end

  # @frozen
  #: (?Numeric?) -> Rational
  def rationalize eps = nil
    raise NotImplementedError, "Rational#rationalize with an argument" unless eps.nil?
    self
  end

  # @frozen
  #: (Numeric) -> Float
  def fdiv other
    to_f / other
  end

  # @frozen
  #: (Numeric) -> Integer
  def div other
    (self / other).floor
  end

  # @frozen
  #: (Numeric) -> Numeric
  def modulo other
    self - other * div(other)
  end

  #: (Numeric) -> Numeric
  def % other
    modulo other
  end

  # @frozen
  #: (Numeric) -> [Integer, Numeric]
  def divmod other
    [div(other), modulo(other)]
  end

  # @frozen
  #: (Numeric) -> Numeric
  def remainder other
    self - other * (self / other).truncate
  end

  # @frozen
  #: () -> bool
  def integer?
    false
  end

  # @frozen
  #: () -> bool
  def finite?
    true
  end

  # @frozen
  #: () -> nil
  def infinite?
    nil
  end

  # @frozen
  #: () -> String
  def to_s
    "#{@numerator}/#{@denominator}"
  end

  # @frozen
  #: () -> String
  def inspect
    "(#{to_s})"
  end

  private

  # @frozen
  #: (untyped, Symbol) -> Numeric
  def coerce_bin other, op
    unless Primitive.rb_respond_to(other, :coerce)
      desc = other.nil? || other == true || other == false ? other.inspect : other.class
      raise TypeError, "#{desc} can't be coerced into Rational"
    end
    a, b = other.coerce(self)
    a.__send__(op, b)
  end

  # An Integer when `ndigits` is not positive, a Rational of that many decimal
  # places when it is, as CRuby's `f_round_common`.
  # @frozen
  #: (Integer, Symbol) -> (Integer | Rational)
  def round_to ndigits, mode
    raise TypeError, "not an integer" unless ndigits.is_a?(Integer)
    return round_int(@numerator, @denominator, mode) if ndigits == 0

    s = 10 ** ndigits.abs
    if ndigits > 0
      Primitive.send(Rational, :reduce, round_int(@numerator * s, @denominator, mode), s)
    else
      round_int(@numerator, @denominator * s, mode) * s
    end
  end

  # `n / d` rounded by `mode`, for a positive `d`.
  # @frozen
  #: (Integer, Integer, Symbol) -> Integer
  def round_int n, d, mode
    if mode == :floor
      n / d
    elsif mode == :ceil
      -(-n / d)
    elsif mode == :truncate
      n < 0 ? -(-n / d) : n / d
    else
      mag = n.abs
      q = mag / d
      twice = (mag - q * d) * 2
      if twice > d || (twice == d && (mode == :round_up || (mode == :round_even && q.odd?)))
        q += 1
      end
      n < 0 ? -q : q
    end
  end

  # @frozen
  #: () -> Array[Integer]
  def marshal_dump
    [@numerator, @denominator]
  end

  # @frozen
  #: (Array[Integer]) -> Rational
  def marshal_load a
    raise FrozenError, "can't modify frozen Rational: #{self}" if frozen?
    raise ArgumentError, "wrong number of arguments" unless a.is_a?(Array) && a.size == 2
    num = a[0]
    den = a[1]
    num = num.to_i unless num.is_a?(Integer)
    den = den.to_i unless den.is_a?(Integer)
    raise ZeroDivisionError, "divided by 0" if den == 0
    if den < 0
      num = -num
      den = -den
    end
    g = num.gcd(den)
    unless g == 1
      num /= g
      den /= g
    end
    @numerator = num
    @denominator = den
    freeze
  end
end

class Integer
  # @frozen
  #: () -> Integer
  def numerator
    self
  end

  # @frozen
  #: () -> Integer
  def denominator
    1
  end

  # @frozen
  #: () -> Rational
  def to_r
    Primitive.rb_rational_raw(self, 1)
  end

  # @frozen
  #: (?Numeric?) -> Rational
  def rationalize eps = nil
    to_r
  end

  # Exact: an Integer divisor gives a Rational, where `/` would floor.
  # @frozen
  #: (Numeric) -> (Rational | Float)
  def quo other
    if other.is_a?(Integer)
      Primitive.send(Rational, :reduce, self, other)
    elsif other.is_a?(Float)
      to_f / other
    else
      to_r / other
    end
  end

  # @frozen
  #: (Integer) -> Integer
  def gcd other
    raise TypeError, "not an integer" unless other.is_a?(Integer)
    a = abs
    b = other.abs
    until b == 0
      a, b = b, a % b
    end
    a
  end

  # @frozen
  #: (Integer) -> Integer
  def lcm other
    raise TypeError, "not an integer" unless other.is_a?(Integer)
    return 0 if self == 0 || other == 0
    (self / gcd(other) * other).abs
  end

  # @frozen
  #: (Integer) -> [Integer, Integer]
  def gcdlcm other
    [gcd(other), lcm(other)]
  end
end

class Float
  # Exact: doubling a Float until it is whole loses nothing, so the result is
  # the binary fraction the Float holds.
  # @frozen
  #: () -> Rational
  def to_r
    f = self
    e = 0
    until f == f.floor
      f *= 2
      e += 1
    end
    Primitive.send(Rational, :reduce, f.to_i, 1 << e)
  end

  # @frozen
  #: () -> Integer
  def numerator
    to_r.numerator
  end

  # @frozen
  #: () -> Integer
  def denominator
    to_r.denominator
  end

  # @frozen
  #: (Numeric) -> Float
  def quo other
    self / other
  end
end

module Kernel
  # @frozen
  #: (untyped, ?untyped, ?exception: bool) -> Numeric?
  def Rational x, y = (y_omitted = true; nil), exception: true
    unless exception == true || exception == false
      raise ArgumentError, "expected true or false as exception: #{exception.inspect}"
    end
    if x.nil? || (!y_omitted && y.nil?)
      return nil unless exception
      raise TypeError, "can't convert nil into Rational"
    end

    if x.is_a?(Complex) && !x.imaginary.is_a?(Float) && x.imaginary == 0
      x = x.real
    end
    if !y_omitted && y.is_a?(Complex) && !y.imaginary.is_a?(Float) && y.imaginary == 0
      y = y.real
    end

    sentinel = Object.new
    if x.is_a?(Float)
      x = x.to_r
    elsif Primitive.rb_builtin_is_string(x)
      if exception
        x = Primitive.send(Rational, :parse, x)
      else
        x = begin
          Primitive.send(Rational, :parse, x)
        rescue ArgumentError, ZeroDivisionError
          return nil
        end
      end
    elsif !x.is_a?(Integer) && !x.is_a?(Rational) && !Primitive.rb_respond_to(x, :to_r)
      tmp = begin
        res = Primitive.rb_check_funcall(x, :to_int, sentinel)
        !sentinel.equal?(res) && res.is_a?(Integer) ? res : nil
      rescue StandardError
        nil
      end
      x = tmp unless tmp.nil?
    end

    unless y_omitted
      if y.is_a?(Float)
        y = y.to_r
      elsif Primitive.rb_builtin_is_string(y)
        if exception
          y = Primitive.send(Rational, :parse, y)
        else
          y = begin
            Primitive.send(Rational, :parse, y)
          rescue ArgumentError, ZeroDivisionError
            return nil
          end
        end
      elsif !y.is_a?(Integer) && !y.is_a?(Rational) && !Primitive.rb_respond_to(y, :to_r)
        tmp = begin
          res = Primitive.rb_check_funcall(y, :to_int, sentinel)
          !sentinel.equal?(res) && res.is_a?(Integer) ? res : nil
        rescue StandardError
          nil
        end
        y = tmp unless tmp.nil?
      end
    end

    if x.is_a?(Rational) && (y_omitted || (y.is_a?(Integer) && y == 1))
      return x
    end

    if y_omitted
      return Primitive.rb_rational_raw(x, 1) if x.is_a?(Integer)
      if exception
        r = Primitive.rb_check_funcall(x, :to_r, sentinel)
        if sentinel.equal?(r)
          desc = x == true || x == false ? x.inspect : x.class
          raise TypeError, "can't convert #{desc} into Rational"
        end
        return r if r.is_a?(Rational)
        desc = r.nil? || r == true || r == false ? r.inspect : r.class
        raise TypeError, "can't convert #{x.class} into Rational (#{x.class}#to_r gives #{desc})"
      else
        begin
          r = Primitive.rb_check_funcall(x, :to_r, sentinel)
          return r if !sentinel.equal?(r) && r.is_a?(Rational)
        rescue StandardError
        end
        return nil
      end
    else
      unless x.is_a?(Numeric)
        if exception
          r = Primitive.rb_check_funcall(x, :to_r, sentinel)
          if sentinel.equal?(r)
            desc = x == true || x == false ? x.inspect : x.class
            raise TypeError, "can't convert #{desc} into Rational"
          end
          unless r.is_a?(Rational)
            desc = r.nil? || r == true || r == false ? r.inspect : r.class
            raise TypeError, "can't convert #{x.class} into Rational (#{x.class}#to_r gives #{desc})"
          end
          x = r
        else
          begin
            r = Primitive.rb_check_funcall(x, :to_r, sentinel)
            return nil if sentinel.equal?(r) || !r.is_a?(Rational)
            x = r
          rescue StandardError
            return nil
          end
        end
      end
      unless y.is_a?(Numeric)
        if exception
          r = Primitive.rb_check_funcall(y, :to_r, sentinel)
          if sentinel.equal?(r)
            desc = y == true || y == false ? y.inspect : y.class
            raise TypeError, "can't convert #{desc} into Rational"
          end
          unless r.is_a?(Rational)
            desc = r.nil? || r == true || r == false ? r.inspect : r.class
            raise TypeError, "can't convert #{y.class} into Rational (#{y.class}#to_r gives #{desc})"
          end
          y = r
        else
          begin
            r = Primitive.rb_check_funcall(y, :to_r, sentinel)
            return nil if sentinel.equal?(r) || !r.is_a?(Rational)
            y = r
          rescue StandardError
            return nil
          end
        end
      end
      if x.is_a?(Integer) && y.is_a?(Integer)
        return Primitive.send(Rational, :reduce, x, y)
      end
      begin
        tmp = x.to_r
        x = tmp if tmp.is_a?(Rational)
      rescue StandardError
      end
      x / y
    end
  end
  module_function :Rational
end
