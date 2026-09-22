# frozen_string_literal: true

module GC
  #: () -> Integer
  def self.total_time
    Primitive.rb_gc_total_time
  end
end
