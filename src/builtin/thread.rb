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
  # thread died of an exception.
  def join
    Primitive.rb_thread_join(self)
    self
  end

  # Block until the thread finishes and return the value of its block.
  def value
    Primitive.rb_thread_join(self)
  end

  def backtrace
    Primitive.rb_thread_backtrace(self)
  end

  # Give another runnable thread a chance to run.
  def self.pass
    Primitive.rb_thread_pass
  end
end
