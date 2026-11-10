class NilClass
  # @frozen
  #: () -> fix
  def to_i
    0
  end

  # @frozen
  #: () -> Array
  def to_a
    []
  end

  # @frozen
  #: () -> bool
  def nil?
    true
  end

  # @frozen
  #: () -> String
  def to_s
    ""
  end

  # @frozen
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
  # @frozen
  #: () -> String
  def to_s
    "true"
  end

  # @frozen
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
  # @frozen
  #: () -> String
  def to_s
    "false"
  end

  # @frozen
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
  # @frozen
  #: () -> bool
  def nil?
    false
  end
end
