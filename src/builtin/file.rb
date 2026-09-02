class File < IO
  def self.open(path, *rest)
    mode = rest[0]
    mode = "r" if mode.nil?
    f = Primitive.rb_builtin_file_open(path, mode)
    return f unless block_given?
    begin
      yield f
    ensure
      f.close
    end
  end

  def self.read(path)
    f = File.open(path)
    begin
      f.read
    ensure
      f.close
    end
  end

  def self.dirname(path)
    Primitive.rb_file_dirname(path)
  end

  def self.expand_path(path, *rest)
    Primitive.rb_file_expand_path(path, rest[0])
  end
end
