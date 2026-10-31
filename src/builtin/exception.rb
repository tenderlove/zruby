class Exception
  class << self
    private

    # What `Thread#raise` and `Fiber#raise` deliver for `args`: `Kernel#raise`'s
    # rules, except that no arguments is a fresh RuntimeError.
    #: (Array) -> Exception
    def from_raise_args args
      exc = if args.empty?
        RuntimeError.new("")
      elsif args.size == 1 && args[0].is_a?(String)
        RuntimeError.new(args[0])
      elsif args.size == 1 && args[0].is_a?(Exception)
        args[0]
      elsif args.size <= 2 && args[0].is_a?(Class)
        args[0].new(*args[1, 1])
      else
        ::Kernel.raise TypeError, "exception class/object expected"
      end
      ::Kernel.raise TypeError, "exception object expected" unless exc.is_a?(Exception)
      exc
    end
  end

  #: () -> String
  def inspect
    name = self.class.to_s
    str = to_s
    return name if str.empty?
    return "#<#{name}:#{str.inspect}>" if str.include?("\n")
    "#<#{name}: #{str}>"
  end
end

class SystemExit
  #: (*untyped) -> void
  def initialize *args
    status = 0
    if args[0] == true
      args.shift
    elsif args[0] == false
      status = 1
      args.shift
    elsif Primitive.rb_builtin_is_fixnum(args[0])
      status = args.shift
    end
    # Counted after the status, as CRuby's `exit_initialize` does.
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    super(*args)
    @status = status
  end

  #: () -> Integer
  def status
    @status
  end

  #: () -> bool
  def success?
    @status == 0
  end
end

class KeyError < IndexError
end

class StopIteration < IndexError
  #: () -> untyped
  def result
    @result
  end
end

class UncaughtThrowError < ArgumentError
  #: (*untyped) -> void
  def initialize *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 2+)" if args.size < 2
    @tag = args[0]
    @value = args[1]
    msg = args[2] || "uncaught throw %p"
    super(sprintf(msg, @tag))
  end

  #: () -> untyped
  def tag
    @tag
  end

  #: () -> untyped
  def value
    @value
  end

  #: () -> String
  def to_s
    message
  end
end

module Kernel
  #: (?untyped) -> bot
  def exit status = true
    raise SystemExit.new(exit_status(status), "exit")
  end

  # Leaves at once: no `ensure`, no `at_exit`.
  #: (?untyped) -> bot
  def exit! status = false
    Primitive.rb_exit_bang(exit_status(status))
  end

  #: (?String) -> bot
  def abort msg = nil
    if msg.nil?
      raise SystemExit.new(1, "exit")
    end
    msg = Primitive.coerce_to(msg, :str)
    $stderr.puts msg
    raise SystemExit.new(1, msg)
  end

  def exit_status status
    return 0 if status == true
    return 1 if status == false
    Primitive.coerce_to(status, :long)
  end

  private :exit, :exit!, :abort, :exit_status
end
