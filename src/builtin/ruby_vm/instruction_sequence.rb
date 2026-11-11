module RubyVM
  class InstructionSequence
    # @frozen
    #: (String, ?String, ?String?, ?Integer, ?untyped) -> InstructionSequence
    def self.compile source, file = "<compiled>", path = nil, line = 1, options = nil
      Primitive.rb_iseq_compile(source, file)
    end

    # @frozen
    #: () -> untyped
    def eval
      Primitive.rb_iseq_eval(self)
    end
  end
end
