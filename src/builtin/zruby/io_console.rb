# frozen_string_literal: true

module ZRuby
  module IOConsole
    #: (IO) -> String
    def self.get_termios io
      Primitive.rb_io_console_get_termios(io)
    end

    #: (IO, String, ?Integer) -> nil
    def self.set_termios io, bytes, action = 0
      Primitive.rb_io_console_set_termios(io, bytes, action)
    end

    #: (String, Integer, ?untyped, ?untyped, ?untyped) -> untyped
    def self.modify_termios bytes, op, a = -1, b = -1, c = false
      Primitive.rb_io_console_modify_termios(bytes, op, a, b, c)
    end

    #: (IO, ?Array[Integer?]?) -> Array[Integer]
    def self.winsize io, size = nil
      Primitive.rb_io_console_winsize(io, size)
    end

    #: (IO, Integer) -> IO
    def self.flush io, which
      Primitive.rb_io_console_flush(io, which)
    end

    #: (IO) -> String?
    def self.ttyname io
      Primitive.rb_io_console_ttyname(io)
    end
  end
end
