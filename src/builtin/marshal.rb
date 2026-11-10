module Marshal
  MAJOR_VERSION = 4
  MINOR_VERSION = 8

  # @frozen
  #: (*untyped) -> untyped
  def dump *args
    if args.empty? || args.size > 3
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)"
    end
    Primitive.rb_marshal_dump(args)
  end

  # @frozen
  #: (untyped, ?untyped, ?freeze: boolish) -> untyped
  def load source, proc = nil, freeze: false
    Primitive.rb_marshal_load(source, proc, freeze)
  end

  # @frozen
  #: (untyped, ?untyped, ?freeze: boolish) -> untyped
  def restore source, proc = nil, freeze: false
    Primitive.rb_marshal_load(source, proc, freeze)
  end

  module_function :dump, :load, :restore
end
