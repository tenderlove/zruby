//! What was written to an IO with `sync = false` and hasn't reached its descriptor yet.
//!
//! It isn't in the GC heap, so that the collector can write it out when the IO dies, and the
//! end of the program can without looking for the IO.

const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const isBlockingFd = @import("io.zig").isBlockingFd;
const ThreadState = @import("thread.zig").ThreadState;
const FiberState = @import("fiber.zig").FiberState;

const allocator = std.heap.c_allocator;

pub const WriteBuffer = struct {
    rt: *Runtime,
    fd: i32,
    bytes: std.ArrayList(u8) = .empty,
    /// How much of `bytes` is already written.
    start: usize = 0,
    /// Nothing is held back from a terminal.
    tty: bool,
    /// The thread that's writing it out. The others wait on `key`, to keep the order.
    writer: ?*ThreadState = null,
    /// Which of its fibers. Another one of a fiber scheduler can get here meanwhile.
    writer_fiber: ?*FiberState = null,
    key: u64,
    prev: ?*WriteBuffer = null,
    next: ?*WriteBuffer = null,

    /// It's written out once it holds this much.
    pub const capacity = 8192;

    pub fn create(rt: *Runtime, fd: i32) error{OutOfMemory}!*WriteBuffer {
        const self = try allocator.create(WriteBuffer);
        self.* = .{
            .rt = rt,
            .fd = fd,
            .tty = std.c.isatty(fd) == 1,
            .key = rt.scheduler.newWaitKey(),
            .next = rt.write_buffers,
        };
        if (self.next) |n| n.prev = self;
        rt.write_buffers = self;
        return self;
    }

    /// Drops what's left in it.
    pub fn destroy(self: *WriteBuffer) void {
        if (self.prev) |p| p.next = self.next else self.rt.write_buffers = self.next;
        if (self.next) |n| n.prev = self.prev;
        self.bytes.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn pending(self: *const WriteBuffer) []const u8 {
        return self.bytes.items[self.start..];
    }

    pub fn append(self: *WriteBuffer, bytes: []const u8) error{OutOfMemory}!void {
        try self.bytes.appendSlice(allocator, bytes);
    }

    /// The first `n` pending bytes were written.
    pub fn consume(self: *WriteBuffer, n: usize) void {
        self.start += n;
        if (self.start >= self.bytes.items.len) {
            self.start = 0;
            if (self.bytes.capacity > capacity * 2) {
                self.bytes.clearAndFree(allocator);
            } else {
                self.bytes.clearRetainingCapacity();
            }
            return;
        }
        if (self.start >= capacity and self.start * 2 >= self.bytes.items.len) {
            const rest = self.bytes.items[self.start..];
            @memmove(self.bytes.items[0..rest.len], rest);
            self.bytes.items.len = rest.len;
            self.start = 0;
        }
    }

    /// Write it out from where no thread can wait and nothing can raise. Errors are ignored,
    /// and so is a descriptor that isn't ready, unless `may_block` is true and it's a standard
    /// stream: this process may be the one that should be reading from any other.
    pub fn writeOut(self: *WriteBuffer, may_block: bool) void {
        while (self.pending().len > 0) {
            const n = std.c.write(self.fd, self.pending().ptr, self.pending().len);
            if (n >= 0) {
                self.consume(@intCast(n));
                continue;
            }
            switch (std.c.errno(n)) {
                .INTR => if (self.rt.trapPending()) return,
                .AGAIN => {
                    if (!may_block or self.fd > 2) return;
                    var fds = [_]std.c.pollfd{.{ .fd = self.fd, .events = std.c.POLL.OUT, .revents = 0 }};
                    const rc = std.c.poll(&fds, 1, -1);
                    if (rc < 0 and (std.c.errno(rc) != .INTR or self.rt.trapPending())) return;
                },
                else => return,
            }
        }
    }
};

/// Write out every buffer of `rt`, once nothing else can write to one.
pub fn finish(rt: *Runtime) void {
    var at = rt.write_buffers;
    while (at) |b| {
        // Another thread may be in the middle of a write, with no telling how far it got.
        const busy = b.writer != null and b.writer != rt.scheduler.current;
        if (busy and (b.fd <= 2 or isBlockingFd(b.fd)) and !rt.trapPending()) {
            rt.scheduler.parkOnKey(b.key, null);
            at = rt.write_buffers;
            continue;
        }
        b.writeOut(true);
        at = b.next;
    }
}

/// Write out every idle buffer of `rt` without yielding to the scheduler (for a retired Ractor
/// whose mutator is gone).
pub fn drain(rt: *Runtime) void {
    var at = rt.write_buffers;
    while (at) |b| : (at = b.next) {
        if (b.writer == null) b.writeOut(true);
    }
}
