# encoding: us-ascii
class Symbol
  #: () -> String
  def to_s
    Primitive.rb_builtin_sym_to_s(self)
  end

  #: () -> String
  def inspect
    ":" + to_s
  end
end
