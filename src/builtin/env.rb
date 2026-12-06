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

  # @frozen
  #: (*untyped) ?{ (String) -> untyped } -> untyped
  def fetch *args
    unless args.size == 1 || args.size == 2
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..2)"
    end
    name = args[0]
    warn "block supersedes default value argument", uplevel: 1 if block_given? && args.size == 2
    key = Primitive.coerce_to(name, :str)
    raise ArgumentError, "bad environment variable name: contains null byte" if key.include?("\0")
    value = self[key]
    return value unless value.nil?
    return yield(name) if block_given?
    raise KeyError.new("key not found: #{name.inspect}", receiver: self, key: name) if args.size == 1
    args[1]
  end

  # @frozen
  #: (String) ?{ (String) -> untyped } -> untyped
  def delete name
    key = Primitive.coerce_to(name, :str)
    raise ArgumentError, "bad environment variable name: contains null byte" if key.include?("\0")
    value = self[key]
    if value.nil?
      return yield(name) if block_given?
      return nil
    end
    self[key] = nil
    value
  end
end
