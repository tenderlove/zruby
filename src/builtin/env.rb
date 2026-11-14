# frozen_string_literal: true

class << ENV
  # @frozen
  #: (*untyped) ?{ (String, String, untyped) -> untyped } -> untyped
  def update *hashes
    resolve = block_given?
    hashes.each do |hash|
      next if hash.equal?(self)
      Primitive.coerce_to(hash, :hash).each do |name, value|
        if resolve
          old = self[name]
          value = yield(name, old, value) unless old.nil?
        end
        self[name] = value
      end
    end
    self
  end

  alias merge! update
end
