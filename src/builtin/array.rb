class Array
  def each
    i = 0
    until Primitive.rb_builtin_eql(Primitive.rb_builtin_alen(self), i)
      yield Primitive.rb_builtin_ary_at(self, i)
      i = Primitive.rb_builtin_fixnum_inc(i)
    end
    self
  end

  def inspect
    seen = Set.new
    seen.add(self)
    stack = [[self, 0]]
    out = "["
    until stack.length == 0
      frame = stack[stack.length - 1]
      ary = frame[0]
      idx = frame[1]
      if idx < ary.length
        frame[1] = idx + 1
        out = out + ", " if idx > 0
        item = ary[idx]
        if item.is_a?(Array)
          if seen.include?(item)
            out = out + "[...]"
          else
            seen.add(item)
            stack << [item, 0]
            out = out + "["
          end
        else
          out = out + item.inspect
        end
      else
        out = out + "]"
        seen.delete(ary)
        stack.pop
      end
    end
    out
  end

  alias to_s inspect
end
