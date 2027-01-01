class Fiber
  # `storage: true`, the default, starts with a copy of the current fiber's storage.
  # @frozen
  #: (?blocking: bool, ?storage: untyped) { (*untyped) -> untyped } -> void
  def initialize blocking: false, storage: true, &block
    ::Kernel.raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    @blocking_depth = blocking ? 1 : 0
    @storage = if storage.equal?(true)
      inherited = Primitive.send(Fiber.current, :storage_hash)
      inherited.nil? ? nil : {}.merge!(inherited)
    else
      Primitive.send(Fiber, :checked_storage, storage)
    end
    Primitive.rb_fiber_init(self, proc { |args| block.call(*args) })
  end

  # @frozen
  #: (Symbol | String) -> untyped
  def self.[] key
    k = storage_key(key)
    storage = Primitive.send(Fiber.current, :storage_hash)
    storage.nil? ? nil : storage[k]
  end

  # Storing nil removes the key.
  # @frozen
  #: (Symbol | String, untyped) -> untyped
  def self.[]= key, value
    k = storage_key(key)
    f = Fiber.current
    storage = Primitive.send(f, :storage_hash)
    if value.nil?
      storage&.delete(k)
    else
      if storage.nil?
        storage = {}
        Primitive.send(f, :storage_hash=, storage)
      end
      storage[k] = value
    end
    value
  end

  # A copy, and only the current fiber's.
  # @frozen
  #: () -> Hash?
  def storage
    check_storage_access
    @storage.nil? ? nil : {}.merge!(@storage)
  end

  # @frozen
  #: (Hash?) -> Hash?
  def storage= value
    check_storage_access
    @storage = Primitive.send(Fiber, :checked_storage, value)
    value
  end

  # @frozen
  #: (*untyped) -> untyped
  def resume *args
    Primitive.rb_fiber_resume(self, args)
  end

  # Switches to the fiber without making it return here: it carries on until it
  # transfers somewhere else, and when it ends, the thread's root fiber continues.
  # @frozen
  #: (*untyped) -> untyped
  def transfer *args
    Primitive.rb_fiber_transfer(self, args)
  end

  # @frozen
  #: (*untyped) -> untyped
  def self.yield *args
    Primitive.rb_fiber_yield(args.size <= 1 ? args[0] : args)
  end

  # @frozen
  #: () -> Fiber
  def self.current
    Primitive.rb_fiber_current
  end

  # @frozen
  #: (*untyped, **untyped) -> untyped
  def raise *args, **kwargs
    Primitive.rb_fiber_raise(self, Primitive.send(Exception, :from_raise_args, args, kwargs))
  end

  # Unwinds the fiber, running its `ensure`s. A thread's running root fiber ends
  # the thread.
  # @frozen
  #: () -> Fiber
  def kill
    if Primitive.rb_fiber_root(self) && equal?(Fiber.current)
      Thread.current.kill
    else
      Primitive.rb_fiber_kill(self)
    end
    self
  end

  # @frozen
  #: (?Integer, ?Integer?) -> Array
  def backtrace start = 0, length = nil
    bt = Primitive.rb_fiber_backtrace(self)
    bt[start, length.nil? ? bt.size : length] || []
  end

  # @frozen
  #: () -> bool
  def alive?
    Primitive.rb_fiber_alive(self)
  end

  # @frozen
  #: () -> bool
  def blocking?
    blocking_depth > 0
  end

  # @frozen
  #: () -> (Integer | false)
  def self.blocking?
    d = Primitive.send(Fiber.current, :blocking_depth)
    d > 0 ? d : false
  end

  # @frozen
  #: () { (Fiber) -> untyped } -> untyped
  def self.blocking
    f = Fiber.current
    prev = Primitive.send(f, :blocking_depth)
    Primitive.send(f, :blocking_depth=, prev + 1)
    begin
      yield f
    ensure
      Primitive.send(f, :blocking_depth=, prev)
    end
  end

  # @frozen
  #: () -> untyped
  def self.scheduler
    Primitive.rb_getiv(Thread.current, :__fiber_scheduler__)
  end

  # @frozen
  #: () -> untyped
  def self.current_scheduler
    Fiber.current.blocking? ? nil : scheduler
  end

  # @frozen
  #: (untyped) -> untyped
  def self.set_scheduler scheduler
    prev = Primitive.rb_getiv(Thread.current, :__fiber_scheduler__)
    if scheduler.nil?
      Primitive.rb_setiv(Thread.current, :__fiber_scheduler__, nil)
      prev.close if !prev.nil? && prev.respond_to?(:close)
      return nil
    end
    [:block, :unblock, :kernel_sleep, :io_wait].each do |m|
      ::Kernel.raise ArgumentError, "Scheduler must implement ##{m}" unless scheduler.respond_to?(m)
    end
    ::Kernel.raise ArgumentError, "Scheduler already set" unless prev.nil?
    Primitive.rb_setiv(Thread.current, :__fiber_scheduler__, scheduler)
    scheduler
  end

  # @frozen
  #: () -> String
  def to_s
    "#<Fiber:0x" + sprintf("%016x", Primitive.address_of(self)) + " (" + Primitive.rb_fiber_status(self).to_s + ")>"
  end

  # @frozen
  #: () -> String
  def inspect
    to_s
  end

  # @frozen
  #: (untyped) -> Hash?
  def self.checked_storage value
    return nil if value.nil?
    ::Kernel.raise TypeError, "storage must be a hash" unless value.is_a?(Hash)
    ::Kernel.raise FrozenError, "storage must not be frozen" if value.frozen?
    value.each do |k, _|
      ::Kernel.raise TypeError, "wrong argument type #{k.class} (expected Symbol)" unless k.is_a?(Symbol)
    end
    {}.merge!(value)
  end

  # @frozen
  #: (untyped) -> Symbol
  def self.storage_key key
    return key if key.is_a?(Symbol)
    return key.to_sym if key.is_a?(String)
    ::Kernel.raise TypeError, "#{key.inspect} is not a symbol nor a string"
  end

  private_class_method :checked_storage, :storage_key

  private

  # @frozen
  #: (bool) -> Hash?
  def locals create
    create ? (@locals ||= {}) : @locals
  end

  # @frozen
  #: () -> Hash?
  def storage_hash
    @storage
  end

  # @frozen
  #: (Hash?) -> Hash?
  def storage_hash= value
    @storage = value
  end

  # @frozen
  #: () -> Integer
  def blocking_depth
    @blocking_depth.nil? ? (Primitive.rb_fiber_root(self) ? 1 : 0) : @blocking_depth
  end

  # @frozen
  #: (Integer) -> Integer
  def blocking_depth= value
    @blocking_depth = value
  end

  # @frozen
  #: () -> void
  def check_storage_access
    return if equal?(Fiber.current)
    ::Kernel.raise ArgumentError, "Fiber storage can only be accessed from the Fiber it belongs to"
  end
end
