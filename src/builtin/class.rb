class Class
  def new(...)
    obj = allocate
    Primitive.send(obj, :initialize, ...)
    obj
  end

  def superclass
    Primitive.rb_class_superclass(self)
  end
end
