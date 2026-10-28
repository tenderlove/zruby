# encoding: us-ascii
class Symbol
  #: () -> String
  def to_s
    Primitive.rb_builtin_sym_to_s(self)
  end

  #: () -> Symbol
  def to_sym
    self
  end

  #: () -> Integer
  def length
    to_s.length
  end

  #: () -> Integer
  def size
    to_s.length
  end

  #: () -> String
  def inspect
    ":" + to_s
  end

  #: () -> Proc
  def to_proc
    cached = Primitive.rb_sym_proc_lookup(self)
    return cached unless cached.nil?
    sym = self
    Primitive.rb_sym_proc_store(self, ->(recv, *args, &blk) { recv.public_send(sym, *args, &blk) })
  end
end
