$/ = "\n".freeze

class String
  # The natives in `src/string.zig`. `[]` and the match methods answer with a
  # String *or* nil and the regexp methods with whatever the block returned, so
  # they are left out until the lattice is asked a question they could settle.
  #
  # @rbs!
  #   def length: () -> fix
  #   def size: () -> fix
  #   def bytesize: () -> fix
  #   def hash: () -> fix
  #   def ==: (untyped) -> bool
  #   def eql?: (untyped) -> bool
  #   def +: (String) -> String
  #   def %: (untyped) -> String
  #   def upcase: () -> String
  #   def downcase: () -> String
  #   def capitalize: () -> String
  #   def swapcase: () -> String
  #   def dup: () -> String
  #   def +@: () -> String
  #   def chars: () -> Array
  #   def bytes: () -> Array
  #   def unpack: (String) -> Array

  #: () -> String
  def to_s
    self
  end

  #: () ?{ (String) -> void } -> String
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

  #: () -> String
  def inspect
    "\"" + self + "\""
  end

  #: (?String?) -> String
  def chomp(rs = $/)
    str = dup
    str.chomp!(rs)
    str
  end

  # The default separator strips one trailing "\n", "\r\n" or "\r"; "" strips
  # every trailing newline; anything else strips itself. nil if nothing went.
  #: (?String?) -> String?
  def chomp!(rs = $/)
    # Even when there is nothing to strip, as CRuby does.
    raise FrozenError, "can't modify frozen String: #{inspect}" if frozen?
    len = bytesize
    return nil if len == 0 || rs.nil?
    unless Primitive.rb_builtin_is_string(rs)
      unless Primitive.rb_respond_to(rs, :to_str)
        raise TypeError, "no implicit conversion of #{rs.class} into String"
      end
      rs = rs.to_str
    end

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
end
