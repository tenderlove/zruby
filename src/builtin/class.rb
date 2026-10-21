class Class
  #: (?Class) ?{ (Class) -> untyped } -> Class
  def self.new superclass = Object, &blk
    klass = Primitive.rb_class_new(superclass)
    klass.class_exec(klass, &blk) unless blk.nil?
    klass
  end

  def new(...)
    obj = Primitive.rb_class_alloc(self)
    Primitive.send(obj, :initialize, ...)
    obj
  end

  def superclass
    Primitive.rb_class_superclass(self)
  end
end
