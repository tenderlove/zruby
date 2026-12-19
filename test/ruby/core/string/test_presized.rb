require_relative "../../helper"

class TestStringPresized < ZRuby::TestCase
  class MyString < String; end

  def test_multiply_returns_repeated_string_across_bit_patterns
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 13, 15, 16, 17, 63, 64, 100].each do |n|
      expected = +""
      n.times { expected << "ab" }
      assert_equal expected, "ab" * n
    end

    assert_equal "", "" * 0
    assert_equal "", "" * 5
    assert_equal "", "" * (2**63 - 1)
    assert_equal Encoding::BINARY, ("abc".b * 0).encoding
    assert_equal Encoding::BINARY, ("abc".b * 3).encoding
    assert_equal "ééé", "é" * 3
    assert_equal Encoding::UTF_8, ("é" * 3).encoding
    assert_equal String, (MyString.new("hi") * 3).class
    assert_equal "hihihi", MyString.new("hi") * 3

    err = assert_raise(ArgumentError) { "abc" * -1 }
    assert_equal "negative argument", err.message
    err2 = assert_raise(ArgumentError) { "abc" * (2**62) }
    assert_equal "argument too big", err2.message
  end

  def test_b_reverse_ljust_rjust_and_center_return_expected_strings
    s = "héllo"
    b = s.b
    assert_equal Encoding::BINARY, b.encoding
    assert_equal s.bytes, b.bytes
    assert_equal "olléh", s.reverse
    assert_equal Encoding::UTF_8, s.reverse.encoding

    assert_equal "abxyxyx", "ab".ljust(7, "xy")
    assert_equal "xyxyxab", "ab".rjust(7, "xy")
    assert_equal "xyabxyx", "ab".center(7, "xy")
    assert_equal "é😀😀", "é".ljust(3, "😀")
    assert_equal "😀😀é", "é".rjust(3, "😀")
    assert_equal "😀é😀", "é".center(3, "😀")
    assert_equal "abc", "abc".ljust(2, "x")
    assert_equal "abc", "abc".rjust(2, "x")
    assert_equal "abc", "abc".center(2, "x")
  end
end
