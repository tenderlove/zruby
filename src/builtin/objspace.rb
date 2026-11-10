module ObjectSpace
  # @frozen
  #: (untyped) -> Array[untyped]
  def self.reachable_objects_from(obj)
    Primitive.rb_reachable_objects_from(obj)
  end
end
