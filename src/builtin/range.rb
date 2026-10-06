class Range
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

  #: (untyped) -> bool
  def === val
    cover?(val)
  end

  #: (untyped) -> bool
  def include? val
    b = self.begin
    e = self.end
    return cover?(val) if b.is_a?(Numeric) || e.is_a?(Numeric) || b.respond_to?(:to_int) || e.respond_to?(:to_int)
    return true if b.nil? && e.nil? && val.is_a?(Numeric)
    raise TypeError, "cannot determine inclusion in beginless/endless ranges" if b.nil? || e.nil?
    raise NotImplementedError, "Range#include? by iteration"
  end

  #: (untyped) -> bool
  def member? val
    include?(val)
  end
end
