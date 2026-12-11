# frozen_string_literal: true

module ZRuby
  # The json gem's API over a native parser and generator. `require "json"` makes
  # this `JSON` and adds `to_json` to every object.
  #
  # Parsing doesn't support `allow_nan`, `allow_trailing_comma`, comments,
  # `create_additions` or `decimal_class`.
  module JSON
    VERSION = "3.1.0"

    NaN = Float::NAN
    Infinity = Float::INFINITY
    MinusInfinity = -Float::INFINITY

    class JSONError < StandardError; end

    class ParserError < JSONError
      # @rbs!
      #   def line: () -> Integer?
      #   def column: () -> Integer?
      attr_reader :line, :column
    end

    class NestingError < ParserError; end

    class GeneratorError < JSONError
      # @rbs!
      #   def invalid_object: () -> untyped
      attr_reader :invalid_object

      #: (untyped, ?untyped) -> void
      def initialize message, invalid_object = nil
        super(message)
        @invalid_object = invalid_object
      end

      #: (*untyped, **untyped) -> String
      def detailed_message *args, **kw
        msg = super
        @invalid_object.nil? ? msg : "#{msg}\nInvalid object: #{@invalid_object.inspect}"
      end
    end

    # Text that `generate` copies into its output as it is.
    class Fragment
      # @rbs!
      #   def json: () -> String
      attr_reader :json

      #: (untyped) -> void
      def initialize json
        str = String.try_convert(json)
        raise TypeError, "no implicit conversion of #{json.class} into String" unless str
        @json = str
      end

      #: (*untyped) -> String
      def to_json *_args
        @json
      end
    end

    # `to_json` for every object, which `require "json"` mixes into Object.
    module GeneratorMethods
      #: (?untyped, *untyped) -> String
      def to_json state = nil, *_rest
        obj = case self
        when nil, false, true, Integer, Float, Array, Hash then self
        else "#{self}"
        end
        State.from_state(state)._generate_no_fallback(obj)
      end
    end

    class State
      #: (untyped, ?untyped, ?untyped) -> untyped
      def self.generate obj, opts = nil, io = nil
        new(opts).generate(obj, io)
      end

      #: (untyped) -> State
      def self.from_state opts
        return opts if opts.is_a?(State)
        new(opts)
      end

      # @rbs!
      #   def indent: () -> String
      #   def space: () -> String
      #   def space_before: () -> String
      #   def object_nl: () -> String
      #   def array_nl: () -> String
      #   def max_nesting: () -> Integer
      #   def depth: () -> Integer
      #   def as_json: () -> untyped
      #   def buffer_initial_length: () -> Integer
      attr_reader :indent, :space, :space_before, :object_nl, :array_nl, :max_nesting, :as_json, :depth, :buffer_initial_length

      #: (?untyped) -> void
      def initialize opts = nil
        @indent = ""
        @space = ""
        @space_before = ""
        @object_nl = ""
        @array_nl = ""
        @max_nesting = 100
        @depth = 0
        @allow_nan = false
        @ascii_only = false
        @script_safe = false
        @strict = false
        @allow_duplicate_key = false
        @as_json = false
        @sort_keys = false
        @buffer_initial_length = 1024
        configure(opts) if opts && !opts.empty?
      end

      #: (untyped) -> self
      def configure opts
        unless opts.is_a?(Hash)
          if opts.respond_to?(:to_hash)
            opts = opts.to_hash
          elsif opts.respond_to?(:to_h)
            opts = opts.to_h
          else
            raise TypeError, "can't convert #{opts.class} into Hash"
          end
        end
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        unknown = []
        opts.each do |key, value|
          case key
          when :indent then self.indent = value
          when :space then self.space = value
          when :space_before then self.space_before = value
          when :object_nl then self.object_nl = value
          when :array_nl then self.array_nl = value
          when :max_nesting then self.max_nesting = value
          when :depth then self.depth = value
          when :allow_nan then @allow_nan = !!value
          when :ascii_only then @ascii_only = !!value
          when :script_safe, :escape_slash then @script_safe = !!value
          when :strict then @strict = !!value
          when :allow_duplicate_key then @allow_duplicate_key = !!value
          when :as_json then @as_json = State.__as_json(value)
          when :sort_keys then @sort_keys = State.__sort_keys(value)
          when :buffer_initial_length then self.buffer_initial_length = value
          when :rfc8785 then raise NotImplementedError, "rfc8785 canonicalization is not supported" if value
          else unknown << key
          end
        end
        unless unknown.empty?
          raise ArgumentError, "unknown keyword#{unknown.size == 1 ? "" : "s"}: #{unknown.map(&:inspect).join(", ")}"
        end
        self
      end
      alias merge configure

      #: (untyped) -> String
      def indent= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        @indent = State.__string(value)
      end

      #: (untyped) -> String
      def space= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        @space = State.__string(value)
      end

      #: (untyped) -> String
      def space_before= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        @space_before = State.__string(value)
      end

      #: (untyped) -> String
      def object_nl= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        @object_nl = State.__string(value)
      end

      #: (untyped) -> String
      def array_nl= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        @array_nl = State.__string(value)
      end

      #: (untyped) -> Integer
      def max_nesting= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        @max_nesting = value ? Primitive.coerce_to(value, :long) : 0
      end

      #: (untyped) -> Integer
      def depth= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        d = value ? Primitive.coerce_to(value, :int) : 0
        raise ArgumentError, "depth must be >= 0 (got #{d})" if d < 0
        raise ArgumentError, "depth is too large (got #{d})" if d > 2147483647
        @depth = d
      end

      #: (untyped) -> Integer
      def buffer_initial_length= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        n = Primitive.coerce_to(value, :int)
        @buffer_initial_length = n if n > 0
        @buffer_initial_length
      end

      #: (untyped) -> untyped
      def as_json= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        @as_json = State.__as_json(value)
      end

      #: (untyped) -> untyped
      def sort_keys= value
        raise FrozenError, "can't modify frozen #{self.class}: #{inspect}" if frozen?
        @sort_keys = State.__sort_keys(value)
      end

      #: () -> untyped
      def sort_keys
        @sort_keys
      end

      #: (untyped) -> untyped
      def self.__as_json value
        return false unless value
        return value if value.is_a?(Proc)
        pr = value.respond_to?(:to_proc) ? value.to_proc : nil
        raise TypeError, "as_json must be a Proc" unless pr.is_a?(Proc)
        pr
      end

      DEFAULT_SORT_KEYS = ->(hash) { hash.sort.to_h }

      #: (untyped) -> untyped
      def self.__sort_keys value
        return value if value.is_a?(Proc)
        return DEFAULT_SORT_KEYS if value == true
        raise TypeError, "The `sort_keys` argument must be a boolean or a Proc" if value
        false
      end

      #: (untyped) -> String
      def self.__string value
        return "" if value.nil?
        Primitive.coerce_to(value, :str).dup.freeze
      end

      #: () -> bool
      def allow_nan?
        @allow_nan
      end

      #: () -> bool
      def ascii_only?
        @ascii_only
      end

      #: () -> bool
      def script_safe?
        @script_safe
      end
      alias escape_slash? script_safe?

      #: () -> bool
      def strict?
        @strict
      end

      #: () -> bool
      def allow_duplicate_key?
        @allow_duplicate_key
      end

      #: () -> bool
      def check_circular?
        @max_nesting != 0
      end

      #: (untyped) -> untyped
      def [] name
        if respond_to?(name)
          __send__(name)
        else
          ivar = :"@#{name}"
          instance_variable_get(ivar) if instance_variable_defined?(ivar)
        end
      end

      #: (untyped, untyped) -> untyped
      def []= name, value
        if respond_to?(:"#{name}=")
          __send__(:"#{name}=", value)
        else
          instance_variable_set(:"@#{name}", value)
        end
      end

      #: () -> Hash[Symbol, untyped]
      def to_h
        {
          indent: @indent, space: @space, space_before: @space_before,
          object_nl: @object_nl, array_nl: @array_nl, as_json: @as_json,
          allow_nan: @allow_nan, ascii_only: @ascii_only, max_nesting: @max_nesting,
          script_safe: @script_safe, strict: @strict, depth: @depth,
          buffer_initial_length: @buffer_initial_length, sort_keys: @sort_keys,
          rfc8785: false, allow_duplicate_key: @allow_duplicate_key,
        }
      end
      alias to_hash to_h

      #: (untyped, ?untyped) -> untyped
      def generate obj, io = nil
        __emit(__generate(obj, true), io)
      end

      #: (untyped, ?untyped) -> untyped
      def _generate_no_fallback obj, io = nil
        __emit(__generate(obj, false), io)
      end

      #: (String, untyped) -> untyped
      def __emit str, io
        return str if io.nil?
        io.write(str)
        io
      end

      #: () -> Integer
      def __flags
        (@allow_nan ? 1 : 0) | (@ascii_only ? 2 : 0) | (@script_safe ? 4 : 0) | (@strict ? 8 : 0)
      end

      #: (untyped, bool) -> String
      def __generate obj, fallback
        config = [@indent, @space, @space_before, @object_nl, @array_nl, __flags, @max_nesting]
        unless @sort_keys || @as_json
          fast = Primitive.rb_zruby_json_generate(obj, config, @depth)
          return fast unless fast.nil?
        end
        buf = +""
        __write(buf, obj, @depth, fallback)
        buf
      end

      #: (String, untyped, Integer, bool) -> void
      def __write buf, obj, depth, fallback
        as_json_called = false
        while true
          if nil.equal?(obj)
            buf << "null"
          elsif true.equal?(obj)
            buf << "true"
          elsif false.equal?(obj)
            buf << "false"
          elsif obj.is_a?(Integer)
            buf << obj.to_s
          elsif obj.is_a?(Float)
            if (obj.nan? || obj.infinite?) && !@allow_nan && @strict && @as_json && !as_json_called
              cast = @as_json.call(obj, false)
              as_json_called = true
              unless cast.equal?(obj)
                obj = cast
                next
              end
            end
            __float(buf, obj)
          elsif obj.is_a?(Symbol)
            @strict ? __string(buf, obj.name) : __fallback(buf, obj, depth)
          # Subclasses fall through, to `to_json` or the strict check.
          elsif obj.is_a?(String) && !(fallback && !obj.instance_of?(String))
            __string(buf, obj)
          elsif obj.is_a?(Hash) && !(fallback && !obj.instance_of?(Hash))
            __object(buf, obj, depth)
          elsif obj.is_a?(Array) && !(fallback && !obj.instance_of?(Array))
            __array(buf, obj, depth)
          elsif obj.is_a?(Fragment)
            buf << obj.json
          elsif @strict
            if @as_json && !as_json_called
              obj = @as_json.call(obj, false)
              as_json_called = true
              next
            end
            raise GeneratorError.new("#{obj.class} not allowed in JSON", obj)
          else
            __fallback(buf, obj, depth)
          end
          break
        end
      end

      #: (String, untyped, Integer) -> void
      def __fallback buf, obj, depth
        unless Primitive.rb_respond_to(obj, :to_json)
          __string(buf, Primitive.send(obj, :to_s))
          return
        end
        saved = @depth
        @depth = depth
        begin
          out = obj.to_json(self)
        ensure
          @depth = saved
        end
        raise TypeError, "wrong argument type #{out.class} (expected String)" unless out.is_a?(String)
        buf << out
      end

      #: (String, Float) -> void
      def __float buf, f
        if f.nan? || f.infinite?
          raise GeneratorError.new("#{f} not allowed in JSON", f) unless @allow_nan
          buf << f.to_s
        else
          buf << Primitive.rb_zruby_json_float(f)
        end
      end

      #: (String, String) -> void
      def __string buf, str
        out = Primitive.rb_zruby_json_escape(str, __flags)
        if out.nil?
          begin
            str = str.encode(Encoding::UTF_8)
          rescue EncodingError => e
            raise GeneratorError.new(e.message, str)
          end
          out = Primitive.rb_zruby_json_escape(str, __flags)
          raise GeneratorError.new("source sequence is illegal/malformed utf-8", str) if out.nil?
        end
        buf << out
      end

      #: (Integer) -> Integer
      def __enter depth
        if @max_nesting != 0 && depth >= @max_nesting
          raise NestingError, "nesting of #{depth + 1} is too deep. Did you try to serialize objects with circular references?"
        end
        depth + 1
      end

      #: (String, Array[untyped], Integer) -> void
      def __array buf, ary, depth
        inner = __enter(depth)
        if ary.empty?
          buf << "[]"
          return
        end
        buf << "[" << @array_nl
        ary.each_with_index do |elem, i|
          buf << "," << @array_nl if i > 0
          buf << (@indent * inner) unless @indent.empty?
          __write(buf, elem, inner, true)
        end
        unless @array_nl.empty?
          buf << @array_nl
          buf << (@indent * depth) unless @indent.empty?
        end
        buf << "]"
      end

      #: (String, Hash[untyped, untyped], Integer) -> void
      def __object buf, hash, depth
        inner = __enter(depth)
        if hash.empty?
          buf << "{}"
          return
        end
        if @sort_keys
          hash = @sort_keys.call(hash)
          raise TypeError, "wrong argument type #{hash.class} (expected Hash)" unless hash.is_a?(Hash)
        end
        buf << "{"
        first = true
        first_kind = nil
        mixed_checked = false
        hash.each do |key, value|
          buf << "," unless first
          first = false
          buf << @object_nl
          buf << (@indent * inner) unless @indent.empty?

          kind = if key.is_a?(String) then :string elsif key.is_a?(Symbol) then :symbol end
          first_kind ||= kind || :other
          # Any key that isn't a String or Symbol can collide with one once converted.
          if (kind ? kind != first_kind : !@strict) && !mixed_checked
            mixed_checked = true
            JSON.__check_mixed_keys(hash) unless @allow_duplicate_key
          end
          key_str = __key(key)
          # A `to_s` that returns a String subclass gets that object's own `to_json`.
          key_str.instance_of?(String) ? __string(buf, key_str) : __write(buf, key_str, inner, true)

          buf << @space_before << ":" << @space
          __write(buf, value, inner, true)
        end
        unless @object_nl.empty?
          buf << @object_nl
          buf << (@indent * depth) unless @indent.empty?
        end
        buf << "}"
      end

      #: (untyped) -> String
      def __key key
        return key if key.instance_of?(String)
        return key.name if key.is_a?(Symbol)
        if key.is_a?(String)
          str = Primitive.send(key, :to_s)
        elsif @strict
          if @as_json
            cast = @as_json.call(key, true)
            return cast if cast.instance_of?(String)
            return cast.name if cast.is_a?(Symbol)
            key = cast unless cast.is_a?(String)
            return cast.to_s if cast.is_a?(String)
          end
          raise GeneratorError.new("#{key.class} not allowed as object key in JSON", key)
        else
          str = Primitive.send(key, :to_s)
        end
        unless str.is_a?(String)
          raise TypeError, "can't convert #{key.class} to String (#{key.class}#to_s gives #{str.class})"
        end
        str
      end
    end

    # A parser and generator configured once: strict generation, with `as_json`
    # (or the block) converting what strict mode rejects.
    class Coder
      PARSER_OPTIONS = %i[
        max_nesting allow_nan allow_trailing_comma allow_comments allow_control_characters
        allow_invalid_escape symbolize_names freeze allow_duplicate_key decimal_class
      ].freeze
      EXCLUDED_GENERATOR_OPTIONS = (PARSER_OPTIONS - %i[max_nesting allow_nan allow_duplicate_key]).freeze

      #: (?object_class: untyped, ?array_class: untyped, ?on_load: untyped, ?strict: bool, **untyped) ?{ (untyped, bool) -> untyped } -> void
      def initialize object_class: nil, array_class: nil, on_load: nil, strict: true, **options, &as_json
        raise ArgumentError, "JSON::Coder requires strict mode" unless strict
        parser_options = options.slice(*PARSER_OPTIONS)
        parser_options[:object_class] = object_class if object_class
        parser_options[:array_class] = array_class if array_class
        parser_options[:on_load] = on_load if on_load
        @parser_config = Parser::Config.new(parser_options).freeze
        generator_options = options.reject { |k, _| EXCLUDED_GENERATOR_OPTIONS.include?(k) }
        @state = State.new(**generator_options, strict: true, as_json: as_json || generator_options[:as_json]).freeze
      end

      #: (untyped, ?untyped) -> untyped
      def dump object, io = nil
        @state.generate(object, io)
      end
      alias generate dump

      #: (untyped) -> untyped
      def load source
        @parser_config.parse(source)
      end
      alias parse load

      #: (untyped) -> untyped
      def load_file path
        load(File.read(path, encoding: Encoding::UTF_8))
      end
    end

    # The class form of `parse`, for code written against the json gem's parser.
    class Parser
      # Parse options checked once, for parsing many documents the same way.
      class Config
        #: (?untyped) -> void
        def initialize opts = nil
          @config = JSON.__parse_config(opts || {}).freeze
        end

        #: (untyped) -> untyped
        def parse source
          JSON.__parse(source, @config)
        end
      end

      # @rbs!
      #   def source: () -> String
      attr_reader :source

      #: (untyped, ?untyped) -> void
      def initialize source, opts = nil
        @source = JSON.__coerce_str(source)
        @opts = opts || {}
      end

      #: () -> untyped
      def parse
        JSON.parse(@source, @opts)
      end

      #: (untyped, ?untyped) -> untyped
      def self.parse source, opts = nil
        JSON.parse(source, opts)
      end
    end

    #: (untyped) -> String
    def self.__coerce_str val
      return val if val.is_a?(String)
      String.try_convert(val) || raise(TypeError, "no implicit conversion of #{val.class} into String")
    end

    #: (untyped, untyped) -> Hash[untyped, untyped]
    def self.__options opts, kw
      return kw if opts.nil?
      h = opts.is_a?(Hash) ? opts : (opts.respond_to?(:to_hash) ? opts.to_hash : opts.to_h)
      kw.empty? ? h : h.merge(kw)
    end

    # A Hash with both String and Symbol keys may name one JSON key twice.
    #: (Hash[untyped, untyped]) -> void
    def self.__check_mixed_keys hash
      seen = {}
      hash.each_key do |key|
        str = key.to_s
        raise GeneratorError, "detected duplicate key #{str.inspect} in #{hash.inspect}" if seen[str]
        seen[str] = true
      end
    end

    # Rebuilds a parsed tree with `object_class`/`array_class`, then hands each value,
    # innermost first, to `on_load`.
    #: (untyped, untyped, untyped, bool, untyped) -> untyped
    def self.__load value, object_class, array_class, freeze, on_load
      case value
      when Array
        items = value.map { |v| __load(v, object_class, array_class, freeze, on_load) }
        if array_class
          value = array_class.new
          items.each { |v| value << v }
        else
          value = freeze ? items.freeze : items
        end
      when Hash
        out = object_class ? object_class.new : {}
        value.each do |k, v|
          out[__load(k, object_class, array_class, freeze, on_load)] = __load(v, object_class, array_class, freeze, on_load)
        end
        out.freeze if freeze && !object_class
        value = out
      end
      on_load ? on_load.call(value) : value
    end

    PARSER_OPTIONS = %i[
      max_nesting allow_nan allow_trailing_comma allow_comments allow_control_characters
      allow_invalid_escape symbolize_names freeze on_load allow_duplicate_key decimal_class
      object_class array_class create_additions create_id
    ].freeze

    # Parse options checked once: `[flags, max_nesting, object_class, array_class, on_load]`.
    #: (untyped) -> Array[untyped]
    def self.__parse_config opts
      unknown = opts.keys.reject { |k| PARSER_OPTIONS.include?(k) }
      unless unknown.empty?
        raise ArgumentError, "unknown keyword#{unknown.size == 1 ? "" : "s"}: #{unknown.map(&:inspect).join(", ")}"
      end
      on_load = opts[:on_load]
      if on_load && !on_load.is_a?(Proc)
        on_load = on_load.respond_to?(:to_proc) ? on_load.to_proc : nil
        raise TypeError, "on_load must be a Proc" unless on_load.is_a?(Proc)
      end
      nesting = opts[:max_nesting]
      nesting = 100 if nesting.nil? && !opts.key?(:max_nesting)
      flags = (opts[:symbolize_names] ? 1 : 0) | (opts[:freeze] ? 2 : 0) | (opts[:allow_duplicate_key] ? 4 : 0)
      [flags, nesting ? Primitive.coerce_to(nesting, :long) : 0, opts[:object_class], opts[:array_class], on_load]
    end

    #: (untyped, Array[untyped]) -> untyped
    def self.__parse source, config
      flags, nesting, object_class, array_class, on_load = config
      source = JSON.__coerce_str(source)
      source = source.dup.force_encoding(Encoding::UTF_8) if source.encoding == Encoding::BINARY
      begin
        value = Primitive.rb_zruby_json_parse(source, ParserError, NestingError, flags, nesting)
      rescue ParserError => e
        if (m = /at line (\d+) column (\d+)\z/.match(e.message))
          e.instance_variable_set(:@line, m[1].to_i)
          e.instance_variable_set(:@column, m[2].to_i)
        end
        raise e
      end
      return value unless object_class || array_class || on_load
      JSON.__load(value, object_class, array_class, flags & 2 != 0, on_load)
    end

    #: (untyped, ?untyped, **untyped) -> untyped
    def parse source, opts = nil, **kw
      JSON.__parse(source, JSON.__parse_config(JSON.__options(opts, kw)))
    end

    #: (untyped, **untyped) -> untyped
    def parse! source, **opts
      parse(source, max_nesting: false, allow_nan: true, **opts)
    end

    #: (untyped, **untyped) -> untyped
    def load_file path, **opts
      parse(File.read(path, encoding: Encoding::UTF_8), **opts)
    end

    #: (untyped, **untyped) -> untyped
    def load_file! path, **opts
      parse!(File.read(path, encoding: Encoding::UTF_8), **opts)
    end

    #: (untyped, ?untyped, ?allow_blank: boolish, **untyped) -> untyped
    def load source, proc = nil, allow_blank: true, **opts
      unless source.is_a?(String)
        if source.respond_to?(:to_str)
          source = source.to_str
        elsif source.respond_to?(:read)
          source = source.read
        elsif source.respond_to?(:to_io)
          source = source.to_io.read
        end
      end
      source = "null" if allow_blank && (source.nil? || (source.is_a?(String) && source.empty?))
      opts = opts.merge(on_load: proc.to_proc) if proc
      parse(source, allow_nan: true, **opts)
    end

    #: (untyped, ?untyped, **untyped) -> untyped
    def unsafe_load source, proc = nil, **opts
      load(source, proc, max_nesting: false, **opts)
    end

    #: (untyped, ?untyped) -> String
    def generate obj, opts = nil
      return opts.generate(obj) if opts.is_a?(State)
      State.generate(obj, opts, nil)
    end

    #: (untyped, ?untyped) -> String
    def fast_generate obj, opts = nil
      generate(obj, opts)
    end

    PRETTY_GENERATE_OPTIONS = { indent: "  ", space: " ", object_nl: "\n", array_nl: "\n" }.freeze

    #: (untyped, ?untyped) -> String
    def pretty_generate obj, opts = nil
      return opts.generate(obj) if opts.is_a?(State)
      options = PRETTY_GENERATE_OPTIONS
      if opts
        unless opts.is_a?(Hash)
          if opts.respond_to?(:to_hash)
            opts = opts.to_hash
          elsif opts.respond_to?(:to_h)
            opts = opts.to_h
          else
            raise TypeError, "can't convert #{opts.class} into Hash"
          end
        end
        options = options.merge(opts)
      end
      State.generate(obj, options, nil)
    end

    #: (untyped, ?untyped, ?untyped, ?untyped) -> untyped
    def dump obj, io = nil, limit = nil, kwargs = nil
      if kwargs.nil?
        if limit.nil?
          if io.is_a?(Hash)
            kwargs = io
            io = nil
          end
        elsif limit.is_a?(Hash)
          kwargs = limit
          limit = nil
        end
      end
      unless io.nil?
        if io.respond_to?(:to_io)
          io = io.to_io
        elsif limit.nil? && !io.respond_to?(:write)
          io, limit = nil, io
        end
      end
      opts = { allow_nan: true }
      opts[:max_nesting] = limit if limit
      opts.merge!(kwargs) if kwargs
      State.generate(obj, opts, io)
    end

    module_function :parse, :parse!, :load_file, :load_file!, :load, :unsafe_load, :generate, :fast_generate, :pretty_generate, :dump

    #: (untyped, ?untyped) -> untyped
    def self.[] object, opts = nil
      opts ||= {}
      return parse(object, **opts) if object.is_a?(String)
      if object.respond_to?(:to_str)
        str = object.to_str
        return parse(str, **opts) if str.is_a?(String)
      end
      generate(object, opts)
    end

    #: () -> singleton(State)
    def self.state
      State
    end
  end
end
