# frozen_string_literal: true

module GC
  # @frozen
  #: () -> nil
  def self.start
    Primitive.rb_gc_start
  end

  # No collector here has a stress mode to switch, so this only remembers the flag.
  # @frozen
  #: () -> untyped
  def self.stress
    @stress || false
  end

  # @frozen
  #: (untyped) -> untyped
  def self.stress= flag
    @stress = flag
  end

  # @frozen
  #: () -> Integer
  def self.total_time
    Primitive.rb_gc_total_time
  end
end

module ObjectSpace
  # @frozen
  #: (untyped, ?untyped) ?{ () -> untyped } -> Array[untyped]
  def self.define_finalizer obj, action = nil, &block
    if action.nil?
      raise ArgumentError, "wrong number of arguments (given 1, expected 2)" unless block
      action = block
    end
    raise ArgumentError, "wrong type argument #{action.class} (should be callable)" unless action.respond_to?(:call)
    Primitive.rb_define_finalizer(obj, action)
  end

  # @frozen
  #: (untyped) -> untyped
  def self.undefine_finalizer obj
    Primitive.rb_undefine_finalizer(obj)
  end
end
