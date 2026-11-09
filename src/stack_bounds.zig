const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

/// A C stack's address range. Stacks grow down, toward `low`.
pub const StackBounds = struct {
    /// The lowest address a frame may use, above any guard page.
    low: usize,
    /// One past the highest address.
    high: usize,

    pub fn ofSlice(mem: []const u8) StackBounds {
        const low = @intFromPtr(mem.ptr);
        return .{ .low = low, .high = low + mem.len };
    }

    pub fn contains(self: StackBounds, addr: usize) bool {
        return addr >= self.low and addr < self.high;
    }

    /// The calling thread's stack, or null where the OS can't say.
    pub fn ofCurrentThread() ?StackBounds {
        return ofCurrentThreadWith(Pthread);
    }

    /// `ofCurrentThread`, asking `api` for the pthread calls `Pthread` declares.
    pub fn ofCurrentThreadWith(comptime api: type) ?StackBounds {
        if (comptime builtin.os.tag.isDarwin()) {
            const self = api.pthread_self();
            const top = @intFromPtr(api.pthread_get_stackaddr_np(self) orelse return null);
            return .{ .low = top - api.pthread_get_stacksize_np(self), .high = top };
        }
        if (comptime builtin.os.tag == .linux) {
            var attr: c.pthread_attr_t = undefined;
            if (api.pthread_getattr_np(api.pthread_self(), &attr) != 0) return null;
            defer _ = api.pthread_attr_destroy(&attr);
            var addr: ?*anyopaque = null;
            var size: usize = 0;
            if (api.pthread_attr_getstack(&attr, &addr, &size) != 0) return null;
            var guard: usize = 0;
            if (api.pthread_attr_getguardsize(&attr, &guard) != 0) guard = 0;
            const base = @intFromPtr(addr orelse return null);
            return .{ .low = base + guard, .high = base + size };
        }
        return null;
    }
};

/// The stack queries `std.c` doesn't bind.
pub const Pthread = struct {
    pub const pthread_self = c.pthread_self;
    pub const pthread_attr_destroy = c.pthread_attr_destroy;

    // Darwin: the address is the stack's top.
    pub extern "c" fn pthread_get_stackaddr_np(thread: c.pthread_t) ?*anyopaque;
    pub extern "c" fn pthread_get_stacksize_np(thread: c.pthread_t) usize;

    // glibc and musl.
    pub extern "c" fn pthread_getattr_np(thread: c.pthread_t, attr: *c.pthread_attr_t) c_int;
    pub extern "c" fn pthread_attr_getstack(attr: *const c.pthread_attr_t, addr: *?*anyopaque, size: *usize) c_int;
    pub extern "c" fn pthread_attr_getguardsize(attr: *const c.pthread_attr_t, size: *usize) c_int;
};

const testing = std.testing;

test "the current thread's stack holds the running frame" {
    const bounds = StackBounds.ofCurrentThread() orelse return error.SkipZigTest;
    try testing.expect(bounds.contains(@frameAddress()));
}

test "stack bounds come from the injected pthread calls, less Linux's guard page" {
    const Fake = struct {
        const top: usize = 0x10_0000;
        const size: usize = 0x4000;
        const guard: usize = 0x1000;

        fn pthread_self() c.pthread_t {
            return c.pthread_self();
        }
        fn pthread_get_stackaddr_np(_: c.pthread_t) ?*anyopaque {
            return @ptrFromInt(top);
        }
        fn pthread_get_stacksize_np(_: c.pthread_t) usize {
            return size;
        }
        fn pthread_getattr_np(_: c.pthread_t, _: *c.pthread_attr_t) c_int {
            return 0;
        }
        fn pthread_attr_destroy(_: *c.pthread_attr_t) c.E {
            return .SUCCESS;
        }
        fn pthread_attr_getstack(_: *const c.pthread_attr_t, addr: *?*anyopaque, sz: *usize) c_int {
            addr.* = @ptrFromInt(top - size);
            sz.* = size;
            return 0;
        }
        fn pthread_attr_getguardsize(_: *const c.pthread_attr_t, sz: *usize) c_int {
            sz.* = guard;
            return 0;
        }
    };
    const bounds = StackBounds.ofCurrentThreadWith(Fake) orelse return error.SkipZigTest;
    try testing.expectEqual(Fake.top, bounds.high);
    const low = if (builtin.os.tag == .linux) Fake.top - Fake.size + Fake.guard else Fake.top - Fake.size;
    try testing.expectEqual(low, bounds.low);
}

test "a slice's bounds run from its first byte to one past its last" {
    var buf: [64]u8 = undefined;
    const bounds = StackBounds.ofSlice(&buf);
    try testing.expect(bounds.contains(@intFromPtr(&buf[0])));
    try testing.expect(bounds.contains(@intFromPtr(&buf[63])));
    try testing.expect(!bounds.contains(@intFromPtr(&buf) + 64));
}
