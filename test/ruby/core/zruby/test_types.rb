require_relative "../../helper"

module TypesFixtures
  class Bar; end

  module Shadow
    class Integer; end

    class User
      #: (::Integer) -> Shadow::Integer
      def go(n) = Shadow::Integer.new
    end
  end

  autoload :NotLoaded, "/nonexistent/types_fixture"

  class Sigs
    #: (Integer) -> String
    #: (String) -> Integer
    def go(x) = x.is_a?(Integer) ? x.to_s : x.size

    #: (Integer n, ?String, *Symbol, k: Bar, ?o: Integer?) { (Integer) -> void } -> bool
    def full(n, s = "", *rest, k:, o: nil) = true

    #: [T] (T) -> T
    def ident(x) = x

    #: (Array[Integer], frozen[String], Hash[Symbol, Integer | nil]) -> (Missing | NotLoaded)
    def gen(a, s, h) = nil

    #: (?) -> untyped
    def dunno(*) = nil

    def untyped_m = nil
  end

  class Base
    #: Integer
    attr_writer :n

    #: String?
    attr_writer :s
  end

  class Sub < Base
    #: Bar
    attr_writer :b
  end

  #: [T]
  class Box
    #: T
    attr_reader :item

    def initialize(item)
      @item = item
    end
  end
end

class TestZRubyTypes < ZRuby::TestCase
  Types = ZRuby::Types
  F = TypesFixtures

  def test_a_method_returns_one_signature_per_line_in_order
    assert_equal [
      { params: [[:req, :x, Integer]], returns: String },
      { params: [[:req, :x, String]], returns: Integer },
    ], Types.of(F::Sigs.instance_method(:go))
    assert_equal Types.of(F::Sigs.instance_method(:go)), Types.of(F::Sigs.new.method(:go))
  end

  def test_parameters_keep_their_kinds_and_names
    sig, = Types.of(F::Sigs.instance_method(:full))
    assert_equal [
      [:req, :n, Integer],
      [:opt, :s, String],
      [:rest, :rest, Symbol],
      [:keyreq, :k, F::Bar],
      [:key, :o, Types::Union.new([Integer, NilClass])],
    ], sig[:params]
    assert_equal Types::Union.new([TrueClass, FalseClass]), sig[:returns]
    assert_equal({ required: true, params: [[:req, nil, Integer]], returns: :void }, sig[:block])
  end

  def test_a_type_variable_is_its_name
    assert_equal [{ params: [[:req, :x, :T]], returns: :T }], Types.of(F::Sigs.instance_method(:ident))
  end

  def test_type_arguments_frozen_and_unresolved_names
    sig, = Types.of(F::Sigs.instance_method(:gen))
    a, s, h = sig[:params].map(&:last)
    assert_equal Types::Generic.new(Array, [Integer]), a
    assert_equal Types::Frozen.new(String), s
    assert_equal "Hash[Symbol, Integer | nil]", h.to_s
    assert_nil sig[:returns]
    assert F.autoload?(:NotLoaded)
  end

  def test_untyped_and_missing_signatures
    assert_equal [{ params: :untyped, returns: :untyped }], Types.of(F::Sigs.instance_method(:dunno))
    assert_equal [], Types.of(F::Sigs.instance_method(:untyped_m))
  end

  def test_names_resolve_where_the_signature_was_written
    sig, = Types.of(F::Shadow::User.instance_method(:go))
    assert_equal [[:req, :n, ::Integer]], sig[:params]
    assert_equal F::Shadow::Integer, sig[:returns]
  end

  def test_builtin_methods_return_their_signatures
    assert_equal({ params: [[:req, nil, Integer]], returns: Integer }, Types.of(1.method(:+)).first)
    sig, = Types.of("a".method(:between?))
    assert_equal [:req, :min, :untyped], sig[:params].first
    assert_equal [{ params: [], returns: Encoding }], Types.of(String.instance_method(:encoding))
  end

  def test_an_instance_returns_its_ivars_and_its_ancestors
    info = Types.of(F::Sub.new)
    assert_equal({ :@n => Integer, :@s => Types::Union.new([String, NilClass]), :@b => F::Bar }, info[:ivars])
    assert_equal({}, info[:bound_types])
    assert_equal({ ivars: {}, bound_types: {} }, Types.of(F::Sub))
  end

  def test_an_instance_resolves_its_type_parameters
    bound = TypesFixtures::Box.new(1) #: TypesFixtures::Box[Integer]
    assert_equal({ ivars: { :@item => Integer }, bound_types: { T: Integer } }, Types.of(bound))
    assert_equal({ ivars: { :@item => :T }, bound_types: { T: nil } }, Types.of(F::Box.new(1)))
  end

  def test_type_objects_match_values
    union = Types::Union.new([Integer, NilClass])
    assert union === 1
    assert union === nil
    refute union === "x"
    assert Types::Frozen.new(String) === "x".freeze
    refute Types::Frozen.new(String) === +"x"
    liar = Class.new { def frozen? = true }.new
    refute Types::Frozen.new(:untyped) === liar
    refute Types::Frozen.new(:untyped) === BasicObject.new
    members = [Integer]
    Types::Union.new(members)
    refute members.frozen?
    assert Types::Generic.new(Array, [Integer]) === []
    assert_equal "#<ZRuby::Types::Union Integer | nil>", union.inspect
    assert_equal "true | false", Types::Union.new([TrueClass, FalseClass]).to_s
  end
end
