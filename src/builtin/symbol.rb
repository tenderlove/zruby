# encoding: us-ascii
class Symbol
  def to_s
    Primitive.rb_builtin_sym_to_s(self)
  end

  def inspect
    ":" + to_s
  end
end
