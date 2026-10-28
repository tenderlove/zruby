class ThreadError < StandardError
end

class Thread
  # The block becomes the thread body, running on its own green-thread stack when the
  # current thread next yields (`join`/`pass`). Defined as `self.new` rather than
  # `initialize` because the native `Class#new` does not forward the block. See
  # docs/green-threads-io.md.
  def self.new(&block)
    t = allocate
    Primitive.rb_thread_spawn(t, block)
    t
  end

  # Block until the thread finishes, then return the thread itself. Re-raises if the
  # thread died of an exception. Returns nil instead once `limit` seconds pass.
  #: (?Numeric?) -> Thread?
  def join limit = nil
    raise ThreadError, "Target thread must not be current thread" if equal?(Thread.current)
    raise ThreadError, "Target thread must not be main thread" if equal?(Thread.main)
    Primitive.rb_thread_join(self, join_limit_ns(limit))
    alive? ? nil : self
  end

  # Block until the thread finishes and return the value of its block.
  #: () -> untyped
  def value
    join
    Primitive.rb_thread_join(self, nil)
  end

  #: () -> bool
  def alive?
    Primitive.rb_thread_alive(self)
  end

  def backtrace
    Primitive.rb_thread_backtrace(self)
  end

  # Give another runnable thread a chance to run.
  def self.pass
    Primitive.rb_thread_pass
  end

  private

  # nil waits for good, and so does an infinite or out-of-range limit.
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
      raise TypeError, "can't convert #{limit.class} into Float"
    end
  end

  #: (Thread::Mutex) -> void
  def mutex_locked m
    (@mutexes ||= []) << m
  end

  #: (Thread::Mutex) -> void
  def mutex_unlocked m
    @mutexes.delete(m)
  end

  #: () -> void
  def release_mutexes
    held = @mutexes
    return if held.nil?
    @mutexes = nil
    held.each { |m| Primitive.send(m, :release) }
  end
end

class Thread
  class Mutex
    #: () -> void
    def initialize
      @owner = nil
      @key = Primitive.rb_thread_wait_key
    end

    #: () -> Thread::Mutex
    def lock
      me = Thread.current
      raise ThreadError, "deadlock; recursive locking" if @owner.equal?(me)
      # Nothing switches threads between the check and the claim.
      Primitive.rb_thread_park(@key) until @owner.nil?
      @owner = me
      Primitive.send(me, :mutex_locked, self)
      self
    end

    #: () -> bool
    def try_lock
      return false unless @owner.nil?
      @owner = Thread.current
      Primitive.send(@owner, :mutex_locked, self)
      true
    end

    #: () -> Thread::Mutex
    def unlock
      raise ThreadError, "Attempt to unlock a mutex which is not locked" if @owner.nil?
      unless @owner.equal?(Thread.current)
        raise ThreadError, "Attempt to unlock a mutex which is locked by another thread/fiber"
      end
      Primitive.send(@owner, :mutex_unlocked, self)
      release
      self
    end

    #: () -> bool
    def locked?
      !@owner.nil?
    end

    #: () -> bool
    def owned?
      @owner.equal?(Thread.current)
    end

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

    #: () -> void
    def release
      @owner = nil
      Primitive.rb_thread_wake(@key)
    end
  end
end

Mutex = Thread::Mutex

module Kernel
  # Parks this thread in the scheduler, so other threads run meanwhile. Returns the
  # whole seconds slept.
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
