class Time
  include Comparable

  #: (*untyped) -> void
  def initialize *args
    raise NotImplementedError, "Time.new with calendar fields" unless args.empty?
    @ns = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
  end

  #: () -> Time
  def self.now
    new
  end

  #: (Time | Integer | Float) -> Time
  def self.at seconds
    t = allocate
    ns = seconds.is_a?(Time) ? Primitive.send(seconds, :epoch_ns) : Primitive.send(t, :numeric_ns, seconds)
    Primitive.send(t, :epoch_ns=, ns)
    t
  end

  #: () -> Integer
  def to_i
    @ns / 1_000_000_000
  end

  #: () -> Float
  def to_f
    @ns / 1_000_000_000.0
  end

  #: () -> Integer
  def nsec
    @ns % 1_000_000_000
  end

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

  #: (untyped) -> bool
  def eql? other
    other.is_a?(Time) && @ns == other.epoch_ns
  end

  #: () -> Integer
  def hash
    @ns.hash
  end

  protected

  def epoch_ns
    @ns
  end

  private

  def epoch_ns= ns
    @ns = ns
  end

  def numeric_ns seconds
    return seconds * 1_000_000_000 if seconds.is_a?(Integer)
    return (seconds * 1_000_000_000).floor if seconds.is_a?(Float)
    raise TypeError, "can't convert #{seconds.class} into an exact number"
  end
end
