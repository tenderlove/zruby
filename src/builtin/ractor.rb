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
      unless timeout.nil?
        raise TypeError, "can't convert #{timeout.class} into time interval" unless timeout.is_a?(Numeric)
        raise ArgumentError, "time interval must not be negative" if timeout < 0
      end
      ns = timeout.nil? || timeout.to_f.infinite? ? nil : (timeout * 1_000_000_000).to_i
      node = Primitive.rb_ractor_port_receive(self, ns)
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

    # @frozen
    #: () -> Exception
    def cause = @cause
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
    native = Primitive.rb_getiv(block, :__symbol__) || Primitive.rb_getiv(block, :__method__)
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
    raise NotImplementedError, "Ractor.make_shareable(copy: true) is not supported yet" if copy
    while (step = Primitive.rb_ractor_make_shareable(obj))
      kind, o = step
      raise Ractor::Error, "can not make shareable object for #{o.inspect}" if kind == :unshareable
      o.freeze
      raise Ractor::Error, "#freeze does not freeze object correctly" unless o.frozen?
    end
    obj
  end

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
    Primitive.send(e, :instance_variable_set, :@cause, v)
    ::Kernel.raise e
  end
end
