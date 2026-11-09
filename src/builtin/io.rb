# frozen_string_literal: true

class IO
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

  def write str
    Primitive.rb_builtin_io_write(self, str)
  end

  def read
    Primitive.rb_builtin_io_read(self)
  end

  def close
    Primitive.rb_builtin_io_close(self)
  end

  def closed?
    Primitive.rb_builtin_io_closed(self)
  end

  def dup
    Primitive.rb_builtin_io_dup self
  end

  def sync= val
    @sync = val
  end

  def sync
    @sync || false
  end

  #: () -> bool
  def tty?
    Primitive.rb_io_isatty(self)
  end
  alias isatty tty?

  #: (String, *untyped) -> nil
  def printf format, *args
    Primitive.send(self, :write, sprintf(format, *args))
    nil
  end

  #: () -> IO
  def flush
    raise IOError, "closed stream" if closed?
    self
  end
end

class IO
  # `write` is what an IO subclass overrides to take this output, as in CRuby.
  def puts *args
    if args.length == 0
      Primitive.send(self, :write, "\n")
      return nil
    end
    args.each do |arg|
      s = if Primitive.rb_builtin_is_string(arg) then arg else arg.to_s end
      Primitive.send(self, :write, s)
      unless Primitive.rb_builtin_str_ends_with_nl(s)
        Primitive.send(self, :write, "\n")
      end
    end
    nil
  end

  def print *args
    args.each do |arg|
      Primitive.send(self, :write, if Primitive.rb_builtin_is_string(arg) then arg else arg.to_s end)
    end
    nil
  end
end

class Object
  def puts(...)
    $stdout.puts(...)
  end

  def print(...)
    $stdout.print(...)
  end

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
