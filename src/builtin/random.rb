# frozen_string_literal: true

class Random
  # @frozen
  #: (Integer) -> String
  def self.urandom n
    Primitive.rb_random_urandom(n)
  end

  # @frozen
  #: (?Integer) -> (Integer | Float)
  def self.rand max = 0
    if max == 0
      Primitive.rb_random_float
    else
      Primitive.rb_random_int(max)
    end
  end
end

module Kernel
  # @frozen
  #: (?Integer) -> (Integer | Float)
  def rand max = 0
    Random.rand max
  end
end
