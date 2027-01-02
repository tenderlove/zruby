class IO
  # Bytes outside the Ruby heap, or a view of a String's, that IO can read into and
  # write from without copying.
  class Buffer
    include Comparable

    class LockedError < RuntimeError; end
    class AllocationError < RuntimeError; end
    class AccessError < RuntimeError; end
    class InvalidatedError < RuntimeError; end
    class MaskError < ArgumentError; end

    # A buffer that owns its memory, or that stands for all of a String.
    class Storage < Buffer; end

    # A range of another buffer.
    class Slice < Buffer; end

    Primitive.rb_io_buffer_setup(self, Storage, Slice)

    PAGE_SIZE, DEFAULT_SIZE = Primitive.rb_io_buffer_constants
    MAP_ALIGNMENT = PAGE_SIZE
    VERSION = 4

    EXTERNAL = 1
    INTERNAL = 2
    MAPPED = 4
    SHARED = 8
    PRIVATE = 64
    READONLY = 128

    LITTLE_ENDIAN = 4
    BIG_ENDIAN = 8
    HOST_ENDIAN = [1].pack("S") == [1].pack("v") ? LITTLE_ENDIAN : BIG_ENDIAN
    NETWORK_ENDIAN = BIG_ENDIAN

    # @frozen
    #: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped
    def self.new(...)
      equal?(Buffer) ? Storage.new(...) : super
    end

    # Without a block, a read-only buffer of the String as it is now. With one, a buffer
    # that also changes the String, which nothing else can do until the block is done.
    # @frozen
    #: (untyped) ?{ (IO::Buffer) -> untyped } -> untyped
    def self.for string
      klass = storage_class
      string = Primitive.coerce_to(string, :str)
      unless block_given?
        string = String.new(string).freeze unless string.frozen?
        return Primitive.rb_io_buffer_init_string(klass.allocate, string, true)
      end
      buffer = Primitive.rb_io_buffer_init_string(klass.allocate, string, false)
      locked = false
      begin
        locked = Primitive.rb_io_buffer_lock_string(buffer)
        yield buffer
      ensure
        Primitive.rb_io_buffer_release(buffer, locked)
      end
    end

    # @frozen
    #: (untyped) { (IO::Buffer) -> untyped } -> String
    def self.string length
      storage_class
      length = Primitive.coerce_to(length, :long)
      raise ArgumentError, "negative string size (or size too big)" if length < 0
      raise LocalJumpError, "no block given" unless block_given?
      string = "\0".b * length
      self.for(string) { |buffer| yield buffer }
      string
    end

    # @frozen
    #: (untyped, ?untyped, ?untyped, ?untyped) -> untyped
    def self.map file, size = nil, offset = 0, flags = 0
      klass = storage_class
      unless IO === file
        raise TypeError, "expected IO or #fileno, #{file.class} given" unless Primitive.rb_respond_to(file, :to_io)
        file = to_io(file)
      end
      Primitive.rb_io_buffer_map(klass.allocate, file, size, Primitive.coerce_to(offset, :long), flags)
    end

    # @frozen
    #: (untyped) -> Integer
    def self.size_of type
      return Primitive.rb_io_buffer_type_size(type) unless Primitive.rb_builtin_is_array(type)
      total = 0
      type.each { |t| total += Primitive.rb_io_buffer_type_size(t) }
      total
    end

    # @frozen
    #: () -> Class
    def self.storage_class
      return Storage if equal?(Buffer)
      return self if self <= Storage
      raise TypeError, "Storage factory requires IO::Buffer::Storage!"
    end

    # @frozen
    #: (untyped) -> IO
    def self.to_io object
      return object if IO === object
      raise TypeError, "no implicit conversion of #{object.nil? ? "nil" : object.class} into IO" unless Primitive.rb_respond_to(object, :to_io)
      IO.try_convert(object)
    end

    # Yields a buffer that a fiber scheduler reads into. It's gone after the block.
    # @frozen
    #: (Integer) { (IO::Buffer) -> untyped } -> untyped
    def self.with_memory length
      buffer = Storage.new(length, INTERNAL)
      Primitive.rb_io_buffer_lock(buffer)
      begin
        yield buffer
      ensure
        Primitive.rb_io_buffer_release(buffer, true)
      end
    end

    # The same, for writing `string`.
    # @frozen
    #: (String) { (IO::Buffer) -> untyped } -> untyped
    def self.with_string string
      buffer = self.for(string)
      Primitive.rb_io_buffer_lock(buffer)
      begin
        yield buffer
      ensure
        Primitive.rb_io_buffer_release(buffer, true)
      end
    end

    private_class_method :storage_class, :to_io, :with_memory, :with_string

    # @frozen
    #: () -> String
    def to_s
      "#<".b << self.class.to_s << Primitive.rb_io_buffer_describe(self) << ">"
    end

    # @frozen
    #: () -> String
    def inspect
      "#<".b << self.class.to_s << Primitive.rb_io_buffer_describe(self) << ">" << Primitive.rb_io_buffer_preview(self)
    end

    # @frozen
    #: (?untyped, ?untyped, ?untyped) -> String?
    def hexdump offset = nil, length = nil, width = 16
      Primitive.rb_io_buffer_hexdump(self, offset, length, width)
    end

    # @frozen
    #: () -> Integer
    def size
      Primitive.rb_io_buffer_size(self)
    end

    # Whether the source still has the range that this buffer is a view of.
    # @frozen
    #: () -> bool
    def valid?
      Primitive.rb_io_buffer_valid_p(self)
    end

    # @frozen
    #: () -> bool
    def null?
      Primitive.rb_io_buffer_null_p(self)
    end

    # @frozen
    #: () -> bool
    def empty?
      Primitive.rb_io_buffer_size(self) == 0
    end

    # @frozen
    #: () -> bool
    def readonly?
      Primitive.rb_io_buffer_readonly_p(self)
    end

    # @frozen
    #: () -> bool
    def locked?
      Primitive.rb_io_buffer_locked_p(self)
    end

    # Runs the block while nothing can resize, transfer or free the memory.
    # @frozen
    #: () { (IO::Buffer) -> untyped } -> untyped
    def locked
      raise LocalJumpError, "no block given" unless block_given?
      Primitive.rb_io_buffer_lock(self)
      begin
        yield self
      ensure
        Primitive.rb_io_buffer_unlock(self)
      end
    end

    # @frozen
    #: () -> untyped
    def source
      Primitive.rb_io_buffer_source(self)
    end

    # @frozen
    #: (?untyped, ?untyped) -> untyped
    def slice offset = nil, length = nil
      Primitive.rb_io_buffer_init_slice(Slice.allocate, self, offset, length)
    end

    # @frozen
    #: (untyped) -> Integer
    def <=> other
      Primitive.rb_io_buffer_compare(self, other)
    end

    # @frozen
    #: (untyped) -> bool
    def == other
      Primitive.rb_io_buffer_p(other) && Primitive.rb_io_buffer_compare(self, other) == 0
    end

    # @frozen
    #: (untyped) -> self
    def advance amount
      Primitive.rb_io_buffer_advance(self, amount)
    end

    # @frozen
    #: (?untyped, ?untyped, ?untyped) -> self
    def clear value = 0, offset = nil, length = nil
      Primitive.rb_io_buffer_clear(self, value, offset, length)
    end

    # @frozen
    #: (untyped, untyped) -> (Integer | Float)
    def get_value type, offset
      Primitive.rb_io_buffer_get_value(self, type, offset)
    end

    # @frozen
    #: (untyped, untyped) -> Array
    def get_values types, offset
      Primitive.rb_io_buffer_get_values(self, types, offset)
    end

    # @frozen
    #: (untyped, untyped, untyped) -> Integer
    def set_value type, offset, value
      Primitive.rb_io_buffer_set_value(self, type, offset, value)
    end

    # @frozen
    #: (untyped, untyped, untyped) -> Integer
    def set_values types, offset, values
      Primitive.rb_io_buffer_set_values(self, types, offset, values)
    end

    # @frozen
    #: (?untyped, ?untyped, ?untyped) ?{ (Integer, Integer | Float) -> untyped } -> untyped
    def each type = :U8, offset = 0, count = nil
      return to_enum(:each, type, offset, count) unless block_given?
      Primitive.rb_io_buffer_lock(self)
      begin
        count = Primitive.rb_io_buffer_count(self, type, offset, count)
        size = Primitive.rb_io_buffer_type_size(type)
        while count > 0
          yield offset, Primitive.rb_io_buffer_get_value(self, type, offset)
          offset += size
          count -= 1
        end
      ensure
        Primitive.rb_io_buffer_unlock(self)
      end
      self
    end

    # @frozen
    #: (?untyped, ?untyped) ?{ (Integer) -> untyped } -> untyped
    def each_byte offset = 0, count = nil
      return to_enum(:each_byte, offset, count) unless block_given?
      Primitive.rb_io_buffer_lock(self)
      begin
        count = Primitive.rb_io_buffer_count(self, :U8, offset, count)
        raise ArgumentError, "Specified offset+count is bigger than the buffer size!" if offset + count > size
        while count > 0
          yield Primitive.rb_io_buffer_get_value(self, :U8, offset)
          offset += 1
          count -= 1
        end
      ensure
        Primitive.rb_io_buffer_unlock(self)
      end
      self
    end

    # @frozen
    #: (?untyped, ?untyped, ?untyped) -> Array
    def values type = :U8, offset = 0, count = nil
      count = Primitive.rb_io_buffer_count(self, type, offset, count)
      Primitive.rb_io_buffer_values(self, type, offset, count)
    end

    # @frozen
    #: (untyped, ?untyped, ?untyped, ?untyped) -> Integer
    def copy source, offset = 0, length = nil, source_offset = 0
      Primitive.rb_io_buffer_copy(self, source, offset, length, source_offset)
    end

    # @frozen
    #: (?untyped, ?untyped, ?untyped) -> String
    def get_string offset = nil, length = nil, encoding = Encoding::BINARY
      unless Encoding === encoding
        # Converting it can change the buffer, but not which range is meant.
        offset, length = Primitive.rb_io_buffer_range(self, offset, length)
        name = Primitive.coerce_to(encoding, :str)
        encoding = begin
          Encoding.find(name)
        rescue ArgumentError
          Encoding::BINARY
        end
      end
      Primitive.rb_io_buffer_get_string(self, offset, length).force_encoding(encoding)
    end

    # @frozen
    #: (untyped, ?untyped, ?untyped, ?untyped) -> Integer
    def set_string string, offset = 0, length = nil, source_offset = 0
      Primitive.rb_io_buffer_set_string(self, Primitive.coerce_to(string, :str), offset, length, source_offset)
    end

    # @frozen
    #: (untyped) -> untyped
    def & mask
      Primitive.rb_io_buffer_mask(self, 0, mask, Storage.allocate)
    end

    # @frozen
    #: (untyped) -> untyped
    def | mask
      Primitive.rb_io_buffer_mask(self, 1, mask, Storage.allocate)
    end

    # @frozen
    #: (untyped) -> untyped
    def ^ mask
      Primitive.rb_io_buffer_mask(self, 2, mask, Storage.allocate)
    end

    # @frozen
    #: () -> untyped
    def ~
      Primitive.rb_io_buffer_mask(self, 3, nil, Storage.allocate)
    end

    # @frozen
    #: (untyped) -> self
    def and! mask
      Primitive.rb_io_buffer_mask_inplace(self, 0, mask)
    end

    # @frozen
    #: (untyped) -> self
    def or! mask
      Primitive.rb_io_buffer_mask_inplace(self, 1, mask)
    end

    # @frozen
    #: (untyped) -> self
    def xor! mask
      Primitive.rb_io_buffer_mask_inplace(self, 2, mask)
    end

    # @frozen
    #: () -> self
    def not!
      Primitive.rb_io_buffer_mask_inplace(self, 3, nil)
    end

    # @frozen
    #: (?untyped, ?untyped) -> Integer
    def bit_count offset = nil, length = nil
      Primitive.rb_io_buffer_bit_count(self, offset, length)
    end

    # These four make one system call and return how many bytes it moved, or the errno as
    # a negative number.

    # @frozen
    #: (untyped, ?untyped, ?untyped) -> untyped
    def read io, offset = nil, length = nil
      transput(io, nil, offset, length, false)
    end

    # @frozen
    #: (untyped, untyped, ?untyped, ?untyped) -> untyped
    def pread io, from, offset = nil, length = nil
      transput(io, Primitive.coerce_to(from, :long), offset, length, false)
    end

    # @frozen
    #: (untyped, ?untyped, ?untyped) -> untyped
    def write io, offset = nil, length = nil
      transput(io, nil, offset, length, true)
    end

    # @frozen
    #: (untyped, untyped, ?untyped, ?untyped) -> untyped
    def pwrite io, from, offset = nil, length = nil
      transput(io, Primitive.coerce_to(from, :long), offset, length, true)
    end

    private

    # @frozen
    #: (untyped, Integer?, untyped, untyped, bool) -> untyped
    def transput io, from, offset, length, writing
      io = Primitive.send(Buffer, :to_io, io)
      offset, length = Primitive.rb_io_buffer_check(self, offset, length, !writing)
      return 0 if length.nil?
      scheduler = Fiber.current_scheduler
      unless scheduler.nil?
        hook = from.nil? ? (writing ? :io_write : :io_read) : (writing ? :io_pwrite : :io_pread)
        if Primitive.rb_respond_to(scheduler, hook)
          return from.nil? ? scheduler.__send__(hook, io, self, offset, length) : scheduler.__send__(hook, io, self, from, offset, length)
        end
      end
      Primitive.rb_io_buffer_transput(self, io, from, offset, length, writing)
    end
  end

  class Buffer::Storage
    # @frozen
    #: (?untyped, ?untyped) -> void
    def initialize size = DEFAULT_SIZE, flags = 0
      Primitive.rb_io_buffer_init(self, size, flags)
    end

    # @frozen
    #: (untyped) -> self
    def initialize_copy other
      Primitive.rb_io_buffer_copy_storage(self, other)
    end

    # Moves the memory to a new buffer and leaves this one null.
    # @frozen
    #: () -> untyped
    def transfer
      Primitive.rb_io_buffer_transfer(self, self.class.allocate)
    end

    # @frozen
    #: () -> self
    def free
      Primitive.rb_io_buffer_free(self)
    end

    # @frozen
    #: (untyped) -> self
    def resize size
      Primitive.rb_io_buffer_resize(self, size)
    end

    # @frozen
    #: () -> bool
    def external?
      Primitive.rb_io_buffer_flag(self, EXTERNAL)
    end

    # @frozen
    #: () -> bool
    def internal?
      Primitive.rb_io_buffer_flag(self, INTERNAL)
    end

    # @frozen
    #: () -> bool
    def mapped?
      Primitive.rb_io_buffer_flag(self, MAPPED)
    end

    # @frozen
    #: () -> bool
    def shared?
      Primitive.rb_io_buffer_flag(self, SHARED)
    end

    # @frozen
    #: () -> bool
    def private?
      Primitive.rb_io_buffer_flag(self, PRIVATE)
    end
  end

  class Buffer::Slice
    class << self
      undef_method :for, :string, :map
    end

    # @frozen
    #: (untyped, ?untyped, ?untyped) -> void
    def initialize source, offset = nil, length = nil
      Primitive.rb_io_buffer_init_slice(self, source, offset, length)
    end

    # @frozen
    #: (untyped) -> self
    def initialize_copy other
      Primitive.rb_io_buffer_copy_slice(self, other)
    end

    # @frozen
    #: (untyped) -> self
    def resize size
      Primitive.rb_io_buffer_resize(self, size)
    end
  end
end
