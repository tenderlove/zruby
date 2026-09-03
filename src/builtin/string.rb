class String
  def to_s
    self
  end

  def each_char
    off = 0
    n = bytesize
    while off < n
      c = Primitive.rb_builtin_str_char_at_byte(self, off)
      yield c
      off = off + c.bytesize
    end
    self
  end

  def inspect
    "\"" + self + "\""
  end
end
