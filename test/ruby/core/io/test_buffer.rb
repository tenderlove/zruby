require_relative "../../helper"
require "tempfile"

class TestIOBuffer < ZRuby::TestCase
  def assert_message(klass, message, &block)
    assert_equal message, assert_raise(klass, &block).message
  end

  def test_a_type_that_is_a_symbol_made_at_run_time
    buffer = IO::Buffer.new(16)
    name = ["not", "a", "type"].join("_").to_sym
    assert_message(ArgumentError, "Invalid type name!") { buffer.get_value(name, 0) }
    assert_equal 0, buffer.get_value(["U", "8"].join.to_sym, 0)
  end

  def test_kinds_of_buffers
    buffer = IO::Buffer.new(16)
    assert_equal [IO::Buffer::Storage, IO::Buffer::Slice], [buffer.class, buffer.slice(1, 2).class]
    assert_equal [16, true, false, false, false], [buffer.size, buffer.internal?, buffer.mapped?, buffer.external?, buffer.readonly?]
    mapped = IO::Buffer.new(IO::Buffer::PAGE_SIZE)
    assert_equal [true, false], [mapped.mapped?, mapped.internal?]
    assert_equal true, IO::Buffer.new(0).null?
    refute buffer.slice(1, 2).respond_to?(:free)
  end

  def test_a_buffer_of_a_string
    string = +"hello"
    copy = IO::Buffer.for(string)
    string << " world"
    assert_equal ["hello", true, true], [copy.get_string, copy.readonly?, copy.external?]
    assert_raise(IO::Buffer::AccessError) { copy.set_string("x") }

    escaped = nil
    result = IO::Buffer.for(string) do |buffer|
      escaped = buffer
      buffer.set_string("J")
      :result
    end
    assert_equal ["Jello world", :result, true], [string, result, escaped.null?]
    assert_equal "\x01\x02\x00".b, IO::Buffer.string(3) { |buffer| buffer.set_values([:U8, :U8], 0, [1, 2]) }
  end

  # Whatever would change the String under the buffer's feet has to wait.
  def test_the_string_is_locked_during_the_block
    string = +"a string that is too long to have its bytes in the object"
    changes = [
      -> { string << "x" }, -> { string.clear }, -> { string.replace("x") }, -> { string[0] = "xx" }, -> { string.upcase! },
      -> { string.freeze }, -> { string.force_encoding("BINARY") }, -> { string.setbyte(0, 1) }, -> { string.squeeze! },
      -> { string.insert(1, "x") }, -> { string.prepend("x") }, -> { string.slice!(0) }, -> { string.concat("x") },
      -> { string.gsub!("a", "b") }, -> { string.reverse! }, -> { string.chomp!("t") }, -> { IO::Buffer.for(string) {} },
    ]
    before = string.dup
    IO::Buffer.for(string) do
      changes.each { |change| assert_kind_of RuntimeError, assert_raise(RuntimeError, &change) }
    end
    assert_equal before, string
    assert_equal before + "x", string << "x"
  end

  def test_values_of_every_type
    buffer = IO::Buffer.new(64)
    {
      U8: 200, S8: -100, u16: 60_000, U16: 60_000, s16: -30_000, S16: -30_000, u32: 4_000_000_000, U32: 4_000_000_000,
      s32: -2_000_000_000, S32: -2_000_000_000, u64: 2**64 - 1, U64: 2**63 + 5, s64: -2**63, S64: -5,
      u128: 2**128 - 1, U128: 2**100 + 7, s128: -2**127, S128: -7, f32: 1.5, F32: -0.25, f64: 1.1, F64: -1e300,
    }.each do |type, value|
      size = IO::Buffer.size_of(type)
      assert_equal [3 + size, value], [buffer.set_value(type, 3, value), buffer.get_value(type, 3)], type.inspect
    end
    buffer.set_value(:U16, 0, 0x0102)
    assert_equal [0x0201, [1, 2]], [buffer.get_value(:u16, 0), buffer.values(:U8, 0, 2)]
    assert_equal 12, IO::Buffer.size_of([:U32, :F64])
    assert_message(ArgumentError, "Invalid type name!") { buffer.get_value(:U7, 0) }
    assert_message(ArgumentError, "Type extends beyond end of buffer! (offset=61 > size=64)") { buffer.get_value(:U32, 61) }
    assert_message(ArgumentError, "Offset can't be negative!") { buffer.get_value(:U8, -1) }
  end

  def test_iterating
    buffer = IO::Buffer.for("\x00\x01\x00\x02\x00\x03")
    assert_equal [[0, 1], [2, 2], [4, 3]], buffer.each(:U16).to_a
    assert_equal [[2, 2]], buffer.each(:U16, 2, 1).to_a
    assert_equal [1, 0, 2], buffer.each_byte(1, 3).to_a
    assert_equal [1, 2, 3], buffer.values(:U16)
  end

  def test_slices_follow_their_source
    buffer = IO::Buffer.new(8)
    slice = buffer.slice(2, 4)
    inner = slice.slice(1, 2)
    buffer.set_string("abcdefgh")
    inner.set_string("XY")
    assert_equal ["abcXYfgh", "cXYf"], [buffer.get_string, slice.get_string]
    assert_same slice, inner.source
    buffer.resize(4)
    assert_equal [false, true], [slice.valid?, buffer.valid?]
    assert_raise(IO::Buffer::InvalidatedError) { slice.get_string }
    buffer.resize(8)
    assert_equal ["cX\0\0", true], [slice.get_string, slice.valid?]
    assert_message(ArgumentError, "Specified offset+length is bigger than the buffer size!") { buffer.slice(6, 3) }
  end

  def test_locking
    buffer = IO::Buffer.new(4)
    buffer.locked do
      buffer.locked { assert_predicate buffer, :locked? }
      assert_predicate buffer, :locked?
      buffer.set_string("test")
      [:free, :transfer].each { |name| assert_raise(IO::Buffer::LockedError) { buffer.public_send(name) } }
      assert_raise(IO::Buffer::LockedError) { buffer.resize(8) }
      assert_predicate buffer.slice(0, 2), :locked?
    end
    refute buffer.locked?
    moved = buffer.transfer
    assert_equal ["test", true], [moved.get_string, buffer.null?]
    moved.free
    assert_predicate moved, :null?
  end

  def test_copies_and_masks
    buffer = IO::Buffer.new(6)
    assert_equal 3, buffer.copy(IO::Buffer.for("abc"), 1)
    assert_equal 2, buffer.set_string("xyz", 4, 2, 1)
    assert_equal "\0abcyz".b[0, 4] + "yz", buffer.get_string
    # The two ranges overlap.
    buffer.set_string("abcdef")
    buffer.copy(buffer, 2, 4, 0)
    assert_equal "ababcd", buffer.get_string

    ones = IO::Buffer.for("1111")
    mask = IO::Buffer.for("\xFF\x00")
    assert_equal ["1\x001\x00".b, "\xFF1\xFF1".b, "\xCE1\xCE1".b, "\xCE".b * 4],
      [ones & mask, ones | mask, ones ^ mask, ~ones].map(&:get_string)
    assert_equal ["ab", 3], [buffer.slice(0, 2).get_string, IO::Buffer.for("\x07").bit_count]
    assert_raise(IO::Buffer::MaskError) { ones & IO::Buffer.new(0) }
  end

  def test_comparing
    a, b, longer = %w[abc abd abcd].map { |string| IO::Buffer.for(string) }
    assert_equal [true, true, true], [a < b, a == IO::Buffer.for("abc"), b < longer]
  end

  def test_dup_has_its_own_memory
    buffer = IO::Buffer.new(4)
    buffer.set_string("test")
    copy = buffer.dup
    copy.set_string("best")
    assert_equal ["test", "best"], [buffer.get_string, copy.get_string]
  end

  def test_mapping_a_file
    Tempfile.create("buffer") do |file|
      file.write "mapped file"
      file.flush
      shared = IO::Buffer.map(file)
      assert_equal ["mapped file", true, true], [shared.get_string, shared.mapped?, shared.shared?]
      shared.set_string("MAPPED")
      assert_equal "MAPPED file", File.read(file.path)
      copy = IO::Buffer.map(file, nil, 0, IO::Buffer::PRIVATE)
      copy.set_string("only here")
      assert_equal "MAPPED file", File.read(file.path)
      assert_raise(IO::Buffer::AccessError) { IO::Buffer.map(file, nil, 0, IO::Buffer::READONLY).set_string("x") }
      assert_message(ArgumentError, "Size can't be zero!") { IO::Buffer.map(file, 0) }
    end
  end

  def test_reading_and_writing
    reader, writer = IO.pipe
    out = IO::Buffer.for("some text")
    assert_equal [4, 5], [out.write(writer, 0, 4), out.write(writer, 4)]
    buffer = IO::Buffer.new(20)
    assert_equal [9, "some text"], [buffer.read(reader), buffer.get_string(0, 9)]
    writer.close
    assert_equal 0, buffer.read(reader)
    reader.close

    Tempfile.create("buffer") do |file|
      assert_equal [9, 4], [out.write(file), out.pwrite(file, 5, 0, 4)]
      assert_equal [6, "e some"], [buffer.pread(file, 3, 1, 6), buffer.get_string(1, 6)]
      file.rewind
      assert_equal [4, "some", " some"], [buffer.read(file, 0, 4), buffer.get_string(0, 4), file.read]
      File.open(file.path) { |readonly| assert_equal(-Errno::EBADF::Errno, out.write(readonly)) }
    end
  end

  def test_inspect
    buffer = IO::Buffer.for("inspect me\n")
    assert_match(/\A#<IO::Buffer::Storage 0x\h{16}\+11 EXTERNAL READONLY.*>\n0x00000000  69 6e 73 70 65 63 74 20 6d 65 0a +inspect me\.\z/, buffer.inspect)
    # The address changes when a short String moves.
    assert_equal buffer.inspect.lines[0].chomp.sub(/0x\h+/, ""), buffer.to_s.sub(/0x\h+/, "")
    assert_equal "0x00000002  73 70 65 63 spec\n0x00000006  74          t", buffer.hexdump(2, 5, 4)
  end

  def test_other_ractors_and_marshal
    assert_raise(TypeError) { Marshal.dump(IO::Buffer.new(1)) }
    assert_equal "ractor", Ractor.new { buffer = IO::Buffer.new(6); buffer.set_string("ractor"); buffer.get_string }.value
  end
end
