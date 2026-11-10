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
    return seconds.dup if seconds.is_a?(Time)
    t = allocate
    Primitive.send(t, :epoch_ns=, Primitive.send(t, :numeric_ns, seconds))
    t
  end

  # Until there is an Object#dup to call `initialize_copy`.
  # @frozen
  #: () -> Time
  def dup
    t = self.class.allocate
    Primitive.send(t, :initialize_copy, self)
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

  # Switches this Time to UTC in place.
  # @frozen
  #: () -> Time
  def utc
    @utc = true
    self
  end
  alias gmtime utc

  # A UTC copy, leaving this Time's zone alone.
  # @frozen
  #: () -> Time
  def getutc
    dup.utc
  end
  alias getgm getutc

  # @frozen
  #: () -> bool
  def utc?
    @utc == true
  end

  # @frozen
  #: () -> Integer
  def utc_offset
    utc? ? 0 : fields[6]
  end
  alias gmt_offset utc_offset

  # @frozen
  #: () -> String
  def to_s
    f = fields
    format("%04d-%02d-%02d %02d:%02d:%02d", f[0], f[1], f[2], f[3], f[4], f[5]) + zone_suffix(f[6])
  end

  # `to_s` with the sub-second part, trailing zeros dropped.
  # @frozen
  #: () -> String
  def inspect
    f = fields
    s = format("%04d-%02d-%02d %02d:%02d:%02d", f[0], f[1], f[2], f[3], f[4], f[5])
    ns = nsec
    s << "." << format("%09d", ns).sub(/0+\z/, "") if ns != 0
    s << zone_suffix(f[6])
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
  #: (Time) -> void
  def initialize_copy orig
    @ns = orig.epoch_ns
    @utc = orig.utc?
  end

  # @frozen
  #: (Integer) -> Integer
  def epoch_ns= ns
    @ns = ns
  end

  # The calendar fields of this Time's second: see `rb_time_fields`.
  # @frozen
  #: () -> Array[Integer]
  def fields
    Primitive.rb_time_fields(to_i, utc?)
  end

  # " UTC", or the offset as " +HHMM", with seconds appended when the zone has them.
  # @frozen
  #: (Integer) -> String
  def zone_suffix off
    return " UTC" if utc?
    sign = off < 0 ? "-" : "+"
    off = off.abs
    s = format(" %s%02d%02d", sign, off / 3600, off % 3600 / 60)
    s << format("%02d", off % 60) if off % 60 != 0
    s
  end

  # @frozen
  #: (Integer | Float) -> Integer
  def numeric_ns seconds
    return seconds * 1_000_000_000 if seconds.is_a?(Integer)
    return (seconds * 1_000_000_000).floor if seconds.is_a?(Float)
    raise TypeError, "can't convert #{seconds.class} into an exact number"
  end
end
