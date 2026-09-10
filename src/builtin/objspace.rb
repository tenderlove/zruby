module ObjectSpace
  def self.reachable_objects_from(obj)
    Primitive.rb_reachable_objects_from(obj)
  end
end
