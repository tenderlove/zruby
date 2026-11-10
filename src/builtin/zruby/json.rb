module ZRuby
  # JSON text to Ruby values and back, backed by Zig's std.json. Objects parse to
  # Hashes with String keys. `generate` takes nil, true, false, Integers, Floats,
  # Strings, Symbols, Arrays and Hashes (String, Symbol or Integer keys).
  module JSON
    class ParserError < StandardError; end

    # @frozen
    #: (String) -> untyped
    def self.parse(source)
      Primitive.rb_zruby_json_parse(source, ParserError)
    end

    # @frozen
    #: (untyped) -> String
    def self.generate(value)
      Primitive.rb_zruby_json_generate(value)
    end
  end
end
