# frozen_string_literal: true

module ZRuby
module Zlib
  VERSION = "3.2.4"
  ZLIB_VERSION = "1.3.1"

  BINARY = 0
  ASCII = 1
  TEXT = 1
  UNKNOWN = 2

  NO_COMPRESSION = 0
  BEST_SPEED = 1
  BEST_COMPRESSION = 9
  DEFAULT_COMPRESSION = -1

  FILTERED = 1
  HUFFMAN_ONLY = 2
  RLE = 3
  FIXED = 4
  DEFAULT_STRATEGY = 0

  MAX_WBITS = 15
  DEF_MEM_LEVEL = 8
  MAX_MEM_LEVEL = 9

  NO_FLUSH = 0
  SYNC_FLUSH = 2
  FULL_FLUSH = 3
  FINISH = 4

  OS_MSDOS = 0x00
  OS_AMIGA = 0x01
  OS_VMS = 0x02
  OS_UNIX = 0x03
  OS_VMCMS = 0x04
  OS_ATARI = 0x05
  OS_OS2 = 0x06
  OS_MACOS = 0x07
  OS_ZSYSTEM = 0x08
  OS_CPM = 0x09
  OS_TOPS20 = 0x0a
  OS_WIN32 = 0x0b
  OS_QDOS = 0x0c
  OS_RISCOS = 0x0d
  OS_UNKNOWN = 0xff
  OS_CODE = OS_UNIX

  class Error < StandardError; end
  class StreamEnd < Error; end
  class NeedDict < Error; end
  class DataError < Error; end
  class StreamError < Error; end
  class MemError < Error; end
  class BufError < Error; end
  class VersionError < Error; end
  class InProgressError < Error; end

  #: () -> String
  def zlib_version
    ZLIB_VERSION.dup
  end

  #: (?untyped, ?untyped) -> Integer
  def adler32 string = nil, adler = nil
    adler = __coerce_int(adler) unless adler.nil?
    if string.nil?
      return Primitive.rb_zlib_adler32(nil, adler)
    elsif string.is_a?(IO)
      sum = adler || 1
      while (buf = string.read(8192))
        s = String.try_convert(buf) || raise(TypeError, "no implicit conversion of #{buf.class} into String")
        sum = Primitive.rb_zlib_adler32(s, sum)
      end
      return sum
    else
      s = String.try_convert(string) || raise(TypeError, "no implicit conversion of #{string.class} into String")
      Primitive.rb_zlib_adler32(s, adler)
    end
  end

  #: (?untyped, ?untyped) -> Integer
  def crc32 string = nil, crc = nil
    crc = __coerce_int(crc) unless crc.nil?
    if string.nil?
      return Primitive.rb_zlib_crc32(nil, crc)
    elsif string.is_a?(IO)
      sum = crc || 0
      while (buf = string.read(8192))
        s = String.try_convert(buf) || raise(TypeError, "no implicit conversion of #{buf.class} into String")
        sum = Primitive.rb_zlib_crc32(s, sum)
      end
      return sum
    else
      s = String.try_convert(string) || raise(TypeError, "no implicit conversion of #{string.class} into String")
      Primitive.rb_zlib_crc32(s, crc)
    end
  end

  #: () -> Array[Integer]
  def crc_table
    Primitive.rb_zlib_crc_table
  end

  #: (untyped, ?untyped) -> String?
  def deflate string, level = DEFAULT_COMPRESSION, &block
    Deflate.deflate(string, level, &block)
  end

  #: (untyped) -> String?
  def inflate string, &block
    Inflate.inflate(string, &block)
  end

  #: (untyped, ?level: Integer?, ?strategy: Integer?) -> String
  def gzip src, level: nil, strategy: nil
    s = String.try_convert(src) || raise(TypeError, "no implicit conversion of #{src.class} into String")
    lev = level.nil? ? DEFAULT_COMPRESSION : __coerce_int(level)
    strat = strategy.nil? ? DEFAULT_STRATEGY : __coerce_int(strategy)
    if lev < -1 || lev > 9 || strat < 0 || strat > FIXED
      raise StreamError, "stream error"
    end
    io = GzipFile::BufferIO.new(+"")
    gz = GzipWriter.new(io, lev, strat)
    gz.mtime = 0
    gz.write(s) if s.bytesize > 0
    gz.close
    io.string
  end

  #: (untyped) -> String
  def gunzip src
    s = String.try_convert(src) || raise(TypeError, "no implicit conversion of #{src.class} into String")
    io = GzipFile::BufferIO.new(s, string_mode: true)
    gz = GzipReader.new(io, external_encoding: Encoding::ASCII_8BIT)
    res = gz.read
    gz.finish
    res
  end

  module_function :zlib_version, :adler32, :crc32, :crc_table, :deflate, :inflate, :gzip, :gunzip

  #: (untyped) -> Integer
  def self.__coerce_int val
    return val if val.is_a?(Integer)
    if val.respond_to?(:to_int)
      res = val.to_int
      return res if res.is_a?(Integer)
      raise TypeError, "can't convert #{val.class} to Integer (#{val.class}#to_int gives #{res.class})"
    end
    raise TypeError, "no implicit conversion of #{val.nil? ? 'nil' : val.class} into Integer"
  end

  #: (untyped) -> String
  def self.__coerce_str val
    return val if val.is_a?(String)
    s = String.try_convert(val)
    return s if s.is_a?(String)
    raise TypeError, "no implicit conversion of #{val.nil? ? 'nil' : val.class} into String"
  end

  class ZStream
    class << self
      undef_method :new if method_defined?(:new)
      undef_method :allocate if method_defined?(:allocate)
    end

    #: () -> Integer
    def avail_out
      Primitive.rb_zlib_zstream_avail_out(self)
    end

    #: (Integer) -> Integer
    def avail_out= size
      n = Zlib.__coerce_int(size)
      Primitive.rb_zlib_zstream_set_avail_out(self, n)
    end

    #: () -> Integer
    def avail_in
      Primitive.rb_zlib_zstream_avail_in(self)
    end

    #: () -> Integer
    def total_in
      Primitive.rb_zlib_zstream_total_in(self)
    end

    #: () -> Integer
    def total_out
      Primitive.rb_zlib_zstream_total_out(self)
    end

    #: () -> Integer
    def data_type
      Primitive.rb_zlib_zstream_data_type(self)
    end

    #: () -> Integer
    def adler
      Primitive.rb_zlib_zstream_adler(self)
    end

    #: () -> bool
    def finished?
      Primitive.rb_zlib_zstream_finished_p(self)
    end
    alias stream_end? finished?

    #: () -> bool
    def closed?
      Primitive.rb_zlib_zstream_closed_p(self)
    end
    alias ended? closed?

    #: () -> nil
    def close
      raise InProgressError, "zlib stream is in progress" if @in_progress
      Primitive.rb_zlib_zstream_end(self)
    end
    alias end close

    #: () -> nil
    def reset
      raise InProgressError, "zlib stream is in progress" if @in_progress
      Primitive.rb_zlib_zstream_reset(self)
    end

    #: () -> String?
    def finish &block
      raise InProgressError, "zlib stream is in progress" if @in_progress
      if is_a?(Deflate)
        Primitive.send(self, :deflate, nil, FINISH, &block)
      else
        Primitive.send(self, :inflate, nil, &block)
      end
    end

    #: () -> String
    def flush_next_in
      Primitive.rb_zlib_zstream_flush_next_in(self)
    end

    #: () -> String?
    def flush_next_out
      out = Primitive.rb_zlib_zstream_detach_buffer(self)
      if block_given?
        yield out
        return nil
      end
      out
    end
  end

  class Deflate < ZStream
    #: () -> Deflate
    def self.allocate
      Primitive.rb_zlib_deflate_alloc(self)
    end

    #: (*untyped) -> Deflate
    def self.new *args
      obj = allocate
      obj.__send__(:initialize, *args)
      obj
    end

    #: (untyped, ?untyped) -> String?
    def self.deflate string, level = DEFAULT_COMPRESSION, &block
      s = Zlib.__coerce_str(string)
      lev = level.nil? ? DEFAULT_COMPRESSION : Zlib.__coerce_int(level)
      z = new(lev)
      begin
        z.deflate(s, FINISH, &block)
      ensure
        z.close unless z.closed?
      end
    end

    #: (?untyped, ?untyped, ?untyped, ?untyped) -> void
    def initialize level = DEFAULT_COMPRESSION, window_bits = MAX_WBITS, mem_level = DEF_MEM_LEVEL, strategy = DEFAULT_STRATEGY
      lev = level.nil? ? DEFAULT_COMPRESSION : Zlib.__coerce_int(level)
      wb = window_bits.nil? ? MAX_WBITS : Zlib.__coerce_int(window_bits)
      ml = mem_level.nil? ? DEF_MEM_LEVEL : Zlib.__coerce_int(mem_level)
      st = strategy.nil? ? DEFAULT_STRATEGY : Zlib.__coerce_int(strategy)
      @in_progress = false
      Primitive.rb_zlib_deflate_init(self, lev, wb, ml, st)
    end

    #: () -> String?
    def finish &block
      raise InProgressError, "zlib stream is in progress" if @in_progress
      deflate(nil, FINISH, &block)
    end

    #: (Deflate) -> self
    def initialize_copy orig
      Primitive.rb_zlib_deflate_copy(self, orig)
    end

    #: (untyped, ?untyped) -> String?
    def deflate string, flush = NO_FLUSH
      raise InProgressError, "zlib stream is in progress" if @in_progress
      fl = flush.nil? ? NO_FLUSH : Zlib.__coerce_int(flush)
      s = string.nil? ? nil : Zlib.__coerce_str(string)
      @in_progress = true
      begin
        if block_given? && !s.nil? && s.bytesize > 16384
          pos = 0
          while pos < s.bytesize
            chunk = s.byteslice(pos, 16384)
            pos += chunk.bytesize
            is_last = pos >= s.bytesize
            Primitive.rb_zlib_deflate_run(self, chunk, is_last ? fl : NO_FLUSH)
            while (piece = Primitive.rb_zlib_zstream_shift_buffer(self, 16384))
              if pos < s.bytesize
                rem_in = s.byteslice(pos, s.bytesize - pos)
                Primitive.rb_zlib_deflate_store_unprocessed(self, rem_in)
              end
              yield piece
              Primitive.rb_zlib_zstream_flush_next_in(self) if pos < s.bytesize
            end
          end
          if fl != NO_FLUSH || finished?
            if (piece = Primitive.rb_zlib_zstream_shift_buffer(self, 0))
              yield piece
            end
          end
          return nil
        end

        Primitive.rb_zlib_deflate_run(self, s, fl)
        if block_given?
          yielded = false
          while (piece = Primitive.rb_zlib_zstream_shift_buffer(self, 16384))
            yielded = true
            yield piece
          end
          if (fl != NO_FLUSH || s.nil? || finished?) && (piece = Primitive.rb_zlib_zstream_shift_buffer(self, 0))
            yielded = true
            yield piece
          end
          yield "".b if !yielded && (s.nil? || fl != NO_FLUSH)
          return nil
        end
        Primitive.rb_zlib_zstream_detach_buffer(self)
      ensure
        @in_progress = false
      end
    end

    #: (untyped) -> self
    def << string
      raise InProgressError, "zlib stream is in progress" if @in_progress
      s = string.nil? ? nil : Zlib.__coerce_str(string)
      Primitive.rb_zlib_deflate_run(self, s, NO_FLUSH)
      self
    end

    #: (?untyped) -> String?
    def flush flush = SYNC_FLUSH, &block
      fl = flush.nil? ? SYNC_FLUSH : Zlib.__coerce_int(flush)
      deflate("", fl, &block)
    end

    #: (untyped, untyped) -> nil
    def params level, strategy
      raise InProgressError, "zlib stream is in progress" if @in_progress
      lev = level.nil? ? DEFAULT_COMPRESSION : Zlib.__coerce_int(level)
      st = strategy.nil? ? DEFAULT_STRATEGY : Zlib.__coerce_int(strategy)
      Primitive.rb_zlib_deflate_params(self, lev, st)
    end

    #: (untyped) -> String
    def set_dictionary string
      raise InProgressError, "zlib stream is in progress" if @in_progress
      s = Zlib.__coerce_str(string)
      Primitive.rb_zlib_deflate_set_dictionary(self, s)
    end
  end

  class Inflate < ZStream
    #: () -> Inflate
    def self.allocate
      obj = Primitive.rb_zlib_inflate_alloc(self)
      obj.instance_variable_set(:@dictionaries, {})
      obj
    end

    #: (*untyped) -> Inflate
    def self.new *args
      obj = allocate
      obj.__send__(:initialize, *args)
      obj
    end

    #: (untyped) -> String?
    def self.inflate string, &block
      s = Zlib.__coerce_str(string)
      z = new
      begin
        if block_given?
          z.inflate(s, &block)
          z.finish(&block)
          nil
        else
          buf = z.inflate(s)
          fin = z.finish
          buf << fin if fin && !fin.empty?
          buf
        end
      ensure
        z.close unless z.closed?
      end
    end

    #: (?untyped) -> void
    def initialize window_bits = MAX_WBITS
      wb = window_bits.nil? ? MAX_WBITS : Zlib.__coerce_int(window_bits)
      @dictionaries ||= {}
      @in_progress = false
      Primitive.rb_zlib_inflate_init(self, wb)
    end

    #: () -> String?
    def finish &block
      raise InProgressError, "zlib stream is in progress" if @in_progress
      inflate(nil, &block)
    end

    #: (untyped) -> self
    def add_dictionary string
      s = Zlib.__coerce_str(string)
      @dictionaries ||= {}
      @dictionaries[Zlib.adler32(s)] = s
      self
    end

    #: (untyped, ?buffer: String?) -> String?
    def inflate deflate_string, buffer: nil
      raise InProgressError, "zlib stream is in progress" if @in_progress
      s = deflate_string.nil? ? nil : Zlib.__coerce_str(deflate_string)
      buf_opt = buffer.nil? ? nil : Zlib.__coerce_str(buffer)
      @in_progress = true
      begin
        begin
          Primitive.rb_zlib_inflate_run(self, s, s.nil?)
        rescue NeedDict
          dict = @dictionaries && @dictionaries[adler]
          raise unless dict
          Primitive.rb_zlib_inflate_set_dictionary(self, dict)
          Primitive.rb_zlib_inflate_run(self, "", s.nil?)
        end
        if block_given?
          yielded = false
          while (chunk = Primitive.rb_zlib_zstream_shift_buffer(self, 16384))
            yielded = true
            if buf_opt
              buf_opt.replace(chunk)
              yield buf_opt
            else
              yield chunk
            end
          end
          if (chunk = Primitive.rb_zlib_zstream_shift_buffer(self, 0))
            yielded = true
            if buf_opt
              buf_opt.replace(chunk)
              yield buf_opt
            else
              yield chunk
            end
          end
          if !yielded && (finished? || s.nil?)
            if buf_opt
              buf_opt.clear
              yield buf_opt
            else
              yield "".b
            end
          end
          return nil
        end
        out = Primitive.rb_zlib_zstream_detach_buffer(self)
        if buf_opt
          buf_opt.replace(out)
          return buf_opt
        end
        out
      ensure
        @in_progress = false
      end
    end

    #: (untyped) -> self
    def << string
      raise InProgressError, "zlib stream is in progress" if @in_progress
      s = string.nil? ? nil : Zlib.__coerce_str(string)
      begin
        Primitive.rb_zlib_inflate_run(self, s, s.nil?)
      rescue NeedDict
        dict = @dictionaries && @dictionaries[adler]
        raise unless dict
        Primitive.rb_zlib_inflate_set_dictionary(self, dict)
        Primitive.rb_zlib_inflate_run(self, "", s.nil?)
      end
      self
    end

    #: (untyped) -> bool
    def sync string
      raise InProgressError, "zlib stream is in progress" if @in_progress
      s = Zlib.__coerce_str(string)
      Primitive.rb_zlib_inflate_sync(self, s)
    end

    #: () -> bool
    def sync_point?
      Primitive.rb_zlib_inflate_sync_point_p(self)
    end

    #: (untyped) -> String
    def set_dictionary string
      s = Zlib.__coerce_str(string)
      Primitive.rb_zlib_inflate_set_dictionary(self, s)
    end
  end

  class GzipFile
    class Error < Zlib::Error
      #: () -> String?
      def input
        @input
      end

      #: () -> String
      def inspect
        s = super
        if @input
          s[0...-1] + ", input=#{@input.inspect}>"
        else
          s
        end
      end
    end

    class NoFooter < Error; end
    class CRCError < Error; end
    class LengthError < Error; end

    class BufferIO
      #: () -> String
      def string
        @string
      end

      #: () -> Integer
      def pos
        @pos
      end

      #: (Integer) -> Integer
      def pos= val
        @pos = val
      end

      #: (String, ?string_mode: bool) -> void
      def initialize str, string_mode: false
        @string = str.b
        @pos = 0
        @string_mode = string_mode
      end

      #: () -> bool
      def string_mode?
        @string_mode
      end

      #: (String) -> Integer
      def write data
        @string << data.b
        data.bytesize
      end

      #: (?Integer?, ?String?) -> String?
      def read len = nil, outbuf = nil
        if len.nil?
          return "".b if @pos >= @string.bytesize
          res = @string.byteslice(@pos, @string.bytesize - @pos)
          @pos = @string.bytesize
          outbuf ? outbuf.replace(res) : res
        else
          return nil if @pos >= @string.bytesize
          res = @string.byteslice(@pos, len)
          @pos += res.bytesize
          outbuf ? outbuf.replace(res) : res
        end
      end

      #: () -> Integer
      def size
        @string.bytesize
      end

      #: (Integer, ?Integer) -> Integer
      def seek offset, whence = 0
        @pos = case whence
        when 0 then offset
        when 1 then @pos + offset
        when 2 then @string.bytesize + offset
        else offset
        end
        0
      end

      #: () -> nil
      def close
        nil
      end
    end

    class << self
      undef_method :new if method_defined?(:new)
      undef_method :allocate if method_defined?(:allocate)
    end

    #: (*untyped, **untyped) -> untyped
    def self.wrap *args, **kwargs
      obj = new(*args, **kwargs)
      return obj unless block_given?
      begin
        yield obj
      ensure
        obj.close unless obj.closed?
      end
    end

    #: () -> untyped
    def to_io
      __check_closed
      @io
    end

    #: () -> Integer
    def crc
      __check_closed
      @crc
    end

    #: () -> Time
    def mtime
      __check_closed
      Time.at(@mtime)
    end

    #: () -> Integer
    def level
      __check_closed
      @level
    end

    #: () -> Integer
    def os_code
      __check_closed
      @os_code
    end

    #: () -> String?
    def orig_name
      __check_closed
      @orig_name
    end

    #: () -> String?
    def comment
      __check_closed
      @comment
    end

    #: () -> bool
    def closed?
      @closed
    end

    #: () -> untyped
    def close
      return nil if @closed
      io = Primitive.send(self, :finish)
      io.close if io.respond_to?(:close)
      io
    end

    #: () -> bool
    def sync
      __check_closed
      @sync
    end

    #: (boolish) -> boolish
    def sync= flag
      __check_closed
      @sync = !!flag
      flag
    end

    private

    #: () -> void
    def __check_closed
      raise GzipFile::Error, "closed gzip stream" if @closed
    end

    #: (Hash[Symbol, untyped]?) -> void
    def __parse_encoding_opts opts
      @external_encoding = Encoding.default_external
      @internal_encoding = nil
      @transcode_opts = {}
      return unless opts && !opts.empty?

      if opts.key?(:encoding) && (opts.key?(:external_encoding) || opts.key?(:internal_encoding))
        raise ArgumentError, "encoding option is specified with external/internal encoding"
      end

      if opts[:encoding]
        enc_arg = opts[:encoding]
        if enc_arg.is_a?(Encoding)
          @external_encoding = enc_arg
        else
          s = Zlib.__coerce_str(enc_arg)
          ext_s, int_s = s.split(":", 2)
          @external_encoding = Encoding.find(ext_s) if ext_s && !ext_s.empty?
          @internal_encoding = Encoding.find(int_s) if int_s && !int_s.empty? && int_s != "-"
        end
      else
        if opts.key?(:external_encoding) && !opts[:external_encoding].nil?
          ext = opts[:external_encoding]
          @external_encoding = ext.is_a?(Encoding) ? ext : Encoding.find(Zlib.__coerce_str(ext))
        end
        if opts.key?(:internal_encoding) && !opts[:internal_encoding].nil?
          int = opts[:internal_encoding]
          if int.is_a?(Encoding)
            @internal_encoding = int
          else
            int_s = Zlib.__coerce_str(int)
            @internal_encoding = Encoding.find(int_s) unless int_s == "-"
          end
        end
      end

      [:invalid, :undef, :replace, :newline, :universal_newline, :cr_newline, :crlf_newline, :xml].each do |k|
        @transcode_opts[k] = opts[k] if opts.key?(k)
      end
    end

    #: () -> void
    def __setup_path
      if @io.respond_to?(:path)
        begin
          p = @io.path
          define_singleton_method(:path) { p }
        rescue IOError
        end
      end
    end
  end

  class GzipWriter < GzipFile
    class << self
      #: () -> GzipWriter
      def allocate
        Primitive.rb_class_alloc(self)
      end

      #: (*untyped, **untyped) -> GzipWriter
      def new *args, **kwargs
        obj = allocate
        obj.__send__(:initialize, *args, **kwargs)
        obj
      end

      #: (untyped, ?untyped, ?untyped, **untyped) -> untyped
      def open filename, level = nil, strategy = nil, **opts, &block
        f = File.open(filename, "wb")
        begin
          wrap(f, level, strategy, **opts, &block)
        rescue
          f.close unless f.closed?
          raise
        end
      end
    end

    #: (untyped, ?untyped, ?untyped, **untyped) -> void
    def initialize io, level = nil, strategy = nil, **opts
      if strategy.is_a?(Hash) && opts.empty?
        opts = strategy
        strategy = nil
      elsif level.is_a?(Hash) && strategy.nil? && opts.empty?
        opts = level
        level = nil
      end
      @io = io
      @level = level.nil? ? DEFAULT_COMPRESSION : Zlib.__coerce_int(level)
      @strategy = strategy.nil? ? DEFAULT_STRATEGY : Zlib.__coerce_int(strategy)
      @deflate = Deflate.new(@level, -MAX_WBITS, DEF_MEM_LEVEL, @strategy)
      @mtime = 0
      @mtime_set = false
      @os_code = OS_CODE
      @orig_name = nil
      @comment = nil
      @crc = 0
      @total_in = 0
      @header_written = false
      @closed = false
      @sync = false
      __parse_encoding_opts(opts)
      __setup_path
    end

    #: (untyped) -> untyped
    def mtime= time
      __check_closed
      raise GzipFile::Error, "header is already written" if @header_written
      t = time.is_a?(Time) ? time.to_i : Integer(time)
      @mtime = t & 0xffffffff
      @mtime_set = true
      time
    end

    #: (untyped) -> untyped
    def orig_name= str
      __check_closed
      raise GzipFile::Error, "header is already written" if @header_written
      if str.nil?
        @orig_name = nil
        return str
      end
      s = Zlib.__coerce_str(str).dup
      if (z = s.byteindex("\0"))
        s = s.byteslice(0, z)
      end
      @orig_name = s
      str
    end

    #: (untyped) -> untyped
    def comment= str
      __check_closed
      raise GzipFile::Error, "header is already written" if @header_written
      if str.nil?
        @comment = nil
        return str
      end
      s = Zlib.__coerce_str(str).dup
      if (z = s.byteindex("\0"))
        s = s.byteslice(0, z)
      end
      @comment = s
      str
    end

    #: () -> Integer
    def pos
      __check_closed
      @total_in
    end
    alias tell pos

    #: (*untyped) -> Integer
    def write *args
      __check_closed
      __write_header unless @header_written
      total = 0
      args.each do |arg|
        s = arg.is_a?(String) ? arg : arg.to_s
        if @internal_encoding && @external_encoding && @external_encoding != Encoding::ASCII_8BIT && s.encoding != @external_encoding
          s = s.encode(@external_encoding, **@transcode_opts)
        elsif @external_encoding && @external_encoding != Encoding::ASCII_8BIT && s.encoding != @external_encoding && s.encoding != Encoding::ASCII_8BIT
          s = s.encode(@external_encoding, **@transcode_opts)
        end
        len = s.bytesize
        if len > 0 || @sync
          @crc = Zlib.crc32(s, @crc)
          @total_in += len
          out = @deflate.deflate(s, @sync ? SYNC_FLUSH : NO_FLUSH)
          __write_raw(out) if out && !out.empty?
        end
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
      __check_closed
      if ch.is_a?(String)
        write(ch[0, 1])
      else
        c = Zlib.__coerce_int(ch) & 0xff
        if @external_encoding && @external_encoding != Encoding::ASCII_8BIT
          write(c.chr(@external_encoding))
        else
          write([c].pack("C"))
        end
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

    #: (?untyped) -> self
    def flush flush = SYNC_FLUSH
      __check_closed
      __write_header unless @header_written
      fl = flush.nil? ? SYNC_FLUSH : Zlib.__coerce_int(flush)
      if fl != NO_FLUSH
        out = @deflate.deflate("", fl)
        __write_raw(out) if out && !out.empty?
      end
      @io.flush if @io.respond_to?(:flush)
      self
    end

    #: () -> untyped
    def finish
      __check_closed
      io = @io
      begin
        __write_header unless @header_written
        out = @deflate.finish
        footer = [@crc & 0xffffffff, @total_in & 0xffffffff].pack("VV")
        __write_raw((out || "".b) << footer)
      ensure
        @deflate.close unless @deflate.closed?
        @closed = true
        @io = nil
      end
      io
    end

    private

    #: () -> void
    def __write_header
      flags = 0
      flags |= 0x08 unless @orig_name.nil?
      flags |= 0x10 unless @comment.nil?
      @mtime = Time.now.to_i & 0xffffffff unless @mtime_set
      xfl = 0
      xfl |= 4 if @level == BEST_SPEED
      xfl |= 2 if @level == BEST_COMPRESSION
      hdr = [0x1f, 0x8b, 8, flags, @mtime & 0xffffffff, xfl, @os_code & 0xff].pack("CCCCVCC")
      hdr << @orig_name.b << "\0".b unless @orig_name.nil?
      hdr << @comment.b << "\0".b unless @comment.nil?
      @header_written = true
      __write_raw(hdr)
    end

    #: (String) -> void
    def __write_raw data
      return if data.empty?
      @io.write(data)
      @io.flush if @sync && @io.respond_to?(:flush)
    end
  end

  class GzipReader < GzipFile
    include Enumerable

    class << self
      #: () -> GzipReader
      def allocate
        Primitive.rb_class_alloc(self)
      end

      #: (*untyped, **untyped) -> GzipReader
      def new *args, **kwargs
        obj = allocate
        obj.__send__(:initialize, *args, **kwargs)
        obj
      end

      #: (untyped, **untyped) -> untyped
      def open filename, **opts, &block
        f = File.open(filename, "rb")
        begin
          wrap(f, **opts, &block)
        rescue
          f.close unless f.closed?
          raise
        end
      end

      #: (untyped, **untyped) -> String?
      def zcat io, **opts, &block
        buf = block_given? ? nil : +""
        loop do
          gz = new(io, **opts)
          if block_given?
            gz.each(&block)
          else
            buf << gz.read
          end
          gz.read
          pos = io.pos
          unused = gz.unused
          gz.finish
          if unused
            pos -= unused.bytesize
            io.pos = pos
          end
          break if pos >= io.size
        end
        buf
      end
    end

    #: (untyped, **untyped) -> void
    def initialize io, **opts
      @io = io
      @inflate = Inflate.new(-MAX_WBITS)
      @raw_in = "".b
      @raw_read_bytes = 0
      @buf = "".b
      @crc = 0
      @total_out = 0
      @ungetc_count = 0
      @lineno = 0
      @mtime = 0
      @level = DEFAULT_COMPRESSION
      @os_code = OS_CODE
      @orig_name = nil
      @comment = nil
      @footer_checked = false
      @closed = false
      @sync = false
      __parse_encoding_opts(opts)
      __read_header
      __setup_path
    end

    #: () -> Encoding
    def external_encoding
      __check_closed
      @external_encoding
    end

    #: () -> Integer
    def lineno
      __check_closed
      @lineno
    end

    #: (Integer) -> Integer
    def lineno= n
      __check_closed
      @lineno = Zlib.__coerce_int(n)
    end

    #: () -> Integer
    def pos
      __check_closed
      @total_out - @buf.bytesize
    end
    alias tell pos

    #: () -> Integer
    def rewind
      __check_closed
      n = @raw_read_bytes
      @io.seek(-n, 1)
      @inflate.reset
      @raw_in = "".b
      @raw_read_bytes = 0
      @buf = "".b
      @crc = 0
      @total_out = 0
      @ungetc_count = 0
      @lineno = 0
      @footer_checked = false
      __read_header
      0
    end

    #: () -> String?
    def unused
      return nil if @closed
      return nil unless __stream_finished?
      __check_footer unless @footer_checked
      return nil if @raw_in.empty?
      @raw_in.dup
    end

    #: () -> bool
    def eof?
      __check_closed
      while !@inflate.finished? && @buf.empty?
        break if __read_more == 0
      end
      __stream_finished?
    end
    alias eof eof?

    #: (?untyped, ?untyped) -> String?
    def read len = nil, outbuf = nil
      __check_closed
      outbuf = Zlib.__coerce_str(outbuf) unless outbuf.nil?
      if len.nil?
        return __read_all(outbuf)
      end
      n = Zlib.__coerce_int(len)
      raise ArgumentError, "negative length #{n} given" if n < 0
      if n == 0
        if outbuf
          outbuf.clear
          return outbuf
        end
        return +""
      end
      avail = __fill(n)
      if avail < 0
        outbuf.clear if outbuf
        return nil
      end
      __shift_buffer(avail, outbuf)
    end

    #: (untyped, ?untyped) -> String
    def readpartial maxlen, outbuf = nil
      __check_closed
      n = Zlib.__coerce_int(maxlen)
      raise ArgumentError, "negative length #{n} given" if n < 0
      outbuf = Zlib.__coerce_str(outbuf) unless outbuf.nil?
      if n == 0
        if outbuf
          outbuf.clear
          return outbuf
        end
        return +""
      end
      while !@inflate.finished? && @buf.empty?
        __read_more
      end
      if __stream_finished?
        __check_footer unless @footer_checked
        outbuf.clear if outbuf
        raise EOFError, "end of file reached"
      end
      take = n < @buf.bytesize ? n : @buf.bytesize
      __shift_buffer(take, outbuf)
    end

    #: () -> Integer?
    def getbyte
      __check_closed
      s = read(1)
      s ? s.getbyte(0) : nil
    end

    #: () -> Integer
    def readbyte
      b = getbyte
      raise EOFError, "end of file reached" if b.nil?
      b
    end

    #: () -> self?
    def each_byte
      return to_enum(:each_byte) unless block_given?
      while (b = getbyte)
        yield b
      end
      nil
    end

    #: () -> String?
    def getc
      __check_closed
      while !@inflate.finished? && @buf.bytesize < 6
        __read_more
      end
      if __stream_finished?
        __check_footer unless @footer_checked
        return nil
      end
      tmp = @buf.byteslice(0, 6)
      tmp.force_encoding(@external_encoding)
      ch = tmp[0]
      n = ch.bytesize
      dst = __shift_buffer(n, nil)
      __apply_encoding(dst)
    end

    #: () -> String
    def readchar
      c = getc
      raise EOFError, "end of file reached" if c.nil?
      c
    end

    #: () -> self?
    def each_char
      return to_enum(:each_char) unless block_given?
      while (c = getc)
        yield c
      end
      nil
    end

    #: (untyped) -> nil
    def ungetbyte ch
      __check_closed
      return nil if ch.nil?
      b = if ch.is_a?(String)
        ch.b
      else
        [Zlib.__coerce_int(ch) & 0xff].pack("C")
      end
      @buf.prepend(b)
      @ungetc_count += b.bytesize
      nil
    end

    #: (untyped) -> nil
    def ungetc s
      __check_closed
      return nil if s.nil?
      return ungetbyte(s) if s.is_a?(Integer)
      str = Zlib.__coerce_str(s)
      return nil if str.empty?
      if @internal_encoding && @external_encoding != Encoding::ASCII_8BIT
        str = str.encode(@external_encoding)
      end
      b = str.b
      @buf.prepend(b)
      @ungetc_count += b.bytesize
      nil
    end

    #: (*untyped) -> String?
    def gets *args
      __check_closed
      dst = __gets(*args)
      $_ = dst unless dst.nil?
      dst
    end

    #: (*untyped) -> String
    def readline *args
      dst = gets(*args)
      raise EOFError, "end of file reached" if dst.nil?
      dst
    end

    #: (*untyped) -> Array[String]
    def readlines *args
      __check_closed
      ary = []
      while (line = __gets(*args))
        ary << line
      end
      ary
    end

    #: (*untyped) -> self
    def each *args
      return to_enum(:each, *args) unless block_given?
      __check_closed
      while (line = __gets(*args))
        yield line
      end
      self
    end
    alias each_line each

    #: () -> untyped
    def finish
      __check_closed
      io = @io
      begin
        if __stream_finished? && !@footer_checked
          __check_footer
        end
      ensure
        @inflate.close unless @inflate.closed?
        @closed = true
        @io = nil
      end
      io
    end

    private

    #: () -> bool
    def __stream_finished?
      @inflate.finished? && @buf.empty?
    end

    #: (?Integer) -> String?
    def __read_raw size = 2048
      chunk = nil
      if @io.respond_to?(:readpartial)
        begin
          chunk = @io.readpartial(size)
        rescue EOFError
          chunk = nil
        rescue NoMethodError
          chunk = @io.read(size)
        end
      else
        chunk = @io.read(size)
      end
      return nil if chunk.nil?
      s = String.try_convert(chunk) || raise(TypeError, "can't convert #{chunk.class} into String")
      @raw_read_bytes += s.bytesize
      s.b
    end

    #: (Integer) -> bool
    def __ensure_raw size
      while @raw_in.bytesize < size
        chunk = __read_raw
        if chunk.nil? || chunk.empty?
          if @io.is_a?(BufferIO) && @io.string_mode?
            __raise_gz_error(GzipFile::Error, "unexpected end of string")
          end
          return false
        end
        @raw_in << chunk
      end
      true
    end

    #: () -> String
    def __read_raw_until_zero
      loop do
        if (idx = @raw_in.byteindex("\0"))
          str = @raw_in.byteslice(0, idx)
          @raw_in = @raw_in.byteslice(idx + 1, @raw_in.bytesize - idx - 1)
          return str
        end
        if @io.is_a?(BufferIO) && @io.string_mode?
          __raise_gz_error(GzipFile::Error, "unexpected end of string")
        end
        chunk = __read_raw
        if chunk.nil? || chunk.empty?
          __raise_gz_error(GzipFile::Error, "unexpected end of file")
        end
        @raw_in << chunk
      end
    end

    #: (Class, String) -> bot
    def __raise_gz_error klass, msg
      exc = klass.new(msg)
      input = @raw_in.empty? ? nil : @raw_in.dup
      exc.instance_variable_set(:@input, input)
      raise exc
    end

    #: () -> void
    def __read_header
      unless __ensure_raw(10)
        __raise_gz_error(GzipFile::Error, "not in gzip format")
      end
      if @raw_in.getbyte(0) != 0x1f || @raw_in.getbyte(1) != 0x8b
        __raise_gz_error(GzipFile::Error, "not in gzip format")
      end
      method = @raw_in.getbyte(2)
      if method != 8
        __raise_gz_error(GzipFile::Error, "unsupported compression method #{method}")
      end
      flags = @raw_in.getbyte(3)
      if (flags & 0x02) != 0
        __raise_gz_error(GzipFile::Error, "multi-part gzip file is not supported")
      elsif (flags & 0x20) != 0
        __raise_gz_error(GzipFile::Error, "encrypted gzip file is not supported")
      elsif (flags & 0xc0) != 0
        __raise_gz_error(GzipFile::Error, sprintf("unknown flags 0x%02x", flags))
      end

      xfl = @raw_in.getbyte(8)
      if (xfl & 4) != 0
        @level = BEST_SPEED
      elsif (xfl & 2) != 0
        @level = BEST_COMPRESSION
      else
        @level = DEFAULT_COMPRESSION
      end

      @mtime = @raw_in.byteslice(4, 4).unpack1("V")
      @os_code = @raw_in.getbyte(9)
      @raw_in = @raw_in.byteslice(10, @raw_in.bytesize - 10)

      if (flags & 0x04) != 0
        __raise_gz_error(GzipFile::Error, "unexpected end of file") unless __ensure_raw(2)
        xlen = @raw_in.byteslice(0, 2).unpack1("v")
        __raise_gz_error(GzipFile::Error, "unexpected end of file") unless __ensure_raw(2 + xlen)
        @raw_in = @raw_in.byteslice(2 + xlen, @raw_in.bytesize - 2 - xlen)
      end

      if (flags & 0x08) != 0
        __raise_gz_error(GzipFile::Error, "unexpected end of file") unless __ensure_raw(1)
        @orig_name = __apply_encoding(__read_raw_until_zero)
      end

      if (flags & 0x10) != 0
        __raise_gz_error(GzipFile::Error, "unexpected end of file") unless __ensure_raw(1)
        @comment = __apply_encoding(__read_raw_until_zero)
      end

      if !@raw_in.empty?
        chunk = @raw_in
        @raw_in = "".b
        __feed_inflate(chunk)
      end
    end

    #: (String) -> void
    def __feed_inflate chunk
      out = @inflate.inflate(chunk)
      if out && !out.empty?
        @buf << out
        @total_out += out.bytesize
      end
      if @inflate.finished?
        unused_in = @inflate.flush_next_in
        @raw_in << unused_in if unused_in && !unused_in.empty?
      end
    end

    #: () -> Integer
    def __read_more
      while !@inflate.finished?
        if !@raw_in.empty?
          chunk = @raw_in
          @raw_in = "".b
          __feed_inflate(chunk)
          break if !@buf.empty? || @inflate.finished?
        end
        chunk = __read_raw
        if chunk.nil?
          unless @inflate.finished?
            __raise_gz_error(GzipFile::Error, "unexpected end of file")
          end
          break
        end
        __feed_inflate(chunk) unless chunk.empty?
        break unless @buf.empty?
      end
      @buf.bytesize
    end

    #: () -> void
    def __check_footer
      @footer_checked = true
      unless __ensure_raw(8)
        __raise_gz_error(NoFooter, "footer is not found")
      end
      expected_crc, expected_len = @raw_in.byteslice(0, 8).unpack("VV")
      @raw_in = @raw_in.byteslice(8, @raw_in.bytesize - 8)
      if @crc != expected_crc
        raise CRCError, "invalid compressed data -- crc error"
      end
      if (@total_out & 0xffffffff) != expected_len
        raise LengthError, "invalid compressed data -- length error"
      end
    end

    #: (String) -> void
    def __calc_crc str
      len = str.bytesize
      if len <= @ungetc_count
        @ungetc_count -= len
      else
        part = @ungetc_count > 0 ? str.byteslice(@ungetc_count, len - @ungetc_count) : str
        @crc = Zlib.crc32(part, @crc)
        @ungetc_count = 0
      end
    end

    #: (String) -> String
    def __apply_encoding str
      str.force_encoding(@external_encoding)
      if @internal_encoding
        str = str.encode(@internal_encoding, @external_encoding, **@transcode_opts)
      end
      str
    end

    #: (Integer) -> Integer
    def __fill len
      return 0 if len == 0
      while !@inflate.finished? && @buf.bytesize < len
        __read_more
      end
      if __stream_finished?
        __check_footer unless @footer_checked
        return -1
      end
      len < @buf.bytesize ? len : @buf.bytesize
    end

    #: (Integer, String?) -> String
    def __shift_buffer len, outbuf
      if @buf.bytesize <= len
        dst = @buf
        @buf = "".b
      else
        dst = @buf.byteslice(0, len)
        @buf = @buf.byteslice(len, @buf.bytesize - len)
      end
      __calc_crc(dst)
      if outbuf
        outbuf.replace(dst)
        return outbuf
      end
      dst
    end

    #: (String?) -> String
    def __read_all outbuf
      while !@inflate.finished?
        __read_more
      end
      if __stream_finished?
        __check_footer unless @footer_checked
        if outbuf
          outbuf.clear
          return outbuf
        end
        return __apply_encoding(+"")
      end
      dst = @buf
      @buf = "".b
      __calc_crc(dst)
      dst = __apply_encoding(dst)
      if outbuf
        outbuf.replace(dst)
        return outbuf
      end
      dst
    end

    #: () -> void
    def __skip_linebreaks
      while @buf.empty?
        return if __stream_finished?
        __read_more
      end
      n = 0
      while n < @buf.bytesize && @buf.getbyte(n) == 10
        n += 1
        if n == @buf.bytesize && !@inflate.finished?
          __shift_buffer(n, nil)
          n = 0
          while @buf.empty? && !@inflate.finished?
            __read_more
          end
        end
      end
      __shift_buffer(n, nil) if n > 0
    end

    #: (*untyped) -> String?
    def __gets *args
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..2)" if args.size > 2
      rs = $/
      limit = nil
      if args.size == 1
        a0 = args[0]
        if a0.nil?
          rs = nil
        elsif a0.is_a?(String)
          rs = a0
        else
          tmp = String.try_convert(a0)
          if tmp
            rs = tmp
          else
            limit = Zlib.__coerce_int(a0)
          end
        end
      elsif args.size == 2
        rs = args[0].nil? ? nil : Zlib.__coerce_str(args[0])
        limit = args[1].nil? ? nil : Zlib.__coerce_int(args[1])
      end

      return +"" if limit == 0

      if rs.nil?
        if limit.nil? || limit < 0
          dst = __read_all(nil)
          return nil if dst.empty?
          @lineno += 1
          return dst
        else
          n = __fill(limit)
          return nil if n <= 0
          dst = __shift_buffer(n, nil)
          @lineno += 1
          return __apply_encoding(dst)
        end
      end

      rspara = rs.empty?
      sep = rspara ? "\n\n".b : rs.b
      __skip_linebreaks if rspara

      while @buf.bytesize < sep.bytesize
        if @inflate.finished?
          if @buf.empty?
            __check_footer unless @footer_checked
            return nil
          end
          @lineno += 1
          dst = __shift_buffer(@buf.bytesize, nil)
          return __apply_encoding(dst)
        end
        __read_more
      end

      loop do
        search_len = limit && limit > 0 && @buf.bytesize > limit ? limit : @buf.bytesize
        idx = @buf.byteindex(sep)
        if idx && idx + sep.bytesize <= search_len
          n = idx + sep.bytesize
          @lineno += 1
          dst = __shift_buffer(n, nil)
          __skip_linebreaks if rspara
          return __apply_encoding(dst)
        end
        if (limit && limit > 0 && @buf.bytesize >= limit) || @inflate.finished?
          n = search_len
          @lineno += 1
          dst = __shift_buffer(n, nil)
          __skip_linebreaks if rspara
          return __apply_encoding(dst)
        end
        __read_more
      end
    end
  end
end
end
