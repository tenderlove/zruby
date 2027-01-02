require_relative "../../helper"

class TestMarshalException < ZRuby::TestCase
  def test_dump_and_load_rescued_exception_without_reading_backtrace
    e = begin
      raise "boom"
    rescue => ex
      ex
    end

    loaded = Marshal.load(Marshal.dump(e))
    assert_instance_of RuntimeError, loaded
    assert_equal "boom", loaded.message
    assert_instance_of Array, loaded.backtrace
    refute_predicate loaded.backtrace, :empty?
    assert_equal e.backtrace, loaded.backtrace
  end

  def test_dump_and_load_frozen_rescued_exception
    e = begin
      raise "frozen boom"
    rescue => ex
      ex.freeze
    end

    loaded = Marshal.load(Marshal.dump(e))
    assert_equal "frozen boom", loaded.message
    assert_instance_of Array, loaded.backtrace
    refute_predicate loaded.backtrace, :empty?
  end

  def caused(message, cause)
    raise message, cause: cause
  rescue => e
    e
  end

  def test_cause
    e = caused("outer", caused("inner", nil))
    loaded, inner = Marshal.load(Marshal.dump([e, e.cause]))
    assert_equal "outer", loaded.message
    assert_equal "inner", loaded.cause.message
    assert_equal e.cause.backtrace, loaded.cause.backtrace
    assert_same inner, loaded.cause
    assert_nil loaded.cause.cause
  end

  def test_no_cause
    refute Marshal.dump(RuntimeError.new("x")).include?("cause")
    assert_nil Marshal.load(Marshal.dump(caused("x", nil))).cause
  end

  def test_cause_that_is_not_an_exception
    data = "\x04\bo:\x11RuntimeError\b:\tmesg0:\abt0:\ncausei\x06".b
    error = assert_raise(TypeError) { Marshal.load(data) }
    assert_equal "exception object expected", error.message
  end

  def test_circular_cause
    data = "\x04\bo:\x11RuntimeError\b:\tmesg0:\abt0:\ncause".b
    error = assert_raise(ArgumentError) { Marshal.load(data + "@\x00") }
    assert_equal "circular causes", error.message
    error = assert_raise(ArgumentError) { Marshal.load(data + "o;\x00\x06;\b@\x00") }
    assert_equal "circular causes", error.message
  end
end
