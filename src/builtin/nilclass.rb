class NilClass
  #: () -> Integer
  def to_i
    0
  end

  #: () -> bool
  def nil?
    true
  end

  #: () -> String
  def to_s
    ""
  end

  #: () -> String
  def inspect
    "nil"
  end
end

class TrueClass
  #: () -> String
  def to_s
    "true"
  end

  #: () -> String
  def inspect
    "true"
  end
end

class FalseClass
  #: () -> String
  def to_s
    "false"
  end

  #: () -> String
  def inspect
    "false"
  end
end

class Object
  #: () -> bool
  def nil?
    false
  end
end
