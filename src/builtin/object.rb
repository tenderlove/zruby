class Object
  def !
    if self
      false
    else
      true
    end
  end

  def === other
    equal?(other) || self == other
  end

  def inspect
    "#<" + self.class.name + ">"
  end
end
