# frozen_string_literal: true

module Math
  class DomainError < StandardError
  end

  # @frozen
  #: (Integer | Float) -> Float
  def self.sqrt x
    raise DomainError, "Numerical argument is out of domain - sqrt" if x < 0
    x ** 0.5
  end
end
