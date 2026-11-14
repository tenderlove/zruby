# frozen_string_literal: true

class EOFError < IOError
end

class IO
  module WaitReadable
  end

  module WaitWritable
  end

  class EAGAINWaitReadable < Errno::EAGAIN
    include WaitReadable
  end

  class EAGAINWaitWritable < Errno::EAGAIN
    include WaitWritable
  end

  class EINPROGRESSWaitWritable < Errno::EINPROGRESS
    include WaitWritable
  end

  # @frozen
  #: (?Array[untyped]?, ?Array[untyped]?, ?Array[untyped]?, ?(Integer | Float | nil)) -> [Array[IO], Array[IO], Array[IO]]?
  def self.select reads, writes = nil, excepts = nil, timeout = nil
    Primitive.rb_builtin_io_select(reads, writes, excepts, timeout)
  end

  # @frozen
  #: (?(Integer | Float | nil)) -> IO?
  def wait_readable timeout = nil
    Primitive.rb_builtin_io_wait(self, false, timeout)
  end

  # @frozen
  #: (?(Integer | Float | nil)) -> IO?
  def wait_writable timeout = nil
    Primitive.rb_builtin_io_wait(self, true, timeout)
  end

  # @frozen
  #: (IO | String, IO | String, ?Integer?, ?Integer?) -> Integer
  def self.copy_stream src, dst, copy_length = nil, src_offset = nil
    src_io = src.is_a?(IO) ? src : nil
    dst_io = dst.is_a?(IO) ? dst : nil
    begin
      src_io ||= File.open(src, "rb")
      dst_io ||= File.open(dst, "wb")
      Primitive.rb_builtin_io_copy_stream(self, src_io, dst_io, copy_length, src_offset)
    ensure
      src_io.close if !src.is_a?(IO) && src_io && !src_io.closed?
      dst_io.close if !dst.is_a?(IO) && dst_io && !dst_io.closed?
    end
  end

  # @frozen
  #: () ?{ (IO, IO) -> untyped } -> (Array[IO] | untyped)
  def self.pipe
    ios = Primitive.rb_builtin_io_pipe
    return ios unless block_given?
    begin
      yield ios[0], ios[1]
    ensure
      ios[0].close unless ios[0].closed?
      ios[1].close unless ios[1].closed?
    end
  end

  # @frozen
  #: (String) -> Integer
  def write str
    Primitive.rb_builtin_io_write(self, str)
  end

  # @frozen
  #: (?Integer?) -> String?
  def read length = nil
    Primitive.rb_builtin_io_read(self, length)
  end

  # @frozen
  #: (?(String | Integer)?, ?Integer?) -> String?
  def gets sep = $/, limit = nil
    if sep.is_a?(Integer) && limit.nil?
      limit = sep
      sep = $/
    end
    return read(limit) if sep.nil?
    unless Primitive.rb_builtin_is_string(sep)
      sep = String.try_convert(sep) || raise(TypeError, "no implicit conversion of #{sep.class} into String")
    end
    Primitive.rb_builtin_io_gets(self, sep, limit)
  end

  # @frozen
  #: (Integer, ?String?, ?exception: bool) -> (String | Symbol | nil)
  def read_nonblock maxlen, outbuf = nil, exception: true
    Primitive.rb_builtin_io_read_nonblock(self, maxlen, outbuf, exception)
  end

  # @frozen
  #: (String, ?exception: bool) -> (Integer | Symbol)
  def write_nonblock str, exception: true
    Primitive.rb_builtin_io_write_nonblock(self, str, exception)
  end

  # @frozen
  #: () -> Integer
  def pos
    Primitive.rb_builtin_io_pos(self)
  end

  # @frozen
  #: () -> Integer
  def tell
    Primitive.rb_builtin_io_pos(self)
  end

  # @frozen
  #: () -> nil
  def close
    Primitive.rb_builtin_io_close(self)
  end

  # @frozen
  #: () -> bool
  def closed?
    Primitive.rb_builtin_io_closed(self)
  end

  # @frozen
  #: () -> Integer
  def fileno
    Primitive.rb_builtin_io_fileno(self)
  end
  alias to_i fileno

  # @frozen
  #: () -> IO
  def dup
    Primitive.rb_builtin_io_dup self
  end

  # @frozen
  #: (IO | String, ?String?) -> IO
  def reopen other, mode = nil
    if mode.nil? && IO === other
      Primitive.rb_io_reopen(self, other, true)
      @sync = other.sync
      return self
    end
    file = File.open(other, mode || Primitive.rb_io_access_mode(self))
    begin
      Primitive.rb_io_reopen(self, file, false)
    ensure
      file.close
    end
    self
  end

  # @frozen
  #: (bool) -> bool
  def sync= val
    @sync = val
  end

  # @frozen
  #: () -> bool
  def sync
    @sync || false
  end

  # @frozen
  #: () -> bool
  def tty?
    Primitive.rb_io_isatty(self)
  end
  alias isatty tty?

  # @frozen
  #: (String, *untyped) -> nil
  def printf format, *args
    Primitive.send(self, :write, sprintf(format, *args))
    nil
  end

  # @frozen
  #: () -> IO
  def flush
    raise IOError, "closed stream" if closed?
    self
  end
end

class IO
  # `write` is what an IO subclass overrides to take this output, as in CRuby.
  # @frozen
  #: (*untyped) -> nil
  def puts *args
    if args.length == 0
      Primitive.send(self, :write, "\n")
      return nil
    end
    args.each { |arg| puts_line arg, [] }
    nil
  end

  # One `puts` argument: an Array, or anything with `to_ary`, goes out an element
  # per line. `seen` holds the Arrays being walked, so one inside itself stops.
  # @frozen
  #: (untyped, Array[untyped]) -> nil
  def puts_line arg, seen
    unless Primitive.rb_builtin_is_string(arg)
      ary = if Primitive.rb_builtin_is_array(arg)
        arg
      elsif arg.respond_to?(:to_ary)
        arg.to_ary
      end
      if ary
        if seen.any? { |s| s.equal?(ary) }
          Primitive.send(self, :write, "[...]\n")
          return nil
        end
        seen.push ary
        ary.each { |e| puts_line e, seen }
        seen.pop
        return nil
      end
    end
    s = if Primitive.rb_builtin_is_string(arg) then arg else arg.to_s end
    Primitive.send(self, :write, s)
    unless Primitive.rb_builtin_str_ends_with_nl(s)
      Primitive.send(self, :write, "\n")
    end
    nil
  end
  private :puts_line

  # @frozen
  #: (untyped) -> self
  def << obj
    Primitive.send(self, :write, if Primitive.rb_builtin_is_string(obj) then obj else obj.to_s end)
    self
  end

  # @frozen
  #: (*untyped) -> nil
  def print *args
    args.each do |arg|
      Primitive.send(self, :write, if Primitive.rb_builtin_is_string(arg) then arg else arg.to_s end)
    end
    nil
  end
end

class Object
  # @frozen
  #: (*untyped) -> nil
  def puts(...)
    $stdout.puts(...)
  end

  # @frozen
  #: (*untyped) -> nil
  def print(...)
    $stdout.print(...)
  end

  # @frozen
  #: (*untyped) -> untyped
  def p *args
    args.each do |arg|
      $stdout.write(arg.inspect)
      $stdout.write("\n")
    end
    if args.length == 0
      nil
    elsif args.length == 1
      args[0]
    else
      args
    end
  end
end

module Warning
  #: (String, ?category: Symbol?) -> nil
  def warn message, category: nil
    $stderr.write message
    nil
  end

  extend Warning
end

module Kernel
  #: (*untyped, ?uplevel: Integer?, ?category: Symbol?) -> nil
  def warn *msgs, uplevel: nil, category: nil
    return nil if $VERBOSE.nil?
    return nil if msgs.empty?

    str = ""
    msgs.each do |msg|
      s = if Primitive.rb_builtin_is_string(msg) then msg else msg.to_s end
      str += s
      str += "\n" unless Primitive.rb_builtin_str_ends_with_nl(s)
    end
    ::Warning.warn str, category: category
  end

  module_function :warn

  # @frozen
  #: (*untyped) -> nil
  def printf *args
    return nil if args.empty?
    out = Primitive.rb_builtin_is_string(args[0]) ? $stdout : args.shift
    out.write(sprintf(*args))
    nil
  end

  module_function :printf

  #: (String) -> String
  def `(cmd)
    Primitive.rb_f_backquote(cmd)
  end

  private :`
end
