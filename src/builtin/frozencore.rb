class RubyVM::FrozenCore
  def coerce_to_ary obj
    if Primitive.rb_respond_to(obj, :to_ary)
      res = obj.to_ary
      if Primitive.rb_builtin_eql(res, nil)
        [obj]
      elsif Primitive.rb_builtin_is_array(res)
        res
      else
        raise TypeError, "can't convert #{obj.class} to Array (#{obj.class}#to_ary gives #{res.class})"
      end
    else
      [obj]
    end
  end

  # Coerce a splat argument (`foo(*obj)`) to an Array, following the `to_a`
  # rules: an object with `to_a` must return an Array, otherwise the value is
  # wrapped in a one-element Array.
  def coerce_to_a obj
    if Primitive.rb_respond_to(obj, :to_a)
      res = obj.to_a
      if Primitive.rb_builtin_is_array(res)
        res
      else
        raise TypeError, "can't convert #{obj.class} to Array (#{obj.class}#to_a gives #{res.class})"
      end
    else
      [obj]
    end
  end
end
