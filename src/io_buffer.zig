//! `IO::Buffer`: bytes outside the Ruby heap, or a view of a String's bytes, that
//! can be read, written and handed to system calls without copying.
//!
//! A `Storage` owns an allocation or a mapping, or borrows a String's bytes. A `Slice`
//! is a range of another buffer. Both have a `Buffer` as their payload. The argument
//! checks and their order follow CRuby's `io_buffer.c`.

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RClass = @import("class.zig").RClass;
const RNumeric = @import("numeric.zig").RNumeric;
const bignum = @import("bignum.zig");
const RBignum = bignum.RBignum;
const data = @import("data.zig");
const RData = data.RData;
const DataType = data.DataType;
const errno = @import("errno.zig");
const io = @import("io.zig");
const handle = @import("handle.zig");

/// CRuby's `rb_io_buffer_flags`. `file` is only shown by `to_s`.
pub const Flags = bitpack struct(u32) {
    external: bool = false,
    internal: bool = false,
    mapped: bool = false,
    shared: bool = false,
    _4: u2 = 0,
    private: bool = false,
    readonly: bool = false,
    file: bool = false,
    _9: u23 = 0,

    /// What `IO::Buffer.new` and `IO::Buffer.map` accept. Other bits are ignored.
    const public: u32 = 0b1100_1111;
};

const Buffer = struct {
    /// The first byte, or for a buffer with a `source`, the offset of its first byte
    /// there. Never a pointer into the Ruby heap, where a String can move.
    base: usize = 0,
    size: usize = 0,
    flags: Flags = .{},
    is_slice: bool,
    /// The String or the buffer the bytes belong to, or nil.
    source: Value = .qnil,
    /// How many operations need the allocation to stay as it is. A slice has none of
    /// its own and counts on its source's.
    locks: usize = 0,

    fn mark(payload: *anyopaque, ctx: *anyopaque, visit: data.VisitSlot) callconv(.c) void {
        const self: *Buffer = @ptrCast(@alignCast(payload));
        visit(ctx, &self.source);
    }

    fn free(payload: *anyopaque) callconv(.c) void {
        const self: *Buffer = @ptrCast(@alignCast(payload));
        self.release();
        std.heap.c_allocator.destroy(self);
    }

    fn memsize(payload: *const anyopaque) callconv(.c) usize {
        const self: *const Buffer = @ptrCast(@alignCast(payload));
        return @sizeOf(Buffer) + if (self.owns()) self.size else 0;
    }

    fn owns(self: *const Buffer) bool {
        return self.flags.internal or self.flags.mapped;
    }

    /// Gives back what the buffer owns and leaves it null.
    fn release(self: *Buffer) void {
        if (self.base != 0 and self.source.isNil()) {
            if (self.flags.internal) std.c.free(@ptrFromInt(self.base));
            if (self.flags.mapped) unmap(self.base, self.size);
        }
        self.* = .{ .is_slice = self.is_slice };
    }
};

const data_type: DataType = .{ .name = "IO::Buffer", .mark = Buffer.mark, .free = Buffer.free, .size = Buffer.memsize };

fn unmap(base: usize, size: usize) void {
    const ptr: [*]align(std.heap.page_size_min) const u8 = @ptrFromInt(base);
    std.posix.munmap(ptr[0..size]);
}

fn allocate(rt: *Runtime, class: Value, is_slice: bool) Error!Value {
    const buffer = try std.heap.c_allocator.create(Buffer);
    buffer.* = .{ .is_slice = is_slice };
    errdefer std.heap.c_allocator.destroy(buffer);
    return RData.init(rt, class, &data_type, buffer);
}

fn allocateStorage(rt: *Runtime, class: Value) Error!Value {
    return allocate(rt, class, false);
}

fn allocateSlice(rt: *Runtime, class: Value) Error!Value {
    return allocate(rt, class, true);
}

/// `Primitive.rb_io_buffer_setup(IO::Buffer, Storage, Slice)`
pub fn primSetup(rt: *Runtime, class: Value, storage: Value, slice: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const storage_h = scope.holdRef(storage);
    const slice_h = scope.holdRef(slice);
    try rt.defineAllocFunc(class, Runtime.undefinedAlloc);
    try rt.defineAllocFunc(storage_h.get(), allocateStorage);
    try rt.defineAllocFunc(slice_h.get(), allocateSlice);
    return .qnil;
}

/// `Primitive.rb_io_buffer_constants` -> page size, default size
pub fn primConstants(rt: *Runtime) Error!Value {
    const page = std.heap.pageSize();
    var default: usize = @max(64 * 1024, page);
    if (std.c.getenv("RUBY_IO_BUFFER_DEFAULT_SIZE")) |s| {
        const text = std.mem.span(s);
        const digits = std.mem.findNone(u8, text, "0123456789") orelse text.len;
        const n = std.fmt.parseInt(i32, text[0..digits], 10) catch 0;
        if (n > 0) default = @intCast(n);
    }
    const out = try RArray.init(rt, 2, rt.cArray);
    out.cast(RArray).pushPresized(rt.heap, Value.fromInt(@intCast(page)));
    out.cast(RArray).pushPresized(rt.heap, Value.fromInt(@intCast(default)));
    return out;
}

// ---- errors and arguments

fn raise(rt: *Runtime, comptime name: []const u8, msg: []const u8) Error {
    const id = try rt.intern("Buffer");
    const error_id = try rt.intern(name);
    const class = rt.cIO.cast(RClass).constGet(id) orelse return rt.raiseWith(rt.eRuntimeError, msg);
    if (!class.isClass()) return rt.raiseWith(rt.eRuntimeError, msg);
    return rt.raiseWith(class.cast(RClass).constGet(error_id) orelse rt.eRuntimeError, msg);
}

fn get(rt: *Runtime, v: Value) Error!*Buffer {
    const payload = RData.unwrap(v, &data_type) orelse
        return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected IO::Buffer)", .{
            if (v.isNil()) "nil" else if (v.isTrue()) "true" else if (v.isFalse()) "false" else rt.nameOfClassOf(v),
        });
    return @ptrCast(@alignCast(payload));
}

/// An argument that must be an Integer and not negative.
fn extract(rt: *Runtime, v: Value, comptime what: []const u8) Error!usize {
    if (v.isFixnum()) {
        if (v.toInt() < 0) return rt.raiseWith(rt.eArgumentError, what ++ " can't be negative!");
        return @intCast(v.toInt());
    }
    if (!v.isBignum()) return rt.raiseWith(rt.eTypeError, "not an Integer");
    const big = v.cast(RBignum);
    if (big.isNegative()) return rt.raiseWith(rt.eArgumentError, what ++ " can't be negative!");
    if (big.len > 1) return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'unsigned long long'");
    return big.digits()[0];
}

const Range = struct { offset: usize, length: usize };

/// `offset` and `length`, where nil means from the start and up to the end.
fn extractRange(rt: *Runtime, buffer: *const Buffer, offset_v: Value, length_v: Value) Error!Range {
    const offset = if (offset_v.isNil()) 0 else try extract(rt, offset_v, "Offset");
    if (!length_v.isNil()) return .{ .offset = offset, .length = try extract(rt, length_v, "Length") };
    if (offset > buffer.size) return rt.raiseWith(rt.eArgumentError, "The given offset is bigger than the buffer size!");
    return .{ .offset = offset, .length = buffer.size - offset };
}

fn fits(offset: usize, length: usize, size: usize) bool {
    return offset <= size and length <= size - offset;
}

fn checkRange(rt: *Runtime, buffer: *const Buffer, range: Range) Error!void {
    _ = try readable(rt, buffer);
    if (!fits(range.offset, range.length, buffer.size)) {
        return rt.raiseWith(rt.eArgumentError, "Specified offset+length is bigger than the buffer size!");
    }
}

// ---- finding the bytes

/// The bytes, or null when a source no longer reaches that far. They may be in a
/// String, so anything that allocates or parks makes the slice stale.
fn resolve(from: *const Buffer) ?[]u8 {
    var buffer = from;
    var offset: usize = 0;
    while (!buffer.source.isNil()) {
        const source = buffer.source;
        const parent: ?*const Buffer = if (buffer.is_slice) @ptrCast(@alignCast(source.cast(RData).data.?)) else null;
        const source_size = if (parent) |p| p.size else source.cast(RString).byteLen();
        if (!fits(buffer.base, buffer.size, source_size)) return null;
        offset += buffer.base;
        buffer = parent orelse return (source.cast(RString).mutablePtr() + offset)[0..from.size];
    }
    // Only an uninitialized slice has no source.
    if (buffer.is_slice) return null;
    if (buffer.base == 0) return &.{};
    return @as([*]u8, @ptrFromInt(buffer.base + offset))[0..from.size];
}

/// Whether the buffer has no memory at all, which an empty slice of one that has some
/// isn't.
fn isNull(from: *const Buffer) bool {
    if (resolve(from) == null) return true;
    var buffer = from;
    while (!buffer.source.isNil()) {
        if (!buffer.is_slice) return false;
        buffer = @ptrCast(@alignCast(buffer.source.cast(RData).data.?));
    }
    return buffer.base == 0;
}

/// The String at the end of the chain of sources, or null for native memory.
fn backingString(from: *const Buffer) ?Value {
    var buffer = from;
    while (buffer.is_slice and !buffer.source.isNil()) buffer = @ptrCast(@alignCast(buffer.source.cast(RData).data.?));
    return if (buffer.is_slice or buffer.source.isNil()) null else buffer.source;
}

fn isReadonly(from: *const Buffer) bool {
    var buffer = from;
    while (true) {
        if (buffer.flags.readonly) return true;
        const source = buffer.source;
        if (source.isNil()) return false;
        if (source.isFrozen()) return true;
        if (!buffer.is_slice) return false;
        buffer = @ptrCast(@alignCast(source.cast(RData).data.?));
    }
}

fn readable(rt: *Runtime, buffer: *const Buffer) Error![]u8 {
    return resolve(buffer) orelse raise(rt, "InvalidatedError", "Buffer has been invalidated!");
}

fn writable(rt: *Runtime, buffer: *const Buffer) Error![]u8 {
    if (isReadonly(buffer)) return raise(rt, "AccessError", "Buffer is not writable!");
    const bytes = resolve(buffer) orelse return raise(rt, "InvalidatedError", "Buffer is invalid!");
    // What a String knows about its characters is about to be wrong.
    if (backingString(buffer)) |s| s.setCoderange(.unknown);
    return bytes;
}

/// The receiver of a method that writes to it.
fn getForWriting(rt: *Runtime, self: Value) Error!*Buffer {
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const buffer = try get(rt, self);
    _ = try writable(rt, buffer);
    return buffer;
}

/// The receiver of a method only `Storage` has.
fn getStorage(rt: *Runtime, self: Value) Error!*Buffer {
    const buffer = try get(rt, self);
    if (buffer.is_slice) return raise(rt, "AccessError", "Slice does not manage an allocation!");
    return buffer;
}

// ---- allocation

fn flagsForSize(size: usize) Flags {
    return if (size >= std.heap.pageSize()) .{ .mapped = true } else .{ .internal = true };
}

/// Zeroed memory for a buffer of `size` bytes, which isn't 0.
fn allocateMemory(rt: *Runtime, size: usize, flags: Flags) Error!usize {
    if (flags.internal) {
        const ptr = std.c.calloc(size, 1) orelse return raise(rt, "AllocationError", "Could not allocate buffer!");
        return @intFromPtr(ptr);
    }
    const ptr = std.c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{
        .TYPE = if (flags.shared) .SHARED else .PRIVATE,
        .ANONYMOUS = true,
    }, -1, 0);
    if (ptr == std.c.MAP_FAILED) return errno.raise(rt, errno.last(), null, "io_buffer_map_memory:mmap");
    return @intFromPtr(ptr);
}

/// Points an empty storage at new zeroed memory.
fn fill(rt: *Runtime, buffer: *Buffer, size: usize, flags: Flags) Error!void {
    if (size == 0) return;
    buffer.base = try allocateMemory(rt, size, flags);
    buffer.size = size;
    buffer.flags = flags;
}

fn flagsArgument(rt: *Runtime, v: Value) Error!Flags {
    const n = try extract(rt, v, "Flags");
    if (n > std.math.maxInt(u32)) return rt.raisef(rt.eRangeError, "integer {d} too big to convert to 'unsigned int'", .{n});
    return @bitCast(@as(u32, @intCast(n)) & Flags.public);
}

/// `Primitive.rb_io_buffer_init(storage, size, flags)`
pub fn primInit(rt: *Runtime, self: Value, size_v: Value, flags_v: Value) Error!Value {
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const size = try extract(rt, size_v, "Size");
    var flags = try flagsArgument(rt, flags_v);
    if (size == 0) {
        flags = .{};
    } else {
        if (!flags.internal and !flags.mapped) {
            if (flags.shared or flags.private or size >= std.heap.pageSize()) flags.mapped = true else flags.internal = true;
        }
        const problem: ?[]const u8 = if (flags.internal and flags.mapped)
            "Flags can't include both IO::Buffer::INTERNAL and IO::Buffer::MAPPED!"
        else if (flags.external)
            "IO::Buffer::EXTERNAL can't be used with IO::Buffer.new!"
        else if ((flags.shared or flags.private) and !flags.mapped)
            "IO::Buffer::SHARED and IO::Buffer::PRIVATE require IO::Buffer::MAPPED!"
        else if (flags.shared and flags.private)
            "Flags can't include both IO::Buffer::SHARED and IO::Buffer::PRIVATE!"
        else
            null;
        if (problem) |msg| return rt.raiseWith(rt.eArgumentError, msg);
    }
    const buffer = try getStorage(rt, self);
    if (buffer.locks > 0) return raise(rt, "LockedError", "Cannot initialize locked buffer!");
    buffer.release();
    try fill(rt, buffer, size, flags);
    return self;
}

/// `Primitive.rb_io_buffer_init_string(storage, string, readonly)`: a new storage backed
/// by the whole of `string`.
pub fn primInitString(rt: *Runtime, self: Value, string: Value, readonly: Value) Error!Value {
    const flags: Flags = .{ .external = true, .readonly = readonly.isTruthy() or string.isFrozen() };
    if (!flags.readonly) try RString.modify(rt, string);
    const buffer = try getStorage(rt, self);
    buffer.* = .{ .is_slice = false, .size = string.cast(RString).byteLen(), .flags = flags };
    rt.heap.writeRef(self, &buffer.source, string);
    return self;
}

/// `Primitive.rb_io_buffer_init_slice(slice, source, offset, length)`
pub fn primInitSlice(rt: *Runtime, self: Value, source: Value, offset: Value, length: Value) Error!Value {
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const slice = try get(rt, self);
    if (!slice.source.isNil()) return rt.raiseWith(rt.eRuntimeError, "Slice is already initialized!");
    const parent = try get(rt, source);
    const range = try extractRange(rt, parent, offset, length);
    try checkRange(rt, parent, range);
    slice.base = range.offset;
    slice.size = range.length;
    rt.heap.writeRef(self, &slice.source, source);
    return self;
}

/// `Primitive.rb_io_buffer_copy_slice(slice, other)`: `Slice#initialize_copy`
pub fn primCopySlice(rt: *Runtime, self: Value, other: Value) Error!Value {
    if (self == other) return self;
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const slice = try get(rt, self);
    const original = try get(rt, other);
    if (!original.is_slice) return rt.raiseWith(rt.eTypeError, "Expected IO::Buffer::Slice!");
    if (!slice.source.isNil()) return rt.raiseWith(rt.eRuntimeError, "Slice is already initialized!");
    slice.base = original.base;
    slice.size = original.size;
    slice.flags = original.flags;
    rt.heap.writeRef(self, &slice.source, original.source);
    return self;
}

/// `Primitive.rb_io_buffer_copy_storage(storage, other)`: `Storage#initialize_copy`
pub fn primCopyStorage(rt: *Runtime, self: Value, other: Value) Error!Value {
    if (self == other) return self;
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const original = try get(rt, other);
    _ = try readable(rt, original);
    const buffer = try getStorage(rt, self);
    if (buffer.locks > 0) return raise(rt, "LockedError", "Cannot initialize locked buffer!");
    buffer.release();
    try fill(rt, buffer, original.size, flagsForSize(original.size));
    @memcpy(resolve(buffer).?, resolve(original).?);
    return self;
}

/// `Primitive.rb_io_buffer_map(storage, io, size, offset, flags)`
pub fn primMap(rt: *Runtime, self: Value, io_v: Value, size_v: Value, offset_v: Value, flags_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const self_h = scope.holdRef(self);
    const io_h = scope.holdRef(io_v);

    var st: io.Stat = undefined;
    const stat_err = try io.statBlocking(rt, .{ .fd = try descriptor(rt, io_h.get()) }, &st);
    if (stat_err != .SUCCESS) return errno.raise(rt, stat_err, null, null);
    const file_size: usize = if (st.size > 0) @intCast(st.size) else return rt.raiseWith(rt.eArgumentError, "Invalid negative or zero file size!");

    var size = file_size;
    if (!size_v.isNil()) {
        size = try extract(rt, size_v, "Size");
        if (size == 0) return rt.raiseWith(rt.eArgumentError, "Size can't be zero!");
        if (size > file_size) {
            return rt.raisef(rt.eArgumentError, "Size ({d}) can't be larger than file size ({d})", .{ size, file_size });
        }
    }
    const page = std.heap.pageSize();
    const offset = offset_v.toInt();
    if (offset < 0) return rt.raisef(rt.eArgumentError, "Offset ({d}) can't be negative!", .{offset});
    const start: usize = @intCast(offset);
    if (start >= file_size) {
        return rt.raisef(rt.eArgumentError, "Offset ({d}) can't be larger than file size ({d})", .{ start, file_size });
    }
    if (size_v.isNil()) {
        size = file_size - start;
    } else if (file_size - start < size) {
        const limit = (file_size - size) / page * page;
        return rt.raisef(rt.eArgumentError, "Offset ({d}) can't be larger than {d} for requested size ({d})", .{ start, limit, size });
    }

    const asked = try flagsArgument(rt, flags_v);
    if (asked.internal) return rt.raiseWith(rt.eArgumentError, "IO::Buffer::INTERNAL can't be used with IO::Buffer.map!");
    if (asked.external) return rt.raiseWith(rt.eArgumentError, "IO::Buffer::EXTERNAL can't be used with IO::Buffer.map!");
    if (asked.shared and asked.private) {
        return rt.raiseWith(rt.eArgumentError, "Flags can't include both IO::Buffer::SHARED and IO::Buffer::PRIVATE!");
    }
    if (start % page != 0) {
        return rt.raisef(rt.eArgumentError, "Offset ({d}) must be a multiple of IO::Buffer::MAP_ALIGNMENT ({d})!", .{ start, page });
    }

    const buffer = try getStorage(rt, self_h.get());
    const ptr = std.c.mmap(null, size, .{ .READ = true, .WRITE = !asked.readonly }, .{
        .TYPE = if (asked.private) .PRIVATE else .SHARED,
    }, try descriptor(rt, io_h.get()), offset);
    if (ptr == std.c.MAP_FAILED) return errno.raise(rt, errno.last(), null, "io_buffer_storage_map_file:mmap");
    buffer.* = .{
        .is_slice = false,
        .base = @intFromPtr(ptr),
        .size = size,
        .flags = .{
            .mapped = true,
            .file = true,
            .readonly = asked.readonly,
            .private = asked.private,
            .shared = !asked.private,
            .external = !asked.private,
        },
    };
    return self_h.get();
}

// ---- locks

fn lockOwner(rt: *Runtime, from: *Buffer) Error!*Buffer {
    var buffer = from;
    while (buffer.is_slice) {
        if (buffer.source.isNil()) return raise(rt, "InvalidatedError", "Uninitialized slice!");
        buffer = @ptrCast(@alignCast(buffer.source.cast(RData).data.?));
    }
    return buffer;
}

fn isLocked(rt: *Runtime, buffer: *Buffer) bool {
    if (buffer.is_slice and buffer.source.isNil()) return false;
    return (lockOwner(rt, buffer) catch return false).locks > 0;
}

fn unlockStorage(rt: *Runtime, storage: *Buffer) Error!void {
    if (storage.locks == 0) return raise(rt, "LockedError", "Buffer not locked!");
    storage.locks -= 1;
    // Only the buffer of an `IO::Buffer.for` or `IO::Buffer.string` block has a String
    // that isn't frozen, and it keeps the String locked for as long as it's used.
    const source = storage.source;
    if (storage.locks == 0 and source.isString() and !storage.flags.readonly) {
        storage.release();
        try RString.unlock(rt, source);
    }
}

/// `Primitive.rb_io_buffer_lock(buffer)`: only a view that is valid now, since the lock
/// is on the source.
pub fn primLock(rt: *Runtime, self: Value) Error!Value {
    const buffer = try get(rt, self);
    _ = try readable(rt, buffer);
    (try lockOwner(rt, buffer)).locks += 1;
    return self;
}

/// `Primitive.rb_io_buffer_unlock(buffer)`
pub fn primUnlock(rt: *Runtime, self: Value) Error!Value {
    try unlockStorage(rt, try lockOwner(rt, try get(rt, self)));
    return .qnil;
}

/// `Primitive.rb_io_buffer_release(buffer, locked)`: ends an `IO::Buffer.for` block.
/// Unlike `free`, a frozen buffer is no obstacle.
pub fn primRelease(rt: *Runtime, self: Value, locked: Value) Error!Value {
    const storage = try getStorage(rt, self);
    if (locked == Value.qtrue) try unlockStorage(rt, storage);
    if (storage.locks > 0) return raise(rt, "LockedError", "Buffer is locked!");
    storage.release();
    return .qnil;
}

/// `Primitive.rb_io_buffer_range(buffer, offset, length)` -> both as Integers, which may
/// go past the end of the buffer.
pub fn primRange(rt: *Runtime, self: Value, offset: Value, length: Value) Error!Value {
    const range = try extractRange(rt, try get(rt, self), offset, length);
    const out = try RArray.init(rt, 2, rt.cArray);
    out.cast(RArray).pushPresized(rt.heap, Value.fromInt(@intCast(range.offset)));
    out.cast(RArray).pushPresized(rt.heap, Value.fromInt(@intCast(range.length)));
    return out;
}

/// `Primitive.rb_io_buffer_lock_string(storage)`: locks the String behind `storage` too,
/// if it can change. Returns whether it did.
pub fn primLockString(rt: *Runtime, self: Value) Error!Value {
    const storage = try getStorage(rt, self);
    if (storage.source.isFrozen()) return .qfalse;
    try RString.lock(rt, storage.source);
    storage.locks += 1;
    return .qtrue;
}

// ---- state

/// `Primitive.rb_io_buffer_flag(buffer, mask)` -> whether any of the bits are set
pub fn primFlag(rt: *Runtime, self: Value, mask: Value) Error!Value {
    const flags: u32 = @bitCast((try get(rt, self)).flags);
    return Value.fromBool(flags & @as(u32, @intCast(mask.toInt())) != 0);
}

pub fn primSize(rt: *Runtime, self: Value) Error!Value {
    return sizeValue(rt, (try get(rt, self)).size);
}

pub fn primSource(rt: *Runtime, self: Value) Error!Value {
    return (try get(rt, self)).source;
}

pub fn primValidP(rt: *Runtime, self: Value) Error!Value {
    return Value.fromBool(resolve(try get(rt, self)) != null);
}

pub fn primNullP(rt: *Runtime, self: Value) Error!Value {
    return Value.fromBool(isNull(try get(rt, self)));
}

pub fn primReadonlyP(rt: *Runtime, self: Value) Error!Value {
    return Value.fromBool(isReadonly(try get(rt, self)));
}

pub fn primLockedP(rt: *Runtime, self: Value) Error!Value {
    return Value.fromBool(isLocked(rt, try get(rt, self)));
}

fn sizeValue(rt: *Runtime, n: usize) Error!Value {
    return RNumeric.boxInt(rt, n);
}

/// `Primitive.rb_io_buffer_describe(buffer)` -> what `to_s` shows after the class name
pub fn primDescribe(rt: *Runtime, self: Value) Error!Value {
    const buffer = try get(rt, self);
    const null_memory = isNull(buffer);
    const address = if (null_memory) 0 else @intFromPtr(resolve(buffer).?.ptr);
    const flags = buffer.flags;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);
    try out.print(rt.mem, " 0x{x:0>16}+{d}", .{ address, buffer.size });
    const words = [_]struct { bool, []const u8 }{
        .{ null_memory, " NULL" },
        .{ flags.external, " EXTERNAL" },
        .{ flags.internal, " INTERNAL" },
        .{ flags.mapped, " MAPPED" },
        .{ flags.file, " FILE" },
        .{ flags.shared, " SHARED" },
        .{ isLocked(rt, buffer), " LOCKED" },
        .{ flags.private, " PRIVATE" },
        .{ isReadonly(buffer), " READONLY" },
        .{ !buffer.source.isNil(), " SLICE" },
        .{ resolve(buffer) == null, " INVALID" },
    };
    for (words) |word| {
        if (word[0]) try out.appendSlice(rt.mem, word[1]);
    }
    return rt.newString(out.items);
}

const max_dump_width = 1024;

fn hexdumpInto(rt: *Runtime, out: *std.ArrayList(u8), bytes: []const u8, start: usize, width: usize, first: bool) Error!void {
    var offset = start;
    var newline = !first;
    while (offset < bytes.len) : (offset += width) {
        if (newline) try out.append(rt.mem, '\n');
        newline = true;
        try out.print(rt.mem, "0x{x:0>8} ", .{offset});
        const row = bytes[offset..@min(bytes.len, offset + width)];
        for (row) |b| try out.print(rt.mem, " {x:0>2}", .{b});
        try out.appendNTimes(rt.mem, ' ', (width - row.len) * 3 + 1);
        for (row) |b| try out.append(rt.mem, if (std.ascii.isPrint(b)) b else '.');
    }
}

/// `Primitive.rb_io_buffer_hexdump(buffer, offset, length, width)`
pub fn primHexdump(rt: *Runtime, self: Value, offset: Value, length: Value, width_v: Value) Error!Value {
    const buffer = try get(rt, self);
    const range = try extractRange(rt, buffer, offset, length);
    const width = try extract(rt, width_v, "Width");
    if (width < 1) return rt.raiseWith(rt.eArgumentError, "Width must be at least 1!");
    if (width > max_dump_width) return rt.raisef(rt.eArgumentError, "Width must be at most {d}!", .{max_dump_width});
    try checkRange(rt, buffer, range);
    if (isNull(buffer)) return .qnil;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);
    try hexdumpInto(rt, &out, resolve(buffer).?[0 .. range.offset + range.length], range.offset, width, true);
    return rt.newString(out.items);
}

/// `Primitive.rb_io_buffer_preview(buffer)` -> what `inspect` shows after `to_s`
pub fn primPreview(rt: *Runtime, self: Value) Error!Value {
    const buffer = try get(rt, self);
    if (isNull(buffer)) return rt.newString("");
    const bytes = resolve(buffer).?;
    const shown = bytes[0..@min(bytes.len, 256)];
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);
    try hexdumpInto(rt, &out, shown, 0, 16, false);
    if (shown.len < bytes.len) try out.print(rt.mem, "\n(and {d} more bytes not printed)", .{bytes.len - shown.len});
    return rt.newString(out.items);
}

// ---- changing the memory

/// `Primitive.rb_io_buffer_free(storage)`
pub fn primFree(rt: *Runtime, self: Value) Error!Value {
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const buffer = try getStorage(rt, self);
    if (buffer.locks > 0) return raise(rt, "LockedError", "Buffer is locked!");
    buffer.release();
    return self;
}

/// `Primitive.rb_io_buffer_transfer(from, to)`: `to` is a new storage.
pub fn primTransfer(rt: *Runtime, self: Value, to: Value) Error!Value {
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const buffer = try getStorage(rt, self);
    if (buffer.locks > 0) return raise(rt, "LockedError", "Cannot transfer ownership of locked buffer!");
    const target = try getStorage(rt, to);
    target.* = buffer.*;
    rt.heap.writeRef(to, &target.source, buffer.source);
    buffer.* = .{ .is_slice = false };
    return to;
}

/// `Primitive.rb_io_buffer_resize(buffer, size)`
pub fn primResize(rt: *Runtime, self: Value, size_v: Value) Error!Value {
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const size = try extract(rt, size_v, "Size");
    const buffer = try get(rt, self);
    if (buffer.is_slice) {
        if (buffer.source.isNil()) return raise(rt, "InvalidatedError", "Uninitialized slice!");
        const source = resolve(try get(rt, buffer.source)) orelse return raise(rt, "InvalidatedError", "Buffer is invalid!");
        if (buffer.base > source.len) return raise(rt, "InvalidatedError", "Buffer is invalid!");
        // The new range is what has to fit: shrinking a slice can make it valid again.
        if (size > source.len - buffer.base) return rt.raiseWith(rt.eArgumentError, "Resized slice exceeds its source buffer!");
        buffer.size = size;
        return self;
    }

    _ = try readable(rt, buffer);
    if (buffer.flags.external) return raise(rt, "AccessError", "Cannot resize external buffer!");
    if (buffer.locks > 0) return raise(rt, "LockedError", "Cannot resize locked buffer!");
    if (buffer.base == 0) {
        try fill(rt, buffer, size, flagsForSize(size));
        return self;
    }
    if (size == 0) {
        buffer.release();
        return self;
    }

    const old_size = buffer.size;
    if (buffer.flags.internal) {
        const ptr = std.c.realloc(@ptrFromInt(buffer.base), size) orelse
            return errno.raise(rt, .NOMEM, null, "rb_io_buffer_resize:realloc");
        buffer.base = @intFromPtr(ptr);
        buffer.size = size;
    } else if (builtin.os.tag == .linux and !buffer.flags.file) {
        const linux = std.os.linux;
        const rc = linux.mremap(@ptrFromInt(buffer.base), old_size, size, .{ .MAYMOVE = true }, null);
        if (linux.errno(rc) != .SUCCESS) return errno.raise(rt, linux.errno(rc), null, "rb_io_buffer_resize:mremap");
        buffer.base = rc;
        buffer.size = size;
    } else {
        // Growing a mapping of a file would reach past its end.
        var flags = flagsForSize(size);
        flags.readonly = buffer.flags.readonly;
        const base = try allocateMemory(rt, size, flags);
        const kept = @min(old_size, size);
        @memcpy(@as([*]u8, @ptrFromInt(base))[0..kept], resolve(buffer).?[0..kept]);
        buffer.release();
        buffer.base = base;
        buffer.size = size;
        buffer.flags = flags;
        return self;
    }
    if (size > old_size) @memset(resolve(buffer).?[old_size..], 0);
    return self;
}

/// `Primitive.rb_io_buffer_advance(buffer, amount)`
pub fn primAdvance(rt: *Runtime, self: Value, amount_v: Value) Error!Value {
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const amount = try extract(rt, amount_v, "Amount");
    const buffer = try get(rt, self);
    if (buffer.owns()) return raise(rt, "AccessError", "Cannot advance an owning buffer!");
    _ = try readable(rt, buffer);
    if (amount > buffer.size) return rt.raiseWith(rt.eArgumentError, "Advance amount exceeds buffer size!");
    if (!buffer.source.isNil()) buffer.base += amount;
    buffer.size -= amount;
    return self;
}

// ---- values

/// Lower case is little endian, upper case is big endian.
const Type = enum {
    U8,
    S8,
    u16,
    U16,
    s16,
    S16,
    u32,
    U32,
    s32,
    S32,
    u64,
    U64,
    s64,
    S64,
    u128,
    U128,
    s128,
    S128,
    f32,
    F32,
    f64,
    F64,

    fn Int(comptime t: Type) type {
        var bits: u16 = 0;
        for (@tagName(t)[1..]) |digit| bits = bits * 10 + (digit - '0');
        return @Int(if (t.kind() == 's') .signed else .unsigned, bits);
    }

    /// `u`, `s` or `f`
    fn kind(comptime t: Type) u8 {
        return std.ascii.toLower(@tagName(t)[0]);
    }

    fn endian(comptime t: Type) std.lang.Endian {
        return if (std.ascii.isLower(@tagName(t)[0])) .little else .big;
    }

    fn size(self: Type) usize {
        @setEvalBranchQuota(10_000);
        return switch (self) {
            inline else => |t| @divExact(@bitSizeOf(t.Int()), 8),
        };
    }
};

fn typeArgument(rt: *Runtime, v: Value) Error!Type {
    if (!v.isSymbol()) return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Symbol)", .{rt.nameOfClassOf(v)});
    return std.meta.stringToEnum(Type, rt.shared.symbols.nameOf(v.toSymbolId())) orelse
        rt.raiseWith(rt.eArgumentError, "Invalid type name!");
}

fn checkType(rt: *Runtime, t: Type, size: usize, offset: usize) Error!void {
    if (fits(offset, t.size(), size)) return;
    return rt.raisef(rt.eArgumentError, "Type extends beyond end of buffer! (offset={d} > size={d})", .{ offset, size });
}

fn readValue(rt: *Runtime, bytes: []const u8, t: Type, offset: usize) Error!Value {
    try checkType(rt, t, bytes.len, offset);
    switch (t) {
        inline else => |tag| {
            const Int = tag.Int();
            const n = std.mem.readInt(Int, bytes[offset..][0..@sizeOf(Int)], tag.endian());
            if (comptime tag.kind() == 'f') return RNumeric.newFloat(rt, @as(if (Int == u32) f32 else f64, @bitCast(n)));
            if (Int == u128) return RBignum.fromDigits(rt, &.{ @truncate(n), @truncate(n >> 64) }, false);
            return RNumeric.boxInt(rt, n);
        },
    }
}

/// `v` as the C code for its type would convert it: small unsigned types wrap around.
fn convertInt(rt: *Runtime, comptime Int: type, v: Value) Error!Int {
    // Raises if it's too big for any of them.
    if (v.isFloat() and @abs(v.floatValue()) >= 0x1p64) _ = try RNumeric.toLong(rt, v);
    const info = @typeInfo(Int).int;
    const signed = info.signedness == .signed;
    if (info.bits <= 32) {
        const what = if (signed) "int" else "unsigned int";
        const n = toInt: {
            const n = try RNumeric.toInteger(rt, v);
            if (n.isFixnum()) break :toInt n.toInt();
            const big = n.cast(RBignum);
            if (big.len == 1) {
                const mag: i128 = big.digits()[0];
                const full = if (big.isNegative()) -mag else mag;
                if (full >= std.math.minInt(i64) and full <= std.math.maxInt(i64)) break :toInt @as(i64, @intCast(full));
            }
            return rt.raisef(rt.eRangeError, "bignum too big to convert into '{s}long'", .{if (signed) "" else "unsigned "});
        };
        if (n < std.math.minInt(i32)) return rt.raisef(rt.eRangeError, "integer {d} too small to convert to '{s}'", .{ n, what });
        const limit: i64 = if (signed) std.math.maxInt(i32) else std.math.maxInt(u32);
        if (n > limit) return rt.raisef(rt.eRangeError, "integer {d} too big to convert to '{s}'", .{ n, what });
        return @truncate(if (signed) n else @as(u64, @bitCast(n)));
    }

    if (info.bits == 128 and !v.isInteger()) return rt.raiseWith(rt.eTypeError, "not an integer");
    const integer = try RNumeric.toInteger(rt, v);
    const negative = if (integer.isFixnum()) integer.toInt() < 0 else integer.cast(RBignum).isNegative();
    const magnitude: ?u128 = if (integer.isFixnum()) @abs(integer.toInt()) else blk: {
        const big = integer.cast(RBignum);
        if (big.len > 2) break :blk null;
        break :blk big.digits()[0] | if (big.len == 2) @as(u128, big.digits()[1]) << 64 else 0;
    };
    if (info.bits == 128) {
        if (!signed and negative) {
            return rt.raiseWith(rt.eRangeError, "negative integer cannot be converted to unsigned 128-bit integer");
        }
        const limit: u128 = if (!signed) std.math.maxInt(u128) else (@as(u128, 1) << 127) - @intFromBool(!negative);
        if (magnitude == null or magnitude.? > limit) {
            return rt.raisef(rt.eRangeError, "bignum too big to convert into '{s} 128-bit integer'", .{if (signed) "signed" else "unsigned"});
        }
    } else {
        const what = if (signed) "long long" else "unsigned long long";
        const top: u128 = if (signed or negative) 1 << 63 else std.math.maxInt(u64);
        if (magnitude == null or magnitude.? > @as(u128, std.math.maxInt(u64))) {
            return rt.raisef(rt.eRangeError, "bignum too big to convert into '{s}'", .{what});
        }
        if (magnitude.? > if (signed and !negative) top - 1 else top) {
            if (signed) return rt.raisef(rt.eRangeError, "bignum too big to convert into '{s}'", .{what});
            return rt.raisef(rt.eRangeError, "bignum out of range of {s}", .{what});
        }
    }
    const bits = if (negative) 0 -% magnitude.? else magnitude.?;
    return @bitCast(@as(@Int(.unsigned, info.bits), @truncate(bits)));
}

/// Writes `value` at `offset`. Converting it can run Ruby, which can change the buffer,
/// so it's checked before and after. The caller holds `value`.
fn writeValue(rt: *Runtime, buffer: *Buffer, t: Type, offset: usize, value: Value) Error!void {
    try checkType(rt, t, (try writable(rt, buffer)).len, offset);
    switch (t) {
        inline else => |tag| {
            const Int = tag.Int();
            const n: Int = if (comptime tag.kind() == 'f') blk: {
                const d = try toDouble(rt, value);
                break :blk if (Int == u32) @bitCast(@as(f32, @floatCast(d))) else @bitCast(d);
            } else try convertInt(rt, Int, value);
            const bytes = try writable(rt, buffer);
            try checkType(rt, t, bytes.len, offset);
            std.mem.writeInt(Int, bytes[offset..][0..@sizeOf(Int)], n, tag.endian());
        },
    }
}

fn toDouble(rt: *Runtime, v: Value) Error!f64 {
    if (v.isFloat()) return v.floatValue();
    if (v.isFixnum()) return @floatFromInt(v.toInt());
    const name: ?[]const u8 = if (v.isNil()) "nil" else if (v.isTrue()) "true" else if (v.isFalse()) "false" else if (v.isString()) "String" else null;
    if (name) |n| return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Float", .{n});
    // `Float()`, which takes any Numeric.
    return (try rt.callRuby(rt.mKernel, "Float", &.{v})).floatValue();
}

/// `Primitive.rb_io_buffer_type_size(type)`
pub fn primTypeSize(rt: *Runtime, type_v: Value) Error!Value {
    return Value.fromInt(@intCast((try typeArgument(rt, type_v)).size()));
}

/// `Primitive.rb_io_buffer_get_value(buffer, type, offset)`
pub fn primGetValue(rt: *Runtime, self: Value, type_v: Value, offset_v: Value) Error!Value {
    const offset = try extract(rt, offset_v, "Offset");
    const bytes = try readable(rt, try get(rt, self));
    return readValue(rt, bytes, try typeArgument(rt, type_v), offset);
}

/// `Primitive.rb_io_buffer_get_values(buffer, types, offset)`
pub fn primGetValues(rt: *Runtime, self: Value, types: Value, offset_v: Value) Error!Value {
    var offset = try extract(rt, offset_v, "Offset");
    const buffer = try get(rt, self);
    _ = try readable(rt, buffer);
    if (!types.isArray()) return rt.raiseWith(rt.eArgumentError, "Argument buffer_types should be an array!");
    const scope = rt.newScope();
    defer scope.release();
    // Keeps `buffer`, which the array and the values it allocates could collect.
    _ = scope.holdRef(self);
    const types_h = scope.hold(RArray, types);
    const out = scope.hold(RArray, try rt.newArray(types_h.ptr().slice().len));
    for (0..types_h.ptr().slice().len) |i| {
        const t = try typeArgument(rt, types_h.ptr().slice()[i]);
        const v = try readValue(rt, try readable(rt, buffer), t, offset);
        out.ptr().pushPresized(rt.heap, v);
        offset += t.size();
    }
    return out.get();
}

/// `Primitive.rb_io_buffer_count(buffer, type, offset, count)`: how many values of `type`
/// to go through from `offset`, all that fit when `count` is nil.
pub fn primCount(rt: *Runtime, self: Value, type_v: Value, offset_v: Value, count_v: Value) Error!Value {
    const bytes = try readable(rt, try get(rt, self));
    const t = try typeArgument(rt, type_v);
    const offset = try extract(rt, offset_v, "Offset");
    if (!count_v.isNil()) return sizeValue(rt, try extract(rt, count_v, "Count"));
    if (offset > bytes.len) return rt.raiseWith(rt.eArgumentError, "The given offset is bigger than the buffer size!");
    return sizeValue(rt, (bytes.len - offset) / t.size());
}

/// `Primitive.rb_io_buffer_values(buffer, type, offset, count)`, with a `count` from
/// `rb_io_buffer_count`
pub fn primValues(rt: *Runtime, self: Value, type_v: Value, offset_v: Value, count_v: Value) Error!Value {
    const buffer = try get(rt, self);
    const t = try typeArgument(rt, type_v);
    var offset = try extract(rt, offset_v, "Offset");
    const count = try extract(rt, count_v, "Count");
    const size = (try readable(rt, buffer)).len;
    const scope = rt.newScope();
    defer scope.release();
    _ = scope.holdRef(self);
    // Values that don't fit raise below, so no count makes a bigger array than this.
    const fitting = if (offset > size) 0 else (size - offset) / t.size();
    const out = scope.hold(RArray, try rt.newArray(@min(count, fitting)));
    for (0..count) |_| {
        const v = try readValue(rt, try readable(rt, buffer), t, offset);
        out.ptr().pushPresized(rt.heap, v);
        offset += t.size();
    }
    return out.get();
}

/// `Primitive.rb_io_buffer_set_value(buffer, type, offset, value)` -> the offset after it
pub fn primSetValue(rt: *Runtime, self: Value, type_v: Value, offset_v: Value, value: Value) Error!Value {
    const buffer = try getForWriting(rt, self);
    const offset = try extract(rt, offset_v, "Offset");
    const t = try typeArgument(rt, type_v);
    const scope = rt.newScope();
    defer scope.release();
    _ = scope.holdRef(self);
    const value_h = scope.holdRef(value);
    try writeValue(rt, buffer, t, offset, value_h.get());
    return sizeValue(rt, offset + t.size());
}

/// `Primitive.rb_io_buffer_set_values(buffer, types, offset, values)` -> the offset after
pub fn primSetValues(rt: *Runtime, self: Value, types: Value, offset_v: Value, values: Value) Error!Value {
    const buffer = try getForWriting(rt, self);
    if (!types.isArray()) return rt.raiseWith(rt.eArgumentError, "Argument buffer_types should be an array!");
    var offset = try extract(rt, offset_v, "Offset");
    if (!values.isArray()) return rt.raiseWith(rt.eArgumentError, "Argument values should be an array!");
    if (types.cast(RArray).slice().len != values.cast(RArray).slice().len) {
        return rt.raiseWith(rt.eArgumentError, "Argument buffer_types and values should have the same length!");
    }
    const scope = rt.newScope();
    defer scope.release();
    _ = scope.holdRef(self);
    const types_h = scope.hold(RArray, types);
    const values_h = scope.hold(RArray, values);
    var i: usize = 0;
    // Converting a value can run Ruby that changes either array.
    while (i < types_h.ptr().slice().len) : (i += 1) {
        const t = try typeArgument(rt, types_h.ptr().slice()[i]);
        const items = values_h.ptr().slice();
        try writeValue(rt, buffer, t, offset, if (i < items.len) items[i] else .qnil);
        offset += t.size();
    }
    return sizeValue(rt, offset);
}

// ---- copying

/// Copies into `buffer` from `source`, which the arguments give a part of.
fn copyInto(rt: *Runtime, buffer: *Buffer, source: []const u8, offset_v: Value, length_v: Value, source_offset_v: Value) Error!Value {
    const offset = try extract(rt, offset_v, "Offset");
    const source_offset = try extract(rt, source_offset_v, "Offset");
    if (source_offset > source.len) {
        return rt.raiseWith(rt.eArgumentError, "The given source offset is bigger than the source itself!");
    }
    const length = if (length_v.isNil()) source.len - source_offset else try extract(rt, length_v, "Length");
    const bytes = try writable(rt, buffer);
    if (!fits(offset, length, bytes.len)) {
        return rt.raiseWith(rt.eArgumentError, "Specified offset+length is bigger than the buffer size!");
    }
    if (!fits(source_offset, length, source.len)) {
        return rt.raiseWith(rt.eArgumentError, "The computed source range exceeds the size of the source buffer!");
    }
    @memmove(bytes[offset..][0..length], source[source_offset..][0..length]);
    return sizeValue(rt, length);
}

/// `Primitive.rb_io_buffer_copy(buffer, source, offset, length, source_offset)`
pub fn primCopy(rt: *Runtime, self: Value, source: Value, offset: Value, length: Value, source_offset: Value) Error!Value {
    const from = try readable(rt, try get(rt, source));
    return copyInto(rt, try getForWriting(rt, self), from, offset, length, source_offset);
}

/// `Primitive.rb_io_buffer_set_string(buffer, string, offset, length, source_offset)`
pub fn primSetString(rt: *Runtime, self: Value, string: Value, offset: Value, length: Value, source_offset: Value) Error!Value {
    return copyInto(rt, try getForWriting(rt, self), string.cast(RString).slice(), offset, length, source_offset);
}

/// `Primitive.rb_io_buffer_get_string(buffer, offset, length)`, in binary
pub fn primGetString(rt: *Runtime, self: Value, offset: Value, length: Value) Error!Value {
    const buffer = try get(rt, self);
    const range = try extractRange(rt, buffer, offset, length);
    try checkRange(rt, buffer, range);
    if (range.length > RString.max_capa) return rt.raiseWith(rt.eArgumentError, "string size too big");
    const scope = rt.newScope();
    defer scope.release();
    _ = scope.holdRef(self);
    const out = try RString.initSizedBuffer(rt, range.length, rt.cString);
    try RString.appendRaw(rt, out, resolve(buffer).?[range.offset..][0..range.length]);
    out.setEncodingIndex(.ascii_8bit);
    return out;
}

/// `Primitive.rb_io_buffer_clear(buffer, value, offset, length)`
pub fn primClear(rt: *Runtime, self: Value, value: Value, offset: Value, length: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const self_h = scope.holdRef(self);
    const offset_h = scope.holdRef(offset);
    const length_h = scope.holdRef(length);
    const byte = try convertInt(rt, u8, value);
    const buffer = try get(rt, self_h.get());
    const range = try extractRange(rt, buffer, offset_h.get(), length_h.get());
    _ = try getForWriting(rt, self_h.get());
    try checkRange(rt, buffer, range);
    @memset((try writable(rt, buffer))[range.offset..][0..range.length], byte);
    return self_h.get();
}

/// `Primitive.rb_io_buffer_compare(buffer, other)`
pub fn primCompare(rt: *Runtime, self: Value, other: Value) Error!Value {
    const a = try readable(rt, try get(rt, self));
    const b = try readable(rt, try get(rt, other));
    if (a.len != b.len) return Value.fromInt(if (a.len < b.len) -1 else 1);
    return Value.fromInt(switch (std.mem.order(u8, a, b)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    });
}

/// `Primitive.rb_io_buffer_p(object)`
pub fn primP(_: *Runtime, v: Value) Error!Value {
    return Value.fromBool(RData.unwrap(v, &data_type) != null);
}

// ---- masks

const Op = enum { @"and", @"or", xor, not };

fn combine(op: Op, out: []u8, in: []const u8, mask: []const u8) void {
    var m: usize = 0;
    for (out, in) |*o, byte| {
        o.* = switch (op) {
            .@"and" => byte & mask[m],
            .@"or" => byte | mask[m],
            .xor => byte ^ mask[m],
            .not => ~byte,
        };
        if (op == .not) continue;
        m += 1;
        if (m == mask.len) m = 0;
    }
}

fn opArgument(op: Value) Op {
    return @fromBackingInt(@as(@typeInfo(Op).@"enum".tag_type, @intCast(op.toInt())));
}

/// `Primitive.rb_io_buffer_mask(buffer, op, mask, out)`: `out` is a new storage for the
/// result. `op` is 0 for and, 1 for or, 2 for xor and 3 for not.
pub fn primMask(rt: *Runtime, self: Value, op_v: Value, mask_v: Value, out: Value) Error!Value {
    const op = opArgument(op_v);
    const buffer = try get(rt, self);
    const mask_buffer = if (op == .not) buffer else try get(rt, mask_v);
    const bytes = try readable(rt, buffer);
    const mask = try readable(rt, mask_buffer);
    if (op != .not and mask.len == 0) return raise(rt, "MaskError", "Zero-length mask given!");
    const target = try getStorage(rt, out);
    try fill(rt, target, bytes.len, flagsForSize(bytes.len));
    combine(op, resolve(target).?, bytes, mask);
    return out;
}

/// `Primitive.rb_io_buffer_mask_inplace(buffer, op, mask)`
pub fn primMaskInplace(rt: *Runtime, self: Value, op_v: Value, mask_v: Value) Error!Value {
    const op = opArgument(op_v);
    const buffer = try getForWriting(rt, self);
    const bytes = try writable(rt, buffer);
    if (op == .not) {
        combine(op, bytes, bytes, &.{});
        return self;
    }
    const mask_buffer = try get(rt, mask_v);
    if (mask_buffer.size == 0) return raise(rt, "MaskError", "Zero-length mask given!");
    if (resolve(mask_buffer)) |mask| {
        const a = @intFromPtr(bytes.ptr);
        const b = @intFromPtr(mask.ptr);
        if (bytes.len > 0 and a < b + mask.len and b < a + bytes.len) {
            return raise(rt, "MaskError", "Mask overlaps source buffer!");
        }
    }
    combine(op, bytes, bytes, try readable(rt, mask_buffer));
    return self;
}

/// `Primitive.rb_io_buffer_bit_count(buffer, offset, length)`
pub fn primBitCount(rt: *Runtime, self: Value, offset: Value, length: Value) Error!Value {
    const buffer = try get(rt, self);
    const range = try extractRange(rt, buffer, offset, length);
    try checkRange(rt, buffer, range);
    var rest: []const u8 = resolve(buffer).?[range.offset..][0..range.length];
    var count: usize = 0;
    while (rest.len >= 8) : (rest = rest[8..]) count += @popCount(std.mem.readInt(u64, rest[0..8], .little));
    for (rest) |b| count += @popCount(b);
    return sizeValue(rt, count);
}

// ---- system calls

fn descriptor(rt: *Runtime, io_v: Value) Error!i32 {
    const fd = (try io.castIO(rt, io_v)).fd;
    if (fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    return fd;
}

/// `Primitive.rb_io_buffer_check(buffer, offset, length, writing)` -> the offset and the
/// length to read or write, checked, or nil when there's nothing to do
pub fn primCheck(rt: *Runtime, self: Value, offset: Value, length: Value, writing: Value) Error!Value {
    const buffer = try get(rt, self);
    const range = try extractRange(rt, buffer, offset, length);
    if (writing.isTruthy()) _ = try getForWriting(rt, self);
    try checkRange(rt, buffer, range);
    if (range.length == 0) return .qnil;
    const out = try RArray.init(rt, 2, rt.cArray);
    out.cast(RArray).pushPresized(rt.heap, Value.fromInt(@intCast(range.offset)));
    out.cast(RArray).pushPresized(rt.heap, Value.fromInt(@intCast(range.length)));
    return out;
}

/// `Primitive.rb_io_buffer_transput(buffer, io, from, offset, length, write)`: one `read`
/// or `write`, at the position `from` unless it's nil. Returns the number of bytes, or
/// the errno as a negative number.
pub fn primTransput(rt: *Runtime, self: Value, io_v: Value, from: Value, offset_v: Value, length_v: Value, write_v: Value) Error!Value {
    const write = write_v.isTruthy();
    const range: Range = .{ .offset = @intCast(offset_v.toInt()), .length = @intCast(length_v.toInt()) };
    const at: ?i64 = if (from.isNil()) null else from.toInt();
    const scope = rt.newScope();
    defer scope.release();
    _ = scope.holdRef(self);
    const io_h = scope.holdRef(io_v);

    const buffer = if (write) try get(rt, self) else try getForWriting(rt, self);
    try checkRange(rt, buffer, range);
    _ = try descriptor(rt, io_v);

    // Another thread may run meanwhile, and the lock keeps it from giving the memory
    // away. A String's bytes can still move, so those go through a copy.
    const storage = try lockOwner(rt, buffer);
    storage.locks += 1;
    var copy: []u8 = &.{};
    defer rt.mem.free(copy);
    const result = blk: {
        errdefer unlockStorage(rt, storage) catch {};
        const bytes = resolve(buffer).?[range.offset..][0..range.length];
        var target = bytes;
        if (backingString(buffer) != null) {
            copy = if (write) try rt.mem.dupe(u8, bytes) else try rt.mem.alloc(u8, range.length);
            target = copy;
        }
        const result = try io.transputOnce(rt, io_h.get(), target, at, write);
        if (!write and copy.len > 0 and result > 0) {
            const n: usize = @intCast(result);
            @memcpy((try writable(rt, buffer))[range.offset..][0..n], copy[0..n]);
        }
        break :blk result;
    };
    try unlockStorage(rt, storage);
    return Value.fromInt(result);
}
