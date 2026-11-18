class Set
  # @frozen
  #: (*untyped) -> instance
  def self.[] *ary
    new ary
  end

  # `to_a` snapshots in insertion order, so this yields in insertion order too and a
  # `delete` from inside the block cannot disturb the walk.
  # @frozen
  #: () ?{ (untyped) -> void } -> self
  def each
    return to_enum(:each) { size } unless block_given?
    to_a.each do |item|
      yield item
    end
    self
  end

  # @frozen
  #: () -> String
  def inspect
    out = "Set["
    first = true
    each do |item|
      out = out + ", " unless first
      out = out + item.inspect
      first = false
    end
    out + "]"
  end

  alias to_s inspect
end
