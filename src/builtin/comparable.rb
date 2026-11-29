# frozen_string_literal: true

module Comparable
  # FIXME: prevent infinite recursion
  # @frozen
  #: (untyped) -> bool
  def ==(other)
    return true if equal?(other)
    c = self <=> other
    return false if c.nil?
    c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, other)
    c == 0
  end

  #: (untyped) -> bool
  def >(other)
    c = Primitive.rb_ensure_cmp(self <=> other, self, other)
    c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, other)
    c > 0
  end

  #: (untyped) -> bool
  def >=(other)
    c = Primitive.rb_ensure_cmp(self <=> other, self, other)
    c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, other)
    c >= 0
  end

  #: (untyped) -> bool
  def <(other)
    c = Primitive.rb_ensure_cmp(self <=> other, self, other)
    c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, other)
    c < 0
  end

  #: (untyped) -> bool
  def <=(other)
    c = Primitive.rb_ensure_cmp(self <=> other, self, other)
    c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, other)
    c <= 0
  end

  # @frozen
  #: (untyped, untyped) -> bool
  def between?(min, max)
    c = Primitive.rb_ensure_cmp(self <=> min, self, min)
    c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, min)
    return false if c < 0
    c = Primitive.rb_ensure_cmp(self <=> max, self, max)
    c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, max)
    c <= 0
  end

  # `clamp(min, max)` or `clamp(range)`. Splatted rather than `max = nil` because an
  # explicit `clamp(x, nil)` is the two-argument form with no upper bound, which a
  # default could not tell apart from the one-argument form.
  # @frozen
  #: (*untyped) -> untyped
  def clamp(*args)
    if args.length == 1
      range = args[0]
      unless range.is_a?(Range)
        name = if range.nil? || range.equal?(true) || range.equal?(false) then range.inspect else range.class.name end
        raise TypeError, "wrong argument type #{name} (expected Range)"
      end
      min = range.begin
      max = range.end
      raise ArgumentError, "cannot clamp with an exclusive range" if !max.nil? && range.exclude_end?
    elsif args.length == 2
      min = args[0]
      max = args[1]
    else
      raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 1..2)"
    end

    if !min.nil? && !max.nil?
      c = Primitive.rb_ensure_cmp(min <=> max, min, max)
      c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, min, max)
      raise ArgumentError, "min argument must be less than or equal to max argument" if c > 0
    end

    unless min.nil?
      c = Primitive.rb_ensure_cmp(self <=> min, self, min)
      c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, min)
      return self if c == 0
      return min if c < 0
    end
    unless max.nil?
      c = Primitive.rb_ensure_cmp(self <=> max, self, max)
      c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, max)
      return max if c > 0
    end
    self
  end
end

class Numeric
  include Comparable
end

class String
  include Comparable
end

class Symbol
  include Comparable
end
