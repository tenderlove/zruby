# frozen_string_literal: true

module GC
  #: () -> nil
  def self.start
    Primitive.rb_gc_start
  end

  #: () -> Integer
  def self.total_time
    Primitive.rb_gc_total_time
  end
end
