class NilClass
  def to_i
    0
  end

  def nil?
    true
  end

  def to_s
    ""
  end

  def inspect
    "nil"
  end
end

class TrueClass
  def to_s
    "true"
  end

  def inspect
    "true"
  end
end

class FalseClass
  def to_s
    "false"
  end

  def inspect
    "false"
  end
end

class Object
  def nil?
    false
  end
end
