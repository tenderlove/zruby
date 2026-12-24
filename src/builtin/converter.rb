class Encoding
  # @rbs!
  #   def self.find: (encoding) -> Encoding
  #   def self._load: (encoding) -> Encoding
  #   def self.list: () -> Array
  #   def self.name_list: () -> Array
  #   def self.aliases: () -> Hash
  #   def self.locale_charmap: () -> String
  #   def self.default_external: () -> Encoding
  #   def self.default_external=: (encoding) -> untyped
  #   def self.default_internal: () -> Encoding?
  #   def self.default_internal=: (encoding?) -> untyped
  #   def self.compatible?: (untyped, untyped) -> Encoding?
  #   def name: () -> String
  #   def names: () -> Array
  #   def inspect: () -> String
  #   def dummy?: () -> bool
  #   def ascii_compatible?: () -> bool
  #   def _dump: (?untyped) -> String
end

class Encoding::InvalidByteSequenceError
  # @rbs!
  #   def error_bytes: () -> String?
  #   def readagain_bytes: () -> String?
  #   def incomplete_input?: () -> bool?
  #   def source_encoding_name: () -> String?
  #   def destination_encoding_name: () -> String?
  #   def source_encoding: () -> Encoding?
  #   def destination_encoding: () -> Encoding?
end

class Encoding::UndefinedConversionError
  # @rbs!
  #   def error_char: () -> String?
  #   def source_encoding_name: () -> String?
  #   def destination_encoding_name: () -> String?
  #   def source_encoding: () -> Encoding?
  #   def destination_encoding: () -> Encoding?
end

class Encoding::Converter
  # @rbs!
  #   def self.asciicompat_encoding: (encoding) -> Encoding?
  #   def self.search_convpath: (encoding, encoding, ?Integer?, **untyped) -> Array
  #   def initialize: (*untyped, **untyped) -> void
  #   def inspect: () -> String
  #   def convpath: () -> Array
  #   def source_encoding: () -> Encoding?
  #   def destination_encoding: () -> Encoding?
  #   def primitive_errinfo: () -> Array
  #   def insert_output: (string) -> nil
  #   def last_error: () -> Exception?
  #   def replacement: () -> String
  #   def replacement=: (string) -> untyped
  #   def ==: (untyped) -> bool?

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
    dst = "".b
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
    dst = "".b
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
