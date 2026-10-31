class Enumerator
  include Enumerable

  class Yielder
    #: () { (*untyped) -> untyped } -> void
    def initialize &block
      @block = block
    end

    #: (*untyped) -> untyped
    def yield *args
      @block.call(*args)
    end

    #: (untyped) -> self
    def << value
      @block.call(value)
      self
    end

    #: () -> Proc
    def to_proc
      y = self
      proc { |*args| y.yield(*args) }
    end
  end

  class Generator
    include Enumerable

    #: () { (Yielder, *untyped) -> untyped } -> void
    def initialize &block
      ::Kernel.raise ArgumentError, "no block given" if block.nil?
      @block = block
    end

    #: (*untyped) { (*untyped) -> untyped } -> untyped
    def each *args, &block
      @block.call(Yielder.new(&block), *args)
    end
  end

  #: (?untyped) { (Yielder) -> untyped } -> void
  def initialize size = nil, &block
    ::Kernel.raise ArgumentError, "no block given" if block.nil?
    setup Generator.new(&block), :each, [], {}, size
  end

  #: (*untyped) ?{ (*untyped) -> untyped } -> untyped
  def each *args, &block
    return self if args.empty? && block.nil?
    unless args.empty?
      e = Primitive.rb_class_alloc(Enumerator)
      Primitive.send(e, :setup, @receiver, @meth, @args + args, @kwargs, @size)
      return block.nil? ? e : e.each(&block)
    end
    @receiver.__send__(@meth, *@args, **@kwargs, &block)
  end

  #: () -> Integer?
  def size
    s = @size
    s.respond_to?(:call) ? s.call(*@args) : s
  end

  #: (?Integer) ?{ (untyped, Integer) -> untyped } -> untyped
  def with_index offset = 0
    return to_enum(:with_index, offset) { size } unless block_given?
    i = offset.nil? ? 0 : Primitive.coerce_to(offset, :int)
    each do |item, argc|
      Primitive.pack_args
      r = yield(item, i)
      i += 1
      r
    end
  end

  #: () ?{ (untyped, Integer) -> untyped } -> untyped
  def each_with_index &block
    return to_enum(:each_with_index) { size } if block.nil?
    with_index(0, &block)
  end

  #: (untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def with_object memo
    return to_enum(:with_object, memo) { size } unless block_given?
    each { |item, argc| Primitive.pack_args; yield(item, memo) }
    memo
  end

  #: (untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def each_with_object memo, &block
    return to_enum(:each_with_object, memo) { size } if block.nil?
    with_object(memo, &block)
  end

  #: () -> untyped
  def next
    vals = next_values
    vals.size <= 1 ? vals[0] : vals
  end

  # Runs `each` on a fiber of its own, one element per call.
  #: () -> Array
  def next_values
    if (vals = @lookahead)
      @lookahead = nil
      return vals
    end
    ::Kernel.raise @stop unless @stop.nil?
    @fiber ||= Fiber.new do
      each do |item, argc|
        Primitive.pack_args
        Fiber.yield(argc.equal?(1) ? [item] : argc.equal?(0) ? [] : item)
      end
    end
    vals = @fiber.resume
    return vals if @fiber.alive?
    @fiber = nil
    @stop = StopIteration.new("iteration reached an end")
    Primitive.send(@stop, :result=, vals)
    ::Kernel.raise @stop
  end

  #: () -> untyped
  def peek
    vals = peek_values
    vals.size <= 1 ? vals[0] : vals
  end

  #: () -> Array
  def peek_values
    (@lookahead ||= next_values).dup
  end

  #: () -> self
  def rewind
    @receiver.rewind if @receiver.respond_to?(:rewind)
    @fiber = nil
    @lookahead = nil
    @stop = nil
    self
  end

  #: () -> String
  def inspect
    s = "#<Enumerator: " + @receiver.inspect + ":" + @meth.to_s
    s += "(" + @args.map(&:inspect).join(", ") + ")" unless @args.empty?
    s + ">"
  end

  #: () -> String
  def to_s
    inspect
  end

  private

  def setup receiver, meth, args, kwargs, size
    @receiver = receiver
    @meth = meth
    @args = args
    @kwargs = kwargs
    @size = size
    self
  end
end

class StopIteration
  private

  def result= value
    @result = value
  end
end

module Kernel
  #: (?Symbol, *untyped, **untyped) ?{ (*untyped) -> Integer? } -> Enumerator
  def to_enum meth = :each, *args, **kwargs, &size
    e = Primitive.rb_class_alloc(Enumerator)
    Primitive.send(e, :setup, self, meth, args, kwargs, size)
  end

  #: (?Symbol, *untyped, **untyped) ?{ (*untyped) -> Integer? } -> Enumerator
  def enum_for meth = :each, *args, **kwargs, &size
    e = Primitive.rb_class_alloc(Enumerator)
    Primitive.send(e, :setup, self, meth, args, kwargs, size)
  end
end
