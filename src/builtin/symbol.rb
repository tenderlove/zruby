class Symbol
  def to_s
    sprintf("%s", self)
  end

  def inspect
    ":" + to_s
  end
end
