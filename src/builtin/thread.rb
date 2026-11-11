class ThreadError < StandardError
end

class Thread
  # The block becomes the thread body, running on its own green-thread stack when the
  # current thread next yields (`join`/`pass`), and gets `args`. Defined as
  # `self.new` rather than `initialize` because the native `Class#new` does not
  # forward the block. See docs/green-threads-io.md.
  # @frozen
  #: (*untyped) { (*untyped) -> untyped } -> Thread
  def self.new *args, &block
    raise ThreadError, "must be called with a block" if block.nil?
    t = allocate
    Primitive.send(t, :adopt_group, Thread.current.group)
    Primitive.rb_thread_spawn(t, args.empty? ? block : proc { block.call(*args) })
    # Fiber storage carries over to the new thread's root fiber.
    storage = Primitive.send(Fiber.current, :storage_hash)
    Primitive.send(Primitive.rb_thread_fiber(t), :storage_hash=, {}.merge!(storage)) unless storage.nil?
    t
  end

  # @frozen
  #: (*untyped) { (*untyped) -> untyped } -> Thread
  def self.start *args, &block
    Thread.new(*args, &block)
  end

  # @frozen
  #: (*untyped) { (*untyped) -> untyped } -> Thread
  def self.fork *args, &block
    Thread.new(*args, &block)
  end

  # @frozen
  #: () -> Array
  def self.list
    Primitive.rb_thread_list
  end

  # @frozen
  #: (Thread) -> Thread
  def self.kill thread
    thread.kill
  end

  # @frozen
  #: () -> untyped
  def self.exit
    Thread.current.kill
  end

  # Block until the thread finishes, then return the thread itself. Re-raises if the
  # thread died of an exception. Returns nil instead once `limit` seconds pass.
  # @frozen
  #: (?Numeric?) -> Thread?
  def join limit = nil
    ::Kernel.raise ThreadError, "Target thread must not be current thread" if equal?(Thread.current)
    ::Kernel.raise ThreadError, "Target thread must not be main thread" if equal?(Thread.main)
    Primitive.rb_thread_join(self, join_limit_ns(limit))
    alive? ? nil : self
  end

  # Block until the thread finishes and return the value of its block.
  # @frozen
  #: () -> untyped
  def value
    join
    Primitive.rb_thread_join(self, nil)
  end

  # @frozen
  #: () -> bool
  def alive?
    Primitive.rb_thread_alive(self)
  end

  # @frozen
  #: () -> Array[String]?
  def backtrace
    Primitive.rb_thread_backtrace(self)
  end

  # End the thread, running its `ensure`s; it shows as finished normally. Killing
  # the main thread exits the program.
  # @frozen
  #: () -> Thread
  def kill
    if equal?(Thread.main)
      Primitive.rb_thread_raise(self, SystemExit.new(0, "exit"))
    else
      Primitive.rb_thread_kill(self)
    end
    self
  end

  # @frozen
  #: () -> Thread
  def exit
    kill
  end

  # @frozen
  #: () -> Thread
  def terminate
    kill
  end

  # @frozen
  #: () -> Thread
  def wakeup
    ::Kernel.raise ThreadError, "killed thread" unless Primitive.rb_thread_wakeup(self)
    self
  end

  # @frozen
  #: () -> Thread
  def run
    wakeup
    Thread.pass
    self
  end

  # Raise in this thread, the way `Kernel#raise` would there. Nothing happens to a
  # thread that already ended. Inside Thread a bare `raise` is this method, so the
  # other methods here call `::Kernel.raise`.
  # @frozen
  #: (*untyped) -> nil
  def raise *args
    Primitive.rb_thread_raise(self, Primitive.send(Exception, :from_raise_args, args))
  end

  # "run" or "sleep" while alive; false once finished, nil if an exception ended it.
  # @frozen
  #: () -> (String | false | nil)
  def status
    st = Primitive.rb_thread_status(self)
    st.is_a?(Symbol) ? st.to_s : st
  end

  # @frozen
  #: () -> bool
  def stop?
    !Primitive.rb_thread_status(self).equal?(:run)
  end

  # @frozen
  #: () -> ThreadGroup
  def group
    @group || ThreadGroup::Default
  end

  # These are fiber-locals: each fiber running on the thread has its own.
  #: (Symbol | String) -> untyped
  def [] key
    locals = fiber_locals(false)
    locals.nil? ? nil : locals[local_key(key)]
  end

  # Storing nil removes the key.
  #: (Symbol | String, untyped) -> untyped
  def []= key, value
    k = local_key(key)
    if value.nil?
      fiber_locals(false)&.delete(k)
    else
      fiber_locals(true)&.[]=(k, value)
    end
    value
  end

  # @frozen
  #: (Symbol | String, *untyped) ?{ (Symbol) -> untyped } -> untyped
  def fetch key, *default
    ::Kernel.raise ArgumentError, "wrong number of arguments (given #{default.size + 1}, expected 1..2)" if default.size > 1
    k = local_key(key)
    locals = fiber_locals(false)
    return locals[k] if !locals.nil? && locals.key?(k)
    return yield(k) if block_given?
    return default[0] unless default.empty?
    ::Kernel.raise KeyError, "key not found: #{k.inspect}"
  end

  # @frozen
  #: (Symbol | String) -> bool
  def key? key
    locals = fiber_locals(false)
    !locals.nil? && locals.key?(local_key(key))
  end

  # @frozen
  #: () -> Array
  def keys
    locals = fiber_locals(false)
    locals.nil? ? [] : locals.keys
  end

  # These belong to the thread, shared by all its fibers.
  # @frozen
  #: (Symbol | String) -> untyped
  def thread_variable_get key
    vars = @thread_variables
    vars.nil? ? nil : vars[local_key(key)]
  end

  # Storing nil removes the key.
  # @frozen
  #: (Symbol | String, untyped) -> untyped
  def thread_variable_set key, value
    k = local_key(key)
    if value.nil?
      @thread_variables&.delete(k)
    else
      (@thread_variables ||= {})[k] = value
    end
    value
  end

  # @frozen
  #: (Symbol | String) -> bool
  def thread_variable? key
    vars = @thread_variables
    !vars.nil? && vars.key?(local_key(key))
  end

  # @frozen
  #: () -> Array
  def thread_variables
    vars = @thread_variables
    vars.nil? ? [] : vars.keys
  end

  # Give another runnable thread a chance to run.
  # @frozen
  #: () -> nil
  def self.pass
    Primitive.rb_thread_pass
  end

  private

  # @frozen
  #: (ThreadGroup) -> void
  def adopt_group g
    @group = g
  end

  # The locals Hash of the fiber running on this thread, made when `create`.
  # @frozen
  #: (bool) -> Hash?
  def fiber_locals create
    f = Primitive.rb_thread_fiber(self)
    f.nil? ? nil : Primitive.send(f, :locals, create)
  end

  # @frozen
  #: (untyped) -> Symbol
  def local_key key
    return key if key.is_a?(Symbol)
    return key.to_sym if key.is_a?(String)
    ::Kernel.raise TypeError, "#{key.inspect} is not a symbol nor a string"
  end

  # nil waits for good, and so does an infinite or out-of-range limit.
  # @frozen
  #: (Numeric?) -> Integer?
  def join_limit_ns limit
    case limit
    when nil
      nil
    when Integer
      (limit <= 0) ? 0 : limit * 1_000_000_000
    when Numeric
      f = limit.to_f
      return nil if f.infinite? == 1
      (f <= 0) ? 0 : (f * 1_000_000_000).to_i
    else
      ::Kernel.raise TypeError, "can't convert #{limit.class} into Float"
    end
  end

  # @frozen
  #: (Thread::Mutex) -> void
  def mutex_locked m
    (@mutexes ||= []) << m
  end

  # @frozen
  #: (Thread::Mutex) -> void
  def mutex_unlocked m
    @mutexes.delete(m)
  end

  # @frozen
  #: () -> void
  def release_mutexes
    held = @mutexes
    return if held.nil?
    @mutexes = nil
    held.each { |m| Primitive.send(m, :release) }
  end
end

class Thread
  class Backtrace
    class Location
      # @frozen
      #: (String, Integer, String) -> void
      def initialize path, lineno, label
        @path = path
        @lineno = lineno
        @label = label
      end

      # @frozen
      #: () -> String
      def path
        @path
      end

      # @frozen
      #: () -> String?
      def absolute_path
        @path.start_with?("<", "-") ? nil : File.expand_path(@path)
      end

      # @frozen
      #: () -> Integer
      def lineno
        @lineno
      end

      # @frozen
      #: () -> String
      def label
        @label
      end

      # @frozen
      #: () -> String
      def base_label
        @label.sub(/\Ablock (?:\(\d+ levels\) )?in /, "")
      end

      # @frozen
      #: () -> String
      def to_s
        "#{@path}:#{@lineno}:in '#{@label}'"
      end

      # @frozen
      #: () -> String
      def inspect
        to_s.inspect
      end
    end

    class << self
      private

      # @frozen
      #: (Integer | Range[Integer], Integer?) -> Array[Location]?
      def locations start, length
        last = nil
        if start.is_a?(Range)
          raise ArgumentError, "wrong number of arguments (given 2, expected 1)" unless length.nil?
          last = start.end.nil? ? nil : Primitive.coerce_to(start.end, :long)
          exclude_end = start.exclude_end?
          start = start.begin.nil? ? 0 : Primitive.coerce_to(start.begin, :long)
        else
          start = Primitive.coerce_to(start, :long)
        end
        raise ArgumentError, "negative level (#{start})" if start < 0
        unless length.nil?
          length = Primitive.coerce_to(length, :long)
          raise ArgumentError, "negative size (#{length})" if length < 0
        end

        flat = Primitive.rb_caller_locations(start + 2)
        return nil if flat.nil?
        count = flat.size / 3
        unless last.nil?
          last += start + count if last < 0
          length = last - start
          length += 1 unless exclude_end
          length = 0 if length < 0
        end
        count = length if !length.nil? && length < count

        out = []
        i = 0
        until i >= count
          out << Location.new(flat[i * 3], flat[i * 3 + 1], flat[i * 3 + 2])
          i += 1
        end
        out
      end
    end
  end

  # Owned by a fiber. `@thread` is the owner's thread, which releases it when it
  # ends, even if the fiber that locked it ended first.
  class Mutex
    # @frozen
    #: () -> void
    def initialize
      @owner = nil
      @thread = nil
      @key = Primitive.rb_thread_wait_key
    end

    # @frozen
    #: () -> Thread::Mutex
    def lock
      me = Primitive.rb_fiber_current
      th = Thread.current
      owner = @owner
      unless owner.equal?(nil)
        raise ThreadError, "deadlock; recursive locking" if owner.equal?(me)
        # Another fiber of this thread can't run while this one waits.
        if @thread.equal?(th)
          raise ThreadError, "deadlock; lock already owned by another fiber belonging to the same thread"
        end
        # Nothing switches threads between the check and the claim.
        Primitive.rb_thread_park(@key, nil) until @owner.equal?(nil)
      end
      @owner = me
      @thread = th
      Primitive.send(th, :mutex_locked, self)
      self
    end

    # @frozen
    #: () -> bool
    def try_lock
      return false unless @owner.nil?
      @owner = Primitive.rb_fiber_current
      @thread = Thread.current
      Primitive.send(@thread, :mutex_locked, self)
      true
    end

    # @frozen
    #: () -> Thread::Mutex
    def unlock
      raise ThreadError, "Attempt to unlock a mutex which is not locked" if @owner.equal?(nil)
      unless @owner.equal?(Primitive.rb_fiber_current)
        raise ThreadError, "Attempt to unlock a mutex which is locked by another thread/fiber"
      end
      Primitive.send(@thread, :mutex_unlocked, self)
      release
      self
    end

    # @frozen
    #: () -> bool
    def locked?
      !@owner.nil?
    end

    # @frozen
    #: () -> bool
    def owned?
      @owner.equal?(Primitive.rb_fiber_current)
    end

    # @frozen
    #: [T] () { () -> T } -> T
    def synchronize
      lock
      begin
        yield
      ensure
        unlock
      end
    end

    private

    # @frozen
    #: () -> void
    def release
      @owner = nil
      @thread = nil
      Primitive.rb_thread_wake(@key, 1)
    end
  end
end

Mutex = Thread::Mutex

class ThreadGroup
  # @frozen
  #: () -> Array
  def list
    Thread.list.select { |t| t.group.equal?(self) }
  end

  # Moves `thread` here from whatever group it was in.
  # @frozen
  #: (Thread) -> ThreadGroup
  def add thread
    Primitive.send(thread, :adopt_group, self)
    self
  end

  Default = new
end

module Kernel
  # Parks this thread in the scheduler, so other threads run meanwhile. Returns the
  # whole seconds slept.
  # @frozen
  #: (?Numeric?) -> Integer
  def sleep duration = nil
    unless duration.nil?
      raise TypeError, "can't convert #{duration.class} into time interval" unless duration.is_a?(Numeric)
      raise ArgumentError, "time interval must not be negative" if duration < 0
    end
    start = Process.clock_gettime(Process::CLOCK_REALTIME, :second)
    Primitive.rb_thread_sleep(duration.nil? ? nil : (duration * 1_000_000_000).to_i)
    Process.clock_gettime(Process::CLOCK_REALTIME, :second) - start
  end
end
