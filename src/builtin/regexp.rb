class Regexp
  # @frozen
  #: (*(Regexp | String | Array[Regexp | String])) -> Regexp
  def self.union *args
    if args.size == 1
      first = args[0]
      if Primitive.rb_builtin_is_array(first)
        args = first
      elsif Primitive.rb_respond_to(first, :to_ary)
        args = first.to_ary
      end
    end

    case args.size
    when 0
      /(?!)/
    when 1
      arg = args[0]
      return arg if arg.is_a?(Regexp)
      Regexp.new(Regexp.escape(to_str(arg)))
    else
      patterns = args.map do |arg|
        if arg.is_a?(Regexp)
          arg.to_s
        else
          Regexp.escape(to_str(arg))
        end
      end
      Regexp.new(patterns.join("|"))
    end
  end

  class << self
    private

    # @frozen
    #: (untyped) -> String
    def to_str obj
      return obj if Primitive.rb_builtin_is_string(obj)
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
  end
end
