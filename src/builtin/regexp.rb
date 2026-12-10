class Regexp
  # @frozen
  #: (Regexp | String, ?untyped, ?untyped, ?timeout: Numeric?) -> Regexp
  def self.new pattern, options = nil, kcode = nil, timeout: nil
    re = Primitive.rb_reg_new(pattern, options, kcode, self)
    Primitive.rb_reg_set_timeout(re, __timeout(timeout)) unless timeout.nil?
    re
  end

  # @frozen
  #: (Regexp | String, ?untyped, ?untyped, ?timeout: Numeric?) -> Regexp
  def self.compile(...)
    new(...)
  end

  # @frozen
  #: (Regexp | String, ?untyped, ?timeout: Numeric?) -> bool
  def self.linear_time? re, options = nil, timeout: nil
    if re.is_a?(Regexp)
      warn "flags ignored", uplevel: 1 unless options.nil?
    else
      re = Primitive.rb_reg_new(re, options, nil, Regexp)
    end
    Primitive.rb_reg_linear_time_p(re)
  end

  # @frozen
  #: () -> Float?
  def self.timeout
    Primitive.rb_reg_timeout(nil)
  end

  # @frozen
  #: (Numeric?) -> Numeric?
  def self.timeout= timeout
    raise Ractor::IsolationError, "can not access Regexp.timeout from non-main Ractors" unless Ractor.main?
    Primitive.rb_reg_set_timeout(nil, __timeout(timeout))
    timeout
  end

  # @frozen
  #: () -> Float?
  def timeout
    Primitive.rb_reg_timeout(self)
  end

  # @frozen
  #: (untyped, ?Integer, ?start: Integer?, ?anchored: bool) -> MatchData?
  def match_at str, pos = 0, start: nil, anchored: true
    if str.nil?
      Primitive.rb_backref_set(nil)
      return nil
    end
    s = str.is_a?(Symbol) ? str.name : Primitive.coerce_to(str, :str)
    bs = s.bytesize
    p = Primitive.coerce_to(pos, :long)
    p += bs if p < 0
    st = start.nil? ? p : Primitive.coerce_to(start, :long)
    if p < 0 || p > bs
      Primitive.rb_backref_set(nil)
      return nil
    end
    raise ArgumentError, "start offset out of range" if st < 0 || st > p
    Primitive.rb_str_check_byte_boundary(s, p)
    Primitive.rb_str_check_byte_boundary(s, st) if st != p
    m = Primitive.rb_reg_match_at(self, s, p, st, anchored, true)
    return yield m if m && block_given?
    m
  end

  # @frozen
  #: (untyped, ?Integer, ?start: Integer?, ?anchored: bool) -> Integer?
  def match_at? str, pos = 0, start: nil, anchored: true
    return nil if str.nil?
    s = str.is_a?(Symbol) ? str.name : Primitive.coerce_to(str, :str)
    bs = s.bytesize
    p = Primitive.coerce_to(pos, :long)
    p += bs if p < 0
    st = start.nil? ? p : Primitive.coerce_to(start, :long)
    return nil if p < 0 || p > bs
    raise ArgumentError, "start offset out of range" if st < 0 || st > p
    Primitive.rb_str_check_byte_boundary(s, p)
    Primitive.rb_str_check_byte_boundary(s, st) if st != p
    Primitive.rb_reg_match_at(self, s, p, st, anchored, false)
  end

  # @frozen
  #: (?untyped) -> (MatchData | String)?
  def self.last_match n = (no_arg = true; nil)
    m = Primitive.rb_backref_get
    return m if no_arg || m.nil?
    m[n]
  end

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

    # A timeout in seconds as a positive Float, or nil.
    # @frozen
    #: (untyped) -> Float?
    def __timeout timeout
      return nil if timeout.nil?
      f = case timeout
      when Float then timeout
      when String, true, false
        desc = timeout.is_a?(String) ? "String" : timeout.inspect
        raise TypeError, "no implicit conversion of #{desc} into Float"
      else
        raise TypeError, "can't convert #{timeout.class} into Float" unless timeout.respond_to?(:to_f)
        timeout.to_f
      end
      raise ArgumentError, "invalid timeout: #{timeout}" unless f > 0
      f
    end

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
