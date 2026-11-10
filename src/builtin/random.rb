# frozen_string_literal: true

class Random
  # @frozen
  #: (Integer) -> String
  def self.urandom n
    Primitive.rb_random_urandom(n)
  end
end
