# frozen_string_literal: true

JSON = ZRuby::JSON

class Object
  include JSON::GeneratorMethods
end

module Kernel
  private

  def JSON(object, opts = nil)
    JSON[object, opts]
  end
end
