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

  def succ
    self + 1
  end

  def pred
    self - 1
  end
end
