$/ = "\n"

class String
  # The natives in `src/string.zig`. `[]` and the match methods answer with a
  # String *or* nil and the regexp methods with whatever the block returned, so
  # they are left out until the lattice is asked a question they could settle.
  #
  # @rbs!
  #   def <=>: (untyped) -> Integer?
  #   def succ!: () -> self
  #   def []: (int, ?int) -> String?
  #         | (range[int?]) -> String?
  #         | (Regexp, ?MatchData::capture) -> String?
  #         | (String) -> String?
  #   def byteslice: (int, ?int) -> String?
  #                | (range[int?]) -> String?
  #   def <<: (string | Integer) -> self
  #   def to_i: (?int) -> Integer
  #   def upcase!: (*Symbol) -> self?
  #   def downcase!: (*Symbol) -> self?
  #   def capitalize!: (*Symbol) -> self?
  #   def swapcase!: (*Symbol) -> self?
  #   def =~: (untyped) -> untyped
  #   def match: (Regexp | string, ?int) ?{ (MatchData) -> untyped } -> untyped
  #   def match?: (Regexp | string, ?int) -> bool
  #   def freeze: () -> self
  #   def encoding: () -> Encoding
  #   def force_encoding: (encoding) -> self
  #   def valid_encoding?: () -> bool
  #   def ascii_only?: () -> bool
  #   def encode: (*untyped, **untyped) -> String
  #   def encode!: (*untyped, **untyped) -> self
  #   def length: () -> fix
  #   def size: () -> fix
  #   def bytesize: () -> fix
  #   def hash: () -> fix
  #   def ==: (untyped) -> bool
  #   def eql?: (untyped) -> bool
  #   def +: (String) -> String
  #   def %: (untyped) -> String
  #   def upcase: (*untyped) -> String
  #   def downcase: (*untyped) -> String
  #   def capitalize: (*untyped) -> String
  #   def swapcase: (*untyped) -> String
  #   def dup: () -> self
  #   def inspect: () -> String
  #   def dump: () -> String
  #   def +@: () -> String
  #   def -@: () -> String
  #   def dedup: () -> String
  #   def succ: () -> String
  #   def next: () -> String
  #   def chars: () -> Array
  #   def bytes: () -> Array
  #   def getbyte: (Integer) -> Integer?
  #   def to_sym: () -> Symbol
  #   def intern: () -> Symbol
  #   def ord: () -> fix

  # @frozen
  #: (untyped) -> String?
  def self.try_convert obj
    return obj if Primitive.rb_builtin_is_string(obj)
    return nil unless Primitive.rb_respond_to(obj, :to_str)
    res = obj.to_str
    unless res.nil? || Primitive.rb_builtin_is_string(res)
      raise TypeError, "can't convert #{obj.class} into String (#{obj.class}#to_str gives #{res.class})"
    end
    res
  end

  # @frozen
  #: () -> String
  def to_s
    Primitive.rb_obj_class(self).equal?(String) ? self : String.new(self)
  end
  alias to_str to_s

  # @frozen
  #: (?String, ?encoding: untyped, ?capacity: Integer?) -> void
  def initialize str = unspecified = true, encoding: nil, capacity: nil
    Primitive.coerce_to(capacity, :long) unless capacity.nil?
    replace(str) unless unspecified
    force_encoding(encoding) unless encoding.nil?
    self
  end

  # @frozen
  #: () -> String[:bin]
  def b
    out = Primitive.rb_str_new_capa(bytesize)
    Primitive.rb_str_append_raw(out, self)
    out.force_encoding(Encoding::BINARY)
  end

  # @frozen
  #: (*(string | Integer)) -> String
  def concat *args
    Primitive.rb_check_frozen(self)
    return self << args[0] if args.size == 1
    tmp = String.new(encoding: encoding)
    args.each { |arg| tmp << arg }
    Primitive.rb_str_buf_append(self, tmp)
  end

  # @frozen
  #: (Regexp | string, ?(string | Hash[untyped, untyped])) ?{ (String) -> _ToS } -> String
  def sub pattern, replacement = no_repl = true, &blk
    raise ArgumentError, "wrong number of arguments (given 1, expected 2)" if no_repl && blk.nil?
    subst(pattern, replacement, no_repl, blk, false, false) || String.new(self)
  end

  # @frozen
  #: (Regexp | string, ?(string | Hash[untyped, untyped])) ?{ (String) -> _ToS } -> (String | Enumerator)
  def gsub pattern, replacement = no_repl = true, &blk
    return to_enum(:gsub, pattern) if no_repl && blk.nil?
    subst(pattern, replacement, no_repl, blk, true, false) || String.new(self)
  end

  # @frozen
  #: (Regexp | string, ?(string | Hash[untyped, untyped])) ?{ (String) -> _ToS } -> String?
  def sub! pattern, replacement = no_repl = true, &blk
    raise ArgumentError, "wrong number of arguments (given 1, expected 2)" if no_repl && blk.nil?
    Primitive.rb_check_frozen(self)
    out = subst(pattern, replacement, no_repl, blk, false, true)
    out && replace(out)
  end

  # @frozen
  #: (Regexp | string, ?(string | Hash[untyped, untyped])) ?{ (String) -> _ToS } -> (String | Enumerator)?
  def gsub! pattern, replacement = no_repl = true, &blk
    return to_enum(:gsub!, pattern) if no_repl && blk.nil?
    Primitive.rb_check_frozen(self)
    out = subst(pattern, replacement, no_repl, blk, true, true)
    out && replace(out)
  end

  # @frozen
  #: (String) -> String
  def replace other
    Primitive.rb_check_frozen(self)
    other = Primitive.coerce_to(other, :str)
    return self if equal?(other)
    Primitive.rb_str_set_len(self, 0)
    force_encoding(other.encoding)
    self << other
  end

  alias initialize_copy replace

  # @frozen
  #: () ?{ (Integer) -> void } -> (Array[Integer] | String)
  def bytes &blk
    return each_byte(&blk) unless blk.nil?
    Primitive.rb_str_bytes(self)
  end

  # @frozen
  #: () ?{ (String) -> void } -> (Array[String] | String)
  def chars &blk
    return each_char(&blk) unless blk.nil?
    Primitive.rb_str_chars(self, false)
  end

  # @frozen
  #: () ?{ (String) -> void } -> (String | Enumerator)
  def each_char
    return to_enum(:each_char) { length } unless block_given?
    off = 0
    n = bytesize
    while off < n
      c = Primitive.rb_builtin_str_char_at_byte(self, off, false)
      yield c
      off = off + c.bytesize
    end
    self
  end

  # @frozen
  #: () ?{ (String) -> void } -> (Array[String] | String)
  def grapheme_clusters &blk
    return each_grapheme_cluster(&blk) unless blk.nil?
    Primitive.rb_str_chars(self, true)
  end

  # @frozen
  #: () ?{ (String) -> void } -> (String | Enumerator)
  def each_grapheme_cluster
    return to_enum(:each_grapheme_cluster) { encoding == Encoding::UTF_8 ? Primitive.rb_str_chars(self, true).size : length } unless block_given?
    snap = frozen? ? self : dup
    off = 0
    n = snap.bytesize
    while off < n
      c = Primitive.rb_builtin_str_char_at_byte(snap, off, true)
      yield c
      off = off + c.bytesize
    end
    self
  end

  # @frozen
  #: (?String?, ?chomp: boolish) ?{ (String) -> void } -> (Array | String)
  def lines sep = $/, chomp: false, &blk
    return each_line(sep, chomp: chomp, &blk) unless blk.nil?
    out = []
    each_line(sep, chomp: chomp) { |line| out << line }
    out
  end

  # Each line ends after `sep`. nil yields the whole string, and "" splits it into
  # paragraphs: the blank lines after the first one are skipped, though a run that
  # starts the string stays in its first paragraph.
  # @frozen
  #: (?String?, ?chomp: boolish) ?{ (String) -> void } -> (String | Enumerator)
  def each_line sep = $/, chomp: false
    return to_enum(:each_line, sep, chomp: chomp) unless block_given?
    if sep.nil?
      yield self
      return self
    end
    sep = Primitive.coerce_to(sep, :str)
    snap = frozen? ? self : String.new(self)
    len = snap.bytesize
    if sep.empty?
      start = 0
      at = 0
      eol = nil
      while at < len
        # `cut` drops the newline ending the paragraph under chomp; `step` is the
        # second newline, the one that ended it, when one did.
        cut = 0
        step = 0
        while at < len
          cr = (snap.getbyte(at) == 13 && at + 1 < len) ? 1 : 0
          if snap.getbyte(at + cr) == 10
            step = cr + 1
            break if eol == at
            at += step
            unless start.nil?
              eol = at
              cut = -step
            end
          else
            start = at if start.nil?
            at += cr + 1
          end
          step = 0
        end
        break if start.nil?
        cut = 0 if step == 0
        yield snap.byteslice(start, at - start + (chomp ? cut : step))
        start = nil
        eol = nil
      end
      return self
    end

    newline = sep == "\n"
    start = 0
    while start < len
      hit = Primitive.rb_str_index(snap, sep, start)
      break if hit.nil?
      stop = hit + sep.bytesize
      last = stop
      if chomp
        if newline
          last -= 1
          last -= 1 if last > start && snap.getbyte(last - 1) == 13
        else
          last = hit
        end
      end
      yield snap.byteslice(start, last - start)
      start = stop
    end
    yield snap.byteslice(start, len - start) if start < len
    self
  end

  # @frozen
  #: (String, ?offset: Integer) ?{ (untyped) -> void } -> Array[untyped]?
  def unpack fmt, offset: 0, &blk
    values = Primitive.rb_str_unpack(self, fmt, Primitive.coerce_to(offset, :long), false)
    return values unless blk
    values.each(&blk)
    nil
  end

  # @frozen
  #: (String, ?offset: Integer) -> untyped
  def unpack1 fmt, offset: 0
    Primitive.rb_str_unpack(self, fmt, Primitive.coerce_to(offset, :long), true)
  end

  # @frozen
  #: (Integer) -> String
  def * times
    # A long is 64 bits, wider than a Fixnum.
    n = if times.is_a?(Integer) && times.between?(-0x8000_0000_0000_0000, 0x7fff_ffff_ffff_ffff)
      times
    else
      Primitive.coerce_to(times, :long)
    end
    raise ArgumentError, "negative argument" if n < 0
    len = bytesize
    raise ArgumentError, "argument too big" if n > 0 && len > 0x7fff_ffff_ffff_ffff / n
    total = len * n
    out = Primitive.rb_str_new_capa(total)
    out.force_encoding(encoding)
    return out if total == 0
    Primitive.rb_str_buf_append(out, self)
    bit = 1 << (n.bit_length - 1)
    while (bit >>= 1) > 0
      Primitive.rb_str_buf_append(out, out)
      Primitive.rb_str_buf_append(out, self) if (n & bit) != 0
    end
    out
  end

  # @frozen
  #: (Integer, ?String) -> String
  def ljust width, padstr = " "
    width = Primitive.coerce_to(width, :long)
    padstr = Primitive.coerce_to(padstr, :str)
    raise ArgumentError, "zero width padding" if padstr.empty?
    need = width - length
    return String.new(self) if need <= 0
    plen = padstr.length
    reps = need / plen
    rem = need % plen
    tail = rem > 0 ? padstr[0...rem] : nil
    cap = bytesize + reps * padstr.bytesize + (tail ? tail.bytesize : 0)
    out = Primitive.rb_str_new_capa(cap)
    out.force_encoding(encoding)
    Primitive.rb_str_buf_append(out, self)
    Primitive.rb_str_buf_append(out, padstr * reps) if reps > 0
    Primitive.rb_str_buf_append(out, tail) if tail
    out
  end

  # @frozen
  #: (Integer, ?String) -> String
  def rjust width, padstr = " "
    width = Primitive.coerce_to(width, :long)
    padstr = Primitive.coerce_to(padstr, :str)
    raise ArgumentError, "zero width padding" if padstr.empty?
    need = width - length
    return String.new(self) if need <= 0
    plen = padstr.length
    reps = need / plen
    rem = need % plen
    tail = rem > 0 ? padstr[0...rem] : nil
    cap = bytesize + reps * padstr.bytesize + (tail ? tail.bytesize : 0)
    out = Primitive.rb_str_new_capa(cap)
    out.force_encoding(encoding)
    Primitive.rb_str_buf_append(out, padstr * reps) if reps > 0
    Primitive.rb_str_buf_append(out, tail) if tail
    Primitive.rb_str_buf_append(out, self)
  end

  # @frozen
  #: (*untyped) -> String
  def []= *args
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 2..3)" unless args.size == 2 || args.size == 3
    Primitive.rb_check_frozen(self)
    if args[0].is_a?(Regexp)
      m = args[0].match(self)
      raise IndexError, "regexp not matched" if m.nil?
      nth = 0
      if args.size == 3
        nth = args[1]
        nth = Primitive.coerce_to(nth, :long) unless nth.is_a?(String) || nth.is_a?(Symbol)
      end
      if nth.is_a?(Integer)
        n = m.size
        raise IndexError, "index #{nth} out of regexp" if nth >= n || (nth < 0 && -nth >= n)
        nth += n if nth < 0
      end
      head, stop = m.byteoffset(nth)
      raise IndexError, "regexp group #{nth} not matched" if head.nil?
      value = Primitive.coerce_to(args.last, :str)
      splice_bytes head, stop - head, value
      return value
    end

    value = Primitive.coerce_to(args.pop, :str)
    len = length

    if args.size == 2
      start = Primitive.coerce_to(args[0], :long)
      count = Primitive.coerce_to(args[1], :long)
      raise IndexError, "negative length #{count}" if count < 0
      start += len if start < 0
      raise IndexError, "index #{args[0]} out of string" if start < 0 || start > len
    elsif args[0].is_a?(Range)
      range = args[0]
      start = range.begin.nil? ? 0 : Primitive.coerce_to(range.begin, :long)
      stop = range.end.nil? ? len : Primitive.coerce_to(range.end, :long)
      start += len if start < 0
      if start < 0 || start > len
        b = range.begin.nil? ? "" : range.begin.inspect
        e = range.end.nil? ? "" : range.end.inspect
        raise RangeError, "#{b}#{range.exclude_end? ? "..." : ".."}#{e} out of range"
      end
      stop += len if stop < 0
      stop += 1 unless range.end.nil? || range.exclude_end?
      count = stop - start
      count = 0 if count < 0
    elsif Primitive.rb_builtin_is_string(args[0])
      start = index(args[0])
      raise IndexError, "string not matched" if start.nil?
      count = args[0].length
    else
      start = Primitive.coerce_to(args[0], :long)
      start += len if start < 0
      # The end itself is a place to put a character: it appends.
      raise IndexError, "index #{args[0]} out of string" if start < 0 || start > len
      count = 1
    end
    count = len - start if count > len - start

    splice_bytes self[0, start].bytesize, self[start, count].bytesize, value
    value
  end

  # @frozen
  #: (Integer, String) -> self
  def insert index, other
    Primitive.rb_check_frozen(self)
    idx = Primitive.coerce_to(index, :long)
    str = Primitive.coerce_to(other, :str)
    len = length
    idx += len + 1 if idx < 0
    raise IndexError, "index #{index} out of string" if idx < 0 || idx > len
    self[idx, 0] = str
    self
  end

  # @frozen
  #: () -> bool
  def empty?
    bytesize == 0
  end

  # @frozen
  #: (String | Regexp, ?Integer) -> Integer?
  def index substr, offset = 0
    len = length
    pos = Primitive.coerce_to(offset, :long)
    pos += len if pos < 0
    if substr.is_a?(Regexp)
      if pos < 0 || pos > len
        Primitive.rb_backref_set(nil)
        return nil
      end
      m = substr.match(self, pos)
      m ? m.begin(0) : nil
    else
      return nil if pos < 0 || pos > len
      sub = Primitive.coerce_to(substr, :str)
      byte_pos = pos == 0 ? 0 : self[0, pos].bytesize
      hit = Primitive.rb_str_index(self, sub, byte_pos)
      hit.nil? ? nil : byteslice(0, hit).length
    end
  end

  # @frozen
  #: (String | Regexp, ?Integer) -> Integer?
  def rindex substr, offset = length
    len = length
    pos = Primitive.coerce_to(offset, :long)
    pos += len if pos < 0
    pos = len if pos > len
    if substr.is_a?(Regexp)
      Primitive.rb_reg_rindex(substr, self, pos)
    else
      sub = Primitive.coerce_to(substr, :str)
      return nil if pos < 0
      Primitive.rb_str_rindex(self, sub, pos)
    end
  end

  # @frozen
  #: (String | Regexp, ?untyped) -> Integer?
  def byteindex substr, offset = 0
    sub = substr.is_a?(Regexp) ? substr : Primitive.coerce_to(substr, :str)
    bs = bytesize
    pos = Primitive.coerce_to(offset, :long)
    pos += bs if pos < 0
    return nil if pos < 0 || pos > bs
    Primitive.rb_str_check_byte_boundary(self, pos)
    if sub.is_a?(Regexp)
      Primitive.rb_reg_byteindex(sub, self, pos)
    else
      Primitive.rb_str_index(self, sub, pos)
    end
  end

  # @frozen
  #: (String | Regexp, ?untyped) -> Integer?
  def byterindex substr, offset = bytesize
    sub = substr.is_a?(Regexp) ? substr : Primitive.coerce_to(substr, :str)
    bs = bytesize
    pos = Primitive.coerce_to(offset, :long)
    pos += bs if pos < 0
    return nil if pos < 0
    pos = bs if pos > bs
    Primitive.rb_str_check_byte_boundary(self, pos)
    if sub.is_a?(Regexp)
      Primitive.rb_reg_byterindex(sub, self, pos)
    else
      Primitive.rb_str_byterindex(self, sub, pos)
    end
  end

  # @frozen
  #: (String) -> bool
  def include? other
    !Primitive.rb_str_index(self, Primitive.coerce_to(other, :str), 0).nil?
  end

  # @frozen
  #: (*untyped) -> bool
  def start_with? *prefixes
    i = 0
    while i < prefixes.size
      prefix = prefixes[i]
      if prefix.is_a?(Regexp)
        return true if Primitive.rb_reg_start_with_p(prefix, self)
      elsif Primitive.rb_str_affix_p(self, Primitive.coerce_to(prefix, :str), false)
        return true
      end
      i = i.saturating_succ
    end
    false
  end

  # @overload
  def start_with? prefix
    if prefix.is_a?(Regexp)
      Primitive.rb_reg_start_with_p(prefix, self)
    else
      Primitive.rb_str_affix_p(self, Primitive.coerce_to(prefix, :str), false)
    end
  end

  # @frozen
  #: (*untyped) -> bool
  def end_with? *suffixes
    i = 0
    while i < suffixes.size
      return true if Primitive.rb_str_affix_p(self, Primitive.coerce_to(suffixes[i], :str), true)
      i = i.saturating_succ
    end
    false
  end

  # @overload
  def end_with? suffix
    Primitive.rb_str_affix_p(self, Primitive.coerce_to(suffix, :str), true)
  end

  # @frozen
  #: (String) -> String
  def delete_prefix prefix
    prefix = Primitive.coerce_to(prefix, :str)
    if Primitive.rb_str_affix_p(self, prefix, false)
      byteslice(prefix.bytesize, bytesize - prefix.bytesize)
    else
      dup
    end
  end

  # @frozen
  #: (String) -> String?
  def delete_prefix! prefix
    Primitive.rb_check_frozen(self)
    prefix = Primitive.coerce_to(prefix, :str)
    return nil if prefix.empty?
    if Primitive.rb_str_affix_p(self, prefix, false)
      replace(byteslice(prefix.bytesize, bytesize - prefix.bytesize))
    else
      nil
    end
  end

  # @frozen
  #: (String) -> String
  def delete_suffix suffix
    suffix = Primitive.coerce_to(suffix, :str)
    if Primitive.rb_str_affix_p(self, suffix, true)
      byteslice(0, bytesize - suffix.bytesize)
    else
      dup
    end
  end

  # @frozen
  #: (String) -> String?
  def delete_suffix! suffix
    Primitive.rb_check_frozen(self)
    suffix = Primitive.coerce_to(suffix, :str)
    return nil if suffix.empty?
    if Primitive.rb_str_affix_p(self, suffix, true)
      replace(byteslice(0, bytesize - suffix.bytesize))
    else
      nil
    end
  end

  # @frozen
  #: () -> self
  def clear
    replace("")
  end

  # @frozen
  #: () -> String
  def chr
    empty? ? "" : self[0]
  end

  alias slice []

  # @frozen
  #: (Integer | Range[Integer?] | Regexp | String, ?(Integer | String)) -> String?
  def slice! *args
    Primitive.rb_check_frozen(self)
    res = slice(*args)
    return nil if res.nil?
    self[*args] = byteslice(0, 0)
    res
  end

  # @frozen
  #: () ?{ (Integer) -> void } -> (self | Enumerator)
  def each_byte
    return to_enum(:each_byte) { bytesize } unless block_given?
    i = 0
    while i < bytesize
      yield getbyte(i)
      i = i.saturating_succ
    end
    self
  end

  # @frozen
  #: () -> String
  def reverse
    return String.new(self) if bytesize <= 1
    out = Primitive.rb_str_new_capa(bytesize)
    out.force_encoding(encoding)
    cs = chars
    i = cs.length - 1
    while i >= 0
      Primitive.rb_str_buf_append(out, cs[i])
      i -= 1
    end
    out
  end

  # @frozen
  #: () -> self
  def reverse!
    Primitive.rb_check_frozen(self)
    replace(reverse)
  end

  # @frozen
  #: () -> String
  def chop
    str = String.new(self)
    str.chop!
    str
  end

  # @frozen
  #: () -> String?
  def chop!
    Primitive.rb_check_frozen(self)
    return nil if empty?
    n = bytesize
    if n >= 2 && getbyte(n - 2) == 13 && getbyte(n - 1) == 10
      replace(byteslice(0, n - 2))
    else
      last_len = self[-1].bytesize
      replace(byteslice(0, n - last_len))
    end
  end

  # @frozen
  #: (Integer, ?String) -> String
  def center width, padstr = " "
    width = Primitive.coerce_to(width, :long)
    padstr = Primitive.coerce_to(padstr, :str)
    raise ArgumentError, "zero width padding" if padstr.empty?
    len = length
    return String.new(self) if width <= len
    total = width - len
    left = total / 2
    right = total - left
    pad_len = padstr.length
    lreps = left / pad_len
    lrem = left % pad_len
    ltail = lrem > 0 ? padstr[0, lrem] : nil
    rreps = right / pad_len
    rrem = right % pad_len
    rtail = rrem > 0 ? padstr[0, rrem] : nil
    cap = bytesize + (lreps + rreps) * padstr.bytesize + (ltail ? ltail.bytesize : 0) + (rtail ? rtail.bytesize : 0)
    out = Primitive.rb_str_new_capa(cap)
    out.force_encoding(encoding)
    Primitive.rb_str_buf_append(out, padstr * lreps) if lreps > 0
    Primitive.rb_str_buf_append(out, ltail) if ltail
    Primitive.rb_str_buf_append(out, self)
    Primitive.rb_str_buf_append(out, padstr * rreps) if rreps > 0
    Primitive.rb_str_buf_append(out, rtail) if rtail
    out
  end

  # @frozen
  #: (*String) -> self
  def prepend *strs
    Primitive.rb_check_frozen(self)
    return self if strs.empty?
    prefix = byteslice(0, 0)
    strs.each { |s| prefix << Primitive.coerce_to(s, :str) }
    insert(0, prefix)
  end

  # @frozen
  #: (String | Regexp) -> [String, String, String]
  def partition sep
    if sep.is_a?(Regexp)
      m = sep.match(self)
      return [m.pre_match, m[0], m.post_match] if m
      return [String.new(self), "", ""]
    end
    sep = Primitive.coerce_to(sep, :str)
    idx = index(sep)
    return [String.new(self), "", ""] unless idx
    [self[0, idx], self[idx, sep.length], self[idx + sep.length, length - idx - sep.length]]
  end

  # @frozen
  #: (String | Regexp) -> [String, String, String]
  def rpartition sep
    if sep.is_a?(Regexp)
      m = Primitive.rb_reg_rindex_match(sep, self, length)
      return [m.pre_match, m[0], m.post_match] if m
      return ["", "", String.new(self)]
    end
    sep = Primitive.coerce_to(sep, :str)
    idx = rindex(sep)
    return ["", "", String.new(self)] unless idx
    [self[0, idx], self[idx, sep.length], self[idx + sep.length, length - idx - sep.length]]
  end

  # @frozen
  #: (int, int) -> Integer
  def setbyte index, byte
    i = Primitive.coerce_to(index, :long)
    b = Primitive.coerce_to(byte, :long)
    Primitive.rb_check_frozen(self)
    n = bytesize
    j = i < 0 ? i + n : i
    raise IndexError, "index #{i} out of string" if j < 0 || j >= n
    tail = byteslice(j + 1, n - j - 1)
    Primitive.rb_str_set_len(self, j)
    Primitive.rb_str_append_raw(self, (b & 0xff).chr)
    Primitive.rb_str_append_raw(self, tail)
    b
  end

  # @frozen
  #: (?int) -> Integer
  def sum bits = 16
    bits = Primitive.coerce_to(bits, :long)
    total = 0
    each_byte { |b| total += b }
    bits > 0 ? total & ((1 << bits) - 1) : total
  end

  # @frozen
  #: (int, ?lsb_first: bool) -> Integer?
  def bit_get offset, lsb_first: true
    lsb = bit_lsb_first(lsb_first)
    i = bit_offset(offset)
    return nil if i >= bytesize * 8
    Primitive.rb_str_bit_region(self, i, 1, lsb, 0)
  end

  # @frozen
  #: (int, ?lsb_first: bool) -> bool?
  def bit_set? offset, lsb_first: true
    bit = bit_get(offset, lsb_first: lsb_first)
    bit.nil? ? nil : bit == 1
  end

  # @frozen
  #: (int | Range[int?], ?int, ?lsb_first: bool) -> String
  def bit_set target, length = omitted = true, lsb_first: true
    bit_mutate 1, target, length, !omitted, lsb_first
  end

  # @frozen
  #: (int | Range[int?], ?int, ?lsb_first: bool) -> String
  def bit_clear target, length = omitted = true, lsb_first: true
    bit_mutate 2, target, length, !omitted, lsb_first
  end

  # @frozen
  #: (int | Range[int?], ?int, ?lsb_first: bool) -> String
  def bit_flip target, length = omitted = true, lsb_first: true
    bit_mutate 3, target, length, !omitted, lsb_first
  end

  # @frozen
  #: (?(int | Range[int?]), ?int, ?lsb_first: bool) -> Integer
  def bit_count target = no_target = true, length = no_length = true, lsb_first: true
    lsb = bit_lsb_first(lsb_first)
    total = bytesize * 8
    return Primitive.rb_str_bit_region(self, 0, total, lsb, 0) if no_target

    if target.is_a?(Range)
      raise ArgumentError, "bit length not allowed with a Range" unless no_length
      beg, len = bit_range(target)
      return 0 if beg > total
    else
      raise ArgumentError, "no bit length given" if no_length
      beg = bit_offset(target)
      len = bit_length(length)
      return 0 if beg >= total
    end
    len = total - beg if len > total - beg
    Primitive.rb_str_bit_region(self, beg, len, lsb, 0)
  end

  # @frozen
  #: () -> String
  def bitwise_not
    Primitive.rb_str_bitwise(b, nil, 0)
  end

  # @frozen
  #: () -> String
  def bitwise_not!
    Primitive.rb_check_frozen(self)
    Primitive.rb_str_bitwise(self, nil, 0)
  end

  # @frozen
  #: (string) -> String
  def bitwise_and other
    Primitive.rb_str_bitwise(b, bitwise_operand(other), 1)
  end

  # @frozen
  #: (string) -> String
  def bitwise_and! other
    other = bitwise_operand(other)
    Primitive.rb_check_frozen(self)
    Primitive.rb_str_bitwise(self, other, 1)
  end

  # @frozen
  #: (string) -> String
  def bitwise_or other
    Primitive.rb_str_bitwise(b, bitwise_operand(other), 2)
  end

  # @frozen
  #: (string) -> String
  def bitwise_or! other
    other = bitwise_operand(other)
    Primitive.rb_check_frozen(self)
    Primitive.rb_str_bitwise(self, other, 2)
  end

  # @frozen
  #: (string) -> String
  def bitwise_xor other
    Primitive.rb_str_bitwise(b, bitwise_operand(other), 3)
  end

  # @frozen
  #: (string) -> String
  def bitwise_xor! other
    other = bitwise_operand(other)
    Primitive.rb_check_frozen(self)
    Primitive.rb_str_bitwise(self, other, 3)
  end

  # @frozen
  #: (String, ?boolish) ?{ (String) -> void } -> (String | Enumerator)
  def upto last, exclusive = false
    last = Primitive.coerce_to(last, :str)
    return to_enum(:upto, last, exclusive) unless block_given?

    enc = Encoding.compatible?(self, last)
    raise Encoding::CompatibilityError, "incompatible character encodings: #{encoding} and #{last.encoding}" unless enc

    if bytesize == 1 && last.bytesize == 1 && ascii_only? && last.ascii_only?
      c = getbyte(0)
      e = last.getbyte(0)
      e -= 1 if exclusive
      while c <= e
        yield c.chr.force_encoding(enc)
        c += 1
      end
    elsif /\A\d+\z/.match?(self) && /\A\d+\z/.match?(last)
      width = bytesize
      e = last.to_i
      e -= 1 if exclusive
      i = to_i
      while i <= e
        yield i.to_s.rjust(width, "0")
        i += 1
      end
    else
      n = self <=> last
      return self if n > 0 || (exclusive && n == 0)

      after_end = last.succ
      current = String.new(self)
      until current == after_end
        succ = exclusive || current != last ? current.succ : nil
        yield current
        break if succ.nil?
        current = succ
        break if exclusive && current == last
        break if current.length > last.length || current.empty?
      end
    end
    self
  end

  # @frozen
  #: (?String?) ?{ (String) -> String } -> String
  def scrub repl = nil, &blk
    runs = Primitive.rb_str_invalid_runs(self)
    return String.new(self) if runs.nil?
    unless repl.nil?
      repl = Primitive.coerce_to(repl, :str)
      raise ArgumentError, "replacement must be valid byte sequence '#{repl.inspect[1..-2]}'" unless repl.valid_encoding?
    end
    repl = "�" if repl.nil? && blk.nil?

    out = "".b
    pos = 0
    i = 0
    while i < runs.length
      off = runs[i]
      len = runs[i + 1]
      Primitive.rb_str_append_raw(out, byteslice(pos, off - pos))
      Primitive.rb_str_append_raw(out, blk.nil? ? repl : Primitive.coerce_to(blk.call(byteslice(off, len)), :str))
      pos = off + len
      i += 2
    end
    Primitive.rb_str_append_raw(out, byteslice(pos, bytesize - pos))
    out.force_encoding(encoding)
  end

  # @frozen
  #: (?String?) ?{ (String) -> String } -> self
  def scrub! repl = nil, &blk
    return self if Primitive.rb_str_invalid_runs(self).nil?
    replace(scrub(repl, &blk))
  end

  # @frozen
  #: () -> String
  def undump
    raise RuntimeError, "non-ASCII character detected" unless ascii_only?
    raise RuntimeError, "string contains null byte" if include?("\0")
    invalid = "invalid dumped string; not wrapped with '\"' nor '\"...\".force_encoding(\"...\")' form"
    n = bytesize
    raise RuntimeError, invalid if n < 2 || getbyte(0) != 34

    out = "".b
    enc = encoding
    utf8 = false
    binary = false
    i = 1
    while true
      raise RuntimeError, "unterminated dumped string" if i >= n
      b = getbyte(i)
      if b == 34
        i += 1
        break if i == n
        rest = byteslice(i, n - i)
        rest = rest.byteslice(4, rest.bytesize - 4) if rest.bytesize > 4 && rest.start_with?(".dup")
        m = /\A\.force_encoding\("([^"]*)"\)\z/.match(rest)
        raise RuntimeError, invalid if m.nil?
        raise RuntimeError, "dumped string contained Unicode escape but used force_encoding" if utf8
        begin
          enc = Encoding.find(m[1])
        rescue ArgumentError
          raise RuntimeError, "dumped string has unknown encoding name"
        end
        break
      end

      if b != 92
        Primitive.rb_str_append_raw(out, b.chr)
        i += 1
        next
      end
      i += 1
      raise RuntimeError, "invalid escape" if i >= n
      c = getbyte(i)
      i += 1
      case c
      when 92, 34, 35
        Primitive.rb_str_append_raw(out, c.chr)
      when 110 then Primitive.rb_str_append_raw(out, "\n")
      when 114 then Primitive.rb_str_append_raw(out, "\r")
      when 116 then Primitive.rb_str_append_raw(out, "\t")
      when 102 then Primitive.rb_str_append_raw(out, "\f")
      when 118 then Primitive.rb_str_append_raw(out, "\v")
      when 98 then Primitive.rb_str_append_raw(out, "\b")
      when 97 then Primitive.rb_str_append_raw(out, "\a")
      when 101 then Primitive.rb_str_append_raw(out, "\e")
      when 117
        raise RuntimeError, "hex escape and Unicode escape are mixed" if binary
        utf8 = true
        raise RuntimeError, "invalid Unicode escape" if i >= n
        if getbyte(i) == 123
          i += 1
          while true
            raise RuntimeError, "unterminated Unicode escape" if i >= n
            d = getbyte(i)
            if d == 125
              i += 1
              break
            end
            if d == 32 || (d >= 9 && d <= 13)
              i += 1
              next
            end
            hex = /\A\h*/.match(byteslice(i, n - i))[0]
            raise RuntimeError, "invalid Unicode escape" if hex.empty? || hex.length > 6
            i += hex.length
            Primitive.rb_str_append_raw(out, undump_codepoint(hex.to_i(16)))
          end
        else
          hex = /\A\h{0,4}/.match(byteslice(i, n - i))[0]
          raise RuntimeError, "invalid Unicode escape" unless hex.length == 4
          i += 4
          Primitive.rb_str_append_raw(out, undump_codepoint(hex.to_i(16)))
        end
      when 120
        raise RuntimeError, "invalid hex escape" if i >= n
        hex = /\A\h{0,2}/.match(byteslice(i, n - i))[0]
        raise RuntimeError, "invalid hex escape" unless hex.length == 2
        i += 2
        byte = hex.to_i(16)
        if byte >= 0x80
          raise RuntimeError, "hex escape and Unicode escape are mixed" if utf8
          binary = true
        end
        Primitive.rb_str_append_raw(out, byte.chr)
      else
        Primitive.rb_str_append_raw(out, "\\")
        Primitive.rb_str_append_raw(out, c.chr)
      end
    end
    out.force_encoding(utf8 ? Encoding::UTF_8 : enc)
  end

  # @frozen
  #: (?(Regexp | String)?, ?int) ?{ (String) -> void } -> (Array[String] | String)
  def split pattern = nil, limit = 0, &blk
    lim = Primitive.coerce_to(limit, :long)
    raise RangeError, "integer #{lim} too big to convert to 'int'" if lim > 2147483647
    raise RangeError, "integer #{lim} too small to convert to 'int'" if lim < -2147483648
    pattern = Primitive.coerce_to(pattern, :str) unless pattern.nil? || pattern.is_a?(Regexp)
    raise ArgumentError, "invalid byte sequence in #{encoding}" unless valid_encoding?
    if !pattern.nil? && !pattern.is_a?(Regexp) && !pattern.valid_encoding?
      raise ArgumentError, "invalid byte sequence in #{pattern.encoding}"
    end
    parts = if lim == 1
      empty? ? [] : [String.new(self)]
    else
      Primitive.rb_str_split(self, pattern, lim)
    end
    return parts if blk.nil?
    parts.each { |part| blk.call(part) }
    self
  end

  # Each match lands in the caller's `$~` as it is yielded, and the last one stays.
  # @frozen
  #: (Regexp | String) ?{ (untyped) -> void } -> (Array | String)
  def scan pattern, &blk
    pattern = Primitive.coerce_to(pattern, :str) unless pattern.is_a?(Regexp)
    return Primitive.rb_str_scan(self, pattern) if blk.nil?
    pat = pattern.is_a?(Regexp) ? pattern : Regexp.new(Regexp.escape(pattern))
    last = nil
    pos = 0
    src = match_subject
    while (m = pat.match(src, pos))
      last = m
      blk.call(m.size == 1 ? m[0] : m.captures)
      Primitive.rb_backref_set(m)
      b = m.begin(0)
      pos = m.end(0)
      if b == pos
        break if pos >= length
        pos += 1
      end
    end
    raise RuntimeError, "string modified" unless src.equal?(self) || src == self
    Primitive.rb_backref_set(last)
    self
  end

  # @frozen
  #: (String, String) -> String
  def tr from, to
    Primitive.rb_str_tr(self, Primitive.coerce_to(from, :str), Primitive.coerce_to(to, :str), false) || String.new(self)
  end

  # @frozen
  #: (String, String) -> String?
  def tr! from, to
    from = Primitive.coerce_to(from, :str)
    to = Primitive.coerce_to(to, :str)
    Primitive.rb_check_frozen(self)
    s = Primitive.rb_str_tr(self, from, to, false)
    s && replace(s)
  end

  # @frozen
  #: (String, String) -> String
  def tr_s from, to
    Primitive.rb_str_tr(self, Primitive.coerce_to(from, :str), Primitive.coerce_to(to, :str), true) || String.new(self)
  end

  # @frozen
  #: (String, String) -> String?
  def tr_s! from, to
    from = Primitive.coerce_to(from, :str)
    to = Primitive.coerce_to(to, :str)
    Primitive.rb_check_frozen(self)
    s = Primitive.rb_str_tr(self, from, to, true)
    s && replace(s)
  end

  # @frozen
  #: (*String) -> String
  def delete *sets
    raise ArgumentError, "wrong number of arguments (given 0, expected 1+)" if sets.empty?
    Primitive.rb_str_tr_sets(self, sets.map { |s| Primitive.coerce_to(s, :str) }, false) || String.new(self)
  end

  # @frozen
  #: (*String) -> String?
  def delete! *sets
    raise ArgumentError, "wrong number of arguments (given 0, expected 1+)" if sets.empty?
    sets = sets.map { |s| Primitive.coerce_to(s, :str) }
    Primitive.rb_check_frozen(self)
    s = Primitive.rb_str_tr_sets(self, sets, false)
    s && replace(s)
  end

  # @frozen
  #: (*String) -> String
  def squeeze *sets
    Primitive.rb_str_tr_sets(self, sets.map { |s| Primitive.coerce_to(s, :str) }, true) || String.new(self)
  end

  # @frozen
  #: (*String) -> String?
  def squeeze! *sets
    sets = sets.map { |s| Primitive.coerce_to(s, :str) }
    Primitive.rb_check_frozen(self)
    s = Primitive.rb_str_tr_sets(self, sets, true)
    s && replace(s)
  end

  # @frozen
  #: (*String) -> Integer
  def count *selectors
    raise ArgumentError, "wrong number of arguments (given 0, expected 1+)" if selectors.empty?
    parsed = selectors.map do |sel|
      s = Primitive.coerce_to(sel, :str)
      raise Encoding::CompatibilityError, "incompatible character encodings: #{encoding} and #{s.encoding}" unless Encoding.compatible?(self, s)
      parse_char_selector(s)
    end
    n = 0
    each_char do |ch|
      n += 1 if parsed.all? { |neg, set| set.include?(ch) != neg }
    end
    n
  end

  # @frozen
  #: (?String?) -> String
  def chomp(rs = $/)
    str = String.new(self)
    str.chomp!(rs)
    str
  end

  # The default separator strips one trailing "\n", "\r\n" or "\r"; "" strips
  # every trailing newline; anything else strips itself. nil if nothing went.
  # @frozen
  #: (?String?) -> String?
  def chomp!(rs = $/)
    # Even when there is nothing to strip, as CRuby does.
    Primitive.rb_check_frozen(self)
    len = bytesize
    return nil if len == 0 || rs.nil?
    rs = Primitive.coerce_to(rs, :str)

    cut = len
    if rs == "\n"
      if byteslice(cut - 1, 1) == "\n"
        cut -= 1
        cut -= 1 if cut > 0 && byteslice(cut - 1, 1) == "\r"
      elsif byteslice(cut - 1, 1) == "\r"
        cut -= 1
      end
    elsif rs.bytesize == 0
      while cut > 0 && byteslice(cut - 1, 1) == "\n"
        cut -= 1
        cut -= 1 if cut > 0 && byteslice(cut - 1, 1) == "\r"
      end
    else
      n = rs.bytesize
      cut -= n if n <= len && byteslice(len - n, n) == rs
    end
    return nil if cut == len
    Primitive.rb_str_set_len(self, cut)
  end

  # @frozen
  #: () -> String
  def strip
    str = String.new(self)
    str.strip!
    str
  end

  # @frozen
  #: () -> String
  def lstrip
    str = String.new(self)
    str.lstrip!
    str
  end

  # @frozen
  #: () -> String
  def rstrip
    str = String.new(self)
    str.rstrip!
    str
  end

  # @frozen
  #: () -> String?
  def strip!
    Primitive.rb_check_frozen(self)
    len = bytesize
    head = lstrip_offset(len)
    tail = rstrip_offset(head)
    return nil if head == 0 && tail == len
    return Primitive.rb_str_set_len(self, tail) if head == 0
    replace(byteslice(head, tail - head))
  end

  # @frozen
  #: () -> String?
  def lstrip!
    Primitive.rb_check_frozen(self)
    len = bytesize
    head = lstrip_offset(len)
    return nil if head == 0
    replace(byteslice(head, len - head))
  end

  # @frozen
  #: () -> String?
  def rstrip!
    Primitive.rb_check_frozen(self)
    len = bytesize
    tail = rstrip_offset(0)
    return nil if tail == len
    Primitive.rb_str_set_len(self, tail)
  end

  # @frozen
  #: (*(String | Integer)) -> self
  def append_as_bytes *args
    Primitive.rb_check_frozen(self)
    buf = "".b
    args.each do |arg|
      if arg.is_a?(String)
        Primitive.rb_str_append_raw(buf, arg)
      elsif arg.is_a?(Integer)
        Primitive.rb_str_append_raw(buf, (arg & 0xFF).chr(Encoding::BINARY))
      else
        raise TypeError, "wrong argument type #{arg.class} (expected String or Integer)"
      end
    end
    Primitive.rb_str_append_raw(self, buf)
    self
  end

  # @frozen
  #: (*untyped) -> self
  def bytesplice *args
    Primitive.rb_check_frozen(self)
    n = args.length
    raise ArgumentError, "wrong number of arguments (given #{n}, expected 2, 3, or 5)" unless n == 2 || n == 3 || n == 5

    if args[0].is_a?(Range)
      raise ArgumentError, "wrong number of arguments (given #{n}, expected 2 or 3)" if n == 5
      dst_beg, dst_len = resolve_byte_range(self, args[0], nil, false)
      sub = Primitive.coerce_to(args[1], :str)
      if n == 2
        rep = sub
      else
        unless args[2].is_a?(Range)
          raise TypeError, "wrong argument type #{args[2].class} (expected Range)"
        end
        src_beg, src_len = resolve_byte_range(sub, args[2], nil, false)
        rep = sub.byteslice(src_beg, src_len)
      end
    elsif n == 2
      raise TypeError, "wrong argument type #{args[0].class} (expected Range)"
    else
      dst_beg, dst_len = resolve_byte_range(self, args[0], args[1], true)
      sub = Primitive.coerce_to(args[2], :str)
      if n == 3
        rep = sub
      else
        src_beg, src_len = resolve_byte_range(sub, args[3], args[4], true)
        rep = sub.byteslice(src_beg, src_len)
      end
    end

    enc = Encoding.compatible?(self, rep)
    raise Encoding::CompatibilityError, "incompatible character encodings: #{encoding} and #{rep.encoding}" unless enc

    head = byteslice(0, dst_beg)
    tail = byteslice(dst_beg + dst_len, bytesize - dst_beg - dst_len)
    out = "".b
    Primitive.rb_str_append_raw(out, head)
    Primitive.rb_str_append_raw(out, rep)
    Primitive.rb_str_append_raw(out, tail)
    out.force_encoding(enc)
    replace(out)
  end

  private

  # NUL, "\t".."\r" and space: what the strip family drops from either end.
  # @frozen
  #: (Integer) -> bool
  def strip_byte? b
    b == 0 || b == 32 || (b >= 9 && b <= 13)
  end

  # Byte offset of the first non-space byte before `stop`.
  # @frozen
  #: (Integer) -> Integer
  def lstrip_offset stop
    at = 0
    at += 1 while at < stop && strip_byte?(getbyte(at))
    if at < stop && getbyte(at) >= 0x80 && encoding == Encoding::UTF_8
      n = stop - at
      byteslice(at, n > 4 ? 4 : n).ord
    end
    at
  end

  # Byte offset just past the last non-space byte at or after `start`.
  # @frozen
  #: (Integer) -> Integer
  def rstrip_offset start
    raise Encoding::CompatibilityError, "invalid byte sequence in #{encoding}" unless valid_encoding?
    at = bytesize
    at -= 1 while at > start && strip_byte?(getbyte(at - 1))
    at
  end

  # Parse a `String#count` / `delete` / `squeeze` selector into `[negated, Set]`.
  # @frozen
  #: (String) -> [bool, Set]
  def parse_char_selector sel
    neg = false
    cs = sel.chars
    idx = 0
    if cs.length > 1 && cs[0] == "^"
      neg = true
      idx = 1
    end
    set = Set.new
    tokens = []
    while idx < cs.length
      ch = cs[idx]
      if ch == "\\" && idx + 1 < cs.length
        tokens << [cs[idx + 1], true]
        idx += 2
      else
        tokens << [ch, false]
        idx += 1
      end
    end
    i = 0
    while i < tokens.length
      ch, escaped = tokens[i]
      if i + 2 < tokens.length && !tokens[i + 1][1] && tokens[i + 1][0] == "-"
        hi = tokens[i + 2][0]
        if ch.bytesize == 1 && hi.bytesize == 1
          b = ch.getbyte(0)
          e = hi.getbyte(0)
          raise ArgumentError, "invalid range \"#{ch}-#{hi}\" in string transliteration" if b > e
          while b <= e
            set.add(b.chr(encoding))
            b += 1
          end
        else
          cur = ch
          raise ArgumentError, "invalid range \"#{ch}-#{hi}\" in string transliteration" if cur > hi
          while cur <= hi
            set.add(cur)
            break if cur == hi
            cur = cur.succ
          end
        end
        i += 3
      else
        set.add(ch)
        i += 1
      end
    end
    [neg, set]
  end

  private

  # `<<` with anything but a String, which the native handles itself.
  #: (untyped) -> String
  def append_other other
    other = other.is_a?(Integer) ? codepoint_str(other) : Primitive.coerce_to(other, :str)
    Primitive.rb_str_buf_append(self, other)
  end

  # The character `code` names in this string's encoding, for `<<`.
  #: (Integer) -> String
  def codepoint_str code
    raise RangeError, "#{code} out of char range" if code < 0
    raise RangeError, "bignum out of char range" if code > 0x3fff_ffff_ffff_ffff
    if encoding == Encoding::BINARY
      raise RangeError, "#{code} out of char range" if code > 255
      return code.chr
    end
    code.chr(encoding)
  end

  # Plain `sub` works on a copy, so a block may change self.
  #: (Regexp | string, untyped, bool, Proc?, bool, bool) -> String?
  def subst pattern, replacement, no_repl, blk, global, bang
    unless no_repl || replacement.is_a?(Hash)
      replacement = Primitive.coerce_to(replacement, :str)
      pattern = subst_pattern(pattern)
      return global ? Primitive.rb_str_gsub(self, pattern, replacement) : Primitive.rb_str_sub(self, pattern, replacement)
    end
    pattern = subst_pattern(pattern)
    pattern = Regexp.new(Regexp.escape(pattern)) unless pattern.is_a?(Regexp)
    src = global || bang ? self : String.new(self)
    Primitive.send(src, :subst_each, pattern, no_repl ? nil : replacement, blk, global)
  end

  #: (Regexp | string) -> (Regexp | String)
  def subst_pattern pattern
    return pattern if pattern.is_a?(Regexp) || pattern.is_a?(String)
    raise TypeError, "wrong argument type #{pattern.class} (expected Regexp)" unless Primitive.rb_respond_to(pattern, :to_str)
    Primitive.coerce_to(pattern, :str)
  end

  # `sub`/`gsub` with a Hash or a block, which run Ruby for every match. Nil when
  # nothing matched.
  #: (Regexp, Hash[untyped, untyped]?, Proc?, bool) -> String?
  def subst_each pat, hash, blk, global
    len = bytesize
    out = String.new(encoding: encoding)
    offset = 0
    last = nil
    src = match_subject
    while (m = Primitive.rb_reg_match_at(pat, src, offset, 0, false, true))
      last = m
      b, e = m.byteoffset(0)
      val = (hash.nil? ? blk.call(m[0]) : hash[m[0]]).to_s
      raise RuntimeError, "string modified" if bytesize != len
      out << src.byteslice(offset, b - offset) << val
      offset = e
      if b == e
        break if e >= len
        n = char_bytes_at(e)
        out << src.byteslice(e, n)
        offset = e + n
      end
      break unless global
    end
    raise RuntimeError, "string modified" unless src.equal?(self) || src == self
    out << src.byteslice(offset, len - offset) if len > offset
    Primitive.rb_backref_set(last)
    last && out
  end

  # What to match against when a block runs for every match. A MatchData keeps a
  # frozen string and copies any other, so a long string is frozen once here rather
  # than copied per match, which is quadratic. A short one is cheap to copy, and
  # matching `self` lets later matches see a change the block makes in place. CRuby
  # draws that line near 1000 bytes too, and raises for a change past it.
  #: () -> String
  def match_subject
    frozen? || bytesize < 1000 ? self : String.new(self).freeze
  end

  # Byte length of the character starting at byte `i`.
  #: (Integer) -> Integer
  def char_bytes_at i
    lead = getbyte(i)
    n = if encoding != Encoding::UTF_8 || lead < 0xc0
      1
    elsif lead < 0xe0
      2
    elsif lead < 0xf0
      3
    else
      4
    end
    n > bytesize - i ? bytesize - i : n
  end

  # Truncate at the cut and append the rest back: the two in-place edits there
  # are primitives for. `value` may be this very string, so it is copied first.
  #: (Integer, Integer, String) -> void
  def splice_bytes head, cut, value
    unless Encoding.compatible?(self, value)
      raise Encoding::CompatibilityError, "incompatible character encodings: #{encoding} and #{value.encoding}"
    end
    value = value.dup if value.equal?(self)
    tail = byteslice(head + cut, bytesize - head - cut)
    Primitive.rb_str_set_len(self, head)
    self << value
    self << tail
  end

  #: (untyped) -> bool
  def bit_lsb_first value
    return value if value == true || value == false
    raise ArgumentError, "lsb_first must be true or false"
  end

  # A Bignum offset is valid up to 2**64 - 1 but always lies past the string,
  # so callers bounds-check it before it reaches a primitive.
  #: (int) -> Integer
  def bit_offset index
    i = index.is_a?(Integer) ? index : Primitive.coerce_to(index, :long)
    raise IndexError, "bit index out of range" if i < 0
    raise ArgumentError, "bit index out of representable range" if i > 0xffff_ffff_ffff_ffff
    i
  end

  #: (int) -> Integer
  def bit_length length
    l = length.is_a?(Integer) ? length : Primitive.coerce_to(length, :long)
    raise ArgumentError, "negative bit length" if l < 0
    raise ArgumentError, "bit length out of representable range" if l > 0xffff_ffff_ffff_ffff
    l
  end

  # [offset, length] for a bit Range; the length is not clamped to the string.
  #: (Range[int?]) -> [Integer, Integer]
  def bit_range range
    beg = range.begin.nil? ? 0 : bit_offset(range.begin)
    if range.end.nil?
      stop = bytesize * 8
    else
      stop = bit_offset(range.end)
      stop += 1 unless range.exclude_end?
    end
    stop = beg if stop < beg
    [beg, stop - beg]
  end

  # Op 1, 2 or 3 sets, clears or flips. Writes never clamp: a region past the
  # end raises even when it is empty.
  #: (Integer, untyped, untyped, bool, untyped) -> String
  def bit_mutate op, target, length, has_length, lsb_first
    lsb = bit_lsb_first(lsb_first)
    if target.is_a?(Range)
      raise ArgumentError, "bit length not allowed with a Range" if has_length
      beg, len = bit_range(target)
    elsif has_length
      beg = bit_offset(target)
      len = bit_length(length)
    else
      i = bit_offset(target)
      Primitive.rb_check_frozen(self)
      raise IndexError, "bit index out of range" if i >= bytesize * 8
      return Primitive.rb_str_bit_region(self, i, 1, lsb, op)
    end
    Primitive.rb_check_frozen(self)
    total = bytesize * 8
    raise IndexError, "bit range out of range" if beg > total || len > total - beg
    Primitive.rb_str_bit_region(self, beg, len, lsb, op)
  end

  #: (string) -> String
  def bitwise_operand other
    other = Primitive.coerce_to(other, :str)
    if bytesize != other.bytesize
      raise ArgumentError, "operands must have the same length (#{bytesize} vs #{other.bytesize})"
    end
    other
  end

  #: (Integer) -> String
  def undump_codepoint c
    raise RuntimeError, "invalid Unicode codepoint (too large)" if c > 0x10ffff
    raise RuntimeError, "invalid Unicode codepoint" if c >= 0xd800 && c <= 0xdfff
    c.chr(Encoding::UTF_8)
  end

  #: (String, untyped, untyped, bool) -> Array
  def resolve_byte_range str, idx_or_range, len_arg, has_len
    bs = str.bytesize
    if has_len
      orig_i = Primitive.coerce_to(idx_or_range, :long)
      l = Primitive.coerce_to(len_arg, :long)
      i = orig_i < 0 ? orig_i + bs : orig_i
      raise IndexError, "index #{orig_i} out of string" if i < 0 || i > bs
      raise IndexError, "negative length #{l}" if l < 0
      e = i + l
      e = bs if e > bs
      Primitive.rb_str_check_byte_boundary(str, i)
      Primitive.rb_str_check_byte_boundary(str, e)
      [i, e - i]
    else
      raise TypeError, "wrong argument type #{idx_or_range.class} (expected Range)" unless idx_or_range.is_a?(Range)
      beg = idx_or_range.begin.nil? ? 0 : Primitive.coerce_to(idx_or_range.begin, :long)
      beg += bs if beg < 0
      raise RangeError, "#{idx_or_range} out of range" if beg < 0 || beg > bs
      fin = idx_or_range.end.nil? ? bs : Primitive.coerce_to(idx_or_range.end, :long)
      fin += bs if fin < 0 && !idx_or_range.end.nil?
      fin += 1 unless idx_or_range.exclude_end? || idx_or_range.end.nil?
      fin = bs if fin > bs
      len = fin > beg ? fin - beg : 0
      Primitive.rb_str_check_byte_boundary(str, beg)
      Primitive.rb_str_check_byte_boundary(str, beg + len)
      [beg, len]
    end
  end

  public

  # @frozen
  #: () -> Integer
  def hex
    to_i(16)
  end

  # @frozen
  #: () -> Integer
  def oct
    Primitive.rb_str_to_inum(self, -8, false)
  end

  # @frozen
  #: () -> Float
  def to_f
    Primitive.rb_str_to_dbl(self, false)
  end

  # @frozen
  #: () -> Rational
  def to_r
    v = Primitive.send(Rational, :scan, sub(/\A\s*/, ""))
    v.nil? ? Primitive.rb_rational_raw(0, 1) : v[0]
  end

  # @frozen
  #: () -> Complex
  def to_c
    v = Primitive.send(Complex, :scan, sub(/\A\s*/, ""))
    v.nil? ? Primitive.rb_complex_raw(0, 0) : v[0]
  end

  # @frozen
  #: (untyped) -> Integer?
  def casecmp other
    other = String.try_convert(other)
    return nil unless other
    return 0 if empty? && other.empty?
    return nil unless Encoding.compatible?(self, other)
    a = bytes
    b = other.bytes
    n = a.length < b.length ? a.length : b.length
    i = 0
    while i < n
      ca = a[i]
      cb = b[i]
      ca += 32 if ca >= 65 && ca <= 90
      cb += 32 if cb >= 65 && cb <= 90
      return ca < cb ? -1 : 1 if ca != cb
      i += 1
    end
    a.length <=> b.length
  end

  # @frozen
  #: (untyped) -> bool?
  def casecmp? other
    other = String.try_convert(other)
    return nil unless other
    return true if empty? && other.empty?
    return nil unless Encoding.compatible?(self, other)
    Primitive.rb_str_downcase_fold(self) == Primitive.rb_str_downcase_fold(other)
  end

  # @frozen
  #: () { (Integer) -> void } -> self
  #: () -> Enumerator[Integer, self]
  def each_codepoint
    return enum_for(:each_codepoint) { size } unless block_given?
    raise ArgumentError, "invalid byte sequence in #{encoding}" unless valid_encoding?
    each_char { |c| yield c.ord }
    self
  end

  # @frozen
  #: () { (Integer) -> void } -> self
  #: () -> Array[Integer]
  def codepoints &block
    if block
      each_codepoint(&block)
    else
      out = []
      each_codepoint { |cp| out << cp }
      out
    end
  end

  # @frozen
  #: (?untyped) -> String
  def unicode_normalize form = :nfc
    ::Kernel.require "unicode_normalize/normalize.rb" unless defined?(::UnicodeNormalize::REGEXP_C)
    ::UnicodeNormalize.normalize(self, form)
  end

  # @frozen
  #: (?untyped) -> self
  def unicode_normalize! form = :nfc
    replace(unicode_normalize(form))
  end

  # @frozen
  #: (?untyped) -> bool
  def unicode_normalized? form = :nfc
    ::Kernel.require "unicode_normalize/normalize.rb" unless defined?(::UnicodeNormalize::REGEXP_C)
    ::UnicodeNormalize.normalized?(self, form)
  end
end
