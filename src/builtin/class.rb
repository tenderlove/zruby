class Class
  # @frozen
  #: (?Class) ?{ (Class) -> untyped } -> Class
  def self.new superclass = Object, &blk
    klass = Primitive.rb_class_new(superclass)
    klass.class_exec(klass, &blk) unless blk.nil?
    klass
  end

  # @frozen
  #: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  def new(...)
    obj = Primitive.rb_class_alloc(self)
    Primitive.send(obj, :initialize, ...)
    obj
  end

  # @frozen
  #: () -> Class?
  def superclass
    Primitive.rb_class_superclass(self)
  end
end
