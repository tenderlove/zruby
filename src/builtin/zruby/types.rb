module ZRuby
  # Declared types, as classes.
  #
  # A type that is one class is that class. `Integer | String` is a `Union`,
  # `Array[Integer]` a `Generic` and `frozen[String]` a `Frozen`. An RBS keyword,
  # alias, interface or type variable is its name as a Symbol (`:untyped`, `:int`,
  # `:_ToS`, `:T`), and a constant that isn't defined is nil.
  module Types
    # What the type objects share.
    module Type
      BARE = %i[untyped void self top bot instance class boolish int string interned encoding range].freeze

      #: () -> String
      def inspect
        "#<#{self.class} #{self}>"
      end

      private

      #: (untyped, untyped) -> bool
      def match type, value
        case type
        when nil then false
        when Symbol then type == :untyped || type == :top
        else type === value
        end
      end

      #: (untyped) -> String
      def rbs type
        if type.equal?(NilClass)
          "nil"
        elsif type.equal?(TrueClass)
          "true"
        elsif type.equal?(FalseClass)
          "false"
        elsif type.nil?
          "?"
        elsif Symbol === type && !BARE.include?(type) && !type.start_with?("_") && !type.match?(/\A[A-Z]/)
          type.inspect
        else
          type.to_s
        end
      end
    end

    # A union's members, in the order written.
    class Union
      include Type

      # @rbs!
      #   def types: () -> Array[untyped]

      attr_reader :types

      #: (Array[untyped]) -> void
      def initialize types
        @types = types.dup.freeze
        freeze
      end

      #: (untyped) -> bool
      def === value
        @types.any? { |t| match t, value }
      end

      #: (untyped) -> bool
      def == other
        Union === other && other.types == @types
      end
      alias eql? ==

      #: () -> Integer
      def hash
        [Union, @types].hash
      end

      #: () -> String
      def to_s
        @types.map { |t| rbs t }.join(" | ")
      end
    end

    # A class with type arguments. `===` checks only the class.
    class Generic
      include Type

      # @rbs!
      #   def klass: () -> untyped
      #   def args: () -> Array[untyped]

      attr_reader :klass, :args

      #: (untyped, Array[untyped]) -> void
      def initialize klass, args
        @klass = klass
        @args = args.dup.freeze
        freeze
      end

      #: (untyped) -> bool
      def === value
        match @klass, value
      end

      #: (untyped) -> bool
      def == other
        Generic === other && other.klass == @klass && other.args == @args
      end
      alias eql? ==

      #: () -> Integer
      def hash
        [Generic, @klass, @args].hash
      end

      #: () -> String
      def to_s
        "#{rbs @klass}[#{@args.map { |a| rbs a }.join(", ")}]"
      end
    end

    # `frozen[T]`: a frozen `T`.
    class Frozen
      include Type

      # Not the value's own `frozen?`, which it can override.
      FROZEN_P = Kernel.instance_method(:frozen?)

      # @rbs!
      #   def type: () -> untyped

      attr_reader :type

      #: (untyped) -> void
      def initialize type
        @type = type
        freeze
      end

      #: (untyped) -> bool
      def === value
        FROZEN_P.bind_call(value) && match(@type, value)
      end

      #: (untyped) -> bool
      def == other
        Frozen === other && other.type == @type
      end
      alias eql? ==

      #: () -> Integer
      def hash
        [Frozen, @type].hash
      end

      #: () -> String
      def to_s
        "frozen[#{rbs @type}]"
      end
    end

    # A Method or UnboundMethod's signatures, one Hash per `#:` line in the order
    # written. Any other object's declared ivar types, its ancestors' included, and
    # what its type parameters are bound to.
    # @frozen
    #: (untyped) -> (Array[Hash[Symbol, untyped]] | Hash[Symbol, Hash[Symbol, untyped]])
    def self.of target
      case target
      when Method, UnboundMethod then signatures target
      else instance target
      end
    end

    class << self
      private

      #: (Method | UnboundMethod) -> Array[Hash[Symbol, untyped]]
      def signatures method
        scope, overloads, class_vars = Primitive.rb_types_signatures(method)
        names = method.parameters
        overloads.map do |params, block, returns, vars|
          vars += class_vars
          sig = { params: params(scope, params, vars, names), returns: type(scope, returns, vars) }
          if block
            required, block_params, block_returns = block
            sig[:block] = { required: required, params: params(scope, block_params, vars, nil), returns: type(scope, block_returns, vars) }
          end
          sig
        end
      end

      #: (untyped) -> Hash[Symbol, Hash[Symbol, untyped]]
      def instance obj
        bound = {}
        Primitive.rb_types_bound(obj).each { |param, ty| bound[param] = ty && type(Object, ty, []) }
        params = bound.keys
        ivars = {}
        Primitive.rb_types_ivars(obj).each do |name, cref, ty, param|
          next if ivars.key?(name)
          ivars[name] = param ? bound[params[param]] || params[param] : type(cref, ty, [])
        end
        { ivars: ivars, bound_types: bound }
      end

      # `(?)` is `:untyped`. A parameter the RBS didn't name takes the name of the
      # method's own parameter of the same kind at the same place.
      #: (untyped, Array[untyped]?, Array[Symbol], Array[untyped]?) -> untyped
      def params scope, params, vars, names
        return :untyped unless params
        seen = Hash.new(0)
        params.map do |kind, name, ty|
          at = seen[kind]
          seen[kind] += 1
          name ||= names&.select { |k, _| k == kind }&.dig(at, 1)
          [kind, name, type(scope, ty, vars)]
        end
      end

      #: (untyped, Array[untyped], Array[Symbol]) -> untyped
      def type scope, leaves, vars
        members = leaves.flat_map do |name, args, frozen|
          t = leaf scope, name, args, vars
          t = Frozen.new(t) if frozen
          Union === t ? t.types : [t]
        end.uniq
        members.size == 1 ? members.first : Union.new(members)
      end

      #: (untyped, String, Array[untyped], Array[Symbol]) -> untyped
      def leaf scope, name, args, vars
        t = case name
        when "nil" then NilClass
        when "true" then TrueClass
        when "false" then FalseClass
        when "bool" then Union.new([TrueClass, FalseClass])
        when /\A(::)?[A-Z]/
          vars.include?(name.to_sym) ? name.to_sym : Primitive.rb_types_const(scope, name)
        when /\A:/ then name[1..].to_sym
        when /\A[a-z_]/ then name.to_sym
        end
        return t if t.nil? || args.empty?
        Generic.new(t, args.map { |a| type scope, a, vars })
      end
    end
  end
end
