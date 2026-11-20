# frozen_string_literal: true

class Ractor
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
    args.each do |a|
      next if Ractor.shareable?(a)
      ::Kernel.raise NotImplementedError, "Ractor.new with unshareable arguments is not supported yet"
    end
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
