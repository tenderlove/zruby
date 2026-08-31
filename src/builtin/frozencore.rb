class RubyVM::FrozenCore
  def coerce_to_ary obj
    if Primitive.rb_respond_to(obj, :to_ary)
      res = obj.to_ary
      if Primitive.rb_is_nil(res)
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
end
