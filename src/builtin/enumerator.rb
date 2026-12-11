class Enumerator
  include Enumerable

  class Yielder
    # @frozen
    #: () { (*untyped) -> untyped } -> void
    def initialize &block
      @block = block
    end

    # @frozen
    #: (*untyped) -> untyped
    def yield *args
      @block.call(*args)
    end

    #: (untyped) -> self
    def << value
      @block.call(value)
      self
    end

    # @frozen
    #: () -> Proc
    def to_proc
      y = self
      proc { |*args| y.yield(*args) }
    end
  end

  class Generator
    include Enumerable

    # @frozen
    #: () { (Yielder, *untyped) -> untyped } -> void
    def initialize &block
      ::Kernel.raise ArgumentError, "no block given" if block.nil?
      @block = block
    end

    # @frozen
    #: (*untyped) { (*untyped) -> untyped } -> untyped
    def each *args, &block
      @block.call(Yielder.new(&block), *args)
    end
  end

  # @frozen
  #: (?untyped) { (Yielder) -> untyped } -> void
  def initialize size = nil, &block
    ::Kernel.raise ArgumentError, "no block given" if block.nil?
    setup Generator.new(&block), :each, [], {}, size
  end

  # @frozen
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

  # @frozen
  #: () -> (Integer | Float)?
  def size
    s = @size
    s.respond_to?(:call) ? s.call(*@args) : s
  end

  # @frozen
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

  # @frozen
  #: () ?{ (untyped, Integer) -> untyped } -> untyped
  def each_with_index &block
    return to_enum(:each_with_index) { size } if block.nil?
    with_index(0, &block)
  end

  # @frozen
  #: (untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def with_object memo
    return to_enum(:with_object, memo) { size } unless block_given?
    each { |item, argc| Primitive.pack_args; yield(item, memo) }
    memo
  end

  # @frozen
  #: (untyped) ?{ (untyped, untyped) -> untyped } -> untyped
  def each_with_object memo, &block
    return to_enum(:each_with_object, memo) { size } if block.nil?
    with_object(memo, &block)
  end

  # @frozen
  #: () -> untyped
  def next
    vals = next_values
    vals.size <= 1 ? vals[0] : vals
  end

  # Runs `each` on a fiber of its own, one element per call.
  # @frozen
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

  # @frozen
  #: () -> untyped
  def peek
    vals = peek_values
    vals.size <= 1 ? vals[0] : vals
  end

  # @frozen
  #: () -> Array
  def peek_values
    (@lookahead ||= next_values).dup
  end

  # @frozen
  #: () -> self
  def rewind
    @receiver.rewind if @receiver.respond_to?(:rewind)
    @fiber = nil
    @lookahead = nil
    @stop = nil
    self
  end

  # @frozen
  #: () -> String
  def inspect
    s = "#<Enumerator: " + @receiver.inspect + ":" + @meth.to_s
    s += "(" + @args.map(&:inspect).join(", ") + ")" unless @args.empty?
    s + ">"
  end

  # @frozen
  #: () -> String
  def to_s
    inspect
  end

  class ArithmeticSequence < Enumerator
    # @frozen
    #: (untyped, untyped, untyped, boolish) -> void
    def initialize beg, fin, step, exclude_end = false
      @begin = beg
      @end = fin
      @step = step
      @exclude_end = exclude_end ? true : false
    end

    # @frozen
    #: () -> untyped
    def begin
      @begin
    end

    # @frozen
    #: () -> untyped
    def end
      @end
    end

    # @frozen
    #: () -> untyped
    def step
      @step
    end

    # @frozen
    #: () -> bool
    def exclude_end?
      @exclude_end
    end

    # @frozen
    #: () ?{ (untyped) -> untyped } -> untyped
    def each &block
      return self if block.nil?
      b = @begin
      e = @end
      s = @step.nil? ? 1 : @step
      ::Kernel.raise ArgumentError, "step can't be 0" if s == 0
      ::Kernel.raise TypeError, "can't iterate from NilClass" if b.nil?
      if b.is_a?(Float) || e.is_a?(Float) || s.is_a?(Float)
        float_each(b.to_f, e.nil? ? (s < 0 ? -Float::INFINITY : Float::INFINITY) : e.to_f, s.to_f, &block)
        return self
      end
      i = b
      if s > 0
        while e.nil? || (@exclude_end ? i < e : i <= e)
          yield i
          i += s
        end
      else
        while e.nil? || (@exclude_end ? i > e : i >= e)
          yield i
          i += s
        end
      end
      self
    end

    # @frozen
    #: () -> String
    def inspect
      op = @exclude_end ? "..." : ".."
      "((#{@begin.inspect}#{op}#{@end.inspect}).step(#{@step.inspect}))"
    end

    # CRuby's arith_seq_size.
    # @frozen
    #: () -> (Integer | Float)
    def size
      b = @begin
      e = @end
      s = @step.nil? ? 1 : @step
      return Float::INFINITY if e.nil?
      if b.is_a?(Float) || e.is_a?(Float) || s.is_a?(Float)
        return float_step_size(b.to_f, e.to_f, s.to_f, @exclude_end)
      end
      if s > 0
        return 0 if b > e
        n = (e - b).div(s)
      else
        return 0 if b < e
        n = (b - e).div(-s)
      end
      n -= 1 if @exclude_end && b + n * s == e
      n + 1
    end

    private

    # CRuby's ruby_float_step_size: how many of b, b + s, b + 2s, ... reach e,
    # allowing for the rounding error in (e - b) / s.
    # @frozen
    #: (Float, Float, Float, bool) -> (Integer | Float)
    def float_step_size b, e, s, excl
      return Float::INFINITY if s == 0
      return (s > 0 ? b <= e : b >= e) ? 1 : 0 if s.infinite?
      n = (e - b) / s
      return Float::INFINITY if n == Float::INFINITY
      err = (b.abs + e.abs + (e - b).abs) / s.abs * Float::EPSILON
      err = 0.5 if err > 0.5
      if excl
        return 0 if n <= 0
        n = n < 1 ? 0 : (n - err).floor
        d = (n + 1) * s + b
        if b < e
          n += 1 if d < e
        elsif b > e
          n += 1 if d > e
        end
      else
        return 0 if n < 0
        n = (n + err).floor
      end
      n + 1
    end

    # CRuby's ruby_float_step: each element computed as b + i * s, so rounding
    # error never accumulates, and clamped to e.
    # @frozen
    #: (Float, Float, Float) { (Float) -> untyped } -> void
    def float_each b, e, s
      n = float_step_size(b, e, s, @exclude_end)
      if s.infinite?
        yield b if n > 0
        return
      end
      i = 0
      while i < n
        d = i * s + b
        d = e if s >= 0 ? e < d : d < e
        yield d
        i += 1
      end
    end
  end

  private

  # @frozen
  #: (untyped, Symbol, Array[untyped]?, Hash[Symbol, untyped]?, (Proc | Integer | Float)?) -> self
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

  # @frozen
  #: (untyped) -> untyped
  def result= value
    @result = value
  end
end

module Kernel
  # @frozen
  #: (?Symbol, *untyped, **untyped) ?{ (*untyped) -> (Integer | Float)? } -> Enumerator
  def to_enum meth = :each, *args, **kwargs, &size
    e = Primitive.rb_class_alloc(Enumerator)
    Primitive.send(e, :setup, self, meth, args, kwargs, size)
  end
  alias enum_for to_enum
end
