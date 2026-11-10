class Time
  include Comparable

  # @frozen
  #: (*untyped) -> void
  def initialize *args
    raise NotImplementedError, "Time.new with calendar fields" unless args.empty?
    @ns = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
  end

  # @frozen
  #: () -> Time
  def self.now
    new
  end

  # @frozen
  #: (Time | Integer | Float) -> Time
  def self.at seconds
    t = allocate
    ns = seconds.is_a?(Time) ? Primitive.send(seconds, :epoch_ns) : Primitive.send(t, :numeric_ns, seconds)
    Primitive.send(t, :epoch_ns=, ns)
    t
  end

  # @frozen
  #: () -> Integer
  def to_i
    @ns / 1_000_000_000
  end

  # @frozen
  #: () -> Float
  def to_f
    @ns / 1_000_000_000.0
  end

  # @frozen
  #: () -> Integer
  def nsec
    @ns % 1_000_000_000
  end

  # @frozen
  #: () -> Integer
  def usec
    nsec / 1000
  end

  #: (Time) -> Float
  #: (Integer | Float) -> Time
  def - other
    return (@ns - other.epoch_ns) / 1_000_000_000.0 if other.is_a?(Time)
    t = Time.allocate
    Primitive.send(t, :epoch_ns=, @ns - numeric_ns(other))
    t
  end

  #: (Integer | Float) -> Time
  def + other
    raise TypeError, "time + time?" if other.is_a?(Time)
    t = Time.allocate
    Primitive.send(t, :epoch_ns=, @ns + numeric_ns(other))
    t
  end

  #: (untyped) -> Integer?
  def <=> other
    return nil unless other.is_a?(Time)
    @ns <=> other.epoch_ns
  end

  # @frozen
  #: (untyped) -> bool
  def eql? other
    other.is_a?(Time) && @ns == other.epoch_ns
  end

  # @frozen
  #: () -> Integer
  def hash
    @ns.hash
  end

  protected

  # @frozen
  #: () -> Integer
  def epoch_ns
    @ns
  end

  private

  # @frozen
  #: (Integer) -> Integer
  def epoch_ns= ns
    @ns = ns
  end

  # @frozen
  #: (Integer | Float) -> Integer
  def numeric_ns seconds
    return seconds * 1_000_000_000 if seconds.is_a?(Integer)
    return (seconds * 1_000_000_000).floor if seconds.is_a?(Float)
    raise TypeError, "can't convert #{seconds.class} into an exact number"
  end
end
