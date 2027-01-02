class Fiber
  # `storage: true`, the default, starts with a copy of the current fiber's storage.
  # @frozen
  #: (?blocking: bool, ?storage: untyped) { (*untyped) -> untyped } -> void
  def initialize blocking: false, storage: true, &block
    ::Kernel.raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    @blocking_depth = 1 if blocking
    if storage.equal?(true)
      Primitive.rb_fiber_init(self, block, true)
    else
      @storage = Primitive.send(Fiber, :checked_storage, storage)
      Primitive.rb_fiber_init(self, block, false)
    end
  end

  # @overload
  #: () { (*untyped) -> untyped } -> void
  def initialize &block
    ::Kernel.raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    Primitive.rb_fiber_init(self, block, true)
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

  # @overload
  #: () -> untyped
  def resume
    Primitive.rb_fiber_resume(self, nil)
  end

  # Switches to the fiber without making it return here: it carries on until it
  # transfers somewhere else, and when it ends, the thread's root fiber continues.
  # @frozen
  #: (*untyped) -> untyped
  def transfer *args
    Primitive.rb_fiber_transfer(self, args)
  end

  # @overload
  #: () -> untyped
  def transfer
    Primitive.rb_fiber_transfer(self, nil)
  end

  # @frozen
  #: (*untyped) -> untyped
  def self.yield *args
    Primitive.rb_fiber_yield(args.size <= 1 ? args[0] : args)
  end

  class << self
    # @overload
    #: () -> untyped
    def yield
      Primitive.rb_fiber_yield(nil)
    end

    # @overload
    #: (untyped) -> untyped
    def yield value
      Primitive.rb_fiber_yield(value)
    end
  end

  # @frozen
  #: () -> Fiber
  def self.current
    Primitive.rb_fiber_current
  end

  # @frozen
  #: (*untyped) -> untyped
  def raise *args
    Primitive.rb_fiber_raise(self, Primitive.send(Exception, :from_raise_args, args))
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

  # Replacing a scheduler closes it, which runs its fibers to the end. A thread that
  # ends does the same.
  # @frozen
  #: (untyped) -> untyped
  def self.set_scheduler scheduler
    unless scheduler.nil?
      [:block, :unblock, :kernel_sleep, :io_wait, :fiber_interrupt].each do |m|
        ::Kernel.raise ArgumentError, "Scheduler must implement ##{m}" unless Primitive.rb_respond_to(scheduler, m)
      end
    end
    thread = Thread.current
    old = Primitive.rb_getiv(thread, :__fiber_scheduler__)
    unless old.nil?
      begin
        if Primitive.rb_respond_to(old, :scheduler_close)
          old.scheduler_close
        elsif Primitive.rb_respond_to(old, :close)
          old.close
        end
      ensure
        Primitive.rb_setiv(thread, :__fiber_scheduler__, nil)
        Primitive.rb_fiber_scheduled(false)
      end
    end
    Primitive.rb_setiv(thread, :__fiber_scheduler__, scheduler)
    Primitive.rb_fiber_scheduled(!scheduler.nil?)
    scheduler
  end

  # Runs the block in a new non-blocking fiber made by the scheduler.
  # @frozen
  #: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
  def self.schedule(...)
    current = scheduler
    ::Kernel.raise RuntimeError, "No scheduler is available!" if current.nil?
    current.fiber(...)
  end

  # Has `scheduler` run other fibers until the block returns true. False when `timeout`
  # seconds pass first. `waiting` holds the fibers that wait for `blocker`, each with its
  # scheduler, for `unblock` to find.
  # @frozen
  #: (untyped, untyped, Hash, Numeric?) { () -> bool } -> bool
  def self.block_on scheduler, blocker, waiting, timeout
    fiber = Fiber.current
    timeout = 0 if Float === timeout && timeout.nan?
    limit = timeout.nil? ? nil : Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    done = false
    begin
      loop do
        # Before the check, so what makes it true from here on finds this fiber.
        waiting[fiber] = scheduler
        break if yield
        unless limit.nil?
          timeout = limit - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if timeout <= 0
            done = true
            return false
          end
        end
        scheduler.block(blocker, timeout)
      end
      done = true
    ensure
      # Woken, but not there to use it.
      unblock(blocker, waiting, 1) if waiting.delete(fiber).nil? && !done
    end
  end

  # Makes up to `count` fibers of `waiting` runnable, or all of them when it's nil.
  # @frozen
  #: (untyped, Hash?, Integer?) -> void
  def self.unblock blocker, waiting, count
    return if waiting.nil? || waiting.empty?
    count = waiting.size if count.nil?
    # An interrupt in the middle of `unblock` could leave the fiber blocked for good.
    Thread.handle_interrupt(Exception => :never) do
      while count > 0 && !waiting.empty?
        fiber, scheduler = waiting.shift
        scheduler.unblock(blocker, fiber)
        count -= 1
      end
    end
  end

  # What ends the main program does for its scheduler: an error is only reported.
  # @frozen
  #: () -> void
  def self.finish_scheduler
    set_scheduler(nil)
  rescue Exception => e
    $stderr.write(e.full_message)
  end

  # In a forked child, where the scheduler's other fibers don't exist any more. The one
  # that called `fork` goes on, and blocks like any other.
  # @frozen
  #: () -> void
  def self.forget_scheduler
    Primitive.rb_setiv(Thread.current, :__fiber_scheduler__, nil)
    Primitive.rb_fiber_scheduled(false)
    fiber = Fiber.current
    Primitive.send(fiber, :blocking_depth=, 1) unless fiber.blocking?
  end

  private_class_method :block_on, :unblock, :finish_scheduler, :forget_scheduler

  # Stands for a fiber that waits for an IO which is being closed, and is no longer good
  # for anything once that wait is over.
  class InterruptTarget
    # @frozen
    #: (Fiber?) -> void
    def initialize fiber
      @fiber = fiber
      @exception = nil
    end

    # @frozen
    #: () -> bool
    def alive?
      fiber = @fiber
      !fiber.nil? && fiber.alive?
    end

    # @frozen
    #: (*untyped) -> untyped
    def raise *args
      @fiber&.raise(*args)
    end

    # @frozen
    #: () -> untyped
    def transfer
      @fiber.raise(@exception) if alive?
    end

    private

    # @frozen
    #: (Exception?) -> void
    def interrupt exception
      @exception = exception
    end

    # @frozen
    #: () -> void
    def invalidate
      @fiber = nil
      @exception = nil
    end
  end
  private_constant :InterruptTarget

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
