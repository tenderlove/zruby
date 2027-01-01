require_relative "../../helper"

class TestStructInitialize < ZRuby::TestCase
  Point = Struct.new(:x, :y)
  Keyword = Struct.new(:x, :y, keyword_init: true)
  Positional = Struct.new(:x, :y, keyword_init: false)

  class Sub < Point
    include Module.new
  end

  def test_fills_missing_members_with_nil
    assert_equal [nil, nil], Point.new.to_a
    assert_equal [1, nil], Point.new(1).to_a
    assert_equal [nil, 2], Point.new(y: 2).to_a
    assert_equal [nil, nil], Keyword.new.to_a
  end

  def test_calling_it_again_resets_every_member
    point = Point.new(1, 2)
    point.send(:initialize, 3)
    assert_equal [3, nil], point.to_a
    point.send(:initialize, y: 4)
    assert_equal [nil, 4], point.to_a
    point.send(:initialize)
    assert_equal [nil, nil], point.to_a
  end

  def test_too_many_leaves_the_members_alone
    point = Point.new(1, 2)
    error = assert_raise(ArgumentError) { point.send(:initialize, 3, 4, 5) }
    assert_equal "struct size differs", error.message
    assert_equal [1, 2], point.to_a
  end

  def test_frozen
    point = Point.new(1, 2).freeze
    assert_raise(FrozenError) { point.send(:initialize, 3) }
    assert_equal [1, 2], point.to_a
  end

  def test_keyword_init
    assert_raise(ArgumentError) { Keyword.new(1) }
    assert_equal [1, nil], Keyword.new({ x: 1 }).to_a
    assert_equal [{ x: 1 }, nil], Positional.new(x: 1).to_a
    assert_equal [{ x: 1 }, nil], Point.new({ x: 1 }).to_a
    assert_equal [1, { x: 2 }], Point.new(1, x: 2).to_a
    error = assert_raise(ArgumentError) { Keyword.new(x: 1, z: 2, w: 3) }
    assert_equal "unknown keywords: z, w", error.message
  end

  def test_subclass
    assert_equal [1, 2], Sub.new(1, 2).to_a
    assert_equal [1, 2], Sub.new(x: 1, y: 2).to_a
    assert_equal %i[x y], Sub.members
    assert_nil Sub.keyword_init?
  end
end
