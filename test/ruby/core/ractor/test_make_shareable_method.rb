# frozen_string_literal: true

require_relative "../../helper"

# A Method or UnboundMethod can be made shareable when its receiver already is.
class TestRactorMakeShareableMethod < ZRuby::TestCase
  class Foo
    def answer = 42
  end

  def test_unbound_method
    um = Kernel.instance_method(:puts)
    refute Ractor.shareable?(um)
    assert_same um, Ractor.make_shareable(um)
    assert_predicate um, :frozen?
    assert Ractor.shareable?(um)
  end

  def test_unbound_method_called_from_another_ractor
    um = Ractor.make_shareable(Foo.instance_method(:answer))
    assert_equal 42, Ractor.new(um) { |m| m.bind_call(Foo.new) }.value
  end

  def test_method_with_shareable_receiver
    m = Ractor.make_shareable(1.method(:+))
    assert Ractor.shareable?(m)
    assert_equal 3, Ractor.new(m) { |x| x.call(2) }.value
  end

  def test_method_with_frozen_receiver
    m = Ractor.make_shareable(Ractor.make_shareable(Foo.new).method(:answer))
    assert Ractor.shareable?(m)
    assert_equal 42, Ractor.new(m) { |x| x.call }.value
  end

  # As in CRuby, the receiver isn't frozen to make the Method shareable.
  def test_method_with_unshareable_receiver
    recv = Foo.new
    m = recv.method(:answer)
    assert_raise(Ractor::Error) { Ractor.make_shareable(m) }
    refute_predicate recv, :frozen?
    refute Ractor.shareable?(m)
  end
end
