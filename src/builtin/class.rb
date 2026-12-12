class Class
  # @frozen
  #: (?Class) ?{ (Class) -> untyped } -> Class
  def self.new superclass = Object, &blk
    klass = Primitive.rb_class_new(superclass)
    Primitive.send(superclass, :inherited, klass)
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

  # @frozen
  #: () -> Array[Class]
  def subclasses
    Primitive.rb_class_subclasses(self)
  end

  # @frozen
  #: () -> untyped
  def attached_object
    Primitive.rb_class_attached_object(self)
  end

  private

  # @frozen
  #: (?Class) ?{ (Class) -> untyped } -> self
  def initialize superclass = Object, &blk
    Primitive.rb_class_initialize(self, superclass)
    Primitive.send(superclass, :inherited, self)
    class_exec(self, &blk) unless blk.nil?
    self
  end

  # @frozen
  #: (Class) -> nil
  def inherited subclass
    nil
  end
end
