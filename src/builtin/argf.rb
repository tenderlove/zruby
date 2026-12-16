# frozen_string_literal: true

argf_class = Class.new do
  include Enumerable

  # @frozen
  def initialize *argv
    __init_state argv, false
  end

  # @frozen
  def argv
    @argv
  end

  # @frozen
  def to_s
    "ARGF"
  end
  alias inspect to_s

  # @frozen
  def file
    __next_argv
    @file || $stdin
  end

  # @frozen
  def to_io
    __next_argv
    @file || $stdin
  end

  # @frozen
  def filename
    __next_argv
    @filename || +"-"
  end
  alias path filename

  # @frozen
  def fileno
    f = __require_open_stream("no stream")
    f.fileno
  end
  alias to_i fileno

  # @frozen
  def lineno
    @lineno
  end

  # @frozen
  def lineno= n
    val = Primitive.coerce_to(n, :long)
    @lineno = val
    $. = val if @global
    n
  end

  # @frozen
  def pos
    f = __require_open_stream("no stream to tell")
    f.pos
  end
  alias tell pos

  # @frozen
  def pos= offset
    f = __require_open_stream("no stream to set position")
    f.pos = offset
  end

  # @frozen
  def seek amount, whence = IO::SEEK_SET
    f = __require_open_stream("no stream to seek")
    f.seek amount, whence
  end

  # @frozen
  def rewind
    f = __require_open_stream("no stream to rewind")
    @lineno -= f.lineno
    f.rewind
  end

  # @frozen
  def skip
    __advance_to_next if @init_p && @next_p == 0
    self
  end

  # @frozen
  def close
    __next_argv if !@init_p && !@argv.empty?
    if @init_p && @next_p == 0 && @file
      @file.close unless __stdin_io?(@file) || @file.closed?
      __finish_inplace
      @next_p = 1
    end
    self
  end

  # @frozen
  def closed?
    __next_argv if @init_p || !@argv.empty?
    return false unless @file
    @file.closed?
  end

  # @frozen
  def eof?
    __next_argv
    raise IOError, "closed stream" unless @file
    @file.eof?
  end
  alias eof eof?

  # @frozen
  def binmode
    @binmode = true
    @ext_enc = Encoding::BINARY
    @int_enc = nil
    @enc_args = nil
    @file.binmode if @init_p && @next_p == 0 && @file && !@file.closed?
    @inplace_out.binmode if @inplace_out && !@inplace_out.closed?
    self
  end

  # @frozen
  def binmode?
    return true if @binmode
    return @file.binmode? if @file && !@file.closed?
    false
  end

  # @frozen
  def set_encoding *args, **opts
    raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..2)" if args.empty? || args.size > 2
    ext, int = __parse_encoding_args(args)
    @enc_args = [args, opts]
    @ext_enc = ext
    @int_enc = int
    if @init_p && @next_p == 0 && @file && !@file.closed?
      opts.empty? ? @file.set_encoding(*args) : @file.set_encoding(*args, **opts)
      @ext_enc = @file.external_encoding
      @int_enc = @file.internal_encoding
    end
    self
  end

  # @frozen
  def external_encoding
    return @file.external_encoding if @file && !@file.closed?
    return @ext_enc if @ext_enc
    Encoding.default_external
  end

  # @frozen
  def internal_encoding
    return @file.internal_encoding if @file && !@file.closed?
    return @int_enc if @enc_args || @binmode
    Encoding.default_internal || Encoding.default_external
  end

  # @frozen
  def inplace_mode
    @global ? $-i : @inplace_mode
  end

  # @frozen
  def inplace_mode= ext
    val = ext ? Primitive.coerce_to(ext, :str) : nil
    if @global
      $-i = val
    else
      @inplace_mode = val
    end
    ext
  end

  # @frozen
  def to_write_io
    raise IOError, "not opened for writing" unless @inplace_out
    @inplace_out
  end

  # @frozen
  def write *args
    to_write_io.write(*args)
  end

  # @frozen
  def puts *args
    to_write_io.puts(*args)
  end

  # @frozen
  def print *args
    to_write_io.print(*args)
  end

  # @frozen
  def printf *args
    to_write_io.printf(*args)
  end

  # @frozen
  def putc obj
    to_write_io.putc obj
  end

  # @frozen
  def gets *args, **opts
    while __next_argv
      line = opts.empty? ? @file.gets(*args) : @file.gets(*args, **opts)
      if line.nil?
        __advance_to_next
        next
      end
      @lineno += 1
      $. = @lineno if @global
      $_ = line
      return line
    end
    $_ = nil
  end

  # @frozen
  def readline *args, **opts
    line = opts.empty? ? gets(*args) : gets(*args, **opts)
    raise EOFError, "end of file reached" if line.nil?
    line
  end

  # @frozen
  def readlines *args, **opts
    lines = []
    while (line = opts.empty? ? gets(*args) : gets(*args, **opts))
      lines << line
    end
    lines
  end
  alias to_a readlines

  # @frozen
  def getc
    while __next_argv
      c = @file.getc
      if c.nil?
        __advance_to_next
        next
      end
      return c
    end
    nil
  end

  # @frozen
  def readchar
    c = getc
    raise EOFError, "end of file reached" if c.nil?
    c
  end

  # @frozen
  def getbyte
    while __next_argv
      b = @file.getbyte
      if b.nil?
        __advance_to_next
        next
      end
      return b
    end
    nil
  end

  # @frozen
  def readbyte
    b = getbyte
    raise EOFError, "end of file reached" if b.nil?
    b
  end

  # @frozen
  def read length = nil, outbuf = nil
    len = nil
    unless length.nil?
      len = Primitive.coerce_to(length, :long)
      raise ArgumentError, "negative length #{len} given" if len < 0
    end

    buf = outbuf.nil? ? nil : Primitive.coerce_to(outbuf, :str)
    buf.clear if buf

    if len == 0
      has_stream = __next_argv
      return buf if buf
      return has_stream ? +"".b : nil
    end

    result = nil
    opened_any = false
    remaining = len
    while __next_argv
      opened_any = true
      chunk = remaining.nil? ? @file.read : @file.read(remaining)
      if chunk.nil? || chunk.empty?
        __advance_to_next
        next
      end
      if result.nil?
        result = buf ? buf.replace(chunk) : chunk.dup
      else
        result << chunk
      end
      if remaining
        remaining -= chunk.bytesize
        break if remaining <= 0
      end
      __advance_to_next
    end

    if result.nil?
      return buf if buf
      return nil unless opened_any
      return len.nil? ? +"" : nil
    end
    result
  end

  # @frozen
  def readpartial maxlen, outbuf = nil
    len = Primitive.coerce_to(maxlen, :long)
    raise ArgumentError, "negative length #{len} given" if len < 0
    buf = outbuf.nil? ? nil : Primitive.coerce_to(outbuf, :str)
    buf.clear if buf

    raise EOFError, "end of file reached" unless __next_argv
    return buf || +"".b if len == 0

    begin
      buf.nil? ? @file.readpartial(len) : @file.readpartial(len, buf)
    rescue EOFError
      __advance_to_next
      return buf ? buf.clear : +"" unless @argv.empty?
      raise
    end
  end

  # @frozen
  def read_nonblock maxlen, outbuf = nil, exception: true
    unless true.equal?(exception) || false.equal?(exception)
      raise ArgumentError, "expected true or false as exception: #{exception.inspect}"
    end
    len = Primitive.coerce_to(maxlen, :long)
    raise ArgumentError, "negative length #{len} given" if len < 0
    buf = outbuf.nil? ? nil : Primitive.coerce_to(outbuf, :str)
    buf.clear if buf

    unless __next_argv
      return nil unless exception
      raise EOFError, "end of file reached"
    end
    return buf || +"".b if len == 0

    begin
      res = buf.nil? ? @file.read_nonblock(len, exception: exception) : @file.read_nonblock(len, buf, exception: exception)
    rescue EOFError
      __advance_to_next
      return buf ? buf.clear : +"" unless @argv.empty?
      raise
    end

    if res.nil?
      __advance_to_next
      return (!@argv.empty?) ? (buf ? buf.clear : +"") : nil
    end
    res
  end

  # @frozen
  def each_line *args, **opts
    return enum_for(__callee__, *args, **opts) unless block_given?
    while (line = opts.empty? ? gets(*args) : gets(*args, **opts))
      yield line
    end
    self
  end
  alias each each_line

  # @frozen
  def each_byte
    return enum_for(:each_byte) unless block_given?
    while (b = getbyte)
      yield b
    end
    self
  end

  # @frozen
  def each_char
    return enum_for(:each_char) unless block_given?
    while (c = getc)
      yield c
    end
    self
  end

  # @frozen
  def each_codepoint
    return enum_for(:each_codepoint) unless block_given?
    while (c = getc)
      yield c.ord
    end
    self
  end

  # @frozen
  def __init_state argv, global
    @argv = argv
    @global = global
    @file = nil
    @filename = global ? +"-" : nil
    @init_p = false
    @next_p = 1
    @lineno = 0
    @binmode = false
    @ext_enc = nil
    @int_enc = nil
    @enc_args = nil
    @inplace_mode = nil
    @inplace_out = nil
    @orig_stdout = nil
  end

  # @frozen
  def __stdin_io? io
    io.equal?($stdin) || io.equal?(STDIN)
  end

  # @frozen
  def __require_open_stream msg
    raise ArgumentError, msg unless __next_argv
    raise ArgumentError, msg if @file.closed?
    @file
  end

  # @frozen
  def __parse_encoding_args args
    first = args[0]
    if args.size == 1
      return [nil, nil] if first.nil?
      return [first, nil] if first.is_a?(Encoding)
      str = Primitive.coerce_to(first, :str)
      if (idx = str.index(":"))
        ext_s = str[0, idx]
        int_s = str[(idx + 1)..]
        ext = ext_s.empty? ? nil : Encoding.find(ext_s)
        int = (int_s.empty? || int_s == "-") ? nil : Encoding.find(int_s)
        int = nil if int == ext
        [ext, int]
      else
        [Encoding.find(str), nil]
      end
    else
      second = args[1]
      raise TypeError, "no implicit conversion of nil into String" if first.nil? && !second.nil?
      ext = first.nil? ? nil : (first.is_a?(Encoding) ? first : Encoding.find(Primitive.coerce_to(first, :str)))
      int =
        if second.nil?
          nil
        elsif second.is_a?(Encoding)
          second
        else
          s = Primitive.coerce_to(second, :str)
          (s == "-") ? nil : Encoding.find(s)
        end
      int = nil if int == ext
      [ext, int]
    end
  end

  # @frozen
  def __finish_inplace
    if @inplace_out
      @inplace_out.close unless @inplace_out.closed?
      @inplace_out = nil
    end
    if @orig_stdout
      $stdout = @orig_stdout
      @orig_stdout = nil
    end
  end

  # @frozen
  def __advance_to_next
    @file.close if @file && !__stdin_io?(@file) && !@file.closed?
    __finish_inplace
    @next_p = 1
  end

  # @frozen
  def __apply_stream_modes io
    io.binmode if @binmode
    if @enc_args
      args, opts = @enc_args
      opts.empty? ? io.set_encoding(*args) : io.set_encoding(*args, **opts)
    end
  end

  # @frozen
  def __open_stdin
    @filename = +"-"
    @file = $stdin
    Primitive.rb_argf_set_filename @filename if @global
    __apply_stream_modes @file unless @file.closed?
  end

  # @frozen
  def __open_file fn
    mode_str = @binmode ? "rb" : "r"
    ext = inplace_mode
    if ext
      st = File.stat(fn)
      perm = st.mode & 0o7777
      f = File.open(fn, mode_str)
      begin
        if ext.empty?
          File.unlink fn
        else
          backup = ext.include?("*") ? ext.gsub("*") { fn } : fn + ext
          File.rename fn, backup
        end
        out = File.open(fn, File::WRONLY | File::CREAT | File::EXCL, perm)
      rescue
        f.close unless f.closed?
        raise
      end
      out.binmode if @binmode
      @orig_stdout = $stdout if @orig_stdout.nil?
      @inplace_out = out
      $stdout = out
      @file = f
    else
      @file = File.open(fn, mode_str)
    end
    @filename = fn
    Primitive.rb_argf_set_filename @filename if @global
    __apply_stream_modes @file
  end

  # @frozen
  def __next_argv
    return true if @next_p == 0

    unless @init_p
      @init_p = true
      if @argv.empty?
        warn "Can't do inplace edit for stdio" if inplace_mode
        __open_stdin
        @next_p = 0
        return true
      end
    end

    while true
      if @argv.empty?
        __finish_inplace
        @next_p = -1
        return false
      end

      fn = File.path(@argv.shift)
      if fn == "-"
        if inplace_mode
          warn "Can't do inplace edit for stdio; skipping"
          next
        end
        __finish_inplace
        __open_stdin
      else
        __open_file fn
      end
      @next_p = 0
      return true
    end
  end

  private :__init_state, :__stdin_io?, :__require_open_stream, :__parse_encoding_args,
    :__finish_inplace, :__advance_to_next, :__apply_stream_modes, :__open_stdin,
    :__open_file, :__next_argv
end

class << argf_class
  # @frozen
  def to_s
    "ARGF.class"
  end
  alias inspect to_s
  alias name to_s
end

ARGF = argf_class.allocate
ARGF.__send__ :__init_state, ARGV, true
$< = ARGF
