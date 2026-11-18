# frozen_string_literal: true

class Ractor
  # @frozen
  #: (untyped) -> bool
  def self.shareable? obj
    Primitive.rb_ractor_shareable_p obj
  end

  # @frozen
  #: (untyped, ?copy: bool) -> untyped
  def self.make_shareable obj, copy: false
    raise NotImplementedError, "Ractor.make_shareable(copy: true) is not supported yet" if copy
    while (step = Primitive.rb_ractor_make_shareable(obj))
      kind, o = step
      raise Ractor::Error, "can not make shareable object for #{o.inspect}" if kind == :unshareable
      o.freeze
      raise Ractor::Error, "#freeze does not freeze object correctly" unless o.frozen?
    end
    obj
  end
end
