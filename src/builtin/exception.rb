class Exception
  class << self
    private

    # What `Thread#raise` and `Fiber#raise` deliver for `args`: `Kernel#raise`'s
    # rules, except that no arguments is a fresh RuntimeError.
    # @frozen
    #: (Array) -> Exception
    def from_raise_args args
      exc = if args.empty?
        RuntimeError.new("")
      elsif args.size == 1 && args[0].is_a?(String)
        RuntimeError.new(args[0])
      elsif args.size <= 3 && Primitive.rb_respond_to(args[0], :exception)
        args.size == 1 ? args[0].exception : args[0].exception(args[1])
      elsif args.size > 3
        ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..3)"
      else
        ::Kernel.raise TypeError, "exception class/object expected"
      end
      ::Kernel.raise TypeError, "exception object expected" unless exc.is_a?(Exception)
      exc.set_backtrace(args[2]) if args.size == 3
      exc
    end
  end

  # @frozen
  #: (*untyped) -> Exception
  def self.exception *args
    new(*args)
  end

  # With no argument, or itself, this exception; with a message, a copy carrying it.
  # @frozen
  #: (*untyped) -> Exception
  def exception *args
    return self if args.empty?
    ::Kernel.raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    return self if args[0].equal?(self)
    copy = dup
    Exception.instance_method(:initialize).bind_call(copy, args[0])
    copy
  end

  # @frozen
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
  # @frozen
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

  # @frozen
  #: () -> Integer
  def status
    @status
  end

  # @frozen
  #: () -> bool
  def success?
    @status == 0
  end
end

class SignalException
  # @frozen
  #: (*untyped) -> void
  def initialize *args
    raise ArgumentError, "wrong number of arguments (given 0, expected 1)" if args.empty?
    sig = args[0]
    sig = sig.to_int if !sig.is_a?(Integer) && Primitive.rb_respond_to(sig, :to_int)
    if sig.is_a?(Integer)
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..2)" if args.size > 2
      @signo = Primitive.rb_signal_number(sig)
      msg = args.size > 1 ? args[1] : "SIG#{Signal.signame(sig) || sig}"
    else
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1)" if args.size > 1
      sig = sig.to_s if sig.is_a?(Symbol)
      sig = String.try_convert(sig) || sig
      @signo = Primitive.rb_signal_number(sig)
      msg = sig.start_with?("SIG") ? sig : "SIG#{sig}"
    end
    super(msg)
  end

  # @frozen
  #: () -> Integer
  def signo
    @signo
  end

  # @frozen
  #: () -> String
  def signm
    message
  end
end

class Interrupt
  # @frozen
  #: (*untyped) -> void
  def initialize *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)" if args.size > 1
    super(Signal.list["INT"], args[0])
  end
end

class SystemCallError
  # Given a number with an `Errno` class, builds that class instead.
  # @frozen
  #: (*untyped) -> SystemCallError
  def self.new *args
    if equal?(SystemCallError) && !args[1].nil?
      klass = Primitive.rb_errno_class(Primitive.coerce_to(args[1], :int))
      return klass.new(args[0], *args[2..]) if klass
    end
    super
  end

  # @frozen
  #: (untyped) -> bool
  def self.=== exc
    return exc.is_a?(SystemCallError) if equal?(SystemCallError)
    return false unless exc.respond_to?(:errno)
    exc.errno == self::Errno
  end

  # @frozen
  #: (?String?, *untyped) -> void
  def initialize mesg = nil, *rest
    if self.class.equal?(SystemCallError)
      errno, func = rest
      errno = Primitive.coerce_to(errno, :int) unless errno.nil?
    else
      func, = rest
      errno = self.class::Errno
    end
    err = errno.nil? ? "unknown error" : Primitive.rb_strerror(errno)
    unless mesg.nil?
      mesg = Primitive.coerce_to(mesg, :str)
      err = func.nil? ? "#{err} - #{mesg}" : "#{err} @ #{func} - #{mesg}"
    end
    super(err)
    @errno = errno
  end

  # @frozen
  #: () -> Integer?
  def errno
    @errno
  end
end

class KeyError < IndexError
  # @frozen
  #: (?untyped, ?receiver: untyped, ?key: untyped) -> void
  def initialize message = nil, receiver: no_receiver = true, key: no_key = true
    super(message)
    @receiver = receiver unless no_receiver
    @key = key unless no_key
  end

  # @frozen
  #: () -> untyped
  def receiver
    raise ArgumentError, "no receiver is available" unless instance_variable_defined?(:@receiver)
    @receiver
  end

  # @frozen
  #: () -> untyped
  def key
    raise ArgumentError, "no key is available" unless instance_variable_defined?(:@key)
    @key
  end
end

class StopIteration < IndexError
  # @frozen
  #: () -> untyped
  def result
    @result
  end
end

class UncaughtThrowError < ArgumentError
  # @frozen
  #: (*untyped) -> void
  def initialize *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 2+)" if args.size < 2
    @tag = args[0]
    @value = args[1]
    msg = args[2] || "uncaught throw %p"
    super(sprintf(msg, @tag))
  end

  # @frozen
  #: () -> untyped
  def tag
    @tag
  end

  # @frozen
  #: () -> untyped
  def value
    @value
  end

  # @frozen
  #: () -> String
  def to_s
    message
  end
end

module Kernel
  # @frozen
  #: (?untyped) -> bot
  def exit status = true
    raise SystemExit.new(exit_status(status), "exit")
  end

  # Leaves at once: no `ensure`, no `at_exit`.
  # @frozen
  #: (?untyped) -> bot
  def exit! status = false
    Primitive.rb_exit_bang(exit_status(status))
  end

  # @frozen
  #: (?String) -> bot
  def abort msg = nil
    if msg.nil?
      raise SystemExit.new(1, "exit")
    end
    msg = Primitive.coerce_to(msg, :str)
    $stderr.puts msg
    raise SystemExit.new(1, msg)
  end

  # @frozen
  #: (bool | Integer) -> Integer
  def exit_status status
    return 0 if status == true
    return 1 if status == false
    Primitive.coerce_to(status, :long)
  end

  module_function :exit, :exit!, :abort
  private :exit_status
end
