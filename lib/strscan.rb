# frozen_string_literal: true

class StringScanner
  class Error < StandardError; end

  INSPECT_LENGTH = 5
  private_constant :INSPECT_LENGTH
  Version = "3.1.9"

  def self.must_C_version
    self
  end

  module FixedAnchor # :nodoc:
    def fixed_anchor?; true; end

    private

    def start_offset
      0
    end
  end
  private_constant :FixedAnchor

  def initialize str, _ = nil, fixed_anchor: false
    @str = String.try_convert(str) || raise(TypeError, "no implicit conversion of #{str.class} into String")
    @curr = 0
    @prev = 0
    clear_match_status
    extend(FixedAnchor) if fixed_anchor
  end

  def beginning_of_line?
    return if @curr > @str.bytesize
    return true if @curr == 0
    @str.getbyte(@curr - 1) == 10
  end
  alias :bol? :beginning_of_line?

  def captures
    return unless @matched
    md = materialize_match_data
    md ? md.captures : []
  end

  def charpos
    n = @curr < @str.bytesize ? @curr : @str.bytesize
    @str.byteslice(0, n).length
  end

  def check re
    strscan_do_scan_head(re) do |len|
      @str.byteslice(@prev, len)
    end
  end

  def check_until re
    strscan_do_scan(re) do |len|
      @str.byteslice(@prev, len)
    end
  end

  def concat str
    s = String.try_convert(str) || raise(TypeError, "no implicit conversion of #{str.class} into String")
    materialize_match_data if @matched && @match_data.nil? && @regex
    @str.concat s
    self
  end
  alias :<< :concat

  def eos?
    @curr >= @str.bytesize
  end

  def exist? re
    strscan_do_scan(re) { |len| len }
  end

  def fixed_anchor?; false; end

  def get_byte
    clear_match_status
    return if eos?
    @prev = @curr
    @curr += 1
    set_simple_match(@prev, @curr)
    @str.byteslice(@prev, 1)
  end

  def getch
    clear_match_status
    return if eos?
    str = @str.byteslice(@curr, s_restlen).chr
    @prev = @curr
    @curr += str.bytesize
    set_simple_match(@prev, @curr)
    str
  end

  def inspect
    if defined?(@str) && !@str.nil?
      if eos?
        "#<#{self.class} fin>"
      elsif @curr == 0
        "#<#{self.class} #{@curr}/#{@str.bytesize} @ #{inspect2.dump}>"
      else
        "#<#{self.class} #{@curr}/#{@str.bytesize} #{inspect1.dump} @ #{inspect2.dump}>"
      end
    else
      "#<#{self.class} (uninitialized)>"
    end
  end

  def integer_at i, base = 10
    str = self[i]
    return if str.nil? || str.empty?
    str.to_i(base)
  end

  def match? re
    strscan_do_scan_head(re) { |len| len }
  end

  def matched
    return unless @matched
    ensure_match_bounds
    extract_range(@match_beg, @match_end)
  end

  def matched?
    @matched ? true : false
  end

  def matched_size
    return unless @matched
    ensure_match_bounds
    return if @match_beg > @str.bytesize
    [@match_end, @str.bytesize].min - @match_beg
  end

  def named_captures
    return {} unless @matched && @regex
    md = materialize_match_data
    return {} unless md

    @regex.named_captures.transform_values do |nums|
      nums.inject(nil) { |value, num| md[num] || value }
    end
  end

  def peek len
    n = Integer.try_convert(len) || raise(TypeError, "no implicit conversion of #{len.class} into Integer")
    raise RangeError, "bignum too big to convert into `long'" if n > 0x7fff_ffff_ffff_ffff || n < -0x8000_0000_0000_0000
    raise ArgumentError, "negative string size (or size too big)" if n < 0
    return @str.byteslice(0, 0) if eos? || n == 0

    @str.byteslice(@curr, n)
  end

  def peek_byte
    return if eos?
    @str.getbyte(@curr)
  end

  def pos= i
    n = Integer.try_convert(i) || raise(TypeError, "no implicit conversion of #{i.class} into Integer")
    n += @str.bytesize if n < 0
    raise RangeError, "index out of range" if n < 0 || n > @str.bytesize
    @curr = n
  end
  alias :pointer= :pos=

  def pos
    @curr
  end
  alias :pointer :pos

  def post_match
    return unless @matched
    ensure_match_bounds
    extract_range(@match_end, @str.bytesize)
  end

  def pre_match
    return unless @matched
    ensure_match_bounds
    extract_range(0, @match_beg)
  end

  def reset
    @curr = 0
    clear_match_status
    self
  end

  def rest
    return @str.byteslice(0, 0) if eos?
    extract_range(@curr, @str.bytesize)
  end

  def rest?
    !eos?
  end

  def rest_size
    return 0 if eos?
    s_restlen
  end

  def scan re
    strscan_do_scan_head(re) do |len|
      succ
      @str.byteslice(@prev, len)
    end
  end

  def scan_byte
    clear_match_status
    return if eos?
    byte = @str.getbyte(@curr)
    @prev = @curr
    @curr += 1
    set_simple_match(@prev, @curr)
    byte
  end

  def scan_full re, advance_pointer, return_string
    strscan_do_scan_head(re) do |len|
      succ if advance_pointer
      return_string ? @str.byteslice(@prev, len) : len
    end
  end

  def scan_integer base: 10
    case base
    when 10
      scan_base10_integer
    when 16
      scan_base16_integer
    else
      raise ArgumentError, "Unsupported integer base: #{base.inspect}, expected 10 or 16"
    end
  end

  def scan_until re
    strscan_do_scan(re) do |len|
      succ
      @str.byteslice(@prev, len)
    end
  end

  def search_full re, advance_pointer, return_string
    strscan_do_scan(re) do |len|
      succ if advance_pointer
      return_string ? @str.byteslice(@prev, len) : len
    end
  end

  def size
    return unless @matched
    md = materialize_match_data
    md ? md.size : 1
  end

  def skip re
    strscan_do_scan_head(re) do |len|
      succ
      len
    end
  end

  def skip_until re
    strscan_do_scan(re) do |len|
      succ
      len
    end
  end

  def string
    @str
  end

  def string= str
    @str = String.try_convert(str) || raise(TypeError, "no implicit conversion of #{str.class} into String")
    @curr = 0
    @prev = 0
    clear_match_status
    @str
  end

  def terminate
    @curr = @str.bytesize
    clear_match_status
    self
  end

  def unscan
    unless @matched
      raise StringScanner::Error, "unscan failed: previous match record not exist"
    end

    @curr = @prev
    clear_match_status
    self
  end

  def values_at *args
    return unless @matched

    args.map { |x| self[x] }
  end

  def [] i
    return unless @matched

    if i.is_a?(Integer)
      if i == 0
        ensure_match_bounds
        return extract_range(@match_beg, @match_end)
      end
      md = materialize_match_data
      if md
        i += md.size if i < 0
        return nil if i < 0 || i >= md.size
        return md[i]
      end
      return extract_range(@match_beg, @match_end) if i == -1
      return nil
    elsif i.is_a?(Symbol) || i.is_a?(String)
      md = materialize_match_data
      return md[i] if md
      raise IndexError, "undefined group name reference: #{i}"
    else
      idx = Integer.try_convert(i) || raise(TypeError, "no implicit conversion of #{i.class} into Integer")
      self[idx]
    end
  end

  private

  attr_reader :curr
  alias :start_offset :curr

  def clear_match_status
    @matched = false
    @regex = nil
    @match_beg = nil
    @match_end = nil
    @match_data = nil
    @match_pos = nil
    @match_start = nil
    @match_anchored = nil
  end

  def set_simple_match beg_pos, end_pos
    @matched = end_pos
    @regex = nil
    @match_beg = beg_pos
    @match_end = end_pos
    @match_data = nil
    @match_pos = nil
    @match_start = nil
    @match_anchored = nil
  end

  def ensure_match_bounds
    return unless @match_beg.nil?
    md = materialize_match_data
    @match_beg, @match_end = md.byteoffset(0)
  end

  def materialize_match_data
    return @match_data if @match_data
    return nil unless @regex
    @match_data = @regex.match_at(@str, @match_pos, start: @match_start, anchored: @match_anchored)
    if @match_data && @match_beg.nil?
      @match_beg, @match_end = @match_data.byteoffset(0)
    end
    @match_data
  end

  def extract_range start, finish
    @str.byteslice(start, finish - start)
  end

  # byteindex raises if the offset splits a multibyte character
  def char_head?
    @str.byteindex("", @curr)
    true
  rescue IndexError
    false
  end

  def must_ascii_compat
    return if @str.encoding.ascii_compatible?
    raise Encoding::CompatibilityError, "ASCII incompatible encoding: #{@str.encoding}"
  end

  def digit? byte
    byte && byte >= 0x30 && byte <= 0x39 # 0-9
  end

  def xdigit? byte
    byte && (digit?(byte) ||
             (byte >= 0x41 && byte <= 0x46) || # A-F
             (byte >= 0x61 && byte <= 0x66))   # a-f
  end

  def sign? byte
    byte == 0x2B || byte == 0x2D # + -
  end

  def scan_base10_integer
    clear_match_status
    must_ascii_compat

    rest = s_restlen
    return if rest <= 0

    len = 0
    len += 1 if sign?(@str.getbyte(@curr))
    return unless digit?(@str.getbyte(@curr + len))

    len += 1 while len < rest && digit?(@str.getbyte(@curr + len))

    parse_integer 10, len
  end

  def scan_base16_integer
    clear_match_status
    must_ascii_compat

    rest = s_restlen
    return if rest <= 0

    len = 0
    len += 1 if sign?(@str.getbyte(@curr))

    if rest >= len + 3 &&
        @str.getbyte(@curr + len) == 0x30 && # 0
        @str.getbyte(@curr + len + 1) == 0x78 && # x
        xdigit?(@str.getbyte(@curr + len + 2))
      len += 2
    end

    return if len >= rest || !xdigit?(@str.getbyte(@curr + len))

    len += 1 while len < rest && xdigit?(@str.getbyte(@curr + len))

    parse_integer 16, len
  end

  def parse_integer base, len
    integer = @str.byteslice(@curr, len).to_i(base)
    @prev = @curr
    @curr += len
    set_simple_match(@prev, @curr)
    integer
  end

  def inspect1
    return "" if @curr == 0
    raw = @str.b
    if @curr > INSPECT_LENGTH
      "..." + raw.byteslice(@curr - INSPECT_LENGTH, INSPECT_LENGTH)
    else
      raw.byteslice(0, @curr)
    end
  end

  def inspect2
    return "" if eos?
    raw = @str.b
    len = raw.bytesize - @curr
    if len > INSPECT_LENGTH
      raw.byteslice(@curr, INSPECT_LENGTH) + "..."
    else
      raw.byteslice(@curr, len)
    end
  end

  def strscan_do_scan_head pattern
    clear_match_status

    return if @curr > @str.bytesize
    return unless char_head?

    if pattern.is_a?(Regexp)
      st = start_offset
      end_pos = pattern.match_at?(@str, @curr, start: st, anchored: true)
      return unless end_pos

      @regex = pattern
      @matched = end_pos
      @match_beg = @curr
      @match_end = end_pos
      @match_pos = @curr
      @match_start = st
      @match_anchored = true
    elsif pattern.is_a?(String)
      unless Encoding.compatible?(@str, pattern)
        raise Encoding::CompatibilityError, "incompatible encoding regexp match (#{pattern.encoding} regexp with #{@str.encoding} string)"
      end
      pat_len = pattern.bytesize
      return if @curr + pat_len > @str.bytesize
      return unless @str.byteslice(@curr, pat_len) == pattern

      set_simple_match(@curr, @curr + pat_len)
    else
      raise TypeError, "wrong argument type #{pattern.class} (expected Regexp or String)"
    end

    @prev = @curr
    yield last_match_length
  end

  def strscan_do_scan pattern
    clear_match_status

    return if @curr > @str.bytesize
    return unless char_head?

    if pattern.is_a?(Regexp)
      st = start_offset
      end_pos = pattern.match_at?(@str, @curr, start: st, anchored: false)
      return unless end_pos

      @regex = pattern
      @matched = end_pos
      @match_beg = nil
      @match_end = end_pos
      @match_pos = @curr
      @match_start = st
      @match_anchored = false
    elsif pattern.is_a?(String)
      pos = @str.byteindex(pattern, @curr)
      return unless pos

      set_simple_match(pos, pos + pattern.bytesize)
    else
      raise TypeError, "wrong argument type #{pattern.class} (expected Regexp or String)"
    end

    @prev = @curr
    yield last_match_length
  end

  def s_restlen
    @str.bytesize - @curr
  end

  def succ
    @curr = @matched
  end

  def last_match_length
    @matched - @prev
  end
end
