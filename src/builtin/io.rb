class IO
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
end

class Object
  def puts *args
    if args.length == 0
      $stdout.write("\n")
      return nil
    end
    args.each do |arg|
      s = arg.to_s
      $stdout.write(s)
      unless Primitive.rb_builtin_str_ends_with_nl(s)
        $stdout.write("\n")
      end
    end
    nil
  end

  def print *args
    args.each do |arg|
      $stdout.write(arg.to_s)
    end
    nil
  end
end
