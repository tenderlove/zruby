class Class
  def new(...)
    obj = allocate
    Primitive.send(obj, :initialize, ...)
    obj
  end
end
