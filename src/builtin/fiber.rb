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

  # Switches to the fiber without making it return here: it carries on until it
  # transfers somewhere else, and when it ends, the thread's root fiber continues.
  #: (*untyped) -> untyped
  def transfer *args
    Primitive.rb_fiber_transfer(self, args)
  end

  #: (*untyped) -> untyped
  def self.yield *args
    Primitive.rb_fiber_yield(args.size <= 1 ? args[0] : args)
  end

  #: () -> Fiber
  def self.current
    Primitive.rb_fiber_current
  end

  #: (*untyped) -> untyped
  def raise *args
    Primitive.rb_fiber_raise(self, Primitive.send(Exception, :from_raise_args, args))
  end

  # Unwinds the fiber, running its `ensure`s. A thread's running root fiber ends
  # the thread.
  #: () -> Fiber
  def kill
    if Primitive.rb_fiber_root(self) && equal?(Fiber.current)
      Thread.current.kill
    else
      Primitive.rb_fiber_kill(self)
    end
    self
  end

  #: (?Integer, ?Integer?) -> Array
  def backtrace start = 0, length = nil
    bt = Primitive.rb_fiber_backtrace(self)
    bt[start, length.nil? ? bt.size : length] || []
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
