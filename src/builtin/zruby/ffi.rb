# frozen_string_literal: true

module ZRuby
  # Binds C functions in shared libraries as singleton methods, no C extension
  # needed:
  #
  #   module LibC
  #     include ZRuby::FFI
  #
  #     dlopen nil # the running process, and so libc
  #
  #     bind :strlen, [:string], :size_t
  #     bind :abs, [:int], :int
  #   end
  #
  #   LibC.strlen("hello") # => 5
  #
  # A bound function takes at most six integer or pointer arguments and eight
  # floating-point ones, and cannot be variadic. See src/ffi.zig.
  module FFI
    # Codes match `Type` in src/ffi.zig. C type names alias the fixed-width ones
    # under the LP64 model both supported platforms use.
    TYPES = {
      void: 0, int8: 1, uint8: 2, int16: 3, uint16: 4, int32: 5, uint32: 6,
      int64: 7, uint64: 8, float: 9, double: 10, pointer: 11, string: 12, bool: 13,
      char: 1, uchar: 2, short: 3, ushort: 4, int: 5, uint: 6,
      long: 7, ulong: 8, long_long: 7, ulong_long: 8,
      size_t: 8, ssize_t: 7, intptr_t: 7, uintptr_t: 8,
    }.freeze

    MAX_INT_ARGS = 6
    MAX_FLOAT_ARGS = 8

    #: (Module) -> void
    def self.included base
      base.extend ClassMethods
    end

    #: (untyped) -> Integer
    def self.type_code type
      TYPES.fetch(type) { raise ArgumentError, "unknown FFI type: #{type.inspect}" }
    end

    # A handle for the library `name`, or for the running process when `name` is
    # nil. A bare name like "z" or "libz" also tries "libz.dylib" / "libz.so".
    #: (String?) -> Integer
    def self.open name
      if name.nil?
        candidates = [nil]
      else
        name = name.to_path if name.respond_to?(:to_path)
        candidates = library_candidates(name)
      end
      handle = nil
      first_error = nil
      candidates.each do |candidate|
        next if handle
        result = Primitive.rb_ffi_dlopen(candidate)
        if Integer === result
          handle = result
        else
          first_error ||= result
        end
      end
      raise LoadError, first_error unless handle
      handle
    end

    #: (String) -> Array[String]
    def self.library_candidates name
      return [name] if name.include?("/") || name.match?(/\.(so|dylib|bundle)(\.|\z)/)
      ext = RUBY_PLATFORM.include?("darwin") ? "dylib" : "so"
      base = name.start_with?("lib") ? name : "lib#{name}"
      [name, "#{base}.#{ext}"]
    end

    module ClassMethods
      # Opens each library for later `bind` calls to search, in order. With no
      # arguments, opens the running process.
      #: (*String?) -> nil
      def dlopen *names
        names = [nil] if names.empty?
        @ffi_handles ||= []
        names.each { |name| @ffi_handles << FFI.open(name) }
        nil
      end

      # Defines a singleton method `name` that calls the C function `symbol`,
      # converting each argument by `params` and the result by `ret`.
      #: (Symbol | String, Array[Symbol], ?Symbol, ?symbol: String) -> Symbol
      def bind name, params, ret = :void, symbol: name.to_s
        codes = params.map { |type| FFI.type_code(type) }
        floats = codes.count { |code| code == 9 || code == 10 }
        if floats > MAX_FLOAT_ARGS || codes.size - floats > MAX_INT_ARGS
          raise ArgumentError, "#{symbol}: ZRuby::FFI passes at most #{MAX_INT_ARGS} integer and #{MAX_FLOAT_ARGS} floating-point arguments"
        end
        ret_code = FFI.type_code(ret)

        handles = @ffi_handles || (@ffi_handles = [FFI.open(nil)])
        address = nil
        handles.each do |handle|
          address = Primitive.rb_ffi_dlsym(handle, symbol)
          break if address
        end
        raise NameError, "undefined C function '#{symbol}' for #{self}" unless address

        signature = [ret_code, *codes].pack("C*")
        define_singleton_method(name) { |*args| Primitive.rb_ffi_call(address, signature, args) }
      end
    end
  end
end
