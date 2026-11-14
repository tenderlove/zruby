class Time
  include Comparable

  STRFTIME_DAYS = %w[Sunday Monday Tuesday Wednesday Thursday Friday Saturday].freeze
  STRFTIME_MONTHS = %w[January February March April May June July August September October November December].freeze
  private_constant :STRFTIME_DAYS, :STRFTIME_MONTHS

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
      era = y / 400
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
  #: () -> String?
  def zone
    utc? ? "UTC" : fields[10]
  end

  # @frozen
  #: (untyped) -> String
  def strftime format
    format = Primitive.coerce_to(format, :str)
    enc = format.encoding
    raise ArgumentError, "format should have ASCII compatible encoding" unless enc.ascii_compatible?
    if format.empty?
      warn "strftime called with empty format string" if $VERBOSE
      return String.new.force_encoding(enc)
    end
    out = String.new
    raise ArgumentError, "invalid format: #{format}" unless strftime_into(out, format, fields, format)
    out.force_encoding(enc)
  end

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
    utc? ? t.utc : t
  end

  #: (Integer | Float) -> Time
  def + other
    raise TypeError, "time + time?" if other.is_a?(Time)
    t = Time.allocate
    Primitive.send(t, :epoch_ns=, @ns + numeric_ns(other))
    utc? ? t.utc : t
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

  # Appends `fmt` expanded against the calendar `f` to `out`; false when `fmt` ends
  # inside a directive. Directives it does not know are copied as written.
  # @frozen
  #: (String, String, Array[untyped], String) -> bool
  def strftime_into out, fmt, f, top
    len = fmt.bytesize
    i = 0
    while i < len
      start = i
      i += 1 while i < len && fmt.getbyte(i) != 37 # %
      out << fmt.byteslice(start, i - start) if i > start
      break if i == len

      sp = i
      precision = -1
      left = chcase = upper = lower = false
      padding = nil
      colons = 0
      text = nil
      while true
        i += 1
        return false if i >= len
        case c = fmt.getbyte(i)
        when 37 # %
          text = "%"
        when 110 # n
          text = "\n"
        when 116 # t
          text = "\t"
        when 97, 65, 98, 66, 104 # a A b B h
          if chcase
            chcase = lower = false
            upper = true
          end
          text = case c
          when 97 then STRFTIME_DAYS[f[7]][0, 3] # a
          when 65 then STRFTIME_DAYS[f[7]] # A
          when 66 then STRFTIME_MONTHS[f[1] - 1] # B
          else STRFTIME_MONTHS[f[1] - 1][0, 3]
          end
        when 112, 80 # p P
          if (c == 112 && chcase) || (c == 80 && !chcase && !upper) # p, P
            upper = chcase = false
            lower = true
          end
          text = f[3] < 12 ? "AM" : "PM"
        when 90 # Z
          if chcase
            upper = chcase = false
            lower = true
          end
          text = utc? ? "UTC" : (f[10] || "")
        when 99 # c
          text = strftime_sub("%a %b %e %H:%M:%S %Y", f, top, upper, lower, precision, padding, out)
        when 120, 68 # x D
          text = strftime_sub("%m/%d/%y", f, top, upper, lower, precision, padding, out)
        when 88, 84 # X T
          text = strftime_sub("%H:%M:%S", f, top, upper, lower, precision, padding, out)
        when 114 # r
          text = strftime_sub("%I:%M:%S %p", f, top, upper, lower, precision, padding, out)
        when 82 # R
          text = strftime_sub("%H:%M", f, top, upper, lower, precision, padding, out)
        when 118 # v
          text = strftime_sub("%e-%^b-%4Y", f, top, upper, lower, precision, padding, out)
        when 70 # F
          text = strftime_sub("%Y-%m-%d", f, top, upper, lower, precision, padding, out)
        when 100 # d
          strftime_num out, f[2], "0", 2, precision, padding, left, top
        when 101 # e
          strftime_num out, f[2], " ", 2, precision, padding, left, top
        when 72 # H
          strftime_num out, f[3], "0", 2, precision, padding, left, top
        when 107 # k
          strftime_num out, f[3], " ", 2, precision, padding, left, top
        when 73 # I
          strftime_num out, (f[3] + 11) % 12 + 1, "0", 2, precision, padding, left, top
        when 108 # l
          strftime_num out, (f[3] + 11) % 12 + 1, " ", 2, precision, padding, left, top
        when 106 # j
          strftime_num out, f[8] + 1, "0", 3, precision, padding, left, top
        when 109 # m
          strftime_num out, f[1], "0", 2, precision, padding, left, top
        when 77 # M
          strftime_num out, f[4], "0", 2, precision, padding, left, top
        when 83 # S
          strftime_num out, f[5], "0", 2, precision, padding, left, top
        when 115 # s
          strftime_num out, to_i, "0", 1, precision, padding, left, top
        when 85 # U
          strftime_num out, strftime_week(f[8], f[7], 0), "0", 2, precision, padding, left, top
        when 87 # W
          strftime_num out, strftime_week(f[8], f[7], 1), "0", 2, precision, padding, left, top
        when 119 # w
          strftime_num out, f[7], "0", 1, precision, padding, left, top
        when 117 # u
          strftime_num out, f[7] == 0 ? 7 : f[7], "0", 1, precision, padding, left, top
        when 121 # y
          strftime_num out, f[0] % 100, "0", 2, precision, padding, left, top
        when 89 # Y
          strftime_num out, f[0], "0", f[0] < 0 ? 5 : 4, precision, padding, left, top
        when 67 # C
          strftime_num out, f[0].div(100), "0", 2, precision, padding, left, top
        when 86 # V
          strftime_num out, strftime_iso_week(f[0], f[1], f[2], f[7], f[8]), "0", 2, precision, padding, left, top
        when 71, 103 # G g
          w = strftime_iso_week(f[0], f[1], f[2], f[7], f[8])
          y = f[0]
          if f[1] == 12 && w == 1
            y += 1
          elsif f[1] == 1 && w >= 52
            y -= 1
          end
          if c == 71 # G
            strftime_num out, y, "0", y < 0 ? 5 : 4, precision, padding, left, top
          else
            strftime_num out, y % 100, "0", 2, precision, padding, left, top
          end
        when 76, 78 # L N
          precision = c == 76 ? 3 : 9 if precision <= 0 # L
          strftime_need out, precision, top
          ns = nsec
          if precision > 9
            out << format("%09d", ns) << "0" * (precision - 9)
          else
            digits = (ns / 10**(9 - precision)).to_s
            out << "0" * (precision - digits.bytesize) << digits
          end
        when 122 # z
          if colons > 3
            # `%::::z`: the directive stops before the `z`, which is copied after it.
            i -= 1
            text = fmt.byteslice(sp, i - sp + 1)
            precision = -1
            upper = lower = false
          else
            strftime_zone out, colons, precision, padding, left, f, top
          end
        when 69, 79 # E O
          allowed = c == 69 ? "cCxXyY" : "deHkIlmMSuUVwWy" # E
          nxt = i + 1 < len ? fmt.getbyte(i + 1) : nil
          next if nxt && allowed.bytes.include?(nxt)
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 45 # -
          if precision <= 0
            left = true
            padding = nil
            precision = 0
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 94 # ^
          if precision <= 0
            upper = true
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 35 # #
          if precision <= 0
            chcase = true
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 95 # _
          if precision <= 0
            padding = " "
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 58 # :
          colons = 1
          ok = false
          while colons <= 3
            break if i + colons >= len
            nxt = fmt.getbyte(i + colons)
            if nxt == 122 # z
              ok = true
              break
            end
            break unless nxt == 58 # :
            colons += 1
          end
          if ok || colons > 3
            i += colons - 1
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        when 48..57 # 0-9
          padding = "0" if c == 48 # 0
          n = 0
          while i < len && (b = fmt.getbyte(i)) >= 48 && b <= 57 # 0-9
            n = n * 10 + (b - 48)
            i += 1
          end
          i -= 1
          if n <= 2147483647
            precision = n
            next
          end
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        else
          text = fmt.byteslice(sp, i - sp + 1)
          precision = -1
          upper = lower = false
        end
        break
      end
      i += 1

      next if text.nil? || text.empty?
      if !left && precision > text.bytesize
        strftime_need out, precision, top
        out << (padding || " ") * (precision - text.bytesize)
      end
      if upper && !lower
        text = text.tr("a-z", "A-Z")
      elsif lower && !upper
        text = text.tr("A-Z", "a-z")
      end
      out << text
    end
    true
  end

  # A composite directive like `%c`, expanded and padded into `out` here, so the
  # caller gets nothing back to append.
  # @frozen
  #: (String, Array[untyped], String, bool, bool, Integer, String?, String) -> nil
  def strftime_sub fmt, f, top, upper, lower, precision, padding, out
    sub = String.new
    strftime_into sub, fmt, f, top
    if upper && !lower
      sub = sub.tr("a-z", "A-Z")
    elsif lower && !upper
      sub = sub.tr("A-Z", "a-z")
    end
    if precision > sub.bytesize
      strftime_need out, precision, top
      out << (padding || " ") * (precision - sub.bytesize)
    end
    out << sub
    nil
  end

  # The C `%0*d` / `%*d` a numeric directive formats with.
  # @frozen
  #: (String, Integer, String, Integer, Integer, String?, bool, String) -> void
  def strftime_num out, val, def_pad, def_prec, precision, padding, left, top
    width = left ? 1 : (precision <= 0 ? def_prec : precision)
    strftime_need out, width, top
    digits = val.abs.to_s
    sign = val < 0 ? "-" : ""
    fill = width - sign.bytesize - digits.bytesize
    if padding == "0" || (padding.nil? && def_pad == "0")
      out << sign
      out << "0" * fill if fill > 0
    else
      out << " " * fill if fill > 0
      out << sign
    end
    out << digits
  end

  # `%z` with 0 to 3 colons.
  # @frozen
  #: (String, Integer, Integer, String?, bool, Array[untyped], String) -> bool
  def strftime_zone out, colons, precision, padding, left, f, top
    off = utc? ? 0 : f[6]
    negative = off < 0 || (utc? && left)
    off = off.abs
    size = case colons
    when 0 then 5
    when 1 then 6
    when 2 then 9
    else off % 3600 == 0 ? 3 : (off % 60 == 0 ? 6 : 9)
    end
    precision = size if precision < size
    strftime_need out, precision, top
    precision -= size - 2
    hours = (off / 3600).to_s
    sign = negative ? "-" : "+"
    if padding == " "
      fill = precision + 1 - 1 - hours.bytesize
      out << " " * fill if fill > 0
      out << sign << hours
    else
      out << sign
      out << "0" * (precision - hours.bytesize) if precision > hours.bytesize
      out << hours
    end
    off %= 3600
    return true if colons == 3 && off == 0
    out << ":" if colons >= 1
    out << format("%02d", off / 60)
    off %= 60
    return true if colons == 3 && off == 0
    out << ":" << format("%02d", off) if colons >= 2
    true
  end

  # Room for `n` more bytes, within a megabyte of output per format byte.
  # @frozen
  #: (String, Integer, String) -> void
  def strftime_need out, n, top
    limit = top.bytesize * 1048576
    limit = 1024 if limit < 1024
    raise Errno::ERANGE, top if out.bytesize + n * 2 > limit
  end

  # Week of the year, the first starting on `first` (0 Sunday, 1 Monday).
  # @frozen
  #: (Integer, Integer, Integer) -> Integer
  def strftime_week yday, wday, first
    wday = wday == 0 ? 6 : wday - 1 if first == 1
    w = (yday + 7 - wday) / 7
    w < 0 ? 0 : w
  end

  # The ISO 8601 week number.
  # @frozen
  #: (Integer, Integer, Integer, Integer, Integer) -> Integer
  def strftime_iso_week year, mon, mday, wday, yday
    week = strftime_week(yday, wday, 1)
    jan1 = wday - yday % 7
    jan1 += 7 if jan1 < 0
    case jan1
    when 1
    when 2, 3, 4
      week += 1
    else
      if week == 0
        last = year - 1
        leap = (last % 4 == 0 && last % 100 != 0) || last % 400 == 0
        week = strftime_iso_week(last, 12, 31, jan1 == 0 ? 6 : jan1 - 1, leap ? 365 : 364)
      end
    end
    if mon == 12 && ((wday == 1 && mday >= 29) || (wday == 2 && mday >= 30) || (wday == 3 && mday == 31))
      week = 1
    end
    week
  end

  # @frozen
  #: (Integer | Float) -> Integer
  def numeric_ns seconds
    return seconds * 1_000_000_000 if seconds.is_a?(Integer)
    return (seconds * 1_000_000_000).floor if seconds.is_a?(Float)
    raise TypeError, "can't convert #{seconds.class} into an exact number"
  end
end
