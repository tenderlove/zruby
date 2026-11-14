# encoding: us-ascii
class Symbol
  # @frozen
  #: () -> String
  def to_s
    Primitive.rb_builtin_sym_to_s(self)
  end

  # @frozen
  #: () -> Symbol
  def to_sym
    self
  end

  # @frozen
  #: () -> Integer
  def length
    to_s.length
  end

  # @frozen
  #: () -> Integer
  def size
    to_s.length
  end

  # @frozen
  #: () -> String
  def inspect
    ":" + to_s
  end

  # @frozen
  #: () -> Proc
  def to_proc
    cached = Primitive.rb_sym_proc_lookup(self)
    return cached unless cached.nil?
    sym = self
    pr = ->(recv, *args, &blk) { recv.public_send(sym, *args, &blk) }
    Primitive.rb_setiv(pr, :__symbol__, true)
    Primitive.rb_sym_proc_store(self, pr)
  end
end
