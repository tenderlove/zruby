class Array
  def each
    i = 0
    until Primitive.rb_builtin_ary_at_end(self, i)
      yield Primitive.rb_builtin_ary_at(self, i)
      #i = Primitive.rb_builtin_fixnum_inc(i)
      i = i.succ
    end
    self
  end
end
