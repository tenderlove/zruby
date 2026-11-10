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
