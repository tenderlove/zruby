class ThreadError < StandardError
end

class ClosedQueueError < StopIteration
end

class Thread
  # @rbs!
  #   def self.current: () -> Thread
  #   def self.main: () -> Thread

  @@abort_on_exception = false
  @@report_on_exception = true

  # @frozen
  #: () -> bool
  def self.abort_on_exception
    @@abort_on_exception
  end

  # @frozen
  #: (untyped) -> untyped
  def self.abort_on_exception= val
    @@abort_on_exception = val ? true : false
    val
  end

  # @frozen
  #: () -> bool
  def self.report_on_exception
    @@report_on_exception
  end

  # @frozen
  #: (untyped) -> untyped
  def self.report_on_exception= val
    @@report_on_exception = val ? true : false
    val
  end

  # Defined as `self.new` rather than `initialize` because the native `Class#new` does
  # not forward the block. See docs/green-threads-io.md.
  # @frozen
  #: (*untyped, **untyped) { (*untyped) -> untyped } -> Thread
  def self.new *args, **kwargs, &block
    raise ThreadError, "must be called with a block" if block.nil?
    t = allocate
    Primitive.send(t, :adopt_report_on_exception, false) unless @@report_on_exception
    raise ThreadError, "can't alloc thread" unless Primitive.rb_thread_spawn(t, block, args, kwargs)
    t
  end

  # @frozen
  #: (*untyped, **untyped) { (*untyped) -> untyped } -> Thread
  def self.start *args, **kwargs, &block
    raise ArgumentError, "tried to create Proc object without a block" if block.nil?
    t = allocate
    Primitive.send(t, :adopt_report_on_exception, false) unless @@report_on_exception
    raise ThreadError, "can't alloc thread" unless Primitive.rb_thread_spawn(t, block, args, kwargs)
    t
  end

  class << self
    alias fork start

    # @overload
    #: () { () -> untyped } -> Thread
    def new &block
      raise ThreadError, "must be called with a block" if block.nil?
      t = allocate
      Primitive.send(t, :adopt_report_on_exception, false) unless Thread.report_on_exception
      raise ThreadError, "can't alloc thread" unless Primitive.rb_thread_spawn(t, block, nil, nil)
      t
    end

    # @overload
    #: () { () -> untyped } -> Thread
    def start &block
      raise ArgumentError, "tried to create Proc object without a block" if block.nil?
      t = allocate
      Primitive.send(t, :adopt_report_on_exception, false) unless Thread.report_on_exception
      raise ThreadError, "can't alloc thread" unless Primitive.rb_thread_spawn(t, block, nil, nil)
      t
    end
  end

  # Yields the caller's backtrace one location at a time, as caller_locations
  # would return it.
  # @frozen
  #: (?(Integer | Range[Integer]), ?Integer?) { (Thread::Backtrace::Location) -> void } -> nil
  def self.each_caller_location start = 1, length = nil
    raise LocalJumpError, "no block given" unless block_given?
    Primitive.send(Thread::Backtrace, :locations, start, length)&.each { |loc| yield loc }
    nil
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
    scheduler = Fiber.current_scheduler
    if limit.nil? && scheduler.nil?
      Primitive.rb_thread_join(self, nil)
      return self
    end
    ns = join_limit_ns(limit)
    return nil unless scheduler.nil? || join_in(scheduler, ns)
    Primitive.rb_thread_join(self, ns)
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
    @group || Primitive.rb_ractor_thread_group(nil) || Primitive.rb_ractor_thread_group(ThreadGroup.new)
  end

  # @frozen
  #: () -> bool
  def abort_on_exception
    @abort_on_exception ? true : false
  end

  # @frozen
  #: (untyped) -> untyped
  def abort_on_exception= val
    @abort_on_exception = val ? true : false
    val
  end

  # @frozen
  #: () -> bool
  def report_on_exception
    @report_on_exception.nil? ? true : @report_on_exception
  end

  # @frozen
  #: (untyped) -> untyped
  def report_on_exception= val
    @report_on_exception = val ? true : false
    val
  end

  # @frozen
  #: () -> String?
  def name
    @name
  end

  # @frozen
  #: (String?) -> String?
  def name= n
    unless n.nil?
      ::Kernel.raise TypeError, "no implicit conversion of #{n.class} into String" unless n.is_a?(String)
      n = n.dup.freeze
    end
    @name = n
  end

  # @frozen
  #: () -> String
  def inspect
    s = Primitive.rb_thread_status(self)
    state = s.equal?(:run) ? "run" : s.equal?(:sleep) ? "sleep" : "dead"
    "#<Thread:0x" + sprintf("%016x", Primitive.address_of(self)) + (@name ? " #{@name}" : "") + " #{state}>"
  end
  alias to_s inspect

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

  # While the block runs, an exception another thread sends this one through
  # `Thread#raise` whose class matches a key is taken per its value: `:immediate` as
  # usual, `:on_blocking` at the next sleep, join or IO wait, `:never` once the block
  # is left. The innermost mask naming the class wins. New threads inherit the masks.
  # @frozen
  #: [T] (Hash[Module, Symbol]) { () -> T } -> T
  def self.handle_interrupt hash
    ::Kernel.raise ArgumentError, "block is needed." unless block_given?
    ::Kernel.raise TypeError, "no implicit conversion of #{hash.class} into Hash" unless hash.is_a?(Hash)
    flat = []
    hash.each do |klass, action|
      unless action.equal?(:immediate) || action.equal?(:on_blocking) || action.equal?(:never)
        ::Kernel.raise ArgumentError, "unknown mask signature"
      end
      # A key that is no class or module can match nothing, and is let through.
      flat << klass << action if klass.is_a?(Module)
    end
    Primitive.rb_thread_mask_push(flat)
    begin
      yield
    ensure
      Primitive.rb_thread_mask_pop
    end
  end

  # @frozen
  #: (?Module?) -> bool
  def self.pending_interrupt? err = nil
    Thread.current.pending_interrupt?(err)
  end

  # Is an exception (of `err`, when given) or a kill waiting for this thread to take it?
  # @frozen
  #: (?Module?) -> bool
  def pending_interrupt? err = nil
    unless err.nil? || err.is_a?(Module)
      ::Kernel.raise TypeError, "class or module required for rescue clause"
    end
    Primitive.rb_thread_pending_interrupt(self, err)
  end

  private

  # @frozen
  #: (ThreadGroup) -> void
  def adopt_group g
    @group = g
  end

  # @frozen
  #: (bool) -> void
  def adopt_report_on_exception val
    @report_on_exception = val
  end

  # @frozen
  #: (Exception) -> void
  def handle_unhandled_exception exc
    if exc.is_a?(SystemExit)
      Primitive.rb_thread_raise(Thread.main, exc)
      return
    end
    if report_on_exception
      bt = exc.backtrace
      msg = exc.message.to_s
      first_line, rest = msg.split("\n", 2)
      out = +"#{inspect} terminated with exception (report_on_exception is true):\n"
      out << "#{bt[0]}: " if bt && !bt.empty?
      out << "#{first_line} (#{exc.class})\n"
      out << "#{rest}\n" if rest
      if bt && bt.size > 1
        i = 1
        while i < bt.size
          out << "\tfrom #{bt[i]}\n"
          i += 1
        end
      end
      begin
        $stderr.write(out)
      rescue StandardError
        nil
      end
    end
    if abort_on_exception || @@abort_on_exception || $DEBUG
      Primitive.rb_thread_raise(Thread.main, exc)
    end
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

  # Whether the thread is done, or about to be, before `ns` nanoseconds pass.
  # @frozen
  #: (untyped, Integer?) -> bool
  def join_in scheduler, ns
    waiting = Primitive.rb_thread_joining(self, nil)
    return true if waiting == false || !alive?
    timeout = ns.nil? ? nil : ns / 1_000_000_000.0
    if waiting.nil?
      waiting = {}.compare_by_identity
      Primitive.rb_thread_joining(self, waiting)
    end
    Primitive.send(Fiber, :block_on, scheduler, self, waiting, timeout) { Primitive.rb_thread_joining(self, nil) == false }
  end

  # The last thing a thread does: its joining fibers can go on.
  # @frozen
  #: () -> void
  def __finish
    waiting = Primitive.rb_thread_joining(self, false)
    Primitive.send(Fiber, :unblock, self, waiting, nil) unless waiting.nil?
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
      #: (String, Integer, String, String) -> void
      def initialize path, lineno, label, base_label
        @path = path
        @lineno = lineno
        @label = label
        @base_label = base_label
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
        @base_label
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

        flat = Primitive.rb_caller_locations(start + 2, false)
        return nil if flat.nil?
        count = flat.size / 4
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
          out << Location.new(flat[i * 4], flat[i * 4 + 1], flat[i * 4 + 2], flat[i * 4 + 3])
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
        scheduler = Fiber.current_scheduler
        if !scheduler.nil?
          wait_in(scheduler)
        elsif @thread.equal?(th)
          # Another fiber of this thread can't run while this one waits.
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
      raise ThreadError, "must be called with a block" unless block_given?
      lock
      begin
        yield
      ensure
        unlock
      end
    end

    # @frozen
    #: (?Numeric?) -> Integer?
    def sleep timeout = nil
      unless timeout.nil?
        raise TypeError, "can't convert #{timeout.class} into time interval" unless timeout.is_a?(Numeric)
        raise ArgumentError, "time interval must not be negative" if timeout < 0
      end
      unlock
      start = Process.clock_gettime(Process::CLOCK_REALTIME, :second)
      ns = timeout.nil? ? nil : (timeout * 1_000_000_000).to_i
      woken = false
      begin
        scheduler = Fiber.current_scheduler
        if scheduler.nil?
          woken = Primitive.rb_thread_sleep(ns, true)
        else
          scheduler.kernel_sleep(timeout)
          woken = true
        end
      ensure
        lock_uninterruptible
      end
      Primitive.rb_thread_park(nil, nil)
      woken ? Process.clock_gettime(Process::CLOCK_REALTIME, :second) - start : nil
    end

    private

    # @frozen
    #: () -> void
    def lock_uninterruptible
      me = Primitive.rb_fiber_current
      th = Thread.current
      begin
        unless @owner.equal?(nil)
          scheduler = Fiber.current_scheduler
          wait_in(scheduler) unless scheduler.nil?
        end
        Primitive.rb_thread_park(@key, false) until @owner.equal?(nil)
        @owner = me
        @thread = th
        Primitive.send(th, :mutex_locked, self)
      ensure
        # A fatal can still end the wait; the flag must not outlive it.
        Primitive.rb_thread_park(nil, false)
      end
    end

    # @frozen
    #: (untyped) -> void
    def wait_in scheduler
      waiting = (@fibers ||= {}.compare_by_identity)
      Primitive.send(Fiber, :block_on, scheduler, self, waiting, nil) { @owner.equal?(nil) }
    end

    # Wakes a thread and a fiber if both wait. The one that comes second waits again.
    # @frozen
    #: () -> void
    def release
      @owner = nil
      @thread = nil
      Primitive.rb_thread_wake(@key, 1)
      Primitive.send(Fiber, :unblock, self, @fibers, 1) unless @fibers.nil?
    end
  end

  class ConditionVariable
    # @frozen
    #: () -> void
    def initialize
      @waiters = []
    end

    undef_method :initialize_copy if private_method_defined?(:initialize_copy)

    # @frozen
    #: (untyped, ?Numeric?) -> untyped
    def wait mutex, timeout = nil
      scheduler = Fiber.current_scheduler
      if scheduler.nil?
        waiter = Thread.current
      else
        waiter = {}.compare_by_identity
        waiter[Fiber.current] = scheduler
      end
      (@waiters ||= []) << waiter
      begin
        mutex.sleep(timeout)
      ensure
        @waiters.delete_if { |other| other.equal?(waiter) }
      end
    end

    # @frozen
    #: () -> Thread::ConditionVariable
    def signal
      if (w = @waiters)
        while (t = w.shift)
          break if wake(t)
        end
      end
      self
    end

    # @frozen
    #: () -> Thread::ConditionVariable
    def broadcast
      if (w = @waiters)
        while (t = w.shift)
          wake(t)
        end
      end
      self
    end

    #: () -> bot
    def marshal_dump
      raise TypeError, "can't dump #{self.class}"
    end

    private

    # Whether there was something to wake. `waiter` is a Thread, or a fiber's entry as
    # `Fiber.unblock` takes it.
    # @frozen
    #: (untyped) -> bool
    def wake waiter
      return Primitive.rb_thread_wakeup(waiter) if Thread === waiter
      return false unless waiter.keys[0].alive?
      Primitive.send(Fiber, :unblock, self, waiter, nil)
      true
    end
  end

  class Queue
    # @frozen
    #: (?untyped) -> void
    def initialize enumerable = nil
      @items = if enumerable.nil?
        []
      elsif Primitive.rb_builtin_is_array(enumerable)
        enumerable.dup
      else
        unless Primitive.rb_respond_to(enumerable, :to_a)
          raise TypeError, "can't convert #{enumerable.class} into Array"
        end
        ary = enumerable.to_a
        unless Primitive.rb_builtin_is_array(ary)
          raise TypeError, "can't convert #{enumerable.class} into Array (#{enumerable.class}#to_a gives #{ary.class})"
        end
        ary.dup
      end
      @closed = false
      @wait_key = Primitive.rb_thread_wait_key
    end

    undef_method :initialize_copy if private_method_defined?(:initialize_copy)

    # @frozen
    #: (untyped) -> Thread::Queue
    def push object
      check_initialized
      raise ClosedQueueError, "queue closed" if @closed
      @items << object
      wake_popping(1)
      self
    end
    alias enq push
    alias << push

    # @frozen
    #: (?boolish, ?timeout: Numeric?) -> untyped
    def pop non_block = false, timeout: nil
      raise ArgumentError, "can't set a timeout if non_block is enabled" if non_block && !timeout.nil?
      check_initialized
      if @items.empty?
        raise ThreadError, "queue empty" if non_block
        return nil if timeout == 0
      end
      deadline = timeout_deadline_ns(timeout)
      if @items.empty? && !@closed && !(scheduler = Fiber.current_scheduler).nil?
        waiting = (@popping ||= {}.compare_by_identity)
        ready = Primitive.send(Fiber, :block_on, scheduler, self, waiting, deadline && timeout.to_f) { !@items.empty? || @closed }
        return nil unless ready
      end
      while @items.empty?
        return nil if @closed
        break unless Primitive.rb_thread_park(@wait_key, deadline)
      end
      @items.shift
    end
    alias deq pop
    alias shift pop

    # @frozen
    #: () -> Thread::Queue
    def close
      check_initialized
      unless @closed
        @closed = true
        wake_popping(nil)
      end
      self
    end

    # @frozen
    #: () -> bool
    def closed?
      check_initialized
      @closed
    end

    # @frozen
    #: () -> Integer
    def length
      check_initialized
      @items.size
    end
    alias size length

    # @frozen
    #: () -> bool
    def empty?
      check_initialized
      @items.empty?
    end

    # @frozen
    #: () -> Thread::Queue
    def clear
      check_initialized
      @items.clear
      self
    end

    # @frozen
    #: () -> Integer
    def num_waiting
      check_initialized
      Primitive.rb_thread_wake(@wait_key, 0) + (@popping.nil? ? 0 : @popping.size)
    end

    #: () -> bot
    def marshal_dump
      raise TypeError, "can't dump #{self.class}"
    end

    # @frozen
    #: () -> bot
    def freeze
      raise TypeError, "cannot freeze #{self}"
    end

    private

    # Wakes threads as well as fibers. Those that find the queue empty wait again.
    # @frozen
    #: (Integer?) -> void
    def wake_popping count
      Primitive.rb_thread_wake(@wait_key, count)
      Primitive.send(Fiber, :unblock, self, @popping, count) unless @popping.nil?
    end

    # @frozen
    #: () -> void
    def check_initialized
      raise TypeError, "#{inspect} not initialized" if @items.nil?
    end

    # @frozen
    #: (untyped) -> Integer?
    def timeout_deadline_ns timeout
      case timeout
      when nil
        nil
      when Integer
        timeout <= 0 ? 0 : Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) + timeout * 1_000_000_000
      when Numeric
        f = timeout.to_f
        return nil if f.infinite? == 1
        f <= 0 || f.nan? ? 0 : Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) + (f * 1_000_000_000).to_i
      else
        desc = timeout == true || timeout == false ? timeout.inspect : timeout.class
        raise TypeError, "no implicit conversion of #{desc} into Float"
      end
    end
  end

  class SizedQueue < Queue
    # @frozen
    #: (Integer) -> void
    def initialize max
      n = Primitive.coerce_to(max, :long)
      raise ArgumentError, "queue size must be positive" if n <= 0
      super()
      @max = n
      @push_key = Primitive.rb_thread_wait_key
    end

    # @frozen
    #: () -> Integer
    def max
      check_initialized
      @max
    end

    # @frozen
    #: (Integer) -> Integer
    def max= max
      check_initialized
      n = Primitive.coerce_to(max, :long)
      raise ArgumentError, "queue size must be positive" if n <= 0
      diff = n - @max
      @max = n
      wake_pushing(diff) if diff > 0
      max
    end

    # @frozen
    #: (untyped, ?boolish, ?timeout: Numeric?) -> Thread::SizedQueue?
    def push object, non_block = false, timeout: nil
      raise ArgumentError, "can't set a timeout if non_block is enabled" if non_block && !timeout.nil?
      check_initialized
      if @items.size >= @max
        raise ThreadError, "queue full" if non_block
        return nil if timeout == 0
      end
      deadline = timeout_deadline_ns(timeout)
      if @items.size >= @max && !@closed && !(scheduler = Fiber.current_scheduler).nil?
        waiting = (@pushing ||= {}.compare_by_identity)
        ready = Primitive.send(Fiber, :block_on, scheduler, self, waiting, deadline && timeout.to_f) { @items.size < @max || @closed }
        return nil unless ready
      end
      while @items.size >= @max
        raise ClosedQueueError, "queue closed" if @closed
        return nil unless Primitive.rb_thread_park(@push_key, deadline)
      end
      raise ClosedQueueError, "queue closed" if @closed
      @items << object
      wake_popping(1)
      self
    end
    alias enq push
    alias << push

    # @frozen
    #: (?boolish, ?timeout: Numeric?) -> untyped
    def pop non_block = false, timeout: nil
      val = super(non_block, timeout: timeout)
      wake_pushing(1) if @items.size < @max
      val
    end
    alias deq pop
    alias shift pop

    # @frozen
    #: () -> Thread::SizedQueue
    def close
      check_initialized
      unless @closed
        @closed = true
        wake_popping(nil)
        wake_pushing(nil)
      end
      self
    end

    # @frozen
    #: () -> Thread::SizedQueue
    def clear
      check_initialized
      @items.clear
      wake_pushing(nil)
      self
    end

    # @frozen
    #: () -> Integer
    def num_waiting
      check_initialized
      super + Primitive.rb_thread_wake(@push_key, 0) + (@pushing.nil? ? 0 : @pushing.size)
    end

    private

    # @frozen
    #: (Integer?) -> void
    def wake_pushing count
      Primitive.rb_thread_wake(@push_key, count)
      Primitive.send(Fiber, :unblock, self, @pushing, count) unless @pushing.nil?
    end
  end

  class Monitor
    class ConditionVariable
      # @frozen
      #: (Thread::Monitor) -> void
      def initialize monitor
        @monitor = monitor
        @cond = Thread::ConditionVariable.new
      end

      # @frozen
      #: (?Numeric?) -> bool
      def wait timeout = nil
        @monitor.mon_check_owner
        @monitor.wait_for_cond(@cond, timeout)
      end

      # @frozen
      #: () { () -> boolish } -> void
      def wait_while
        while yield
          wait
        end
      end

      # @frozen
      #: () { () -> boolish } -> void
      def wait_until
        until yield
          wait
        end
      end

      # @frozen
      #: () -> Thread::ConditionVariable
      def signal
        @monitor.mon_check_owner
        @cond.signal
      end

      # @frozen
      #: () -> Thread::ConditionVariable
      def broadcast
        @monitor.mon_check_owner
        @cond.broadcast
      end
    end

    # @frozen
    #: () -> void
    def initialize
      @mutex = Mutex.new
      @count = 0
    end

    # @frozen
    #: () -> bool
    def try_enter
      m = mutex
      unless m.owned?
        return false unless m.try_lock
        @count = 0
      end
      @count += 1
      true
    end
    alias try_mon_enter try_enter
    alias mon_try_enter try_enter

    # @frozen
    #: () -> nil
    def enter
      m = mutex
      unless m.owned?
        m.lock
        @count = 0
      end
      @count += 1
      nil
    end
    alias mon_enter enter

    # @frozen
    #: () -> nil
    def exit
      mon_check_owner
      @count -= 1
      @mutex.unlock if @count == 0
      nil
    end
    alias mon_exit exit

    # @frozen
    #: [T] () { () -> T } -> T
    def synchronize
      raise LocalJumpError, "no block given" unless block_given?
      enter
      begin
        yield
      ensure
        exit
      end
    end
    alias mon_synchronize synchronize

    # @frozen
    #: () -> ConditionVariable
    def new_cond
      ConditionVariable.new(self)
    end

    # @frozen
    #: () -> nil
    def mon_check_owner
      raise ThreadError, "current fiber not owner" unless mutex.owned?
      nil
    end

    # @frozen
    #: () -> bool
    def mon_locked?
      mutex.locked?
    end

    # @frozen
    #: () -> bool
    def mon_owned?
      mutex.owned?
    end

    # @frozen
    #: (Thread::ConditionVariable, Numeric?) -> bool
    def wait_for_cond cond, timeout
      cnt = @count
      @count = 0
      begin
        !cond.wait(mutex, timeout).nil?
      ensure
        @count = cnt
      end
    end

    private

    # @frozen
    #: () -> Thread::Mutex
    def mutex
      @mutex ||= begin
        @count = 0
        Mutex.new
      end
    end
  end
end

Mutex = Thread::Mutex
ConditionVariable = Thread::ConditionVariable
Queue = Thread::Queue
SizedQueue = Thread::SizedQueue
Monitor = Thread::Monitor

module MonitorMixin
  ConditionVariable = Monitor::ConditionVariable

  #: (untyped) -> void
  def self.extend_object obj
    super(obj)
    obj.__send__(:mon_initialize)
  end

  #: () -> bool
  def mon_try_enter
    @mon_data.try_enter
  end
  alias try_mon_enter mon_try_enter

  #: () -> nil
  def mon_enter
    @mon_data.enter
  end

  #: () -> nil
  def mon_exit
    mon_check_owner
    @mon_data.exit
  end

  #: () -> bool
  def mon_locked?
    @mon_data.mon_locked?
  end

  #: () -> bool
  def mon_owned?
    @mon_data.mon_owned?
  end

  #: [T] () { () -> T } -> T
  def mon_synchronize &b
    @mon_data.synchronize(&b)
  end
  alias synchronize mon_synchronize

  #: () -> ConditionVariable
  def new_cond
    unless defined?(@mon_data)
      mon_initialize
      @mon_initialized_by_new_cond = true
    end
    ConditionVariable.new(@mon_data)
  end

  private

  #: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> void
  def initialize *args, **kwargs, &block
    super(*args, **kwargs, &block)
    mon_initialize
  end

  #: () -> void
  def mon_initialize
    if defined?(@mon_data)
      if defined?(@mon_initialized_by_new_cond)
        return
      elsif @mon_data_owner_object_id == object_id
        raise ThreadError, "already initialized"
      end
    end
    @mon_data = ::Monitor.new
    @mon_data_owner_object_id = object_id
  end

  #: () -> nil
  def mon_check_owner
    @mon_data.mon_check_owner
  end
end

class ThreadGroup
  # @frozen
  #: () -> Array
  def list
    Thread.list.select { |t| t.group.equal?(self) }
  end

  # Moves `thread` here from whatever group it was in. An enclosed group lets no
  # thread in or out this way; threads a member spawns still join it.
  # @frozen
  #: (Thread) -> ThreadGroup
  def add thread
    ::Kernel.raise TypeError, "wrong argument type #{thread.class} (expected VM/thread)" unless thread.is_a?(Thread)
    ::Kernel.raise ThreadError, "can't move to the enclosed thread group" if @enclosed
    ::Kernel.raise ThreadError, "can't move from the enclosed thread group" if thread.group.enclosed?
    Primitive.send(thread, :adopt_group, self)
    self
  end

  # @frozen
  #: () -> ThreadGroup
  def enclose
    @enclosed = true
    self
  end

  # @frozen
  #: () -> bool
  def enclosed?
    @enclosed ? true : false
  end

  Default = Primitive.rb_ractor_thread_group(new)
end

module Kernel
  # Parks this thread in the scheduler, so other threads run meanwhile. Returns the
  # whole seconds slept.
  # @frozen
  #: (*untyped) -> Integer
  def sleep *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    start = Process.clock_gettime(Process::CLOCK_REALTIME, :second)
    sched = Fiber.current_scheduler
    if args.empty?
      if sched
        sched.kernel_sleep
      else
        Primitive.rb_thread_sleep(nil, false)
      end
      return Process.clock_gettime(Process::CLOCK_REALTIME, :second) - start
    end

    duration = args[0]
    if duration.nil?
      if sched
        sched.kernel_sleep(nil)
      else
        Primitive.rb_thread_sleep(nil, false)
      end
      return Process.clock_gettime(Process::CLOCK_REALTIME, :second) - start
    end

    ns = sleep_duration_ns(duration)
    if sched
      sched.kernel_sleep(duration)
    else
      Primitive.rb_thread_sleep(ns, false)
    end
    Process.clock_gettime(Process::CLOCK_REALTIME, :second) - start
  end

  # @frozen
  #: (untyped) -> Integer
  def sleep_duration_ns duration
    if duration.is_a?(Integer) || duration.is_a?(Float) || duration.is_a?(Rational)
      raise ArgumentError, "time interval must not be negative" if duration < 0
      return (duration * 1_000_000_000).to_i
    end
    if !duration.is_a?(String) && Primitive.rb_respond_to(duration, :divmod)
      sec, subsec = duration.divmod(1)
      raise ArgumentError, "time interval must not be negative" if sec < 0 || subsec < 0
      return (sec * 1_000_000_000).to_i + (subsec * 1_000_000_000).to_i
    end
    raise TypeError, "can't convert #{duration.class} into time interval"
  end

  module_function :sleep
  private :sleep_duration_ns
end
