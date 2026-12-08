# frozen_string_literal: true

class StringIO
  include Enumerable

  #: (?String, ?(String | Integer)?) -> void
  def initialize string = +"", mode = nil
    string = String.try_convert(string) || raise(TypeError, "no implicit conversion of #{string.class} into String")
    @string = string
    @pos = 0
    @lineno = 0
    @closed_read = false
    @closed_write = false
    if mode.is_a?(Integer)
      if (mode & 3) == 0
        @closed_write = true
      elsif (mode & 3) == 1
        @closed_read = true
      end
      @pos = @string.bytesize if (mode & File::APPEND) != 0
      @string.clear if (mode & File::TRUNC) != 0
    elsif mode.is_a?(String)
      if mode.start_with?("r") && !mode.include?("+")
        @closed_write = true
      elsif mode.start_with?("w")
        @closed_read = true unless mode.include?("+")
        @string.clear
      elsif mode.start_with?("a")
        @closed_read = true unless mode.include?("+")
        @pos = @string.bytesize
      end
    elsif @string.frozen?
      @closed_write = true
    end
  end

  #: (*untyped) -> untyped
  def self.open *args
    io = new(*args)
    return io unless block_given?
    begin
      yield io
    ensure
      io.close
    end
  end

  #: () -> String
  def string
    @string
  end

  #: (String) -> String
  def string= str
    str = String.try_convert(str) || raise(TypeError, "no implicit conversion of #{str.class} into String")
    @string = str
    @pos = 0
    @lineno = 0
    str
  end

  #: () -> Integer
  def pos
    @pos
  end
  alias tell pos

  #: (Integer) -> Integer
  def pos= n
    n = Integer(n)
    raise Errno::EINVAL if n < 0
    @pos = n
  end

  #: () -> Integer
  def lineno
    @lineno
  end

  #: (Integer) -> Integer
  def lineno= n
    @lineno = Integer(n)
  end

  #: () -> Integer
  def rewind
    @pos = 0
    @lineno = 0
    0
  end

  #: (Integer, ?Integer) -> Integer
  def seek offset, whence = IO::SEEK_SET
    raise IOError, "closed stream" if closed?
    offset = Integer(offset)
    new_pos = case whence
    when IO::SEEK_SET, 0
      offset
    when IO::SEEK_CUR, 1
      @pos + offset
    when IO::SEEK_END, 2
      @string.bytesize + offset
    else
      raise Errno::EINVAL, "invalid whence"
    end
    raise Errno::EINVAL if new_pos < 0
    @pos = new_pos
    0
  end

  #: () -> nil
  def close
    @closed_read = true
    @closed_write = true
    nil
  end

  #: () -> nil
  def close_read
    @closed_read = true
    nil
  end

  #: () -> nil
  def close_write
    @closed_write = true
    nil
  end

  #: () -> bool
  def closed?
    @closed_read && @closed_write
  end

  #: () -> bool
  def closed_read?
    @closed_read
  end

  #: () -> bool
  def closed_write?
    @closed_write
  end

  #: () -> bool
  def eof?
    raise IOError, "not opened for reading" if @closed_read
    @pos >= @string.bytesize
  end
  alias eof eof?

  #: () -> self
  def binmode
    @string.force_encoding(Encoding::ASCII_8BIT) unless @string.frozen?
    self
  end

  #: () -> self
  def flush
    self
  end

  #: () -> Integer
  def size
    @string.bytesize
  end
  alias length size

  #: () -> Encoding
  def external_encoding
    @string.encoding
  end

  #: () -> nil
  def internal_encoding
    nil
  end

  #: ((Encoding | String)?, ?(Encoding | String)?, **untyped) -> self
  def set_encoding ext_enc, int_enc = nil, **opts
    if ext_enc
      enc = ext_enc.is_a?(Encoding) ? ext_enc : Encoding.find(ext_enc.to_str)
      @string.force_encoding(enc) unless @string.frozen?
    end
    self
  end

  #: (*untyped) -> Integer
  def write *strs
    raise IOError, "not opened for writing" if @closed_write
    total = 0
    strs.each do |s|
      s = s.to_s unless s.is_a?(String)
      len = s.bytesize
      next if len == 0
      orig_enc = @string.encoding
      @string.force_encoding(Encoding::ASCII_8BIT)
      if @pos > @string.bytesize
        @string << ("\x00".b * (@pos - @string.bytesize))
      end
      @string[@pos, len] = s.b
      @string.force_encoding(orig_enc)
      @pos += len
      total += len
    end
    total
  end

  #: (untyped) -> self
  def << str
    write(str)
    self
  end

  #: (untyped) -> untyped
  def putc ch
    if ch.is_a?(String)
      write(ch[0, 1])
    else
      write([Integer(ch) & 0xff].pack("C"))
    end
    ch
  end

  #: (*untyped) -> nil
  def print *args
    args = [$_] if args.empty?
    args.each { |a| write(a.to_s) }
    write($\) if $\
    nil
  end

  #: (String, *untyped) -> nil
  def printf fmt, *args
    write(sprintf(fmt, *args))
    nil
  end

  #: (*untyped) -> nil
  def puts *args
    if args.empty?
      write("\n")
      return nil
    end
    args.flatten.each do |a|
      s = a.to_s
      write(s)
      write("\n") unless s.end_with?("\n")
    end
    nil
  end

  #: (?Integer?, ?String?) -> String?
  def read length = nil, outbuf = nil
    raise IOError, "not opened for reading" if @closed_read
    outbuf = String.try_convert(outbuf) || raise(TypeError, "no implicit conversion of #{outbuf.class} into String") if !outbuf.nil?
    if length.nil?
      if @pos >= @string.bytesize
        res = "".b
      else
        res = @string.byteslice(@pos, @string.bytesize - @pos)
        @pos = @string.bytesize
      end
      res.force_encoding(@string.encoding)
      if outbuf
        outbuf.replace(res)
        return outbuf
      end
      return res
    end

    len = Integer(length)
    raise ArgumentError, "negative length #{len} given" if len < 0
    if len == 0
      if outbuf
        outbuf.clear
        return outbuf
      end
      return +""
    end

    if @pos >= @string.bytesize
      outbuf.clear if outbuf
      return nil
    end

    chunk = @string.byteslice(@pos, len)
    @pos += chunk.bytesize
    chunk.force_encoding(Encoding::ASCII_8BIT)
    if outbuf
      outbuf.replace(chunk)
      return outbuf
    end
    chunk
  end

  #: (Integer, ?String?) -> String
  def readpartial maxlen, outbuf = nil
    raise IOError, "not opened for reading" if @closed_read
    len = Integer(maxlen)
    raise ArgumentError, "negative length #{len} given" if len < 0
    outbuf = String.try_convert(outbuf) || raise(TypeError, "no implicit conversion of #{outbuf.class} into String") if !outbuf.nil?
    if len == 0
      if outbuf
        outbuf.clear
        return outbuf
      end
      return +""
    end
    if @pos >= @string.bytesize
      outbuf.clear if outbuf
      raise EOFError, "end of file reached"
    end
    read(len, outbuf)
  end

  #: () -> Integer?
  def getbyte
    raise IOError, "not opened for reading" if @closed_read
    return nil if @pos >= @string.bytesize
    b = @string.getbyte(@pos)
    @pos += 1
    b
  end

  #: () -> String?
  def getc
    raise IOError, "not opened for reading" if @closed_read
    return nil if @pos >= @string.bytesize
    rest = @string.byteslice(@pos, @string.bytesize - @pos)
    rest.force_encoding(@string.encoding)
    ch = rest[0]
    @pos += ch.bytesize
    ch
  end

  #: (?(String | Integer)?, ?Integer?) -> String?
  def gets sep = $/, limit = nil
    raise IOError, "not opened for reading" if @closed_read
    if sep.is_a?(Integer) && limit.nil?
      limit = sep
      sep = $/
    end
    return nil if @pos >= @string.bytesize
    rest = @string.byteslice(@pos, @string.bytesize - @pos)
    rest.force_encoding(@string.encoding)
    if sep.nil?
      line = limit ? rest.byteslice(0, limit) : rest
    elsif sep.empty?
      rest_stripped = rest.sub(/\A\n+/, "")
      skipped = rest.bytesize - rest_stripped.bytesize
      @pos += skipped
      return nil if rest_stripped.empty?
      idx = rest_stripped.byteindex("\n\n")
      line = idx ? rest_stripped.byteslice(0, idx + 2) : rest_stripped
      line = line.byteslice(0, limit) if limit && line.bytesize > limit
    else
      idx = rest.byteindex(sep)
      line = idx ? rest.byteslice(0, idx + sep.bytesize) : rest
      line = line.byteslice(0, limit) if limit && line.bytesize > limit
    end
    @pos += line.bytesize
    @lineno += 1
    $_ = line
  end
end
