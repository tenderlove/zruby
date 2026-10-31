class Fiber
  #: (?blocking: bool, ?storage: untyped) { (*untyped) -> untyped } -> void
  def initialize blocking: false, storage: nil, &block
    ::Kernel.raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    Primitive.rb_fiber_init(self, proc { |args| block.call(*args) })
  end

  #: (*untyped) -> untyped
  def resume *args
    Primitive.rb_fiber_resume(self, args)
  end

  #: (*untyped) -> untyped
  def self.yield *args
    Primitive.rb_fiber_yield(args.size <= 1 ? args[0] : args)
  end

  #: () -> Fiber
  def self.current
    Primitive.rb_fiber_current
  end

  #: () -> bool
  def alive?
    Primitive.rb_fiber_alive(self)
  end

  #: () -> bool
  def blocking?
    false
  end

  #: () -> String
  def to_s
    "#<Fiber:0x" + sprintf("%016x", Primitive.address_of(self)) + " (" + Primitive.rb_fiber_status(self).to_s + ")>"
  end

  #: () -> String
  def inspect
    to_s
  end
end
