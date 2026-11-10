class Range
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
end
