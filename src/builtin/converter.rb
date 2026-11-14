class Encoding::Converter
  # @frozen
  #: (String?, String, ?Integer?, ?Integer?, ?Integer?, **untyped) -> Symbol
  def primitive_convert input, output, output_byteoffset = nil, output_bytesize = nil, flags = nil, **opt
    if !flags.nil?
      raise ArgumentError, "wrong number of arguments (given 6, expected 2..5)" unless opt.empty?
      flags = Primitive.coerce_to(flags, :long)
    else
      flags = 0
      flags |= PARTIAL_INPUT if opt[:partial_input]
      flags |= AFTER_OUTPUT if opt[:after_output]
    end
    output_byteoffset = Primitive.coerce_to(output_byteoffset, :long) unless output_byteoffset.nil?
    output_bytesize = Primitive.coerce_to(output_bytesize, :long) unless output_bytesize.nil?
    output = Primitive.coerce_to(output, :str)
    input = Primitive.coerce_to(input, :str) unless input.nil?
    Primitive.rb_econv_primitive_convert(self, input, output, output_byteoffset, output_bytesize, flags)
  end

  # @frozen
  #: (String) -> String
  def convert source_string
    source_string = Primitive.coerce_to(source_string, :str)
    dst = "".force_encoding(Encoding::BINARY)
    ret = Primitive.rb_econv_primitive_convert(self, source_string.dup, dst, nil, nil, PARTIAL_INPUT)
    if ret == :invalid_byte_sequence || ret == :undefined_conversion || ret == :incomplete_input
      Primitive.rb_econv_raise(self)
    end
    raise ArgumentError, "converter already finished" if ret == :finished
    dst
  end

  # @frozen
  #: () -> String
  def finish
    dst = "".force_encoding(Encoding::BINARY)
    ret = Primitive.rb_econv_primitive_convert(self, nil, dst, nil, nil, 0)
    if ret == :invalid_byte_sequence || ret == :undefined_conversion || ret == :incomplete_input
      Primitive.rb_econv_raise(self)
    end
    dst
  end

  # @frozen
  #: (?Integer?) -> String
  def putback max_numbytes = nil
    max_numbytes = Primitive.coerce_to(max_numbytes, :long) unless max_numbytes.nil?
    Primitive.rb_econv_putback(self, max_numbytes)
  end
end
