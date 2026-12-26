# frozen_string_literal: true

class Ractor
  class ClosedError < StopIteration
  end

  class Port
    # @frozen
    #: () -> Ractor::Port
    def self.new
      Primitive.rb_ractor_port_new
    end

    # @frozen
    #: (?timeout: Numeric?) -> untyped
    def receive timeout: nil
      node = Primitive.rb_ractor_port_receive(self, Primitive.send(Ractor, :__timeout_ns, timeout))
      raise ClosedError, "The port was already closed" if node == false
      node && node[0]
    end

    # @frozen
    #: (untyped, ?move: bool) -> Ractor::Port
    def send obj, move: false
      raise NotImplementedError, "Ractor::Port#send(move: true) is not supported" if move
      unless Primitive.rb_ractor_port_send(self, Primitive.rb_ractor_copy(obj))
        raise ClosedError, "The port was already closed"
      end
      self
    end
    alias << send

    # @frozen
    #: () -> Ractor::Port
    def close
      Primitive.rb_ractor_port_close(self)
    end

    # @frozen
    #: () -> bool
    def closed?
      Primitive.rb_ractor_port_info(self)[2]
    end

    # @frozen
    #: () -> String
    def inspect
      owner, id, _ = Primitive.rb_ractor_port_info(self)
      "#<Ractor::Port to:##{Primitive.rb_ractor_info(owner)[0]} id:#{id}>"
    end
    alias to_s inspect
  end

  class RemoteError < Error
    # @frozen
    #: () -> Ractor
    def ractor = @ractor
  end

  # @frozen
  #: (*untyped, ?name: String?) { (*untyped) -> untyped } -> Ractor
  def self.new *args, name: nil, &block
    ::Kernel.raise ArgumentError, "must be called with a block" if block.nil?
    unless name.nil?
      unless Primitive.rb_respond_to(name, :to_str)
        ::Kernel.raise TypeError, "no implicit conversion of #{name.class} into String"
      end
      name = name.to_str.dup.freeze
    end
    args = args.map { |a| Primitive.rb_ractor_copy(a) }
    native = Primitive.rb_is_symbol_proc(block) || Primitive.rb_getiv(block, :__method__)
    Primitive.rb_ractor_new(block, args, name, !native)
  end

  # @frozen
  #: () -> Ractor
  def self.current
    Primitive.rb_ractor_current
  end

  # @frozen
  #: () -> Ractor
  def self.main
    Primitive.rb_ractor_main
  end

  # @frozen
  #: () -> bool
  def self.main?
    Primitive.rb_ractor_current.equal?(Primitive.rb_ractor_main)
  end

  # @frozen
  #: (Symbol | String) -> untyped
  def self.[] sym
    key = __local_key(sym)
    locals = Primitive.rb_ractor_locals(nil)
    locals.nil? ? nil : locals[0][key]
  end

  # @frozen
  #: (Symbol | String, untyped) -> untyped
  def self.[]= sym, val
    __locals[0][__local_key(sym)] = val
  end

  # Yields at most once per key, however many threads ask at the same time.
  # @frozen
  #: (Symbol | String) { (nil) -> untyped } -> untyped
  def self.store_if_absent sym
    key = __local_key(sym)
    h, lock = __locals
    return h[key] if h.key?(key)
    raise LocalJumpError, "no block given" unless block_given?
    lock.synchronize { h.key?(key) ? h[key] : (h[key] = yield(nil)) }
  end

  # @frozen
  #: (*Ractor | Ractor::Port, ?timeout: Numeric?) -> [Ractor | Ractor::Port, untyped]?
  def self.select *ports, timeout: nil
    raise ArgumentError, "specify at least one Ractor::Port or Ractor" if ports.empty?
    monitored = []
    others = []
    mp = nil
    begin
      ports.each do |arg|
        case arg
        when Ractor then monitored << arg
        when Ractor::Port then others << arg
        else raise ArgumentError, "should be Ractor::Port or Ractor"
        end
      end
      # One port for every watched Ractor: the exit message names the Ractor.
      unless monitored.empty?
        mp = Ractor::Port.new
        monitored.each { |r| r.monitor mp }
      end
      if others.empty?
        token = mp.receive(timeout: timeout)
        return nil if token.nil?
      else
        # Last, so a message a Ractor sent before it terminated comes first.
        others << mp if mp
        result = Primitive.rb_ractor_select(others, __timeout_ns(timeout))
        return nil if result.nil?
        raise ClosedError, "The port was already closed" if result == false
        return result unless result[0].equal?(mp)
        token = result[1]
      end
      r = token[0]
      [r, r.value]
    ensure
      if mp
        monitored.each { |r| r.unmonitor mp }
        mp.close
      end
    end
  end

  # Nanoseconds, nil for no timeout.
  # @frozen
  #: (Numeric?) -> Integer?
  def self.__timeout_ns timeout
    return nil if timeout.nil?
    raise TypeError, "can't convert #{timeout.class} into time interval" unless timeout.is_a?(Numeric)
    raise ArgumentError, "time interval must not be negative" if timeout < 0
    timeout.to_f.infinite? ? nil : (timeout * 1_000_000_000).to_i
  end
  private_class_method :__timeout_ns

  # @frozen
  #: () -> [Hash[Symbol, untyped], Thread::Mutex]
  def self.__locals
    Primitive.rb_ractor_locals(nil) || Primitive.rb_ractor_locals([{}, Thread::Mutex.new])
  end
  private_class_method :__locals

  # @frozen
  #: (untyped) -> Symbol
  def self.__local_key key
    return key if key.is_a?(Symbol)
    return key.to_sym if key.is_a?(String)
    raise TypeError, "#{key.inspect} is not a symbol nor a string"
  end
  private_class_method :__local_key

  # @frozen
  #: (?timeout: Numeric?) -> untyped
  def self.receive timeout: nil
    current.default_port.receive(timeout: timeout)
  end

  # @frozen
  #: (?timeout: Numeric?) -> untyped
  def self.recv timeout: nil
    current.default_port.receive(timeout: timeout)
  end

  # @frozen
  #: () -> Integer
  def self.count
    Primitive.rb_ractor_count
  end

  # @frozen
  #: (untyped) -> bool
  def self.shareable? obj
    Primitive.rb_ractor_shareable_p obj
  end

  # @frozen
  #: (untyped, ?copy: bool) -> untyped
  def self.make_shareable obj, copy: false
    # A copy is what a send hands the receiving Ractor; that copy is then made shareable.
    obj = Primitive.rb_ractor_copy(obj) if copy
    while (step = Primitive.rb_ractor_make_shareable(obj))
      kind, o = step
      raise Ractor::Error, "can not make shareable object for #{o.inspect}" if kind == :unshareable
      if kind == :proc
        __make_proc_shareable o
        next
      end
      o.freeze
      raise Ractor::Error, "#freeze does not freeze object correctly" unless o.frozen?
    end
    obj
  end

  # @frozen
  #: (?self: untyped) { (*untyped) -> untyped } -> Proc
  def self.shareable_proc self: nil, &block
    raise ArgumentError, "tried to create Proc object without a block" unless block
    __shareable_proc block, binding.local_variable_get(:self)
  end

  # No `&block` parameter: binding one would turn a literal block into a Proc
  # before the primitive could tell the two apart.
  # @frozen
  #: (?self: untyped) { (*untyped) -> untyped } -> Proc
  def self.shareable_lambda self: nil
    __shareable_proc Primitive.rb_block_lambda(false), binding.local_variable_get(:self)
  end

  # @frozen
  #: (Proc, untyped) -> Proc
  def self.__shareable_proc pr, receiver
    raise Ractor::IsolationError, "self should be shareable: #{receiver}" unless shareable?(receiver)
    pr = Primitive.rb_proc_rebind(pr, receiver)
    __make_proc_shareable pr
    pr
  end
  private_class_method :__shareable_proc

  # @frozen
  #: (Proc) -> void
  def self.__make_proc_shareable pr
    raise RuntimeError, "not supported yet" if Primitive.rb_getiv(pr, :__method__)
    kind, v, name = Primitive.rb_proc_make_shareable(pr)
    case kind
    when :self
      raise Ractor::IsolationError, "Proc's self is not shareable: #{pr}"
    when :unshareable
      raise Ractor::IsolationError, "cannot make a shareable Proc because it can refer unshareable object #{v.inspect} from variable '#{name}'"
    end
  end
  private_class_method :__make_proc_shareable

  # Runs a `require` or an autoload on the main Ractor and waits for it there.
  # @frozen
  #: (Symbol, untyped, ?Symbol?) -> untyped
  def self.__on_main kind, a, b = nil
    port = Port.new
    Primitive.rb_ractor_request(make_shareable([kind, a, b, port]))
    result, raised = port.receive
    port.close
    raise result if raised
    result
  end
  private_class_method :__on_main

  # Main's side of `__on_main`: each request gets its own thread.
  # @frozen
  #: () -> void
  def self.__serve_requests
    Primitive.rb_ractor_take_requests.each do |kind, a, b, port|
      Thread.new do
        begin
          result = case kind
          when :require then Primitive.send(nil, :require, a)
          when :require_relative then Primitive.send(nil, :require_relative, a)
          else Primitive.rb_autoload_load(a, b)
          end
          raised = false
        rescue Exception => e
          result = e
          raised = true
        end
        begin
          port << [result, raised]
        rescue Ractor::ClosedError
        end
      end
    end
  end
  private_class_method :__serve_requests

  # Wait for the block to finish and return its value, which only one caller gets.
  # @frozen
  #: () -> untyped
  def value
    Primitive.rb_ractor_wait(self)
    kind, v = Primitive.rb_ractor_take(self, false)
    __raise_outcome kind, v
    v
  end

  # Wait for the block to finish. Raises if it raised, taking the exception.
  # @frozen
  #: () -> Ractor
  def join
    Primitive.rb_ractor_wait(self)
    kind, v = Primitive.rb_ractor_take(self, true)
    __raise_outcome kind, v unless kind.nil?
    self
  end

  # @frozen
  #: (Symbol | String) -> untyped
  def [] sym
    raise RuntimeError, "Cannot get ractor local storage for non-current ractor" unless equal?(Ractor.current)
    Ractor[sym]
  end

  # @frozen
  #: (Symbol | String, untyped) -> untyped
  def []= sym, val
    raise RuntimeError, "Cannot set ractor local storage for non-current ractor" unless equal?(Ractor.current)
    Ractor[sym] = val
  end

  # @frozen
  #: () -> Ractor::Port
  def default_port
    Primitive.rb_ractor_default_port(self)
  end

  # @frozen
  #: (untyped, ?move: bool) -> Ractor
  def send obj, move: false
    default_port.send(obj, move: move)
    self
  end
  alias << send

  # @frozen
  #: () -> Ractor::Port
  def close
    default_port.close
  end

  # Send `[self, :exited]` or `[self, :aborted]` to `port` when this Ractor
  # terminates, or now if it has. Returns false in that case.
  # @frozen
  #: (Ractor::Port) -> bool
  def monitor port
    raise TypeError, "wrong argument type #{port.class} (expected Ractor::Port)" unless Ractor::Port === port
    how = Primitive.rb_ractor_monitor(self, port)
    return true if how.nil?
    Primitive.rb_ractor_port_send(port, [self, how])
    false
  end

  # @frozen
  #: (Ractor::Port) -> Ractor
  def unmonitor port
    raise TypeError, "wrong argument type #{port.class} (expected Ractor::Port)" unless Ractor::Port === port
    Primitive.rb_ractor_unmonitor(self, port)
  end

  # @frozen
  #: () -> String?
  def name
    Primitive.rb_ractor_info(self)[1]
  end

  # @frozen
  #: () -> String
  def inspect
    id, name, loc, terminated = Primitive.rb_ractor_info(self)
    s = "#<Ractor:##{id}"
    s += " #{name}" if name
    s += " #{loc}" if loc
    s + (terminated ? " terminated>" : " running>")
  end
  alias to_s inspect

  private

  # @frozen
  #: (?timeout: Numeric?) -> untyped
  def receive timeout: nil
    default_port.receive(timeout: timeout)
  end
  alias recv receive

  # @frozen
  #: (Symbol, untyped) -> nil
  def __raise_outcome kind, v
    ::Kernel.raise Ractor::Error, "The value was already taken" if kind.equal?(:taken)
    return unless kind.equal?(:error)
    e = RemoteError.new("thrown by remote Ractor.")
    Primitive.send(e, :instance_variable_set, :@ractor, self)
    ::Kernel.raise e, cause: v
  end
end
