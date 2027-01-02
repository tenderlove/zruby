require_relative "../../helper"

class TestMarshalRandom < ZRuby::TestCase
  class Dice < Random
    def initialize = super(9)
  end

  def round_trip(obj) = Marshal.load(Marshal.dump(obj))

  def test_continues_from_the_same_position
    random = Random.new(5)
    [0, 1, 700].each do |draws|
      draws.times { random.rand }
      copy = round_trip(random)
      assert_equal random, copy
      assert_equal 5, copy.seed
      assert_equal Array.new(700) { random.dup.rand }, Array.new(700) { copy.dup.rand }
      assert_equal random.dup.bytes(5000), copy.bytes(5000)
    end
  end

  def test_large_seed_and_subclass
    assert_equal 2**100, round_trip(Random.new(2**100)).seed
    dice = Dice.new
    copy = round_trip(dice)
    assert_equal Dice, copy.class
    assert_equal dice.rand, copy.rand
  end

  # Checked against Ruby: the size and byte sum of `Marshal.dump(Random.new(5))`.
  def test_dumps_the_bytes_ruby_does
    dump = Marshal.dump(Random.new(5))
    assert_equal [2518, 320321], [dump.bytesize, dump.sum(64)]
  end

  def test_dump_seeds_a_generator_that_has_not_been
    random = Random.allocate
    copy = round_trip(random)
    assert_equal random.seed, copy.seed
    assert_equal random.rand, copy.rand
  end

  def test_missing_position_and_seed
    random = Random.allocate
    random.__send__(:marshal_load, [5])
    assert_equal 0, random.seed
  end

  def test_rejects_bad_data
    {
      [] => "wrong dump data",
      [1, 0, 3] => "wrong value",
      [1, 625, 3] => "wrong value",
    }.each do |data, message|
      error = assert_raise(ArgumentError) { Random.allocate.__send__(:marshal_load, data) }
      assert_equal message, error.message
    end
    assert_raise(TypeError) { Random.allocate.__send__(:marshal_load, 1) }
    assert_raise(TypeError) { Random.allocate.__send__(:marshal_load, [1, 1, nil]) }
    assert_raise(FrozenError) { Random.new(1).freeze.__send__(:marshal_load, [1, 1, 1]) }
  end
end
