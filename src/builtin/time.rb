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

  # @frozen
  #: (*untyped) -> Time
  def self.utc *args
    ns = calc_utc_ns *args
    t = allocate
    Primitive.send(t, :epoch_ns=, ns)
    t.utc
    t
  end

  class << self
    alias gm utc

    private

    # @frozen
    #: (Integer, Integer, Integer) -> Integer
    def days_from_civil y, m, d
      y -= 1 if m <= 2
      era = (y >= 0 ? y : y - 399) / 400
      yoe = y - era * 400
      doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
      doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
      era * 146097 + doe - 719468
    end

    # @frozen
    #: (untyped) -> Integer
    def parse_month mon
      if mon.is_a? Integer
        mon
      elsif mon.is_a? String
        case mon.downcase
        when "jan" then 1
        when "feb" then 2
        when "mar" then 3
        when "apr" then 4
        when "may" then 5
        when "jun" then 6
        when "jul" then 7
        when "aug" then 8
        when "sep" then 9
        when "oct" then 10
        when "nov" then 11
        when "dec" then 12
        else Integer(mon)
        end
      elsif mon.nil?
        1
      else
        mon.to_int
      end
    end

    # @frozen
    #: (Integer, Integer) -> Integer
    def to_bits val, bits
      raise ArgumentError, "argument out of range" if val < 0 || val >= (1 << bits)
      val
    end

    # @frozen
    #: (*untyped) -> Integer
    def calc_utc_ns *args
      case args.size
      when 10
        sec, min, hour, mday, mon, year = args[0], args[1], args[2], args[3], args[4], args[5]
        usec = nil
      when 1..8
        year = args[0]
        mon = args[1]
        mday = args[2]
        hour = args[3]
        min = args[4]
        sec = args[5]
        usec = args[6] if args.size == 7
      else
        raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..8)"
      end

      year = year.is_a?(Integer) ? year : year.to_int
      mon = parse_month mon
      mday = mday.nil? ? 1 : to_bits(mday.is_a?(Integer) ? mday : mday.to_int, 5)

      case mon
      when 2
        leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        mday2 = leap ? 29 : 28
        if mday > mday2
          mday -= mday2
          mon += 1
        end
      when 4, 6, 9, 11
        if mday == 31
          mon += 1
          mday = 1
        end
      end

      raise ArgumentError, "mon out of range" if mon < 1 || mon > 12
      raise ArgumentError, "mday out of range" if mday < 1 || mday > 31

      hour = hour.nil? ? 0 : to_bits(hour.is_a?(Integer) ? hour : hour.to_int, 5)
      raise ArgumentError, "hour out of range" if hour > 24

      min = min.nil? ? 0 : to_bits(min.is_a?(Integer) ? min : min.to_int, 6)
      raise ArgumentError, "min out of range" if min > (hour == 24 ? 0 : 59)

      if sec.nil?
        sec_int = 0
        sub_ns = 0
      elsif sec.is_a? Integer
        sec_int = to_bits sec, 6
        raise ArgumentError, "sec out of range" if sec_int > (hour == 24 ? 0 : 60)
        sub_ns = usec ? (usec * 1000).floor : 0
      elsif sec.is_a? Float
        sec_int = to_bits sec.floor, 6
        raise ArgumentError, "sec out of range" if sec_int > (hour == 24 ? 0 : 60)
        sub_ns = usec ? (usec * 1000).floor : ((sec - sec_int) * 1_000_000_000).floor
      else
        sec_int = to_bits sec.to_int, 6
        raise ArgumentError, "sec out of range" if sec_int > (hour == 24 ? 0 : 60)
        sub_ns = usec ? (usec * 1000).floor : 0
      end

      days = days_from_civil year, mon, mday
      total_sec = days * 86400 + hour * 3600 + min * 60 + sec_int
      total_sec * 1_000_000_000 + sub_ns
    end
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

  # @frozen
  #: () -> Integer
  def year
    fields[0]
  end

  # @frozen
  #: () -> Integer
  def month
    fields[1]
  end
  alias mon month

  # @frozen
  #: () -> Integer
  def day
    fields[2]
  end
  alias mday day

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
