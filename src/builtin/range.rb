class Range
  # @frozen
  #: (untyped, untyped, ?boolish) -> void
  private def initialize b, e, exclude_end = false
    raise FrozenError, "can't modify frozen Range: #{inspect}" if frozen?
    unless b.nil? || e.nil?
      c = b <=> e
      raise ArgumentError, "bad value for range" if c.nil?
    end
    Primitive.rb_range_init(self, b, e, exclude_end)
  end

  # @frozen
  #: () ?{ (untyped) -> void } -> (Range | Enumerator)
  def each
    return to_enum(:each) { enum_size } unless block_given?
    b = self.begin
    e = self.end
    if b.is_a?(Integer) && (e.nil? || e.is_a?(Numeric))
      i = b
      if e.nil?
        while true
          yield i
          i = i.succ
        end
      elsif exclude_end?
        while i < e
          yield i
          i = i.succ
        end
      else
        while i <= e
          yield i
          i = i.succ
        end
      end
      return self
    end

    raise TypeError, "can't iterate from #{b.class}" unless b.respond_to?(:succ)
    v = b
    while true
      unless e.nil?
        c = v <=> e
        break if c.nil? || c > 0
        break if c == 0 && exclude_end?
      end
      yield v
      break if c == 0
      v = v.succ
    end
    self
  end

  # @frozen
  #: (*untyped) -> untyped
  def first *args
    raise RangeError, "cannot get the first element of beginless range" if self.begin.nil?
    return self.begin if args.size == 0
    super
  end

  # @frozen
  #: () -> Array
  def to_a
    raise RangeError, "cannot convert endless range to an array" if self.end.nil?
    super
  end

  # @frozen
  #: (untyped) -> bool
  def cover? val
    raise NotImplementedError, "Range#cover? with a Range" if val.is_a?(Range)
    b = self.begin
    e = self.end
    unless b.nil?
      c = b <=> val
      return false if c.nil? || c > 0
    end
    unless e.nil?
      c = val <=> e
      return false if c.nil? || c > 0
      return false if c == 0 && exclude_end?
    end
    true
  end

  # @frozen
  #: (untyped) -> bool
  def === val
    cover?(val)
  end

  # @frozen
  #: (untyped) -> bool
  def include? val
    b = self.begin
    e = self.end
    return cover?(val) if b.is_a?(Numeric) || e.is_a?(Numeric) || b.respond_to?(:to_int) || e.respond_to?(:to_int)
    return true if b.nil? && e.nil? && val.is_a?(Numeric)
    raise TypeError, "cannot determine inclusion in beginless/endless ranges" if b.nil? || e.nil?
    raise NotImplementedError, "Range#include? by iteration"
  end

  # @frozen
  #: (untyped) -> bool
  def member? val
    include?(val)
  end

  # @frozen
  #: () -> String
  def inspect
    excl = exclude_end?
    return excl ? "(... ... ...)" : "(... .. ...)" unless Primitive.rb_recursion_push(:inspect, self, nil)
    begin
      b = self.begin
      e = self.end
      # A nil end drops out of the text, unless both are nil: `1..`, `..1`, `nil..nil`.
      out = b.nil? && !e.nil? ? "" : b.inspect
      out = out + (excl ? "..." : "..")
      out = out + e.inspect unless e.nil? && !b.nil?
      out
    ensure
      Primitive.rb_recursion_pop(:inspect, self, nil)
    end
  end

  # @frozen
  #: () -> String
  def to_s
    self.begin.to_s + (exclude_end? ? "..." : "..") + self.end.to_s
  end

  # @frozen
  #: (?Integer?) ?{ (untyped, untyped) -> untyped } -> untyped
  def min n = nil, &blk
    b = self.begin
    e = self.end
    unless n.nil?
      n = coerce_count(n)
      raise ArgumentError, "negative size" if n < 0
      raise RangeError, "cannot get the minimum of beginless range" if b.nil?
      if block_given?
        raise RangeError, "cannot get the minimum of endless range with custom comparison method" if e.nil?
        return to_a.sort(&blk).first(n)
      end
      if b.is_a?(Integer)
        if e.nil?
          res = []
          i = 0
          while i < n
            res << b + i
            i += 1
          end
          return res
        end
        c = b <=> e
        return [] if c.nil? || c > 0 || (c == 0 && exclude_end?)
        len = if e.is_a?(Integer)
          e - b + (exclude_end? ? 0 : 1)
        else
          ef = e.floor
          ef - b + (exclude_end? && e == ef ? 0 : 1)
        end
        count = len < n ? len : n
        res = []
        i = 0
        while i < count
          res << b + i
          i += 1
        end
        return res
      end
      raise TypeError, "cannot iterate from #{b.class}" unless b.respond_to?(:succ)
      raise TypeError, "cannot iterate from #{b.class}" if e.nil?
      res = []
      each do |item|
        res << item
        break if res.size >= n
      end
      return res
    end

    if block_given?
      raise RangeError, "cannot get the minimum of endless range with custom comparison method" if e.nil?
      raise RangeError, "cannot get the minimum of beginless range" if b.nil?
      return super
    end

    raise RangeError, "cannot get the minimum of beginless range" if b.nil?
    return b if e.nil?
    c = b <=> e
    return nil if c.nil? || c > 0
    return nil if c == 0 && exclude_end?
    b
  end

  # @frozen
  #: (?Integer?) ?{ (untyped, untyped) -> untyped } -> untyped
  def max n = nil, &blk
    b = self.begin
    e = self.end
    unless n.nil?
      n = coerce_count(n)
      raise ArgumentError, "negative size" if n < 0
      raise RangeError, "cannot get the maximum of endless range" if e.nil?
      if block_given?
        raise RangeError, "cannot get the maximum of beginless range with custom comparison method" if b.nil?
        return to_a.sort { |x, y| yield(y, x) }.first(n)
      end
      if b.nil?
        raise TypeError, "cannot iterate from NilClass" unless e.is_a?(Integer)
        start = exclude_end? ? e - 1 : e
        res = []
        i = 0
        while i < n
          res << start - i
          i += 1
        end
        return res
      end
      if b.is_a?(Integer) && e.is_a?(Integer)
        last = exclude_end? ? e - 1 : e
        return [] if last < b
        len = last - b + 1
        count = len < n ? len : n
        res = []
        i = 0
        while i < count
          res << last - i
          i += 1
        end
        return res
      end
      return to_a.reverse.first(n)
    end

    if block_given?
      raise RangeError, "cannot get the maximum of beginless range with custom comparison method" if b.nil?
      raise RangeError, "cannot get the maximum of endless range" if e.nil?
      return super
    end

    raise RangeError, "cannot get the maximum of endless range" if e.nil?
    if b.nil?
      if exclude_end?
        return e - 1 if e.is_a?(Integer)
        raise TypeError, "cannot exclude non Integer end value"
      end
      return e
    end
    c = b <=> e
    return nil if c.nil? || c > 0
    return nil if c == 0 && exclude_end?
    if exclude_end?
      if b.is_a?(Integer)
        return e - 1 if e.is_a?(Integer)
        raise TypeError, "cannot exclude non Integer end value"
      end
      raise TypeError, "cannot exclude end value with non Integer begin value" if e.is_a?(Integer)
      return super if b.respond_to?(:succ)
      raise TypeError, "cannot exclude non Integer end value"
    end
    e
  end

  # @frozen
  #: (?untyped) ?{ (untyped) -> untyped } -> untyped
  def step n = 1, &block
    if n.is_a?(Numeric)
      raise ArgumentError, "step can't be 0" if n == 0
    end
    seq = Enumerator::ArithmeticSequence.new(self.begin, self.end, n, exclude_end?)
    return seq if block.nil?
    seq.each(&block)
    self
  end

  # @frozen
  #: (untyped) -> Enumerator::ArithmeticSequence
  def % n
    step(n)
  end

  private def coerce_count n
    return n if n.is_a?(Integer)
    unless Primitive.rb_respond_to(n, :to_int)
      raise TypeError, "no implicit conversion of #{n.class} into Integer"
    end
    res = n.to_int
    unless res.is_a?(Integer)
      raise TypeError, "can't convert #{n.class} into Integer (#{n.class}#to_int gives #{res.class})"
    end
    res
  end
end
