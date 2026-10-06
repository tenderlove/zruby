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

  def coerce_to_str obj
    unless Primitive.rb_respond_to(obj, :to_str)
      desc = obj.nil? || obj == true || obj == false ? obj.inspect : obj.class
      raise TypeError, "no implicit conversion of #{desc} into String"
    end
    res = obj.to_str
    unless Primitive.rb_builtin_is_string(res)
      raise TypeError, "can't convert #{obj.class} into String (#{obj.class}#to_str gives #{res.class})"
    end
    res
  end

  def coerce_to_block obj
    unless Primitive.rb_respond_to(obj, :to_proc)
      raise TypeError, "no implicit conversion of #{obj.class} into Proc"
    end
    res = obj.to_proc
    unless Primitive.rb_builtin_is_proc(res)
      raise TypeError, "can't convert #{obj.class} into Proc (#{obj.class}#to_proc gives #{res.class})"
    end
    res
  end
end
