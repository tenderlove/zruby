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
end
