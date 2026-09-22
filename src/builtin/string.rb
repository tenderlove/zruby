class String
  # The natives in `src/string.zig`. `[]` and the match methods answer with a
  # String *or* nil and the regexp methods with whatever the block returned, so
  # they are left out until the lattice is asked a question they could settle.
  #
  # @rbs!
  #   def length: () -> Integer
  #   def size: () -> Integer
  #   def bytesize: () -> Integer
  #   def hash: () -> Integer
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
end
