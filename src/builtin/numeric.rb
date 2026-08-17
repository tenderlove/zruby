class Integer
  def abs
    if self < 0
      0 - self
    else
      self
    end
  end

  def negative?
    self < 0
  end

  def positive?
    self > 0
  end

  def zero?
    self == 0
  end

  def times
    if block_given?
      i = 0
      while i < self
        yield i
        i = i + 1
      end
    end
    self
  end

  def succ
    self + 1
  end

  def pred
    self - 1
  end

  def to_s
    sprintf("%d", self)
  end

  def inspect
    to_s
  end
end

class Float
  def inspect
    to_s
  end
end
