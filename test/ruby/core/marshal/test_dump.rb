require_relative "../../helper"
require "monitor"
require "stringio"
require "strscan"

class TestMarshalDump < ZRuby::TestCase
  class Lock < Thread::Mutex; end
  class Table < Hash; end
  class Été; end
  module Naïve; end

  class Temperature
    def initialize(degrees) = @degrees = degrees
    def _dump(_) = [@degrees].pack("C")
    def self._load(data) = new(data.unpack1("C"))
  end

  class List < Array
    def _dump(_) = "".b
  end

  def assert_undumpable(message, obj)
    error = assert_raise(TypeError) { Marshal.dump(obj) }
    assert_equal message, error.message
  end

  def test_no_dump_data
    {
      "Binding" => binding,
      "Dir" => Dir.new("."),
      "Enumerator" => [1].each,
      "Enumerator::ArithmeticSequence" => 1.step(5, 2),
      "Enumerator::Chain" => [1].each + [2],
      "Enumerator::Lazy" => [1].lazy,
      "Enumerator::Product" => Enumerator.product([1], [2]),
      "File::Stat" => File.stat("."),
      "ObjectSpace::WeakMap" => ObjectSpace::WeakMap.new,
      "Proc" => proc {},
      "StringIO" => StringIO.new("a"),
      "StringScanner" => StringScanner.new("a"),
      "Thread" => Thread.current,
      "Thread::Backtrace::Location" => caller_locations(0).first,
      "Thread::Monitor" => Monitor.new,
      "Thread::Mutex" => Thread::Mutex.new,
      "ThreadGroup" => ThreadGroup.new,
      "TestMarshalDump::Lock" => Lock.new,
    }.each { |name, obj| assert_undumpable "no _dump_data is defined for class #{name}", obj }
  end

  def test_other_messages
    assert_undumpable "can't dump IO", $stdout
    assert_undumpable "can't dump MatchData", "a".match(/a/)
    assert_undumpable "can't dump hash with default proc", Hash.new { 1 }
    assert_undumpable "can't dump hash with default proc", [Table.new { 1 }]
    # Not compared with the module's own `inspect`: the GC can move it in between.
    error = assert_raise(TypeError) { Marshal.dump(Object.new.extend(Module.new)) }
    assert_match(/\Acan't dump anonymous class #<Module:0x\h+>\z/, error.message)
  end

  # Each of these would load as an object its own class didn't set up.
  def test_load_rejects_an_object_of_another_type
    %w[Array File Hash String StringIO Thread::Mutex Thread::Queue Time].each do |name|
      data = "\x04\bo:".b << (name.size + 5) << name << 0
      assert_equal "dump format error", assert_raise(ArgumentError) { Marshal.load(data) }.message
    end
  end

  def test_hash_subclass_comparing_by_identity
    table = Table.new(5).compare_by_identity
    table[:a] = 1
    dump = Marshal.dump(table)
    assert_equal "\x04\bC:\eTestMarshalDump::TableC:\tHash}\x06:\x06ai\x06i\n".b, dump
    loaded = Marshal.load(dump)
    assert_equal [Table, true, 1, 5], [loaded.class, loaded.compare_by_identity?, loaded[:a], loaded[:b]]
  end

  def test_dump_method_returning_a_binary_string
    assert_equal "\x04\bu:!TestMarshalDump::Temperature\x06\x14".b, Marshal.dump(Temperature.new(20))
    list = List.new
    list.instance_variable_set(:@a, 1)
    assert_equal "\x04\bIu:\x1ATestMarshalDump::List\x00\x06:\a@ai\x06".b, Marshal.dump(list)
  end

  def test_class_with_a_non_ascii_name
    assert_equal "\x04\bIc\eTestMarshalDump::Été\x06:\x06ET".b, Marshal.dump(Été)
    assert_equal [Été, Naïve, :a, Été], Marshal.load(Marshal.dump([Été, Naïve, :a, Été]))
  end
end
