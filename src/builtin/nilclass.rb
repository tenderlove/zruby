class NilClass
  #: () -> Integer
  def to_i
    0
  end

  #: () -> Array
  def to_a
    []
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

  #: (untyped) -> false
  def &(obj)
    false
  end

  #: (untyped) -> bool
  def |(obj)
    obj ? true : false
  end

  #: (untyped) -> bool
  def ^(obj)
    obj ? true : false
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

  #: (untyped) -> bool
  def &(obj)
    obj ? true : false
  end

  #: (untyped) -> true
  def |(obj)
    true
  end

  #: (untyped) -> bool
  def ^(obj)
    obj ? false : true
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

  #: (untyped) -> false
  def &(obj)
    false
  end

  #: (untyped) -> bool
  def |(obj)
    obj ? true : false
  end

  #: (untyped) -> bool
  def ^(obj)
    obj ? true : false
  end
end

class Object
  #: () -> bool
  def nil?
    false
  end
end
