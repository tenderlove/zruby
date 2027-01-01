class Exception
  # @rbs!
  #   def initialize: (?untyped) -> void
  #   def message: () -> untyped
  #   def to_s: () -> untyped
  #   def backtrace: () -> Array?
  #   def cause: () -> untyped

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

    # `exc`'s backtrace as an Array of String, empty if it has none.
    # @frozen
    #: (Exception) -> Array
    def backtrace_strings exc
      bt = exc.backtrace
      return [] if bt.nil?
      return [bt] if Primitive.rb_builtin_is_string(bt)
      unless bt.is_a?(Array) && bt.all? { |el| el.is_a?(String) || el.is_a?(Thread::Backtrace::Location) }
        ::Kernel.raise TypeError, "backtrace must be an Array of String or an Array of Thread::Backtrace::Location"
      end
      bt.map(&:to_s)
    end

    # `exc`'s `detailed_message`, or its class name without a usable one.
    # @frozen
    #: (Exception, Hash) -> String
    def message_for exc, opts
      if Primitive.rb_respond_to(exc, :detailed_message)
        msg = Primitive.send(exc, :detailed_message, **opts)
        msg = Primitive.rb_respond_to(msg, :to_str) ? Primitive.coerce_to(msg, :str) : "" unless Primitive.rb_builtin_is_string(msg)
        return msg unless msg.empty?
      end
      opts[:highlight] ? "\e[1;4m#{exc.class}\e[m" : exc.class.to_s
    end

    # What an uncaught `exc` prints after its position.
    # @frozen
    #: (Exception) -> String
    def uncaught_message exc
      message_for(exc, {highlight: false})
    end
  end

  # Whether `full_message` highlights by default.
  # @frozen
  #: () -> bool
  def self.to_tty?
    $stderr.equal?(STDERR) && STDERR.tty?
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
  def detailed_message highlight: (default = true; nil), **opts
    if ::RubyVM::FeatureLoader.load_did_you_mean(self)
      opts[:highlight] = highlight unless default
      return Primitive.send(self, :detailed_message, **opts)
    end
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

  # Whether the class and the stored message and backtrace are the same, whatever
  # a subclass overrides. Another kind of object is converted with `exception`.
  # @frozen
  #: (untyped) -> bool
  def == other
    return true if equal?(other)
    klass = Primitive.rb_obj_class(self)
    if klass.equal?(Primitive.rb_obj_class(other))
      message = Primitive.rb_exc_stored_message(other)
      backtrace = Primitive.rb_exc_stored_backtrace(other)
    else
      begin
        return false unless Primitive.rb_respond_to(other, :exception)
        other = other.exception
      rescue ::Exception
        return false
      end
      return false unless klass.equal?(Primitive.rb_obj_class(other))
      message = other.message
      backtrace = other.backtrace
    end
    Primitive.rb_exc_stored_message(self) == message && Primitive.rb_exc_stored_backtrace(self) == backtrace
  end

  # The message and backtrace of this exception and its causes, laid out as an
  # uncaught exception is. `order: :bottom` puts the message last.
  #: (?highlight: bool?, ?order: untyped, **untyped) -> String
  def full_message highlight: nil, order: (no_order = true; nil), **opts
    unless nil.equal?(highlight) || true.equal?(highlight) || false.equal?(highlight)
      ::Kernel.raise ArgumentError, "expected true or false as highlight: #{highlight.inspect}"
    end
    highlight = Exception.to_tty? if nil.equal?(highlight)
    opts[:highlight] = highlight
    opts[:order] = order unless no_order

    case order
    when nil, :top, "top" then bottom = false
    when :bottom, "bottom" then bottom = true
    else ::Kernel.raise ArgumentError, "expected :top or :bottom as order: #{order.inspect}"
    end

    cause_of = Exception.instance_method(:cause)
    chain = [self]
    while (cause = cause_of.bind_call(chain.last)) && chain.none? { |exc| exc.equal?(cause) }
      chain << cause
    end

    str = +""
    if bottom
      str << (highlight ? "\e[1mTraceback\e[m (most recent call last):\n" : "Traceback (most recent call last):\n")
      chain.reverse!
    end
    chain.each do |exc|
      message = Primitive.send(Exception, :message_for, exc, opts)
      position, *callers = Primitive.send(Exception, :backtrace_strings, exc)
      if position.nil?
        loc = caller_locations(1, 1)[0]
        position = "#{loc.path}:#{loc.lineno}:in 'full_message'"
      end
      if bottom
        width = callers.size.to_s.size
        callers.each_with_index.reverse_each { |line, i| str << "\t#{(i + 1).to_s.rjust(width)}: from #{line}\n" }
      end
      str << position << ": " << message << "\n"
      callers.each { |line| str << "\tfrom #{line}\n" } unless bottom
    end
    str
  end

  # @frozen
  #: () -> String
  def inspect
    name = self.class.to_s
    str = "#{self}"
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
    Primitive.rb_check_frozen(self)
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
  # Given a number with an `Errno` class, builds that class instead. A lone Integer
  # is the number, not the message.
  # @frozen
  #: (*untyped) -> SystemCallError
  def self.new *args
    return super unless equal?(SystemCallError)
    unless args.size.between?(1, 3)
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)"
    end
    mesg, errno, func = args
    mesg, errno = nil, mesg if args.size == 1 && Integer === mesg
    unless errno.nil?
      errno = Primitive.coerce_to(errno, :long)
      klass = Primitive.rb_errno_class(errno)
      return klass.new(mesg, func) if klass
    end
    super(mesg, errno, func)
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

class FrozenError < RuntimeError
  # @frozen
  #: (?untyped, ?receiver: untyped) -> void
  def initialize message = nil, receiver: no_receiver = true
    super(message)
    @receiver = receiver unless no_receiver
  end

  # @frozen
  #: () -> untyped
  def receiver
    raise ArgumentError, "no receiver is available" unless instance_variable_defined?(:@receiver)
    @receiver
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
  #: (?untyped, ?untyped, ?untyped, ?bool, ?receiver: untyped) -> void
  def initialize message = nil, name = nil, args = nil, priv = false, receiver: no_receiver = true
    if no_receiver
      super(message, name)
    else
      super(message, name, receiver: receiver)
    end
    @args = args
    @private_call = !!priv
  end

  # @frozen
  #: () -> untyped
  def args
    @args
  end

  # @frozen
  #: () -> bool
  def private_call?
    !!@private_call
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

class NoMemoryError < Exception
end

class SecurityError < Exception
end

class AbstractMethodError < ScriptError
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
    super(args[2] || "uncaught throw %p")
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
    sprintf(Primitive.rb_exc_stored_message(self), @tag)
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

    # A frozen exception that has been raised before is raised as a copy, so this
    # raise's cause and backtrace don't land on the shared one. The copy is made
    # as Kernel#dup makes one, whatever the class's own frozen? or dup say.
    if Primitive.rb_obj_frozen_p(exc) && !Primitive.rb_exc_stored_backtrace(exc).nil?
      copy = Primitive.rb_class_alloc Primitive.rb_obj_class(exc)
      Primitive.rb_obj_init_copy copy, exc
      Primitive.send copy, :initialize_dup, exc
      exc = copy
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
  #: (?string) -> bot
  def abort msg = no_msg = true
    if no_msg
      $stderr.write($!.full_message) unless $!.nil?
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

class LoadError
  # @rbs!
  #   def path: () -> String?
end
