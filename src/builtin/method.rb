class Method
  def to_s
    klass = Primitive.rb_method_klass(self)
    owner = Primitive.rb_method_body_owner(self)
    origin = klass.name
    if !klass.equal?(owner)
      origin = origin + "(" + owner.name + ")"
    end
    "#<Method: " + origin + "#" + name.to_s + ">"
  end

  def inspect
    to_s
  end
end
