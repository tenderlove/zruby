class Class
  def new(...)
    obj = Primitive.rb_class_alloc(self)
    Primitive.send(obj, :initialize, ...)
    obj
  end

  def superclass
    Primitive.rb_class_superclass(self)
  end
end
