# frozen_string_literal: true

class Date
  include Comparable

  VERSION = "3.5.0"

  ITALY     = 2299161 # 1582-10-15
  ENGLAND   = 2361222 # 1752-09-14
  JULIAN    = Float::INFINITY
  GREGORIAN = -Float::INFINITY

  MONTHNAMES = [
    nil,
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December"
  ].freeze

  ABBR_MONTHNAMES = [
    nil,
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"
  ].freeze

  DAYNAMES = %w[Sunday Monday Tuesday Wednesday Thursday Friday Saturday].freeze
  ABBR_DAYNAMES = %w[Sun Mon Tue Wed Thu Fri Sat].freeze

  class Error < ArgumentError; end

  class Infinity < Numeric
    include Comparable

    #: (?Numeric) -> void
    def initialize d = 1
      @d = d <=> 0
    end

    #: () -> Integer
    def d
      @d
    end

    protected :d

    #: () -> false
    def zero?
      false
    end

    #: () -> false
    def finite?
      false
    end

    #: () -> Integer?
    def infinite?
      @d.nonzero?
    end

    #: () -> bool
    def nan?
      @d.zero?
    end

    #: () -> Infinity
    def abs
      self.class.new
    end

    #: () -> Infinity
    def -@
      self.class.new(-@d)
    end

    #: () -> Infinity
    def +@
      self.class.new(+@d)
    end

    #: (untyped) -> Integer?
    def <=> other
      case other
      when Infinity
        @d <=> other.d
      when Numeric
        @d
      else
        begin
          l, r = other.coerce(self)
          l <=> r
        rescue NoMethodError
          nil
        end
      end
    end

    #: (untyped) -> [Integer, Integer]
    def coerce other
      case other
      when Numeric
        [-@d, @d]
      else
        super
      end
    end

    #: () -> Float
    def to_f
      return Float::NAN if @d == 0
      @d > 0 ? Float::INFINITY : -Float::INFINITY
    end
  end

  HALF_DAYS_IN_DAY = Rational(1, 2)
  HOURS_IN_DAY     = 24
  MINUTES_IN_DAY   = 1440
  SECONDS_IN_DAY   = 86400
  MILLISECONDS_IN_DAY = 86400 * 1000
  NANOSECONDS_IN_DAY  = 86400 * 1_000_000_000

  DAYS_IN_MONTH = [nil, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].freeze

  ZONE_OFFSETS = {
    "UTC" => 0, "UT" => 0, "GMT" => 0, "Z" => 0,
    "EST" => -5 * 3600, "EDT" => -4 * 3600,
    "CST" => -6 * 3600, "CDT" => -5 * 3600,
    "MST" => -7 * 3600, "MDT" => -6 * 3600,
    "PST" => -8 * 3600, "PDT" => -7 * 3600,
    "A" => 1 * 3600, "B" => 2 * 3600, "C" => 3 * 3600, "D" => 4 * 3600,
    "E" => 5 * 3600, "F" => 6 * 3600, "G" => 7 * 3600, "H" => 8 * 3600,
    "I" => 9 * 3600, "K" => 10 * 3600, "L" => 11 * 3600, "M" => 12 * 3600,
    "N" => -1 * 3600, "O" => -2 * 3600, "P" => -3 * 3600, "Q" => -4 * 3600,
    "R" => -5 * 3600, "S" => -6 * 3600, "T" => -7 * 3600, "U" => -8 * 3600,
    "V" => -9 * 3600, "W" => -10 * 3600, "X" => -11 * 3600, "Y" => -12 * 3600
  }.freeze

  class << self
    #: (Integer) -> bool
    def gregorian_leap? y
      y % 4 == 0 && y % 100 != 0 || y % 400 == 0
    end
    alias leap? gregorian_leap?

    #: (Integer) -> bool
    def julian_leap? y
      y % 4 == 0
    end

    #: (Integer, Integer, Integer, ?Numeric) -> Integer
    def civil_to_jd y, m, d, sg = ITALY
      if m <= 2
        y -= 1
        m += 12
      end
      a = (y / 100.0).floor
      b = 2 - a + (a / 4.0).floor
      jd = (365.25 * (y + 4716)).floor + (30.6001 * (m + 1)).floor + d + b - 1524
      if jd < sg
        jd -= b
      end
      jd
    end

    #: (Integer, ?Numeric) -> [Integer, Integer, Integer]
    def jd_to_civil jd, sg = ITALY
      if jd < sg
        a = jd
      else
        x = ((jd - 1867216.25) / 36524.25).floor
        a = jd + 1 + x - (x / 4.0).floor
      end
      b = a + 1524
      c = ((b - 122.1) / 365.25).floor
      d = (365.25 * c).floor
      e = ((b - d) / 30.6001).floor
      dom = b - d - (30.6001 * e).floor
      if e <= 13
        m = e - 1
        y = c - 4716
      else
        m = e - 13
        y = c - 4715
      end
      [y, m, dom]
    end

    #: (Integer, Integer, ?Numeric) -> Integer
    def ordinal_to_jd y, d, sg = ITALY
      civil_to_jd(y, 1, d, sg)
    end

    #: (Integer, ?Numeric) -> [Integer, Integer]
    def jd_to_ordinal jd, sg = ITALY
      y, = jd_to_civil(jd, sg)
      doy = jd - civil_to_jd(y, 1, 1, sg) + 1
      [y, doy]
    end

    #: (Integer, Integer, Integer, ?Numeric) -> Integer
    def commercial_to_jd y, w, d, sg = ITALY
      jd = civil_to_jd(y, 1, 4, sg)
      jd_jan4_wday = jd_to_wday(jd)
      cwday_jan4 = jd_jan4_wday == 0 ? 7 : jd_jan4_wday
      jd - (cwday_jan4 - 1) + (w - 1) * 7 + (d - 1)
    end

    #: (Integer, ?Numeric) -> [Integer, Integer, Integer]
    def jd_to_commercial jd, sg = ITALY
      a = jd_to_civil(jd - 3, sg)[0]
      y = (jd >= commercial_to_jd(a + 1, 1, 1, sg)) ? a + 1 : a
      w = 1 + (jd - commercial_to_jd(y, 1, 1, sg)) / 7
      d = jd_to_wday(jd)
      d = 7 if d == 0
      [y, w, d]
    end

    #: (Integer) -> Integer
    def jd_to_mjd jd
      jd - 2400001
    end

    #: (Integer) -> Integer
    def mjd_to_jd mjd
      mjd + 2400001
    end

    #: (Integer) -> Integer
    def jd_to_ld jd
      jd - 2299160
    end

    #: (Integer) -> Integer
    def ld_to_jd ld
      ld + 2299160
    end

    #: (Integer) -> Integer
    def jd_to_wday jd
      (jd + 1) % 7
    end

    #: (untyped, ?Numeric) -> bool
    def valid_jd? jd, sg = ITALY
      jd.respond_to?(:to_int) || jd.is_a?(Numeric)
    end

    #: (Integer, Integer, Integer, ?Numeric) -> bool
    def valid_civil? y, m, d, sg = ITALY
      return false unless y.is_a?(Integer) && m.is_a?(Integer) && d.is_a?(Integer)
      m = 13 + m if m < 0
      return false if m < 1 || m > 12
      last = last_day_of_month(y, m, sg)
      d = last + 1 + d if d < 0
      return false if d < 1 || d > last
      jd = civil_to_jd(y, m, d, sg)
      cy, cm, cd = jd_to_civil(jd, sg)
      return false if cy != y || cm != m || cd != d
      true
    end
    alias valid_date? valid_civil?

    #: (Integer, Integer, ?Numeric) -> bool
    def valid_ordinal? y, d, sg = ITALY
      return false unless y.is_a?(Integer) && d.is_a?(Integer)
      days = days_in_year(y, sg)
      d = days + 1 + d if d < 0
      return false if d < 1 || d > days
      jd = ordinal_to_jd(y, d, sg)
      cy, cd = jd_to_ordinal(jd, sg)
      cy == y && cd == d
    end

    #: (Integer, Integer, Integer, ?Numeric) -> bool
    def valid_commercial? y, w, d, sg = ITALY
      return false unless y.is_a?(Integer) && w.is_a?(Integer) && d.is_a?(Integer)
      d = 8 + d if d < 0
      return false if d < 1 || d > 7
      return false if w == 0
      if w < 0
        weeks = weeks_in_year(y, sg)
        w = weeks + 1 + w
      end
      return false if w < 1 || w > 53
      jd = commercial_to_jd(y, w, d, sg)
      cy, cw, cd = jd_to_commercial(jd, sg)
      cy == y && cw == w && cd == d
    end

    #: (Numeric) -> Numeric
    def new_sg sg
      return sg if sg == JULIAN || sg == GREGORIAN
      sg = sg.to_i if sg.respond_to?(:to_i)
      sg
    end

    #: (?Integer, ?Numeric) -> Date
    def jd jd = 0, sg = ITALY
      sg = new_sg(sg)
      raise Error, "invalid date" unless valid_jd?(jd, sg)
      new!(jd.to_i, 0, sg)
    end

    #: (?Integer, ?Integer, ?Integer, ?Numeric) -> Date
    def civil y = -4712, m = 1, d = 1, sg = ITALY
      sg = new_sg(sg)
      m = 13 + m if m < 0
      raise Error, "invalid date" if m < 1 || m > 12
      last = last_day_of_month(y, m, sg)
      d = last + 1 + d if d < 0
      raise Error, "invalid date" if d < 1 || d > last
      j = civil_to_jd(y, m, d, sg)
      cy, cm, cd = jd_to_civil(j, sg)
      raise Error, "invalid date" if cy != y || cm != m || cd != d
      new!(j, 0, sg)
    end
    alias new civil

    #: (?Integer, ?Integer, ?Numeric) -> Date
    def ordinal y = -4712, d = 1, sg = ITALY
      sg = new_sg(sg)
      days = days_in_year(y, sg)
      d = days + 1 + d if d < 0
      raise Error, "invalid date" if d < 1 || d > days
      j = ordinal_to_jd(y, d, sg)
      cy, cd = jd_to_ordinal(j, sg)
      raise Error, "invalid date" if cy != y || cd != d
      new!(j, 0, sg)
    end

    #: (?Integer, ?Integer, ?Integer, ?Numeric) -> Date
    def commercial y = -4712, w = 1, d = 1, sg = ITALY
      sg = new_sg(sg)
      d = 8 + d if d < 0
      raise Error, "invalid date" if d < 1 || d > 7
      raise Error, "invalid date" if w == 0
      if w < 0
        w = weeks_in_year(y, sg) + 1 + w
      end
      j = commercial_to_jd(y, w, d, sg)
      cy, cw, cd = jd_to_commercial(j, sg)
      raise Error, "invalid date" if cy != y || cw != w || cd != d
      new!(j, 0, sg)
    end

    #: (?Numeric) -> Date
    def today sg = ITALY
      Time.now.to_date.new_start(sg)
    end

    #: (?Integer, ?Numeric, ?Numeric) -> Date
    def new! ajd_or_jd = 0, df = 0, sg = ITALY
      obj = allocate
      obj.send(:initialize_internal, ajd_or_jd, df, sg)
      obj
    end

    #: (String, ?bool) -> Hash[Symbol, untyped]
    def _parse str, comp = true
      raise TypeError, "no implicit conversion of #{str.class} into String" unless str.is_a?(String)
      s = str.strip
      h = {}
      return h if s.empty?

      if s.sub!(/\s*([+-]\d{2}:?\d{2}|Z|GMT|UTC|UT|[ECMP][DS]T)\z/i, "")
        z = $1
        h[:zone] = z
        h[:offset] = zone_to_diff(z)
      end

      if s =~ /\A([+-]?\d{1,})[-\/](\d{1,2})[-\/](\d{1,2})(?:[T\s]+(\d{1,2}):(\d{1,2})(?::(\d{1,2})(?:[.,](\d+))?)?)?\z/
        y = $1.to_i
        m = $2.to_i
        d = $3.to_i
        y = comp_year(y, comp) if $1.length <= 2 && !$1.start_with?("+", "-")
        h[:year] = y
        h[:mon] = m
        h[:mday] = d
        if $4
          h[:hour] = $4.to_i
          h[:min] = $5.to_i
          h[:sec] = $6 ? $6.to_i : 0
          h[:sec_fraction] = Rational($7.to_i, 10 ** $7.length) if $7
        end
        return h
      end

      if s =~ /\A(\d{4})(\d{2})(\d{2})\z/
        h[:year] = $1.to_i
        h[:mon] = $2.to_i
        h[:mday] = $3.to_i
        return h
      end

      if s =~ /\A(?:([A-Za-z]+),?\s+)?(\d{1,2})[\s-]+([A-Za-z]+)[\s-]+(\d{2,4})(?:\s+(\d{1,2}):(\d{1,2})(?::(\d{1,2})(?:[.,](\d+))?)?)?\z/
        wday_s, d_s, mon_s, y_s = $1, $2, $3, $4
        mon = month_index(mon_s)
        if mon
          y = y_s.to_i
          y = comp_year(y, comp) if y_s.length <= 2
          h[:year] = y
          h[:mon] = mon
          h[:mday] = d_s.to_i
          h[:wday] = wday_index(wday_s) if wday_s && wday_index(wday_s)
          if $5
            h[:hour] = $5.to_i
            h[:min] = $6.to_i
            h[:sec] = $7 ? $7.to_i : 0
            h[:sec_fraction] = Rational($8.to_i, 10 ** $8.length) if $8
          end
          return h
        end
      end

      if s =~ /\A([A-Za-z]+)\s+(\d{1,2}),?\s+(\d{2,4})\z/
        mon = month_index($1)
        if mon
          y = $3.to_i
          y = comp_year(y, comp) if $3.length <= 2
          h[:year] = y
          h[:mon] = mon
          h[:mday] = $2.to_i
          return h
        end
      end

      if s =~ /\A(\d{1,2}):(\d{1,2})(?::(\d{1,2})(?:[.,](\d+))?)?\z/
        h[:hour] = $1.to_i
        h[:min] = $2.to_i
        h[:sec] = $3 ? $3.to_i : 0
        h[:sec_fraction] = Rational($4.to_i, 10 ** $4.length) if $4
        return h
      end

      h
    end

    #: (?String, ?bool, ?Numeric) -> Date
    def parse str = "-4712-01-01", comp = true, sg = ITALY
      elem = _parse(str, comp)
      raise Error, "invalid date" if elem.empty?
      y = elem[:year]
      m = elem[:mon]
      d = elem[:mday]
      if y && m && d
        civil(y, m, d, sg)
      elsif elem[:hour]
        today(sg)
      else
        raise Error, "invalid date"
      end
    end

    #: (String, ?String) -> Hash[Symbol, untyped]?
    def _strptime str, fmt = "%F"
      raise TypeError, "no implicit conversion of #{str.class} into String" unless str.is_a?(String)
      h = {}
      si = 0
      fi = 0
      while fi < fmt.length
        if fmt[fi] == "%"
          fi += 1
          break if fi >= fmt.length
          spec = fmt[fi]
          fi += 1
          case spec
          when "Y"
            return nil unless str[si..] =~ /\A([+-]?\d{1,4})/
            h[:year] = $1.to_i
            si += $1.length
          when "y"
            return nil unless str[si..] =~ /\A(\d{2})/
            y = $1.to_i
            h[:year] = y >= 69 ? 1900 + y : 2000 + y
            si += 2
          when "m"
            return nil unless str[si..] =~ /\A(\s*\d{1,2})/
            h[:mon] = $1.to_i
            si += $1.length
          when "d", "e"
            return nil unless str[si..] =~ /\A(\s*\d{1,2})/
            h[:mday] = $1.to_i
            si += $1.length
          when "H", "k"
            return nil unless str[si..] =~ /\A(\s*\d{1,2})/
            h[:hour] = $1.to_i
            si += $1.length
          when "M"
            return nil unless str[si..] =~ /\A(\d{1,2})/
            h[:min] = $1.to_i
            si += $1.length
          when "S"
            return nil unless str[si..] =~ /\A(\d{1,2})/
            h[:sec] = $1.to_i
            si += $1.length
          when "L"
            return nil unless str[si..] =~ /\A(\d{1,3})/
            h[:sec_fraction] = Rational($1.to_i, 10 ** $1.length)
            si += $1.length
          when "N"
            return nil unless str[si..] =~ /\A(\d{1,9})/
            h[:sec_fraction] = Rational($1.to_i, 10 ** $1.length)
            si += $1.length
          when "b", "B", "h"
            return nil unless str[si..] =~ /\A([A-Za-z]+)/
            m = month_index($1)
            return nil unless m
            h[:mon] = m
            si += $1.length
          when "a", "A"
            return nil unless str[si..] =~ /\A([A-Za-z]+)/
            w = wday_index($1)
            return nil unless w
            h[:wday] = w
            si += $1.length
          when "z"
            return nil unless str[si..] =~ /\A([+-]\d{2}:?\d{2}|Z)/i
            h[:zone] = $1
            h[:offset] = zone_to_diff($1)
            si += $1.length
          when "F"
            sub = _strptime(str[si..], "%Y-%m-%d")
            return nil unless sub
            h.merge!(sub)
            return h if fi >= fmt.length
            str[si..] =~ /\A[+-]?\d{1,4}-\d{1,2}-\d{1,2}/
            si += $&.length
          when "T"
            sub = _strptime(str[si..], "%H:%M:%S")
            return nil unless sub
            h.merge!(sub)
            str[si..] =~ /\A\d{1,2}:\d{1,2}:\d{1,2}/
            si += $&.length
          when "%"
            return nil unless str[si] == "%"
            si += 1
          else
            return nil
          end
        elsif fmt[fi] =~ /\s/
          fi += 1
          si += 1 while si < str.length && str[si] =~ /\s/
        else
          return nil unless str[si] == fmt[fi]
          fi += 1
          si += 1
        end
      end
      h[:leftover] = str[si..] if si < str.length
      h
    end

    #: (?String, ?String, ?Numeric) -> Date
    def strptime str = "-4712-01-01", fmt = "%F", sg = ITALY
      elem = _strptime(str, fmt)
      raise Error, "invalid date" unless elem
      y = elem[:year] || -4712
      m = elem[:mon] || 1
      d = elem[:mday] || 1
      civil(y, m, d, sg)
    end

    #: (?String, ?Numeric) -> Date
    def iso8601 str = "-4712-01-01", sg = ITALY
      parse(str, false, sg)
    end
    alias xmlschema iso8601
    alias rfc3339 iso8601

    #: (?String, ?Numeric) -> Date
    def rfc2822 str = "Mon, 1 Jan -4712 00:00:00 +0000", sg = ITALY
      parse(str, false, sg)
    end
    alias rfc822 rfc2822

    #: (?String, ?Numeric) -> Date
    def httpdate str = "Mon, 01 Jan -4712 00:00:00 GMT", sg = ITALY
      parse(str, false, sg)
    end

    #: (?String, ?Numeric) -> Date
    def jisx0301 str = "-4712-01-01", sg = ITALY
      parse(str, false, sg)
    end

    #: (String) -> Integer?
    def zone_to_diff str
      return 0 if str == "Z" || str == "z"
      if str =~ /\A([+-])(\d{2}):?(\d{2})\z/
        sign = $1 == "-" ? -1 : 1
        return sign * ($2.to_i * 3600 + $3.to_i * 60)
      end
      ZONE_OFFSETS[str.upcase]
    end

    private

    #: (Integer, Integer, Numeric) -> Integer
    def last_day_of_month y, m, sg
      return 31 if m == 1 || m == 3 || m == 5 || m == 7 || m == 8 || m == 10 || m == 12
      return 30 if m != 2
      leap = if sg == JULIAN
        julian_leap?(y)
      elsif sg == GREGORIAN
        gregorian_leap?(y)
      else
        civil_to_jd(y, 2, 28, sg) < sg ? julian_leap?(y) : gregorian_leap?(y)
      end
      leap ? 29 : 28
    end

    #: (Integer, Numeric) -> Integer
    def days_in_year y, sg
      civil_to_jd(y + 1, 1, 1, sg) - civil_to_jd(y, 1, 1, sg)
    end

    #: (Integer, Numeric) -> Integer
    def weeks_in_year y, sg
      (commercial_to_jd(y + 1, 1, 1, sg) - commercial_to_jd(y, 1, 1, sg)) / 7
    end

    #: (Integer, bool) -> Integer
    def comp_year y, comp
      return y unless comp
      y >= 69 ? 1900 + y : 2000 + y
    end

    #: (String) -> Integer?
    def month_index name
      n = name.downcase
      ABBR_MONTHNAMES.each_with_index do |abbr, i|
        next unless abbr
        return i if abbr.downcase == n || MONTHNAMES[i].downcase == n
      end
      nil
    end

    #: (String) -> Integer?
    def wday_index name
      n = name.downcase
      ABBR_DAYNAMES.each_with_index do |abbr, i|
        return i if abbr.downcase == n || DAYNAMES[i].downcase == n
      end
      nil
    end
  end

  #: (Integer, Numeric, Numeric) -> void
  def initialize_internal jd, df, sg
    @jd = jd
    @df = df
    @sg = sg
    @of = 0
  end
  private :initialize_internal

  #: () -> Integer
  def jd
    @jd
  end

  #: () -> Integer
  def mjd
    @jd - 2400001
  end

  #: () -> Integer
  def ld
    @jd - 2299160
  end

  #: () -> Rational
  def ajd
    Rational(@jd * 2 - 1, 2) + Rational(@df, SECONDS_IN_DAY) - Rational(@of, SECONDS_IN_DAY)
  end

  #: () -> Rational
  def amjd
    ajd - Rational(4800001, 2)
  end

  #: () -> Rational
  def day_fraction
    Rational(@df, SECONDS_IN_DAY)
  end

  #: () -> Numeric
  def start
    @sg
  end

  #: (?Numeric) -> Date
  def new_start sg = ITALY
    self.class.new!(@jd, @df, self.class.new_sg(sg))
  end

  #: () -> Date
  def italy
    new_start(ITALY)
  end

  #: () -> Date
  def england
    new_start(ENGLAND)
  end

  #: () -> Date
  def julian
    new_start(JULIAN)
  end

  #: () -> Date
  def gregorian
    new_start(GREGORIAN)
  end

  #: () -> bool
  def julian?
    @jd < @sg
  end

  #: () -> bool
  def gregorian?
    !julian?
  end

  #: () -> Integer
  def year
    self.class.jd_to_civil(@jd, @sg)[0]
  end

  #: () -> Integer
  def mon
    self.class.jd_to_civil(@jd, @sg)[1]
  end
  alias month mon

  #: () -> Integer
  def mday
    self.class.jd_to_civil(@jd, @sg)[2]
  end
  alias day mday

  #: () -> Integer
  def yday
    self.class.jd_to_ordinal(@jd, @sg)[1]
  end

  #: () -> Integer
  def wday
    (@jd + 1) % 7
  end

  #: () -> Integer
  def cwyear
    self.class.jd_to_commercial(@jd, @sg)[0]
  end

  #: () -> Integer
  def cweek
    self.class.jd_to_commercial(@jd, @sg)[1]
  end

  #: () -> Integer
  def cwday
    w = wday
    w == 0 ? 7 : w
  end

  #: () -> bool
  def leap?
    y = year
    julian? ? self.class.julian_leap?(y) : self.class.gregorian_leap?(y)
  end

  #: () -> bool
  def sunday?;    wday == 0; end
  #: () -> bool
  def monday?;    wday == 1; end
  #: () -> bool
  def tuesday?;   wday == 2; end
  #: () -> bool
  def wednesday?; wday == 3; end
  #: () -> bool
  def thursday?;  wday == 4; end
  #: () -> bool
  def friday?;    wday == 5; end
  #: () -> bool
  def saturday?;  wday == 6; end

  #: (Numeric) -> Date
  def + n
    raise TypeError, "expected numeric" unless n.is_a?(Numeric)
    case n
    when Integer
      self.class.new!(@jd + n, @df, @sg)
    else
      total = @jd * SECONDS_IN_DAY + @df + (n * SECONDS_IN_DAY).to_r
      new_jd, new_df = total.divmod(SECONDS_IN_DAY)
      self.class.new!(new_jd, new_df, @sg)
    end
  end

  #: (Numeric) -> Date
  #: (Date) -> Rational
  def - x
    case x
    when Numeric
      self + (-x)
    when Date
      ajd - x.ajd
    else
      raise TypeError, "expected numeric or date"
    end
  end

  #: (?Numeric) -> Date
  def next_day n = 1
    self + n
  end

  #: (?Numeric) -> Date
  def prev_day n = 1
    self - n
  end

  #: () -> Date
  def succ
    self + 1
  end
  alias next succ

  #: (Numeric) -> Date
  def >> n
    raise TypeError, "expected numeric" unless n.is_a?(Numeric)
    y, m, d = self.class.jd_to_civil(@jd, @sg)
    total_m = (y * 12 + (m - 1)) + n.to_i
    ny, nm0 = total_m.divmod(12)
    nm = nm0 + 1
    last = self.class.send(:last_day_of_month, ny, nm, @sg)
    nd = d > last ? last : d
    self.class.new!(self.class.civil_to_jd(ny, nm, nd, @sg), @df, @sg)
  end

  #: (Numeric) -> Date
  def << n
    self >> (-n)
  end

  #: (?Integer) -> Date
  def next_month n = 1
    self >> n
  end

  #: (?Integer) -> Date
  def prev_month n = 1
    self << n
  end

  #: (?Integer) -> Date
  def next_year n = 1
    self >> (n * 12)
  end

  #: (?Integer) -> Date
  def prev_year n = 1
    self << (n * 12)
  end

  #: (untyped) -> Integer?
  def <=> other
    return nil unless other.is_a?(Date)
    ajd <=> other.ajd
  end

  #: (untyped) -> bool
  def === other
    other.is_a?(Date) && ajd == other.ajd
  end

  #: (untyped) -> bool
  def eql? other
    other.is_a?(Date) && self == other
  end

  #: () -> Integer
  def hash
    ajd.hash
  end

  #: (Date, ?Numeric) { (Date) -> void } -> self
  #: (Date, ?Numeric) -> Enumerator[Date, self]
  def step limit, step = 1
    return enum_for(:step, limit, step) unless block_given?
    raise ArgumentError, "step can't be 0" if step == 0
    cur = self
    if step > 0
      while cur <= limit
        yield cur
        cur += step
      end
    else
      while cur >= limit
        yield cur
        cur += step
      end
    end
    self
  end

  #: (Date) { (Date) -> void } -> self
  #: (Date) -> Enumerator[Date, self]
  def upto max, &block
    step(max, 1, &block)
  end

  #: (Date) { (Date) -> void } -> self
  #: (Date) -> Enumerator[Date, self]
  def downto min, &block
    step(min, -1, &block)
  end

  #: () -> String
  def to_s
    format("%.4d-%02d-%02d", year, mon, mday)
  end

  #: () -> String
  def inspect
    "#<#{self.class}: #{to_s} (#{ajd},#{@of},#{@sg})>"
  end

  #: () -> String
  def iso8601
    to_s
  end
  alias xmlschema iso8601
  alias rfc3339 iso8601

  #: () -> String
  def asctime
    strftime("%a %b %e %H:%M:%S %Y")
  end
  alias ctime asctime

  #: () -> String
  def rfc2822
    strftime("%a, %-d %b %Y %T %z")
  end
  alias rfc822 rfc2822

  #: () -> String
  def httpdate
    new_offset_utc = self.class == Date ? self : new_offset(0)
    new_offset_utc.strftime("%a, %d %b %Y %T GMT")
  end

  #: (?String) -> String
  def strftime fmt = "%F"
    y = year
    m = mon
    d = mday
    w = wday
    yd = yday
    cwy = cwyear
    cww = cweek
    cwwd = cwday
    hr = hour_val
    mn = min_val
    sc = sec_val
    sf = sec_fraction_val

    out = +""
    i = 0
    while i < fmt.length
      ch = fmt[i]
      if ch != "%"
        out << ch
        i += 1
        next
      end
      i += 1
      break if i >= fmt.length

      flags = +""
      while i < fmt.length && fmt[i] =~ /[-_0^#]/
        flags << fmt[i]
        i += 1
      end
      width = 0
      while i < fmt.length && fmt[i] >= "0" && fmt[i] <= "9"
        width = width * 10 + fmt[i].to_i
        i += 1
      end
      colons = 0
      while i < fmt.length && fmt[i] == ":"
        colons += 1
        i += 1
      end
      break if i >= fmt.length
      spec = fmt[i]
      i += 1

      piece = case spec
      when "%" then "%"
      when "n" then "\n"
      when "t" then "\t"
      when "Y" then format_num(y, width > 0 ? width : 4, flags, "0")
      when "y" then format_num(y % 100, width > 0 ? width : 2, flags, "0")
      when "C" then format_num(y / 100, width > 0 ? width : 2, flags, "0")
      when "m" then format_num(m, width > 0 ? width : 2, flags, "0")
      when "d" then format_num(d, width > 0 ? width : 2, flags, "0")
      when "e" then format_num(d, width > 0 ? width : 2, flags, " ")
      when "j" then format_num(yd, width > 0 ? width : 3, flags, "0")
      when "u" then cwwd.to_s
      when "w" then w.to_s
      when "A" then apply_case(DAYNAMES[w], flags)
      when "a" then apply_case(ABBR_DAYNAMES[w], flags)
      when "B" then apply_case(MONTHNAMES[m], flags)
      when "b", "h" then apply_case(ABBR_MONTHNAMES[m], flags)
      when "G" then format_num(cwy, width > 0 ? width : 4, flags, "0")
      when "g" then format_num(cwy % 100, width > 0 ? width : 2, flags, "0")
      when "V" then format_num(cww, width > 0 ? width : 2, flags, "0")
      when "H" then format_num(hr, width > 0 ? width : 2, flags, "0")
      when "k" then format_num(hr, width > 0 ? width : 2, flags, " ")
      when "I" then format_num((hr % 12) == 0 ? 12 : (hr % 12), width > 0 ? width : 2, flags, "0")
      when "l" then format_num((hr % 12) == 0 ? 12 : (hr % 12), width > 0 ? width : 2, flags, " ")
      when "M" then format_num(mn, width > 0 ? width : 2, flags, "0")
      when "S" then format_num(sc, width > 0 ? width : 2, flags, "0")
      when "L" then format("%03d", (sf * 1000).to_i)
      when "N"
        digits = width > 0 ? width : 9
        format("%0#{digits}d", (sf * (10 ** digits)).to_i)
      when "p" then hr < 12 ? "AM" : "PM"
      when "P" then hr < 12 ? "am" : "pm"
      when "z"
        sign = @of < 0 ? "-" : "+"
        abs_of = @of.abs
        oh, rem = abs_of.divmod(3600)
        om, os = rem.divmod(60)
        case colons
        when 0 then format("%s%02d%02d", sign, oh, om)
        when 1 then format("%s%02d:%02d", sign, oh, om)
        else        format("%s%02d:%02d:%02d", sign, oh, om, os)
        end
      when "Z" then zone
      when "s" then ((@jd - 2440588) * SECONDS_IN_DAY + @df - @of).to_i.to_s
      when "F" then format("%.4d-%02d-%02d", y, m, d)
      when "T", "X" then format("%02d:%02d:%02d", hr, mn, sc)
      when "R" then format("%02d:%02d", hr, mn)
      when "r" then format("%02d:%02d:%02d %s", (hr % 12) == 0 ? 12 : (hr % 12), mn, sc, hr < 12 ? "AM" : "PM")
      when "D", "x" then format("%02d/%02d/%02d", m, d, y % 100)
      when "v" then format("%2d-%s-%4d", d, ABBR_MONTHNAMES[m].upcase, y)
      when "c" then strftime("%a %b %e %T %Y")
      else "%#{spec}"
      end
      out << piece
    end
    out
  end

  #: () -> String
  def zone
    return "+00:00" if @of == 0
    sign = @of < 0 ? "-" : "+"
    oh, rem = @of.abs.divmod(3600)
    om = rem / 60
    format("%s%02d:%02d", sign, oh, om)
  end

  #: () -> Date
  def to_date
    self.class == Date ? self : Date.new!(@jd, 0, @sg)
  end

  #: () -> DateTime
  def to_datetime
    DateTime.new!(@jd, @df, @sg, @of)
  end

  #: () -> Time
  def to_time
    epoch = (@jd - 2440588) * SECONDS_IN_DAY + @df - @of
    Time.at(epoch)
  end

  #: () -> [Integer, Numeric, Numeric, Integer]
  def marshal_dump
    [@jd, @df, @sg, @of]
  end

  #: ([Integer, Numeric, Numeric, Integer]) -> void
  def marshal_load ary
    @jd, @df, @sg, @of = ary
  end

  private

  #: () -> Integer
  def hour_val; 0; end
  #: () -> Integer
  def min_val; 0; end
  #: () -> Integer
  def sec_val; 0; end
  #: () -> Numeric
  def sec_fraction_val; 0; end

  #: (Integer, Integer, String, String) -> String
  def format_num num, width, flags, default_pad
    s = num.abs.to_s
    sign = num < 0 ? "-" : ""
    return "#{sign}#{s}" if flags.include?("-")
    pad = flags.include?("_") ? " " : (flags.include?("0") ? "0" : default_pad)
    if s.length + sign.length < width
      if pad == "0"
        "#{sign}#{"0" * (width - s.length - sign.length)}#{s}"
      else
        "#{" " * (width - s.length - sign.length)}#{sign}#{s}"
      end
    else
      "#{sign}#{s}"
    end
  end

  #: (String, String) -> String
  def apply_case str, flags
    flags.include?("^") ? str.upcase : str
  end
end

class DateTime < Date
  class << self
    #: (?Integer, ?Integer, ?Integer, ?Integer, ?Integer, ?Numeric, ?(Numeric | String), ?Numeric) -> DateTime
    def civil y = -4712, m = 1, d = 1, h = 0, min = 0, s = 0, of = 0, sg = Date::ITALY
      sg = new_sg(sg)
      of_sec = normalize_offset(of)
      base = Date.civil(y, m, d, sg)
      df = h * 3600 + min * 60 + s
      raise Error, "invalid date" if h < 0 || h > 24 || min < 0 || min >= 60 || s < 0 || s >= 60
      raise Error, "invalid date" if h == 24 && (min != 0 || s != 0)
      jd_adj, df_adj = df.divmod(Date::SECONDS_IN_DAY)
      new!(base.jd + jd_adj, df_adj, sg, of_sec)
    end
    alias new civil

    #: (?Integer, ?Integer, ?Integer, ?Numeric, ?(Numeric | String), ?Numeric) -> DateTime
    def jd jd = 0, h = 0, min = 0, s = 0, of = 0, sg = Date::ITALY
      sg = new_sg(sg)
      of_sec = normalize_offset(of)
      df = h * 3600 + min * 60 + s
      jd_adj, df_adj = df.divmod(Date::SECONDS_IN_DAY)
      new!(jd.to_i + jd_adj, df_adj, sg, of_sec)
    end

    #: (?Integer, ?Integer, ?Integer, ?Integer, ?Numeric, ?(Numeric | String), ?Numeric) -> DateTime
    def ordinal y = -4712, d = 1, h = 0, min = 0, s = 0, of = 0, sg = Date::ITALY
      sg = new_sg(sg)
      of_sec = normalize_offset(of)
      base = Date.ordinal(y, d, sg)
      df = h * 3600 + min * 60 + s
      jd_adj, df_adj = df.divmod(Date::SECONDS_IN_DAY)
      new!(base.jd + jd_adj, df_adj, sg, of_sec)
    end

    #: (?Integer, ?Integer, ?Integer, ?Integer, ?Integer, ?Numeric, ?(Numeric | String), ?Numeric) -> DateTime
    def commercial y = -4712, w = 1, d = 1, h = 0, min = 0, s = 0, of = 0, sg = Date::ITALY
      sg = new_sg(sg)
      of_sec = normalize_offset(of)
      base = Date.commercial(y, w, d, sg)
      df = h * 3600 + min * 60 + s
      jd_adj, df_adj = df.divmod(Date::SECONDS_IN_DAY)
      new!(base.jd + jd_adj, df_adj, sg, of_sec)
    end

    #: (?Numeric) -> DateTime
    def now sg = Date::ITALY
      Time.now.to_datetime.new_start(sg)
    end

    #: (?Integer, ?Numeric, ?Numeric, ?Integer) -> DateTime
    def new! jd = 0, df = 0, sg = Date::ITALY, of = 0
      obj = allocate
      obj.send(:initialize_dt, jd, df, sg, of)
      obj
    end

    #: (?String, ?bool, ?Numeric) -> DateTime
    def parse str = "-4712-01-01T00:00:00+00:00", comp = true, sg = Date::ITALY
      elem = _parse(str, comp)
      raise Error, "invalid date" if elem.empty?
      y = elem[:year] || -4712
      m = elem[:mon] || 1
      d = elem[:mday] || 1
      hr = elem[:hour] || 0
      mn = elem[:min] || 0
      sc = (elem[:sec] || 0) + (elem[:sec_fraction] || 0)
      of = elem[:offset] || 0
      civil(y, m, d, hr, mn, sc, Rational(of, Date::SECONDS_IN_DAY), sg)
    end

    #: (?String, ?String, ?Numeric) -> DateTime
    def strptime str = "-4712-01-01T00:00:00+00:00", fmt = "%FT%T%z", sg = Date::ITALY
      elem = _strptime(str, fmt)
      raise Error, "invalid date" unless elem
      y = elem[:year] || -4712
      m = elem[:mon] || 1
      d = elem[:mday] || 1
      hr = elem[:hour] || 0
      mn = elem[:min] || 0
      sc = (elem[:sec] || 0) + (elem[:sec_fraction] || 0)
      of = elem[:offset] || 0
      civil(y, m, d, hr, mn, sc, Rational(of, Date::SECONDS_IN_DAY), sg)
    end

    #: (?String, ?Numeric) -> DateTime
    def iso8601 str = "-4712-01-01T00:00:00+00:00", sg = Date::ITALY
      parse(str, false, sg)
    end
    alias xmlschema iso8601
    alias rfc3339 iso8601

    #: (?String, ?Numeric) -> DateTime
    def rfc2822 str = "Mon, 1 Jan -4712 00:00:00 +0000", sg = Date::ITALY
      parse(str, false, sg)
    end
    alias rfc822 rfc2822

    #: (?String, ?Numeric) -> DateTime
    def httpdate str = "Mon, 01 Jan -4712 00:00:00 GMT", sg = Date::ITALY
      parse(str, false, sg)
    end

    #: (?String, ?Numeric) -> DateTime
    def jisx0301 str = "-4712-01-01T00:00:00+00:00", sg = Date::ITALY
      parse(str, false, sg)
    end

    private

    #: (Numeric | String) -> Integer
    def normalize_offset of
      case of
      when String
        d = zone_to_diff(of)
        raise Error, "invalid offset" unless d
        d
      when Numeric
        (of * Date::SECONDS_IN_DAY).to_i
      else
        raise TypeError, "expected numeric or string"
      end
    end
  end

  #: (Integer, Numeric, Numeric, Integer) -> void
  def initialize_dt jd, df, sg, of
    @jd = jd
    @df = df
    @sg = sg
    @of = of
  end
  private :initialize_dt

  #: () -> Integer
  def hour
    @df.to_i / 3600
  end

  #: () -> Integer
  def min
    (@df.to_i % 3600) / 60
  end
  alias minute min

  #: () -> Integer
  def sec
    @df.to_i % 60
  end
  alias second sec

  #: () -> Numeric
  def sec_fraction
    @df - @df.to_i
  end
  alias second_fraction sec_fraction

  #: () -> Rational
  def offset
    Rational(@of, SECONDS_IN_DAY)
  end

  #: (?(Numeric | String)) -> DateTime
  def new_offset of = 0
    new_of = self.class.send(:normalize_offset, of)
    total = @jd * SECONDS_IN_DAY + @df - @of + new_of
    new_jd, new_df = total.divmod(SECONDS_IN_DAY)
    self.class.new!(new_jd, new_df, @sg, new_of)
  end

  #: (?Numeric) -> DateTime
  def new_start sg = ITALY
    self.class.new!(@jd, @df, self.class.new_sg(sg), @of)
  end

  #: (Numeric) -> DateTime
  def + n
    raise TypeError, "expected numeric" unless n.is_a?(Numeric)
    case n
    when Integer
      self.class.new!(@jd + n, @df, @sg, @of)
    else
      total = @jd * SECONDS_IN_DAY + @df + (n * SECONDS_IN_DAY).to_r
      new_jd, new_df = total.divmod(SECONDS_IN_DAY)
      self.class.new!(new_jd, new_df, @sg, @of)
    end
  end

  #: (Numeric) -> DateTime
  def >> n
    raise TypeError, "expected numeric" unless n.is_a?(Numeric)
    y, m, d = self.class.jd_to_civil(@jd, @sg)
    total_m = (y * 12 + (m - 1)) + n.to_i
    ny, nm0 = total_m.divmod(12)
    nm = nm0 + 1
    last = self.class.send(:last_day_of_month, ny, nm, @sg)
    nd = d > last ? last : d
    self.class.new!(self.class.civil_to_jd(ny, nm, nd, @sg), @df, @sg, @of)
  end

  #: () -> String
  def to_s
    strftime("%FT%T%:z")
  end

  #: (?Integer) -> String
  def iso8601 n = 0
    if n > 0
      strftime("%FT%T.%#{n}N%:z")
    else
      to_s
    end
  end
  alias xmlschema iso8601
  alias rfc3339 iso8601

  #: (?String) -> String
  def strftime fmt = "%FT%T%:z"
    super(fmt)
  end

  #: () -> DateTime
  def to_datetime
    self
  end

  #: () -> Time
  def to_time
    epoch = (@jd - 2440588) * SECONDS_IN_DAY + @df - @of
    Time.at(epoch)
  end

  private

  #: () -> Integer
  def hour_val; hour; end
  #: () -> Integer
  def min_val; min; end
  #: () -> Integer
  def sec_val; sec; end
  #: () -> Numeric
  def sec_fraction_val; sec_fraction; end
end

class Time
  #: () -> Date
  def to_date
    days, = (to_i + utc_offset).divmod(Date::SECONDS_IN_DAY)
    Date.new!(2440588 + days, 0, Date::ITALY)
  end

  #: () -> DateTime
  def to_datetime
    of = utc_offset
    days, sec_of_day = (to_i + of).divmod(Date::SECONDS_IN_DAY)
    df = sec_of_day + Rational(nsec, 1_000_000_000)
    DateTime.new!(2440588 + days, df, Date::ITALY, of)
  end

  #: () -> Time
  def to_time
    self
  end
end
