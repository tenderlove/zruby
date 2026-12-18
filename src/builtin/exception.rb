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

  # The first line of `message` gets the class name; under `highlight:` each line
  # is bold and the class name underlined.
  #: (?highlight: bool?, **untyped) -> String
  def detailed_message highlight: nil, **_opts
    unless nil.equal?(highlight) || true.equal?(highlight) || false.equal?(highlight)
      ::Kernel.raise ArgumentError, "expected true or false as highlight: #{highlight.inspect}"
    end
    msg = Primitive.send(self, :message)
    msg = Primitive.rb_respond_to(msg, :to_str) ? Primitive.coerce_to(msg, :str) : nil unless Primitive.rb_builtin_is_string(msg)
    msg = "" if msg.nil?
    klass = self.class
    if klass.equal?(RuntimeError) && msg.empty?
      return highlight ? "\e[1;4munhandled exception\e[m" : "unhandled exception"
    end
    name = klass.to_s
    return highlight ? "\e[1;4m#{name}\e[m" : name.dup if msg.empty?

    nl = msg.index("\n")
    str = +""
    str << "\e[1m" if highlight
    str << (nl ? msg[0, nl] : msg)
    unless name.start_with?("#")
      str << (highlight ? " (\e[1;4m#{name}\e[m\e[1m)\e[m" : " (#{name})")
    end
    rest = nl ? msg[(nl + 1)..] : ""
    return str if rest.empty?
    str << "\n"
    if highlight
      rest.scan(/\n+|[^\n]+/) { |part| str << (part.start_with?("\n") ? part : "\e[1m#{part}\e[m") }
    else
      str << rest
    end
    str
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

  # @frozen
  #: () -> Array[Thread::Backtrace::Location]?
  def backtrace_locations
    raw = Primitive.rb_exc_backtrace_locations(self)
    return raw if raw.nil? || raw.empty? || raw[0].is_a?(Thread::Backtrace::Location)
    out = []
    i = 0
    while i < raw.size
      out << Thread::Backtrace::Location.new(raw[i], raw[i + 1], raw[i + 2], raw[i + 3])
      i += 4
    end
    Primitive.rb_exc_set_backtrace(self, false, out)
    out
  end

  # @frozen
  #: (untyped) -> (Array[String] | Array[Thread::Backtrace::Location] | nil)
  def set_backtrace bt
    bad = "backtrace must be an Array of String or an Array of Thread::Backtrace::Location"
    if bt.nil?
      Primitive.rb_exc_set_backtrace(self, nil, false)
      return nil
    end
    if Primitive.rb_builtin_is_string(bt)
      ary = [bt]
      Primitive.rb_exc_set_backtrace(self, ary, false)
      return ary
    end
    ::Kernel.raise TypeError, bad unless bt.is_a?(Array)
    if bt.empty?
      Primitive.rb_exc_set_backtrace(self, bt, false)
      return bt
    end
    if bt.all? { |el| el.is_a?(String) }
      Primitive.rb_exc_set_backtrace(self, bt, false)
      return bt
    end
    if bt.all? { |el| el.is_a?(Thread::Backtrace::Location) }
      strs = bt.map(&:to_s)
      Primitive.rb_exc_set_backtrace(self, strs, bt)
      return bt
    end
    ::Kernel.raise TypeError, bad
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

class NameError < StandardError
  # @frozen
  #: (?untyped, ?untyped, ?receiver: untyped) -> void
  def initialize message = nil, name = nil, receiver: no_receiver = true
    super(message)
    @name = name
    @receiver = receiver unless no_receiver
  end

  # @frozen
  #: () -> untyped
  def name
    @name
  end

  # @frozen
  #: () -> untyped
  def receiver
    raise ArgumentError, "no receiver is available" unless instance_variable_defined?(:@receiver)
    @receiver
  end
end

class NoMethodError < NameError
  # @frozen
  #: (?untyped, ?untyped, ?untyped, ?untyped, ?receiver: untyped) -> void
  def initialize message = nil, name = nil, args = nil, priv = false, receiver: no_receiver = true
    if no_receiver
      super(message, name)
    else
      super(message, name, receiver: receiver)
    end
    @args = args
    @private_call = priv ? true : false
  end

  # @frozen
  #: () -> untyped
  def args
    @args
  end

  # @frozen
  #: () -> bool
  def private_call?
    @private_call ? true : false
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

class NoMatchingPatternError < StandardError
end

class NoMatchingPatternKeyError < NoMatchingPatternError
  # @frozen
  #: (?untyped, ?matchee: untyped, ?key: untyped) -> void
  def initialize message = nil, matchee: no_matchee = true, key: no_key = true
    super(message)
    @matchee = matchee unless no_matchee
    @key = key unless no_key
  end

  # @frozen
  #: () -> untyped
  def matchee
    raise ArgumentError, "no matchee is available" unless instance_variable_defined?(:@matchee)
    @matchee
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
  #: (*untyped, **untyped) -> bot
  def raise *args, **kwargs
    if kwargs.empty?
      has_cause = false
      cause = nil
    elsif kwargs.key?(:cause)
      has_cause = true
      cause = kwargs.delete(:cause)
      args << kwargs unless kwargs.empty?
    else
      has_cause = false
      cause = nil
      args << kwargs
    end

    if args.empty?
      if has_cause
        Primitive.rb_raise_exc(ArgumentError.new("only cause is given with no arguments"), false, nil, false, false)
      end
      cur = $!
      if cur.nil?
        Primitive.rb_raise_exc(RuntimeError.new(""), false, nil, false, true)
      else
        Primitive.rb_raise_exc(cur, false, nil, true, true)
      end
    end

    if args.size == 1 && !has_cause && !Primitive.rb_exc_rescuable_p(args[0])
      Primitive.rb_raise_exc(args[0], false, nil, true, true)
    end

    if args.size > 3
      Primitive.rb_raise_exc(ArgumentError.new("wrong number of arguments (given #{args.size}, expected 0..3)"), false, nil, false, false)
    end

    first = args[0]
    if args.size == 1 && !first.nil?
      str = Primitive.rb_builtin_is_string(first) ? first : String.try_convert(first)
      if str
        Primitive.rb_raise_exc(RuntimeError.new(str), has_cause, cause, false, true)
      end
    end

    if Primitive.rb_respond_to(first, :exception)
      exc = args.size == 1 ? first.exception : first.exception(args[1])
      unless exc.is_a?(Exception)
        Primitive.rb_raise_exc(TypeError.new("exception object expected"), false, nil, false, false)
      end
    else
      Primitive.rb_raise_exc(TypeError.new("exception class/object expected"), false, nil, false, false)
    end

    exc.set_backtrace(args[2]) if args.size == 3
    Primitive.rb_raise_exc(exc, has_cause, cause, false, true)
  end
  alias fail raise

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

  module_function :raise, :fail, :exit, :exit!, :abort
  private :exit_status
end
