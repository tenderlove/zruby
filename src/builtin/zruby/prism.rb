# frozen_string_literal: true

module ZRuby
  # The prism parser ZRuby is built with, for lib/prism/ffi.rb.
  module Prism
    # @frozen
    #: () -> String
    def self.version
      Primitive.rb_prism_version
    end

    # @frozen
    #: (Symbol, String, String) -> String
    def self.serialize mode, source, options
      Primitive.rb_prism_serialize mode, source, options
    end

    # @frozen
    #: (String, String) -> bool
    def self.parse_success? source, options
      Primitive.rb_prism_parse_success_p source, options
    end

    # @frozen
    #: (String, String, Integer) -> [Integer, String]?
    def self.errors_format source, options, format
      Primitive.rb_prism_errors_format source, options, format
    end

    # @frozen
    #: (Symbol, String, String?) -> Integer
    def self.string_query mode, string, version
      Primitive.rb_prism_string_query mode, string, string.encoding.name, version
    end

    # @frozen
    #: (String) -> bool
    def self.version_supported? version
      Primitive.rb_prism_version_supported_p version
    end
  end
end
