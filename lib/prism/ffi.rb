# frozen_string_literal: true

# ZRuby's stand-in for prism's FFI backend, which prism.rb loads on any engine
# but CRuby. LibRubyParser below plays the part of the FFI bindings, calling
# the prism ZRuby is built with through ZRuby::Prism. Everything from
# `class << self` down is copied unchanged from prism's lib/prism/ffi.rb.

require "rbconfig"

# We want to eagerly load this file if there are Ractors so that it does not get
# autoloaded from within a non-main Ractor.
require "prism/serialize" if defined?(Ractor)

module Prism # :nodoc:
  module LibRubyParser # :nodoc:
    ERRORS_FORMAT = { PM_ERRORS_FORMAT_PLAIN: 1, PM_ERRORS_FORMAT_STYLE: 2, PM_ERRORS_FORMAT_COLOR: 3 }.freeze
    STRING_QUERY = { -2 => :PM_STRING_QUERY_ERROR_VERSION, -1 => :PM_STRING_QUERY_ERROR, 0 => :PM_STRING_QUERY_FALSE, 1 => :PM_STRING_QUERY_TRUE }.freeze

    # Collects what a pm_serialize_* function writes.
    class PrismBuffer # :nodoc:
      attr_accessor :value

      def self.with
        yield new
      end

      def pointer
        self
      end

      def read
        value
      end
    end

    # A String standing where the FFI backend has a pointer and a length.
    class PrismSource # :nodoc:
      PLATFORM_EXPECTS_UTF8 =
        RbConfig::CONFIG["host_os"].match?(/cygwin|mingw|mswin|darwin/i)

      def initialize(string)
        @string = string
      end

      def pointer
        @string
      end

      def length
        @string.bytesize
      end

      def read
        @string
      end

      def self.with_string(string)
        yield new(string)
      end

      # Coerce the positional path and encode it for the filesystem.
      def self.encode_filepath(filepath)
        filepath = String.new(File.path(filepath))
        raise ArgumentError, "path name contains null byte" if filepath.include?("\0")

        if PLATFORM_EXPECTS_UTF8 && (encoding = filepath.encoding) != Encoding::ASCII_8BIT && encoding != Encoding::UTF_8
          filepath = filepath.encode(Encoding::UTF_8)
        end
        filepath
      end

      def self.with_file(filepath)
        yield new(File.binread(filepath))
      end
    end

    # What parse_stream reads, one line per call to its fgets callback, up to
    # an __END__ line, where the parser stops reading.
    class StreamSource # :nodoc:
      attr_reader :source

      def initialize(fgets, feof)
        @source = +""
        until feof.call(nil)
          @line = nil
          fgets.call(self, 4096, nil)
          break unless @line
          @source << @line
          break if @line.chomp == "__END__"
        end
      end

      def write_string(string, length)
        @line = string.byteslice(0, length - 1)
      end

      def null?
        false
      end
    end

    class << self
      def pm_serialize_parse(buffer, source, _length, options)
        buffer.value = ZRuby::Prism.serialize(:parse, source, options)
      end

      def pm_serialize_lex(buffer, source, _length, options)
        buffer.value = ZRuby::Prism.serialize(:lex, source, options)
      end

      def pm_serialize_parse_lex(buffer, source, _length, options)
        buffer.value = ZRuby::Prism.serialize(:parse_lex, source, options)
      end

      def pm_serialize_parse_comments(buffer, source, _length, options)
        buffer.value = ZRuby::Prism.serialize(:parse_comments, source, options)
      end

      def pm_serialize_parse_success_p(source, _length, options)
        ZRuby::Prism.parse_success?(source, options)
      end

      def pm_serialize_parse_errors_format(buffer, source, _length, options, format)
        level, buffer.value = ZRuby::Prism.errors_format(source, options, ERRORS_FORMAT.fetch(format))
        level || -1
      end

      def pm_source_stream_new(_stream, fgets, feof)
        StreamSource.new(fgets, feof)
      end

      def pm_serialize_parse_stream(buffer, stream, options)
        buffer.value = ZRuby::Prism.serialize(:parse, stream.source, options)
      end

      def pm_source_free(_source)
      end

      def pm_options_version_supported_p(version, _length)
        ZRuby::Prism.version_supported?(version)
      end

      %i[local constant method_name keyword].each do |query|
        define_method(:"pm_string_query_#{query}") do |string, _length, _encoding, _encoding_length, version, _version_length|
          STRING_QUERY.fetch(ZRuby::Prism.string_query(query, string, version))
        end
      end
    end
  end

  private_constant :LibRubyParser

  VERSION = ZRuby::Prism.version.freeze

  class << self
    # Mirror the Prism.dump API by using the serialization API.
    def dump(source, **options)
      with_string_options(source, options) { |string, serialized| dump_common(string, serialized) }
    end

    # Mirror the Prism.dump_file API by using the serialization API.
    def dump_file(filepath, **options)
      with_file_options(filepath, options) { |string, serialized| dump_common(string, serialized) }
    end

    # Mirror the Prism.lex API by using the serialization API.
    def lex(code, **options)
      with_string_options(code, options) { |string, serialized| lex_common(string, code, serialized) }
    end

    # Mirror the Prism.lex_file API by using the serialization API.
    def lex_file(filepath, **options)
      with_file_options(filepath, options) { |string, serialized| lex_common(string, string.read, serialized) }
    end

    # Mirror the Prism.parse API by using the serialization API.
    def parse(code, **options)
      with_string_options(code, options) { |string, serialized| parse_common(string, code, serialized) }
    end

    # Mirror the Prism.parse_file API by using the serialization API. This uses
    # native strings instead of Ruby strings because it allows us to use mmap
    # when it is available.
    def parse_file(filepath, **options)
      with_file_options(filepath, options) { |string, serialized| parse_common(string, string.read, serialized) }
    end

    # Mirror the Prism.parse_stream API by using the serialization API.
    def parse_stream(stream, **options)
      serialized = serialize_options(options)

      LibRubyParser::PrismBuffer.with do |buffer|
        # The largest number of bytes a single character can occupy in any
        # encoding Ruby supports. IO#gets(limit) may return up to
        # (max_enc_len - 1) bytes more than requested to avoid splitting a
        # multi-byte character, so we reserve that much headroom (plus the NUL
        # terminator) to guarantee the result fits in the caller's buffer. This
        # mirrors MAX_ENC_LEN in ext/prism/extension.c.
        max_enc_len = 6

        source = +""
        callback = -> (string, size, _) {
          raise "Expected size to be > #{max_enc_len}, got: #{size}" if size <= max_enc_len

          line = String.try_convert(stream.gets(size - max_enc_len))
          if !line.nil?
            # A misbehaving `gets` may ignore the limit; never write past the
            # buffer (one byte is reserved for the NUL terminator).
            line = line.byteslice(0, size - 1) if line.bytesize > size - 1
            source << line
            string.write_string("#{line}\x00", line.bytesize + 1)
          end
        }

        eof_callback = -> (_) { stream.eof?  }

        pm_source = LibRubyParser.pm_source_stream_new(nil, callback, eof_callback)
        begin
          LibRubyParser.pm_serialize_parse_stream(buffer.pointer, pm_source, serialized.bytes)
          result = Prism.load(source, buffer.read, serialized.freeze_result)

          if serialized.error_format && result.failure?
            LibRubyParser::PrismSource.with_string(source) do |string|
              raise_error(string, serialized)
            end
          end

          result
        ensure
          LibRubyParser.pm_source_free(pm_source) if pm_source && !pm_source.null?
        end
      end
    end

    # Mirror the Prism.parse_comments API by using the serialization API.
    def parse_comments(code, **options)
      with_string_options(code, options) { |string, serialized| parse_comments_common(string, code, serialized) }
    end

    # Mirror the Prism.parse_file_comments API by using the serialization
    # API. This uses native strings instead of Ruby strings because it allows us
    # to use mmap when it is available.
    def parse_file_comments(filepath, **options)
      with_file_options(filepath, options) { |string, serialized| parse_comments_common(string, string.read, serialized) }
    end

    # Mirror the Prism.parse_lex API by using the serialization API.
    def parse_lex(code, **options)
      with_string_options(code, options) { |string, serialized| parse_lex_common(string, code, serialized) }
    end

    # Mirror the Prism.parse_lex_file API by using the serialization API.
    def parse_lex_file(filepath, **options)
      with_file_options(filepath, options) { |string, serialized| parse_lex_common(string, string.read, serialized) }
    end

    # Mirror the Prism.parse_success? API by using the serialization API.
    def parse_success?(code, **options)
      with_string_options(code, options) { |string, serialized| parse_file_success_common(string, serialized) }
    end

    # Mirror the Prism.parse_failure? API by using the serialization API.
    def parse_failure?(code, **options)
      !parse_success?(code, **options)
    end

    # Mirror the Prism.parse_file_success? API by using the serialization API.
    def parse_file_success?(filepath, **options)
      with_file_options(filepath, options) { |string, serialized| parse_file_success_common(string, serialized) }
    end

    # Mirror the Prism.parse_file_failure? API by using the serialization API.
    def parse_file_failure?(filepath, **options)
      !parse_file_success?(filepath, **options)
    end

    # Mirror the Prism.profile API by using the serialization API.
    def profile(source, **options)
      with_string_options(source, options) { |string, serialized| profile_common(string, serialized) }
    end

    # Mirror the Prism.profile_file API by using the serialization API.
    def profile_file(filepath, **options)
      with_file_options(filepath, options) { |string, serialized| profile_common(string, serialized) }
    end

    private

    def with_string_options(source, options)
      check_option_type(source, String)
      serialized = serialize_options(options)
      LibRubyParser::PrismSource.with_string(source) { |string| yield string, serialized }
    end

    def with_file_options(path, options)
      filepath = LibRubyParser::PrismSource.encode_filepath(path)
      serialized = serialize_options(options, filepath)
      LibRubyParser::PrismSource.with_file(serialized.filepath) { |string| yield string, serialized }
    end

    def profile_common(string, serialized) # :nodoc:
      raise_error(string, serialized) if serialized.error_format

      LibRubyParser::PrismBuffer.with do |buffer|
        LibRubyParser.pm_serialize_parse(buffer.pointer, string.pointer, string.length, serialized.bytes)
        nil
      end
    end

    def serialize_parse(string, bytes)
      LibRubyParser::PrismBuffer.with do |buffer|
        LibRubyParser.pm_serialize_parse(buffer.pointer, string.pointer, string.length, bytes)
        buffer.read
      end
    end

    def dump_common(string, serialized) # :nodoc:
      raise_error(string, serialized) if serialized.error_format

      dumped = serialize_parse(string, serialized.bytes)
      dumped.freeze if serialized.freeze_result
      dumped
    end

    def lex_common(string, code, serialized) # :nodoc:
      LibRubyParser::PrismBuffer.with do |buffer|
        LibRubyParser.pm_serialize_lex(buffer.pointer, string.pointer, string.length, serialized.bytes)
        result = Serialize.load_lex(code, buffer.read, serialized.freeze_result)

        raise_error(string, serialized) if serialized.error_format && result.failure?
        result
      end
    end

    def parse_common(string, code, serialized) # :nodoc:
      dumped = serialize_parse(string, serialized.bytes)
      result = Serialize.load_parse(code, dumped, serialized.freeze_result)

      raise_error(string, serialized) if serialized.error_format && result.failure?
      result
    end

    def parse_comments_common(string, code, serialized) # :nodoc:
      raise_error(string, serialized) if serialized.error_format

      LibRubyParser::PrismBuffer.with do |buffer|
        LibRubyParser.pm_serialize_parse_comments(buffer.pointer, string.pointer, string.length, serialized.bytes)
        Serialize.load_parse_comments(code, buffer.read, serialized.freeze_result)
      end
    end

    def parse_lex_common(string, code, serialized) # :nodoc:
      LibRubyParser::PrismBuffer.with do |buffer|
        LibRubyParser.pm_serialize_parse_lex(buffer.pointer, string.pointer, string.length, serialized.bytes)
        result = Serialize.load_parse_lex(code, buffer.read, serialized.freeze_result)

        raise_error(string, serialized) if serialized.error_format && result.failure?
        result
      end
    end

    def parse_file_success_common(string, serialized) # :nodoc:
      success = LibRubyParser.pm_serialize_parse_success_p(string.pointer, string.length, serialized.bytes)

      raise_error(string, serialized) if serialized.error_format && !success
      success
    end

    # Return the format for errors, or nil if raising is disabled.
    def raise_error_format_type(value) # :nodoc:
      case value
      when nil
        nil
      when true
        # When given true, mirror the behavior of CRuby itself: color when
        # $stderr is a terminal (unless NO_COLOR is set), bold styling when
        # NO_COLOR is set, plain otherwise. This policy is duplicated in
        # ext/prism/extension.c (build_options_i) and the two must stay in
        # sync.
        if $stderr.respond_to?(:tty?) && $stderr.tty?
          no_color = ENV["NO_COLOR"]
          (no_color.nil? || no_color.empty?) ? :PM_ERRORS_FORMAT_COLOR : :PM_ERRORS_FORMAT_STYLE
        else
          :PM_ERRORS_FORMAT_PLAIN
        end
      when :plain
        :PM_ERRORS_FORMAT_PLAIN
      when :style
        :PM_ERRORS_FORMAT_STYLE
      when :color
        :PM_ERRORS_FORMAT_COLOR
      when Symbol
        raise ArgumentError, "invalid raise_error value: #{value}"
      else
        raise TypeError, "wrong argument type #{value.class} (expected Symbol)"
      end
    end

    # Parse the given source and format any errors that are encountered into
    # an appropriate exception, then raise it. If the source parses without
    # any errors, then return nil.
    def raise_error(string, serialized) # :nodoc:
      LibRubyParser::PrismBuffer.with do |buffer|
        level = LibRubyParser.pm_serialize_parse_errors_format(buffer.pointer, string.pointer, string.length, serialized.bytes, serialized.error_format)
        return if level == -1

        encoding_name, _, message = buffer.read.partition("\0")

        case level
        when 0 # syntax
          error = SyntaxError.new(message.force_encoding(encoding_name))
          error.instance_variable_set(:@path, serialized.filepath)
          raise error
        when 1 # argument
          raise ArgumentError, message.force_encoding(encoding_name)
        when 2 # load
          error = LoadError.new(message.force_encoding(Encoding.find("locale")))
          error.instance_variable_set(:@path, nil)
          raise error
        when 3 # stack
          raise SystemStackError, message.force_encoding(encoding_name)
        when 4 # encoding compatibility
          raise Encoding::CompatibilityError, message.force_encoding(encoding_name)
        else
          raise "Unknown error level: #{level}"
        end
      end
    end

    # Return the value that should be dumped for the command_line option.
    def dump_options_command_line(command_line)
      command_line.each_char.inject(0) do |value, char|
        case char
        when "a" then value | 0b000001
        when "e" then value | 0b000010
        when "l" then value | 0b000100
        when "n" then value | 0b001000
        when "p" then value | 0b010000
        when "x" then value | 0b100000
        else raise ArgumentError, "invalid command_line option: #{char}"
        end
      end
    end

    # Return the value that should be dumped for the version option.
    def dump_options_version(version)
      case version
      when "current"
        version_string_to_number(RUBY_VERSION) || raise(CurrentVersionError, RUBY_VERSION)
      when "latest"
        0 # Handled in pm_parser_init
      when "nearest", nil
        dump = version_string_to_number(RUBY_VERSION)
        return dump if dump
        if RUBY_VERSION < "3.3"
          version_string_to_number("3.3")
        else
          0 # Handled in pm_parser_init
        end
      else
        version_string_to_number(version) || raise(ArgumentError, "invalid version: #{version}")
      end
    end

    # Converts a version string like "4.0.0" or "4.0" into a number.
    # Returns nil if the version is unknown.
    def version_string_to_number(version)
      case version
      when /\A3\.3(\.\d+)?\z/
        1
      when /\A3\.4(\.\d+)?\z/
        2
      when /\A3\.5(\.\d+)?\z/, /\A4\.0(\.\d+)?\z/
        3
      when /\A4\.1(\.\d+)?\z/
        4
      end
    end

    def check_option_type(value, type)
      unless type === value
        actual = Kernel.instance_method(:class).bind_call(value)
        raise TypeError, "wrong argument type #{actual} (expected #{type})"
      end
      value
    end

    def option_string_bytes(value)
      String.instance_method(:b).bind_call(check_option_type(value, String))
    end

    def options_line(value)
      line =
        if Integer === value
          value
        elsif Integer.respond_to?(:try_convert)
          Integer.try_convert(value)
        elsif Kernel.instance_method(:respond_to?).bind_call(value, :to_int, true) # Ruby < 3.1
          value.__send__(:to_int)
        end

      if nil.equal?(line)
        actual = Kernel.instance_method(:class).bind_call(value)
        raise TypeError, "no implicit conversion of #{actual} into Integer"
      end

      check_option_type(line, Integer)
      raise RangeError, "line number out of range: #{line}" unless (-2**31...2**31).cover?(line)

      line
    end

    def dump_options_scopes(scopes)
      scopes = Array.new(check_option_type(scopes, Array))
      bytes = [scopes.length].pack("L")

      scopes.each do |scope|
        forwarding = 0

        case scope
        when Array
          locals = scope
        when Scope
          locals = check_option_type(Scope.instance_method(:locals).bind_call(scope), Array)
          names = check_option_type(Scope.instance_method(:forwarding).bind_call(scope), Array)

          Array.new(names).each do |forward|
            check_option_type(forward, Symbol)

            case forward
            when :*     then forwarding |= 0x1
            when :**    then forwarding |= 0x2
            when :&     then forwarding |= 0x4
            when :"..." then forwarding |= 0x8
            else raise ArgumentError, "invalid forwarding value: #{forward}"
            end
          end
        else
          raise TypeError, "wrong argument type #{scope.class} (expected Array or Prism::Scope)"
        end

        locals = Array.new(locals)
        bytes << [locals.length, forwarding].pack("LC")

        locals.each do |local|
          name = check_option_type(local, Symbol).to_s
          bytes << [name.bytesize, name].pack("La*")
        end
      end

      bytes
    end

    SerializedOptions = Struct.new(:bytes, :error_format, :filepath, :freeze_result)
    private_constant :SerializedOptions

    # Convert each option when it is visited, just as build_options_i does in
    # the native extension. The wire format has its own fixed field order.
    def serialize_options(options, filepath = nil)
      line = 1
      encoding = ""
      encoding_locked = 0
      frozen_string_literal = 0
      command_line = 0
      version = nil
      main_script = 0
      partial_script = 0
      freeze_result = false
      attach_comments = 0
      scopes = nil
      format_type = nil

      options.each do |key, value|
        case key
        when :filepath
          unless nil.equal?(value)
            check_option_type(value, String)
            filepath ||= value
          end
        when :line
          line = options_line(value) unless nil.equal?(value)
        when :encoding
          if false.equal?(value)
            encoding_locked = 1
          elsif !nil.equal?(value)
            encoding = Encoding.find(value)&.name || ""
          end
        when :frozen_string_literal
          frozen_string_literal = value ? 1 : -1 unless nil.equal?(value)
        when :command_line
          command_line = dump_options_command_line(option_string_bytes(value)) unless nil.equal?(value)
        when :version
          version = dump_options_version(option_string_bytes(value)) unless nil.equal?(value)
        when :scopes
          scopes = dump_options_scopes(value) unless nil.equal?(value)
        when :raise_error
          format_type = raise_error_format_type(value)
        when :main_script
          main_script = value ? 1 : 0
        when :partial_script
          partial_script = value ? 1 : 0
        when :freeze
          freeze_result = value ? true : false
        when :attach_comments
          attach_comments = value ? 1 : 0
        else
          check_option_type(key, Symbol)
          raise ArgumentError, "unknown keyword: #{key}"
        end
      end

      # Option conversions may have changed the filepath. Snapshot it now with
      # String.new so packing uses the built-in bytesize even if the caller's
      # String subclass overrides it.
      filepath = filepath ? String.new(filepath) : ""
      bytes = [
        filepath.bytesize,
        filepath,
        line,
        encoding.bytesize,
        encoding,
        frozen_string_literal,
        command_line,
        version || dump_options_version(nil),
        encoding_locked,
        main_script,
        partial_script,
        freeze_result ? 1 : 0,
        attach_comments
      ].pack("L a* l L a* c C7")

      bytes << (scopes || [0].pack("L"))
      SerializedOptions.new(bytes, format_type, filepath, freeze_result)
    end
  end

  # Here we are going to patch StringQuery to put in the class-level methods so
  # that it can maintain a consistent interface
  class StringQuery # :nodoc:
    class << self
      # Mirrors the C extension's StringQuery::local? method.
      def local?(string, version: nil)
        version = query_version(version)
        encoding = string.encoding.name
        result = LibRubyParser.pm_string_query_local(string, string.bytesize, encoding, encoding.bytesize, version, version ? version.bytesize : 0)
        query_result(result, version)
      end

      # Mirrors the C extension's StringQuery::constant? method.
      def constant?(string, version: nil)
        version = query_version(version)
        encoding = string.encoding.name
        result = LibRubyParser.pm_string_query_constant(string, string.bytesize, encoding, encoding.bytesize, version, version ? version.bytesize : 0)
        query_result(result, version)
      end

      # Mirrors the C extension's StringQuery::method_name? method.
      def method_name?(string, version: nil)
        version = query_version(version)
        encoding = string.encoding.name
        result = LibRubyParser.pm_string_query_method_name(string, string.bytesize, encoding, encoding.bytesize, version, version ? version.bytesize : 0)
        query_result(result, version)
      end

      # Mirrors the C extension's StringQuery::keyword? method.
      def keyword?(string, version: nil)
        version = query_version(version)
        encoding = string.encoding.name
        result = LibRubyParser.pm_string_query_keyword(string, string.bytesize, encoding, encoding.bytesize, version, version ? version.bytesize : 0)
        query_result(result, version)
      end

      private

      # Read the version option of a string query the way the version option
      # of the parse methods reads it. The nearest version is the running Ruby
      # if prism supports it, 3.3 for an older Ruby, and otherwise the latest
      # (nil). The current version is the running Ruby, which prism must
      # support. Any other version is passed on as it is, and the query itself
      # checks it.
      def query_version(version)
        case version
        when nil, "nearest"
          if running_version_supported?
            RUBY_VERSION
          elsif RUBY_VERSION < "3.3"
            "3.3"
          end
        when "current"
          raise CurrentVersionError, RUBY_VERSION unless running_version_supported?
          RUBY_VERSION
        else
          version = String.try_convert(version) || raise(TypeError, "no implicit conversion of #{version.class} into String")
          raise ArgumentError, "string contains null byte" if version.include?("\0")
          version
        end
      end

      # Return true if prism supports the version of the running Ruby.
      def running_version_supported?
        LibRubyParser.pm_options_version_supported_p(RUBY_VERSION, RUBY_VERSION.bytesize)
      end

      # Convert a string query result to a Ruby boolean.
      def query_result(result, version)
        case result
        when :PM_STRING_QUERY_ERROR_VERSION
          raise ArgumentError, "invalid version: #{version}"
        when :PM_STRING_QUERY_ERROR
          raise ArgumentError, "Invalid or non ascii-compatible encoding"
        when :PM_STRING_QUERY_FALSE
          false
        when :PM_STRING_QUERY_TRUE
          true
        end
      end
    end
  end
end
