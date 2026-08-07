class NilClass
  def to_i
    0
  end

  def nil?
    true
  end
end

class Object
  def nil?
    false
  end
end
