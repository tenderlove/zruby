const std = @import("std");
const builtin = @import("builtin");
const transcode = @import("transcode.zig");
const encoding = @import("encoding.zig");
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Heap = @import("heap.zig").Heap;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RBignum = @import("bignum.zig").RBignum;
const child_mod = @import("child.zig");
const errno = @import("errno.zig");
const Job = @import("blocking.zig").Job;
const Scheduler = @import("scheduler.zig").Scheduler;
const WriteBuffer = @import("write_buffer.zig").WriteBuffer;
const Reactor = @import("reactor.zig").Reactor;
const Wants = @import("reactor.zig").Wants;

pub const RIO = struct {
    header: ObjectHeader,
    fields: Value = Value.qundef,
    fd: i32,
    autoclose: bool,
    has_finalizer: bool = false,
    /// Opened by path on a FIFO, which the reactor can't wait on everywhere (see
    /// `Scheduler.parkOnFd`). An `IO.pipe` end is a FIFO to `fstat` too, but not this.
    fifo: bool = false,
    regular: bool = false,
    append: bool = false,
    /// `IO#timeout`, applied to each wait for readiness.
    timeout_ns: ?u64 = null,
    pid: std.c.pid_t = -1,
    readable: bool = true,
    writable: bool = true,
    duplex: bool = false,
    closed_read: bool = false,
    closed_write: bool = false,
    lineno: i64 = 0,
    binmode: bool = false,
    textmode: bool = false,
    buf_flags: u8 = 0,
    ext_enc: ?encoding.Index = null,
    int_enc: ?encoding.Index = null,
    ecflags: u32 = 0,
    ecopts: Value = Value.qnil,
    pushback: Value = Value.qnil,
    /// Made by the first write with `sync = false`.
    wbuf: ?*WriteBuffer = null,
    /// Whether fibers wait through their scheduler for `wbuf` to be written out.
    flush_awaited: bool = false,
    c_fptr: ?*CRbIoT = null,

    pub const BUF_READ: u8 = 1 << 0;
    pub const BUF_WRITE: u8 = 1 << 1;
    pub const EXPLICIT_NOSYNC: u8 = 1 << 2;

    pub const CRbIoT = extern struct {
        self: usize,
        fd: c_int,
        mode: c_int,
        encs: extern struct {
            enc: ?*anyopaque = null,
            enc2: ?*anyopaque = null,
            ecflags: c_int = 0,
            ecopts: usize = 0,
        } = .{},
    };

    pub fn init(rt: *Runtime, class: Value, fd: i32, autoclose: bool) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try rt.heap.allocCell(@sizeOf(RIO));
        const obj: *RIO = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .io }, .class = cls.get() },
            .fd = fd,
            .autoclose = autoclose,
        };
        const v = Value.fromHeapPtr(obj);
        if (autoclose) obj.ensureFinalizer(rt, v);
        return v;
    }

    pub fn ensureFinalizer(self: *RIO, rt: *Runtime, v: Value) void {
        if (self.has_finalizer) return;
        self.has_finalizer = true;
        rt.heap.registerFinalizer(v);
    }

    pub fn ioAlloc(rt: *Runtime, class: Value) Error!Value {
        return RIO.init(rt, class, -1, false);
    }

    fn hasPending(self: *const RIO) bool {
        return if (self.wbuf) |b| b.pending().len > 0 else false;
    }

    /// Its bytes belong to the descriptor that's about to go.
    fn dropBuffer(self: *RIO) void {
        const b = self.wbuf orelse return;
        self.wbuf = null;
        b.writeOut(false);
        b.destroy();
    }

    pub fn closeFd(self: *RIO) void {
        self.dropBuffer();
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    pub fn initialize(rt: *Runtime) !void {
        _ = rt;
    }
};

pub fn finalizeIO(v: Value) void {
    const rio = v.cast(RIO);
    rio.dropBuffer();
    if (rio.autoclose) rio.closeFd();
    if (rio.c_fptr) |p| {
        std.heap.c_allocator.destroy(p);
        rio.c_fptr = null;
    }
}

/// The IO chokepoints. One syscall attempt each; `null` means "this fd is non-blocking
/// and not ready yet", which is the caller's cue to park on the reactor and retry.
///
/// The retry loop lives in the caller rather than here on purpose: a park lets other
/// threads run, and therefore allocate, and therefore move objects — so the caller has
/// to re-derive its `*RIO` and any byte slice on every pass. A loop inside these
/// functions would be holding exactly the pointers that go stale.
pub fn writeOnce(fd: i32, bytes: []const u8) !?usize {
    return switch (writeOnceErrno(fd, bytes)) {
        .ok => |n| n,
        .again => null,
        .err => error.WriteFailed,
    };
}

fn writeOnceErrno(fd: i32, bytes: []const u8) union(enum) { ok: usize, again, err: std.c.E } {
    const n = std.c.write(fd, bytes.ptr, bytes.len);
    if (n >= 0) return .{ .ok = @intCast(n) };
    const e = std.c.errno(n);
    return switch (e) {
        .AGAIN => .again,
        // Interrupted before writing anything: no progress, but not an error either.
        .INTR => .{ .ok = 0 },
        else => .{ .err = e },
    };
}

fn readOnceErrno(fd: i32, buf: []u8) union(enum) { ok: usize, again, intr, err: std.c.E } {
    const n = std.c.read(fd, buf.ptr, buf.len);
    if (n >= 0) return .{ .ok = @intCast(n) };
    const e = std.c.errno(n);
    return switch (e) {
        .AGAIN => .again,
        .INTR => .intr,
        else => .{ .err = e },
    };
}

pub fn readOnce(fd: i32, buf: []u8) !?usize {
    while (true) {
        switch (readOnceErrno(fd, buf)) {
            .ok => |n| return n,
            .again => return null,
            .intr => continue,
            .err => return error.ReadFailed,
        }
    }
}

/// A read-write `IO.popen` talks to its child over a UNIX socketpair. When the child
/// exits without reading all of its input, Linux reports ECONNRESET on the parent's
/// next read, once the child's output has been drained. CRuby uses pipes there and
/// sees end of file, so treat it as end of file.
fn popenResetIsEof(rio: *const RIO, e: std.c.E) bool {
    return e == .CONNRESET and rio.duplex and rio.pid > 0;
}

/// `readOnce` on an IO, with `popenResetIsEof` applied.
fn readOnceIo(rio: *const RIO, buf: []u8) !?usize {
    while (true) {
        switch (readOnceErrno(rio.fd, buf)) {
            .ok => |n| return n,
            .again => return null,
            .intr => continue,
            .err => |e| {
                if (popenResetIsEof(rio, e)) return 0;
                return error.ReadFailed;
            },
        }
    }
}

/// Put `fd` in non-blocking mode, so the chokepoints above can park on it instead of
/// blocking the one OS thread everything runs on.
///
/// Applied to pipes (and later sockets) at creation, and to anything `File.open` opens
/// that isn't a regular file. Deliberately *not* applied to regular files — `O_NONBLOCK`
/// does nothing for them, they are always "ready" — nor to the inherited fds 0/1/2, where
/// the flag is a property of the shared file description and would leak out to whatever
/// else holds the other end, the terminal included.
pub fn isBlockingFd(fd: i32) bool {
    const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return false;
    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    return (flags & nonblock) == 0;
}

pub fn setNonblock(fd: i32) !void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return error.FcntlFailed;
    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    if (std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) return error.FcntlFailed;
}

pub fn builtinIoNonblockP(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const flags = std.c.fcntl(rio.fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return errno.raise(rt, errno.last(), "fcntl(2)", null);
    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    return Value.fromBool((flags & nonblock) != 0);
}

pub fn builtinIoSetNonblock(rt: *Runtime, recv: Value, enable: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const flags = std.c.fcntl(rio.fd, std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return errno.raise(rt, errno.last(), "fcntl(2)", null);
    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    const new_flags = if (enable.isTruthy()) flags | nonblock else flags & ~nonblock;
    if (std.c.fcntl(rio.fd, std.c.F.SETFL, new_flags) < 0) return errno.raise(rt, errno.last(), "fcntl(2)", null);
    return enable;
}

pub fn builtinIoAutocloseP(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    return Value.fromBool(rio.autoclose);
}

pub fn builtinIoSetAutoclose(rt: *Runtime, recv: Value, val: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const want = val.isTruthy();
    if (want and !rio.autoclose) {
        rio.ensureFinalizer(rt, recv);
    }
    rio.autoclose = want;
    return val;
}

fn pushbackLen(rio: *const RIO) usize {
    if (!rio.pushback.isString()) return 0;
    return rio.pushback.cast(RString).len;
}

fn popPushbackByte(rio: *RIO) ?u8 {
    if (!rio.pushback.isString()) return null;
    const s = rio.pushback.cast(RString);
    if (s.len == 0) return null;
    const b = s.slice()[s.len - 1];
    s.len -= 1;
    return b;
}

fn pushPushbackByte(rt: *Runtime, io_h: anytype, b: u8) Error!void {
    const cur_len = pushbackLen(io_h.ptr());
    const new_s = try RString.initSizedBuffer(rt, cur_len + 1, rt.cString);
    const new_rs = new_s.cast(RString);
    new_rs.len = cur_len + 1;
    const dst: [*]u8 = @constCast(new_rs.slice().ptr);
    if (cur_len > 0) {
        @memcpy(dst[0..cur_len], io_h.ptr().pushback.cast(RString).slice());
    }
    dst[cur_len] = b;
    io_h.ptr().pushback = new_s;
}

pub fn builtinIoEofP(rt: *Runtime, recv: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        if (!rio.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
        if (pushbackLen(rio) > 0) return Value.qfalse;
        if (rio.hasPending()) {
            try flushPending(rt, io_h);
            continue;
        }
        if (rio.regular) {
            var st: Stat = undefined;
            if (statOf(.{ .fd = rio.fd }, &st) != .SUCCESS) return Value.qtrue;
            return Value.fromBool(filePosition(rio.fd) >= st.size);
        }
        var b: [1]u8 = undefined;
        const n = std.c.recvfrom(rio.fd, &b, 1, @as(c_uint, @intCast(std.c.MSG.PEEK | std.c.MSG.DONTWAIT)), null, null);
        if (n > 0) return Value.qfalse;
        if (n == 0) return Value.qtrue;
        const e = errno.last();
        switch (e) {
            .INTR => try rt.checkInterruptsBlocking(),
            .AGAIN => try parkIo(rt, rio, .read, "IO wait failed"),
            .NOTSOCK => {
                if (isIndirect(rt, rio.fd)) {
                    const rn = (try readFdBlocking(rt, io_h, &b)) orelse continue;
                    if (rn == 0) return Value.qtrue;
                    try pushPushbackByte(rt, io_h, b[0]);
                    return Value.qfalse;
                }
                const rn = readOnceIo(rio, &b) catch
                    return errno.raise(rt, errno.last(), "read(2)", null);
                if (rn) |bytes_read| {
                    if (bytes_read == 0) return Value.qtrue;
                    try pushPushbackByte(rt, io_h, b[0]);
                    return Value.qfalse;
                }
                try parkIo(rt, rio, .read, "IO wait failed");
            },
            else => {
                if (popenResetIsEof(rio, e)) return Value.qtrue;
                return errno.raise(rt, e, "eof?", null);
            },
        }
    }
}

pub fn open(path_z: [*:0]const u8, oflag: std.c.O, mode: c_uint) i32 {
    return std.c.open(path_z, oflag, mode);
}

pub fn builtinIoWrite(rt: *Runtime, recv: Value, str: Value) Error!Value {
    _ = try castIO(rt, recv);
    if (!str.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(str)});
    }

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    var str_h = scope.hold(RString, str);

    const rio0 = io_h.ptr();
    if (rio0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (str_h.ptr().slice().len == 0) return Value.fromInt(0);
    if (!rio0.writable) return rt.raiseWith(rt.eIOError, "not opened for writing");

    const src_enc = str_h.get().encodingIndex();
    // Only UTF-8 text is transcoded; binary bytes are written as they are.
    if (rio0.ext_enc != null and encoding.Enc.of(rio0.ext_enc.?) == null and src_enc == .utf_8) {
        const ext_enc = rio0.ext_enc.?;
        const write_mask = transcode.CRLF_NEWLINE_DECORATOR | transcode.CR_NEWLINE_DECORATOR |
            transcode.INVALID_MASK | transcode.UNDEF_MASK | transcode.XML_TEXT_DECORATOR |
            transcode.XML_ATTR_CONTENT_DECORATOR | transcode.XML_ATTR_QUOTE_DECORATOR;
        var ecflags = rio0.ecflags & write_mask;
        if (rio0.binmode) ecflags &= ~transcode.NEWLINE_DECORATOR_MASK;
        const ecopts_v = rio0.ecopts;
        const ec_opts: encoding.REncoding.EcOpts = if (!ecopts_v.isNil())
            try encoding.REncoding.prepareOptions(rt, scope, scope.holdRef(ecopts_v), ecflags)
        else
            .{ .flags = ecflags };
        const converted = try encoding.REncoding.convertBytes(
            rt,
            str_h.ptr().slice(),
            src_enc.name(),
            encoding.name(ext_enc),
            ec_opts.flags & (write_mask | transcode.XML_ATTR_QUOTE_DECORATOR),
            ec_opts,
        );
        defer rt.mem.free(converted);
        str_h.set(try rt.newStringIn(converted, .ascii_8bit));
    } else if (!rio0.binmode and (rio0.ecflags & (transcode.CRLF_NEWLINE_DECORATOR | transcode.CR_NEWLINE_DECORATOR)) != 0) {
        const raw = str_h.ptr().slice();
        if (std.mem.indexOfScalar(u8, raw, '\n') != null) {
            if ((rio0.ecflags & transcode.CRLF_NEWLINE_DECORATOR) != 0) {
                var nl_count: usize = 0;
                for (raw) |c| {
                    if (c == '\n') nl_count += 1;
                }
                const buf = try rt.mem.alloc(u8, raw.len + nl_count);
                defer rt.mem.free(buf);
                var j: usize = 0;
                for (raw) |c| {
                    if (c == '\n') {
                        buf[j] = '\r';
                        buf[j + 1] = '\n';
                        j += 2;
                    } else {
                        buf[j] = c;
                        j += 1;
                    }
                }
                str_h.set(try rt.newStringIn(buf, .ascii_8bit));
            } else {
                const buf = try rt.mem.dupe(u8, raw);
                defer rt.mem.free(buf);
                for (buf) |*c| {
                    if (c.* == '\n') c.* = '\r';
                }
                str_h.set(try rt.newStringIn(buf, .ascii_8bit));
            }
        }
    }

    io_h.ptr().buf_flags = (io_h.ptr().buf_flags & ~RIO.BUF_READ) | RIO.BUF_WRITE;
    if ((io_h.ptr().buf_flags & RIO.EXPLICIT_NOSYNC) != 0 and !io_h.ptr().regular) {
        const b = io_h.ptr().wbuf orelse blk: {
            const b = try WriteBuffer.create(rt, io_h.ptr().fd);
            io_h.ptr().wbuf = b;
            io_h.ptr().ensureFinalizer(rt, io_h.get());
            break :blk b;
        };
        if (!b.tty) {
            const len = str_h.ptr().slice().len;
            try b.append(str_h.ptr().slice());
            if (b.pending().len >= WriteBuffer.capacity) _ = try builtinIoFlush(rt, io_h.get());
            return Value.fromInt(@intCast(len));
        }
    }

    var off: usize = 0;
    while (true) {
        // Both re-derived every pass: a park below may have let a collection move them.
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        if (!rio.writable) return rt.raiseWith(rt.eIOError, "not opened for writing");
        const bytes = str_h.ptr().slice();
        if (off >= bytes.len) break;

        if (rio.regular or isIndirect(rt, rio.fd)) {
            var scratch: [65536]u8 = undefined;
            const chunk_len = @min(bytes.len - off, scratch.len);
            @memcpy(scratch[0..chunk_len], bytes[off..][0..chunk_len]);
            const n = if (!rio.regular)
                (try writeFdBlocking(rt, io_h, scratch[0..chunk_len])) orelse continue
            else
                try writeRegular(rt, io_h, scratch[0..chunk_len]);
            off += n;
            continue;
        }

        switch (writeOnceErrno(rio.fd, bytes[off..])) {
            .ok => |n| off += n,
            .again => {
                try rt.checkThreadInterrupt(true);
                try parkIo(rt, rio, .write, "IO write failed");
                try rt.checkInterruptsBlocking();
            },
            .err => |e| {
                if (e == .PIPE and io_h.ptr().fd == 1) {
                    return rt.raiseException(try rt.callRuby(rt.eSignalException, "new", &.{Value.fromInt(@intCast(@backingInt(std.c.SIG.PIPE)))}));
                }
                return errno.raise(rt, e, null, null);
            },
        }
    }
    return Value.fromInt(@intCast(off));
}

const FcopyfileJob = struct {
    job: Job = .{ .run = run },
    src_fd: i32,
    dst_fd: i32,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *FcopyfileJob = @fieldParentPtr("job", j);
        while (true) {
            const rc = std.c.fcopyfile(self.src_fd, self.dst_fd, null, .{ .DATA = true });
            if (rc == 0) {
                self.err = .SUCCESS;
                return;
            }
            const e = std.c.errno(rc);
            if (e != .INTR or j.isInterrupted()) {
                self.err = e;
                return;
            }
        }
    }
};

const CopyFileRangeJob = struct {
    job: Job = .{ .run = run },
    src_fd: i32,
    dst_fd: i32,
    /// Where to read from, or null to read from the source's position and move it.
    in_off: ?i64,
    max_len: ?usize,
    copied: usize = 0,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *CopyFileRangeJob = @fieldParentPtr("job", j);
        const linux = std.os.linux;
        while (true) {
            const want: usize = if (self.max_len) |m| blk: {
                if (self.copied >= m) {
                    self.err = .SUCCESS;
                    return;
                }
                break :blk @min(m - self.copied, 1 << 24);
            } else 1 << 24;
            const rc = linux.copy_file_range(self.src_fd, if (self.in_off) |*off| off else null, self.dst_fd, null, want, 0);
            const e = linux.errno(rc);
            if (e == .SUCCESS) {
                if (rc == 0) {
                    self.err = .SUCCESS;
                    return;
                }
                self.copied += rc;
                continue;
            }
            if (e != .INTR or j.isInterrupted()) {
                self.err = e;
                return;
            }
        }
    }
};

pub fn builtinIoCopyStream(rt: *Runtime, _: Value, src_val: Value, dst_val: Value, len_val: Value, off_val: Value) Error!Value {
    _ = try castIO(rt, src_val);
    _ = try castIO(rt, dst_val);

    const copy_len: ?usize = if (len_val.isNil()) null else blk: {
        if (!len_val.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(len_val)});
        const n = len_val.toInt();
        if (n < 0) return rt.raisef(rt.eArgumentError, "negative length {d} given", .{n});
        break :blk @intCast(n);
    };
    const explicit_off: ?i64 = if (off_val.isNil()) null else blk: {
        if (!off_val.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(off_val)});
        const o = off_val.toInt();
        if (o < 0) return rt.raisef(rt.eArgumentError, "negative offset {d} given", .{o});
        break :blk o;
    };

    const scope = rt.newScope();
    defer scope.release();
    const src_h = scope.hold(RIO, src_val);
    const dst_h = scope.hold(RIO, dst_val);
    try flushPending(rt, src_h);
    try flushPending(rt, dst_h);

    const src0 = src_h.ptr();
    const dst0 = dst_h.ptr();
    if (src0.fd < 0 or dst0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!src0.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
    if (!dst0.writable) return rt.raiseWith(rt.eIOError, "not opened for writing");
    if (copy_len == 0) return Value.fromInt(0);
    if (explicit_off != null and !src0.regular) return errno.raise(rt, .SPIPE, "lseek", null);

    var src_off = explicit_off;
    var total: usize = 0;

    // Neither system call below can append.
    if (src0.regular and dst0.regular and !dst0.append) {
        if (builtin.os.tag.isDarwin() and copy_len == null and explicit_off == null and
            filePosition(src0.fd) == 0 and filePosition(dst0.fd) == 0)
        {
            while (true) {
                var job: FcopyfileJob = .{ .src_fd = src_h.ptr().fd, .dst_fd = dst_h.ptr().fd };
                try rt.checkThreadInterrupt(true);
                rt.scheduler.runBlocking(&job.job);
                if (job.err == .INTR) {
                    try rt.checkInterruptsBlocking();
                    continue;
                }
                if (job.err == .SUCCESS) {
                    var st: Stat = undefined;
                    if (try statBlocking(rt, .{ .fd = dst_h.ptr().fd }, &st) == .SUCCESS) {
                        const copied: i64 = st.size;
                        _ = std.c.lseek(src_h.ptr().fd, copied, std.c.SEEK.SET);
                        _ = std.c.lseek(dst_h.ptr().fd, copied, std.c.SEEK.SET);
                        return Value.fromInt(copied);
                    }
                }
                if (job.err == .INVAL or job.err == .OPNOTSUPP or job.err == .XDEV) {
                    _ = std.c.lseek(src_h.ptr().fd, 0, std.c.SEEK.SET);
                    _ = std.c.lseek(dst_h.ptr().fd, 0, std.c.SEEK.SET);
                    break;
                }
                return errno.raise(rt, job.err, "fcopyfile", null);
            }
        } else if (builtin.os.tag == .linux) {
            var job: CopyFileRangeJob = .{
                .src_fd = src0.fd,
                .dst_fd = dst0.fd,
                .in_off = src_off,
                .max_len = copy_len,
            };
            while (true) {
                try rt.checkThreadInterrupt(true);
                rt.scheduler.runBlocking(&job.job);
                if (job.err == .INTR) {
                    try rt.checkInterruptsBlocking();
                    continue;
                }
                if (job.err == .SUCCESS) {
                    return Value.fromInt(@intCast(job.copied));
                }
                if (job.err == .INVAL or job.err == .NOSYS or job.err == .XDEV or job.err == .OPNOTSUPP) {
                    // Both files are past what it did copy. The loop below does the rest.
                    total = job.copied;
                    src_off = job.in_off;
                    break;
                }
                return errno.raise(rt, job.err, "copy_file_range", null);
            }
        }
    }

    // Fallback: chunked read/write loop.
    const buf = try rt.mem.alloc(u8, 65536);
    defer rt.mem.free(buf);

    while (true) {
        const want: usize = if (copy_len) |m| blk: {
            if (total >= m) break;
            break :blk @min(m - total, buf.len);
        } else buf.len;

        const src = src_h.ptr();
        if (src.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

        var n: usize = 0;
        if (src.regular) {
            n = if (src_off) |off| try preadBlocking(rt, src.fd, buf[0..want], off) else try readRegular(rt, src_h, buf[0..want]);
            if (n == 0) break;
            if (src_off) |*off| off.* += @intCast(n);
        } else if (isIndirect(rt, src.fd)) {
            n = (try readFdBlocking(rt, src_h, buf[0..want])) orelse continue;
            if (n == 0) break;
        } else {
            while (true) {
                const s = src_h.ptr();
                if (s.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
                const got = readOnceIo(s, buf[0..want]) catch
                    return errno.raise(rt, errno.last(), "read(2)", null);
                if (got) |r| {
                    n = r;
                    break;
                }
                try rt.checkThreadInterrupt(true);
                try parkIo(rt, s, .read, "IO read failed");
                try rt.checkInterruptsBlocking();
            }
            if (n == 0) break;
        }

        var written: usize = 0;
        while (written < n) {
            const dst = dst_h.ptr();
            if (dst.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
            if (dst.regular) {
                written += try writeRegular(rt, dst_h, buf[written..n]);
            } else if (isIndirect(rt, dst.fd)) {
                written += (try writeFdBlocking(rt, dst_h, buf[written..n])) orelse continue;
            } else {
                const wrote = writeOnce(dst.fd, buf[written..n]) catch
                    return rt.raiseWith(rt.eIOError, "IO write failed");
                if (wrote) |w| {
                    written += w;
                } else {
                    try rt.checkThreadInterrupt(true);
                    try parkIo(rt, dst, .write, "IO write failed");
                    try rt.checkInterruptsBlocking();
                }
            }
        }
        total += n;
    }
    return Value.fromInt(@intCast(total));
}

/// What a read hands back: UTF-8 unless the external encoding is binary. An
/// external encoding that is only a name is converted from; an internal one
/// that is only a name is converted to, and comes back as binary.
fn decodeIoString(rt: *Runtime, rio: *const RIO, bytes: []const u8) Error!Value {
    const ext = rio.ext_enc orelse encoding.REncoding.indexOf(rt.shared.default_external_encoding) orelse .ascii_8bit;
    const dest_enc = rio.int_enc orelse if (encoding.Enc.of(ext) == null) .utf_8 else ext;
    const tag: encoding.Enc = encoding.Enc.of(dest_enc) orelse .ascii_8bit;
    const ecflags: u32 = if (rio.binmode) (rio.ecflags & ~transcode.NEWLINE_DECORATOR_MASK) else rio.ecflags;
    const has_newline = (ecflags & transcode.NEWLINE_DECORATOR_MASK) != 0;
    if (dest_enc != ext or has_newline) {
        const ecopts_v = rio.ecopts;
        const scope = rt.newScope();
        defer scope.release();
        const ec_opts: encoding.REncoding.EcOpts = if (!ecopts_v.isNil())
            try encoding.REncoding.prepareOptions(rt, scope, scope.holdRef(ecopts_v), ecflags)
        else
            .{ .flags = ecflags };
        const converted = try encoding.REncoding.convertBytes(
            rt,
            bytes,
            encoding.name(ext),
            encoding.name(dest_enc),
            ec_opts.flags,
            ec_opts,
        );
        defer rt.mem.free(converted);
        return try rt.newStringIn(converted, tag);
    }
    return try rt.newStringIn(bytes, tag);
}

/// `read` with no length takes everything to EOF as text. With one it takes up to
/// that many bytes as binary, and is nil at EOF.
pub fn builtinIoRead(rt: *Runtime, recv: Value, len_arg: Value, outbuf_arg: Value) Error!Value {
    _ = try castIO(rt, recv);
    const want: ?usize = if (len_arg.isNil())
        null
    else if (len_arg.isFixnum()) blk: {
        const n = len_arg.toInt();
        if (n < 0) return rt.raisef(rt.eArgumentError, "negative length {d} given", .{n});
        break :blk @intCast(n);
    } else return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(len_arg)});

    if (!outbuf_arg.isNil() and !outbuf_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(outbuf_arg)});
    }

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const out_h = if (!outbuf_arg.isNil()) scope.holdRef(outbuf_arg) else null;

    io_h.ptr().buf_flags &= ~(RIO.BUF_READ | RIO.BUF_WRITE);

    if (want == 0) {
        if (out_h) |oh| return try writeOutbuf(rt, oh, "");
        return rt.newStringIn("", .ascii_8bit);
    }

    // A plain allocation, not a Ruby object, so a collection during a park leaves it
    // exactly where it is — only the `*RIO` below has to be re-derived.
    var cap: usize = want orelse 4096;
    var buf = try rt.mem.alloc(u8, cap);
    defer rt.mem.free(buf);
    var len: usize = 0;
    var waited = false;
    while (true) {
        if (len == cap) {
            if (want != null) break;
            cap *= 2;
            buf = try rt.mem.realloc(buf, cap);
        }
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, if (waited) "stream closed in another thread" else "closed stream");
        if (!rio.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
        if (rio.hasPending()) {
            try flushPending(rt, io_h);
            continue;
        }

        if (popPushbackByte(rio)) |b| {
            buf[len] = b;
            len += 1;
            continue;
        }

        if (rio.regular) {
            const n = try readRegular(rt, io_h, buf[len..cap]);
            if (n == 0) break;
            len += n;
            continue;
        }
        if (isIndirect(rt, rio.fd)) {
            waited = true;
            const n = (try readFdBlocking(rt, io_h, buf[len..cap])) orelse continue;
            if (n == 0) break;
            len += n;
            continue;
        }

        switch (readOnceErrno(rio.fd, buf[len..cap])) {
            .ok => |n| {
                if (n == 0) break; // EOF
                len += n;
            },
            .again => {
                try rt.checkThreadInterrupt(true);
                waited = true;
                try parkIo(rt, rio, .read, "IO read failed");
                try rt.checkInterruptsBlocking();
            },
            .intr => {
                try rt.checkInterruptsBlocking();
                continue;
            },
            .err => |e| {
                if (popenResetIsEof(rio, e)) break;
                return errno.raise(rt, e, "read(2)", null);
            },
        }
    }
    if (want == null) {
        const decoded = try decodeIoString(rt, io_h.ptr(), buf[0..len]);
        if (out_h) |oh| {
            const dec_h = scope.holdRef(decoded);
            const dec_enc = dec_h.get().encodingIndex();
            const res = try writeOutbuf(rt, oh, dec_h.get().cast(RString).slice());
            res.setEncodingIndex(dec_enc);
            return res;
        }
        return decoded;
    }
    if (len == 0) {
        if (out_h) |oh| _ = try writeOutbuf(rt, oh, "");
        return Value.qnil;
    }
    if (out_h) |oh| return try writeOutbuf(rt, oh, buf[0..len]);
    return try rt.newStringIn(buf[0..len], .ascii_8bit);
}

pub fn builtinIoGets(rt: *Runtime, recv: Value, sep_val: Value, limit_val: Value) Error!Value {
    _ = try castIO(rt, recv);
    const has_sep = !sep_val.isNil();
    const paragraph = has_sep and sep_val.cast(RString).len == 0;
    const limit: ?usize = if (limit_val.isNil()) null else blk: {
        if (!limit_val.isFixnum()) {
            if (limit_val.isBignum()) {
                return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'long'");
            }
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(limit_val)});
        }
        const n_i = limit_val.toInt();
        if (n_i < 0) return rt.raisef(rt.eArgumentError, "negative length {d} given", .{n_i});
        break :blk @intCast(n_i);
    };

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const sep_h = scope.holdRef(sep_val);

    io_h.ptr().buf_flags &= ~RIO.BUF_WRITE;

    if (limit == 0) return try decodeIoString(rt, io_h.ptr(), "");

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(rt.mem);

    const ext_idx = io_h.ptr().ext_enc orelse encoding.REncoding.indexOf(rt.shared.default_external_encoding) orelse .ascii_8bit;
    const onig_enc = if (ext_idx == .utf_8) encoding.onig.encodingFor(.utf_8) else null;
    var char_pos: usize = 0;

    var fd_blocking = !io_h.ptr().regular and isIndirect(rt, io_h.ptr().fd);
    while (true) {
        if (limit) |lim| if (buf.items.len >= lim) {
            if (onig_enc == null or buf.items.len >= lim + 16) break;
            while (char_pos < buf.items.len) {
                switch (encoding.onig.preciseLen(onig_enc.?, buf.items[char_pos..])) {
                    .char => |w| char_pos += w,
                    .invalid => char_pos += 1,
                    .needmore => break,
                }
            }
            if (char_pos >= buf.items.len) break;
        };
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        if (!rio.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
        if (rio.hasPending()) {
            try flushPending(rt, io_h);
            continue;
        }

        var byte: [1]u8 = undefined;
        const got: ?usize = if (popPushbackByte(rio)) |b| blk: {
            byte[0] = b;
            break :blk 1;
        } else if (rio.regular) blk: {
            break :blk try readRegular(rt, io_h, &byte);
        } else if (fd_blocking) blk: {
            const r = try readFdBlocking(rt, io_h, &byte);
            if (r == null) fd_blocking = false;
            break :blk r;
        } else readOnceIo(rio, &byte) catch
            return errno.raise(rt, errno.last(), "read(2)", null);
        if (got) |n| {
            if (n == 0) break;
            if (paragraph and buf.items.len == 0 and byte[0] == '\n') continue;
            try buf.append(rt.mem, byte[0]);
            if (paragraph) {
                if (std.mem.endsWith(u8, buf.items, "\n\n")) {
                    while (try readOneByte(rt, io_h)) |extra| {
                        if (extra != '\n') {
                            try pushPushbackByte(rt, io_h, extra);
                            break;
                        }
                    }
                    break;
                }
            } else if (has_sep) {
                const s = sep_h.get().cast(RString).slice();
                if (buf.items.len >= s.len and std.mem.endsWith(u8, buf.items, s)) {
                    break;
                }
            }
        } else {
            try rt.checkThreadInterrupt(true);
            try parkIo(rt, io_h.ptr(), .read, "IO read failed");
            try rt.checkInterruptsBlocking();
            // Another thread may have run `nonblock=` while this one was parked.
            fd_blocking = !io_h.ptr().regular and isIndirect(rt, io_h.ptr().fd);
        }
    }
    if (buf.items.len == 0) return Value.qnil;
    io_h.ptr().buf_flags |= RIO.BUF_READ;
    io_h.ptr().lineno += 1;
    rt.scheduler.current.last_lineno = io_h.ptr().lineno;
    return try decodeIoString(rt, io_h.ptr(), buf.items);
}

pub fn raiseIoConstError(rt: *Runtime, name: []const u8, msg: []const u8) Error {
    const scope = rt.newScope();
    defer scope.release();
    const RClass = @import("class.zig").RClass;
    const name_id = try rt.intern(name);
    const cls = scope.holdRef(rt.cIO.cast(RClass).constGet(name_id) orelse rt.eIOError);
    const s = scope.holdRef(try rt.newString(msg));
    const new_id = try rt.intern("new");
    const exc = try rt.funcall(cls.get(), new_id, &.{s.get()});
    return rt.raiseException(exc);
}

pub fn writeOutbuf(rt: *Runtime, out_h: anytype, slice: []const u8) Error!Value {
    try RString.resize(rt, out_h.get(), slice.len);
    if (slice.len > 0) {
        @memcpy(out_h.get().cast(RString).mutablePtr()[0..slice.len], slice);
    }
    out_h.get().setCoderange(.unknown);
    return out_h.get();
}

pub fn builtinIoReadNonblock(rt: *Runtime, recv: Value, len_arg: Value, outbuf_arg: Value, exception_arg: Value, blocking_arg: Value, allow_pushback_arg: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!rio.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
    if (!len_arg.isFixnum()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(len_arg)});
    }
    const n_i = len_arg.toInt();
    if (n_i < 0) return rt.raisef(rt.eArgumentError, "negative length {d} given", .{n_i});
    const maxlen: usize = @intCast(n_i);
    const raise_exc = exception_arg.isTruthy();
    const blocking = blocking_arg.isTruthy();
    const allow_pushback = allow_pushback_arg.isTruthy();

    if (!outbuf_arg.isNil() and !outbuf_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(outbuf_arg)});
    }

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const out_h = if (!outbuf_arg.isNil()) scope.holdRef(outbuf_arg) else null;

    if (maxlen == 0) {
        if (out_h) |oh| {
            if (allow_pushback) return writeOutbuf(rt, oh, "");
            return oh.get();
        }
        return rt.newStringIn("", .ascii_8bit);
    }

    const buf = try rt.mem.alloc(u8, maxlen);
    defer rt.mem.free(buf);

    while (true) {
        const cur_io = io_h.ptr();
        if (cur_io.fd < 0) {
            if (out_h) |oh| try RString.setLen(rt, oh.get(), 0);
            return rt.raiseWith(rt.eIOError, "closed stream");
        }
        if (!cur_io.readable) {
            if (out_h) |oh| try RString.setLen(rt, oh.get(), 0);
            return rt.raiseWith(rt.eIOError, "not opened for reading");
        }
        if (cur_io.hasPending()) {
            try flushPending(rt, io_h);
            continue;
        }
        cur_io.buf_flags &= ~RIO.BUF_WRITE;
        if (!allow_pushback and (pushbackLen(cur_io) > 0 or (cur_io.buf_flags & RIO.BUF_READ) != 0)) {
            if (out_h) |oh| try RString.setLen(rt, oh.get(), 0);
            return rt.raiseWith(rt.eIOError, "sysread for buffered IO");
        }
        cur_io.buf_flags &= ~RIO.BUF_READ;
        if (pushbackLen(cur_io) > 0) {
            var pb_count: usize = 0;
            while (pb_count < maxlen) {
                const b = popPushbackByte(cur_io) orelse break;
                buf[pb_count] = b;
                pb_count += 1;
            }
            if (pb_count < maxlen) {
                if (cur_io.regular) {
                    pb_count += readRegular(rt, io_h, buf[pb_count..maxlen]) catch 0;
                } else if (!isBlockingFd(cur_io.fd)) {
                    const n = std.c.read(cur_io.fd, buf[pb_count..].ptr, maxlen - pb_count);
                    if (n > 0) pb_count += @intCast(n);
                }
            }
            const slice = buf[0..pb_count];
            if (out_h) |oh| return writeOutbuf(rt, oh, slice);
            return rt.newStringIn(slice, .ascii_8bit);
        }
        if (blocking and (cur_io.regular or isIndirect(rt, cur_io.fd))) {
            const got: usize = if (cur_io.regular)
                try readRegular(rt, io_h, buf)
            else
                (readFdBlocking(rt, io_h, buf) catch |err| {
                    if (out_h) |oh| try RString.setLen(rt, oh.get(), 0);
                    return err;
                }) orelse continue;
            if (got == 0) {
                if (out_h) |oh| try RString.setLen(rt, oh.get(), 0);
                if (!raise_exc) return Value.qnil;
                const RClass = @import("class.zig").RClass;
                const eof_id = try rt.intern("EOFError");
                const eof_cls = rt.cObject.cast(RClass).constGet(eof_id) orelse rt.eIOError;
                return rt.raiseWith(eof_cls, "end of file reached");
            }
            const slice = buf[0..got];
            if (out_h) |oh| return writeOutbuf(rt, oh, slice);
            return rt.newStringIn(slice, .ascii_8bit);
        }
        const n: isize = blk: {
            if (comptime builtin.os.tag == .linux) {
                if (!blocking and !cur_io.regular) {
                    const rn = std.c.recvfrom(cur_io.fd, buf.ptr, maxlen, std.c.MSG.DONTWAIT, null, null);
                    if (rn >= 0 or errno.last() != .NOTSOCK) break :blk rn;
                }
            }
            if (!blocking and !cur_io.regular) setNonblock(cur_io.fd) catch {};
            break :blk std.c.read(cur_io.fd, buf.ptr, maxlen);
        };
        if (n >= 0) {
            if (n == 0) {
                if (out_h) |oh| try RString.setLen(rt, oh.get(), 0);
                if (!raise_exc) return Value.qnil;
                const RClass = @import("class.zig").RClass;
                const eof_id = try rt.intern("EOFError");
                const eof_cls = rt.cObject.cast(RClass).constGet(eof_id) orelse rt.eIOError;
                return rt.raiseWith(eof_cls, "end of file reached");
            }
            const slice = buf[0..@intCast(n)];
            if (out_h) |oh| return writeOutbuf(rt, oh, slice);
            return rt.newStringIn(slice, .ascii_8bit);
        }
        const e = errno.last();
        switch (e) {
            .AGAIN => {
                if (blocking) {
                    try rt.checkThreadInterrupt(true);
                    parkIo(rt, cur_io, .read, "IO read failed") catch |err| {
                        if (out_h) |oh| try RString.setLen(rt, oh.get(), 0);
                        return err;
                    };
                    try rt.checkInterruptsBlocking();
                } else {
                    if (out_h) |oh| try RString.setLen(rt, oh.get(), 0);
                    if (!raise_exc) return rt.id2sym(try rt.intern("wait_readable"));
                    return raiseIoConstError(rt, "EAGAINWaitReadable", "read would block");
                }
            },
            .INTR => try rt.checkInterruptsBlocking(),
            else => {
                if (out_h) |oh| try RString.setLen(rt, oh.get(), 0);
                if (popenResetIsEof(cur_io, e)) {
                    if (!raise_exc) return Value.qnil;
                    const RClass = @import("class.zig").RClass;
                    const eof_id = try rt.intern("EOFError");
                    const eof_cls = rt.cObject.cast(RClass).constGet(eof_id) orelse rt.eIOError;
                    return rt.raiseWith(eof_cls, "end of file reached");
                }
                return errno.raise(rt, e, "read(2)", null);
            },
        }
    }
}

pub fn builtinIoWriteNonblock(rt: *Runtime, recv: Value, str: Value, exception_arg: Value, blocking_arg: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!rio.writable) return rt.raiseWith(rt.eIOError, "not opened for writing");
    if (!str.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(str)});
    }
    const raise_exc = exception_arg.isTruthy();
    const blocking = blocking_arg.isTruthy();

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    var str_h = scope.hold(RString, str);

    const rio0 = io_h.ptr();
    rio0.buf_flags &= ~RIO.BUF_READ;
    if ((rio0.buf_flags & RIO.BUF_WRITE) != 0) {
        rio0.buf_flags &= ~RIO.BUF_WRITE;
        if (blocking) {
            try rt.warn(null, null, "syswrite for buffered IO");
        }
    }
    if (!blocking) try flushPending(rt, io_h);
    const rio1 = io_h.ptr();
    if (!rio1.binmode and (rio1.ecflags & (transcode.CRLF_NEWLINE_DECORATOR | transcode.CR_NEWLINE_DECORATOR)) != 0) {
        const raw = str_h.ptr().slice();
        if (std.mem.indexOfScalar(u8, raw, '\n') != null) {
            if ((rio1.ecflags & transcode.CRLF_NEWLINE_DECORATOR) != 0) {
                var nl_count: usize = 0;
                for (raw) |c| {
                    if (c == '\n') nl_count += 1;
                }
                const buf = try rt.mem.alloc(u8, raw.len + nl_count);
                defer rt.mem.free(buf);
                var j: usize = 0;
                for (raw) |c| {
                    if (c == '\n') {
                        buf[j] = '\r';
                        buf[j + 1] = '\n';
                        j += 2;
                    } else {
                        buf[j] = c;
                        j += 1;
                    }
                }
                str_h.set(try rt.newStringIn(buf, .ascii_8bit));
            } else {
                const buf = try rt.mem.dupe(u8, raw);
                defer rt.mem.free(buf);
                for (buf) |*c| {
                    if (c.* == '\n') c.* = '\r';
                }
                str_h.set(try rt.newStringIn(buf, .ascii_8bit));
            }
        }
    }

    while (true) {
        const cur_io = io_h.ptr();
        if (cur_io.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        if (!cur_io.writable) return rt.raiseWith(rt.eIOError, "not opened for writing");
        const bytes = str_h.ptr().slice();
        if (blocking and (cur_io.regular or isIndirect(rt, cur_io.fd))) {
            const wrote = if (!cur_io.regular)
                (try writeFdBlocking(rt, io_h, bytes)) orelse continue
            else
                try writeRegular(rt, io_h, bytes);
            return Value.fromInt(@intCast(wrote));
        }
        const n: isize = blk: {
            if (comptime builtin.os.tag == .linux) {
                if (!blocking and !cur_io.regular) {
                    const wn = std.c.sendto(cur_io.fd, bytes.ptr, bytes.len, std.c.MSG.DONTWAIT, null, 0);
                    if (wn >= 0 or errno.last() != .NOTSOCK) break :blk wn;
                }
            }
            if (!blocking and !cur_io.regular) setNonblock(cur_io.fd) catch {};
            break :blk std.c.write(cur_io.fd, bytes.ptr, bytes.len);
        };
        if (n >= 0) {
            return Value.fromInt(@intCast(n));
        }
        const e = errno.last();
        switch (e) {
            .AGAIN => {
                if (blocking) {
                    try rt.checkThreadInterrupt(true);
                    try parkIo(rt, cur_io, .write, "IO write failed");
                    try rt.checkInterruptsBlocking();
                } else {
                    if (!raise_exc) return rt.id2sym(try rt.intern("wait_writable"));
                    return raiseIoConstError(rt, "EAGAINWaitWritable", "write would block");
                }
            },
            .INTR => try rt.checkInterruptsBlocking(),
            else => return errno.raise(rt, e, "write(2)", null),
        }
    }
}

pub fn builtinIoPread(rt: *Runtime, recv: Value, len_arg: Value, offset_arg: Value, outbuf_arg: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!rio.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
    if (!len_arg.isFixnum()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(len_arg)});
    }
    const len_i = len_arg.toInt();
    if (len_i < 0) return rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)");
    if (!offset_arg.isFixnum()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(offset_arg)});
    }
    const offset = offset_arg.toInt();
    if (offset < 0) return errno.raise(rt, .INVAL, "pread", null);

    if (!outbuf_arg.isNil() and !outbuf_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(outbuf_arg)});
    }

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const out_h = if (!outbuf_arg.isNil()) scope.holdRef(outbuf_arg) else null;

    const maxlen: usize = @intCast(len_i);
    if (maxlen == 0) {
        if (out_h) |oh| return oh.get();
        return rt.newStringIn("", .ascii_8bit);
    }

    const buf = try rt.mem.alloc(u8, maxlen);
    defer rt.mem.free(buf);
    const got = try scheduledTransput(rt, io_h.get(), buf, offset, false) orelse
        try preadBlocking(rt, io_h.ptr().fd, buf, offset);
    if (got == 0) {
        const RClass = @import("class.zig").RClass;
        const id_eof = try rt.intern("EOFError");
        const eof_cls = rt.cObject.cast(RClass).constGet(id_eof) orelse rt.eIOError;
        return rt.raiseWith(eof_cls, "end of file reached");
    }
    const slice = buf[0..got];
    if (out_h) |oh| return writeOutbuf(rt, oh, slice);
    return rt.newStringIn(slice, .ascii_8bit);
}

pub fn builtinIoPwrite(rt: *Runtime, recv: Value, str_arg: Value, offset_arg: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!rio.writable) return rt.raiseWith(rt.eIOError, "not opened for writing");
    if (!str_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(str_arg)});
    }
    if (!offset_arg.isFixnum()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(offset_arg)});
    }
    const offset = offset_arg.toInt();
    if (offset < 0) return errno.raise(rt, .INVAL, "pwrite", null);

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const str_h = scope.hold(RString, str_arg);
    if (rt.scheduler.current.fiber_scheduled) {
        const staged = try rt.mem.dupe(u8, str_h.ptr().slice());
        defer rt.mem.free(staged);
        if (try scheduledTransput(rt, io_h.get(), staged, offset, true)) |n| return Value.fromInt(@intCast(n));
    }
    const wrote = try pwriteBlocking(rt, io_h.ptr().fd, str_h.ptr().slice(), offset);
    return Value.fromInt(@intCast(wrote));
}

fn parseFloatTimeoutNs(rt: *Runtime, f: f64, allow_inf: bool) Error!?u64 {
    if (std.math.isNan(f)) return rt.raiseWith(rt.eRangeError, "NaN out of Time range");
    if (f < 0) return rt.raiseWith(rt.eArgumentError, "time interval must not be negative");
    if (std.math.isInf(f)) {
        if (allow_inf) return null;
        return rt.raiseWith(rt.eRangeError, "Inf out of Time range");
    }
    const max_sec: f64 = @floatFromInt(std.math.maxInt(i64));
    if (f >= max_sec) return rt.raiseWith(rt.eRangeError, "out of Time range");
    const ns_f = f * @as(f64, @floatFromInt(std.time.ns_per_s));
    const max_u64_f: f64 = @floatFromInt(std.math.maxInt(u64));
    if (ns_f >= max_u64_f) return std.math.maxInt(u64);
    return @intFromFloat(ns_f);
}

fn parseTimeoutNs(rt: *Runtime, timeout: Value, allow_inf: bool) Error!?u64 {
    if (timeout.isNil()) return null;
    if (timeout.isFixnum()) {
        const n = timeout.toInt();
        if (n < 0) return rt.raiseWith(rt.eArgumentError, "time interval must not be negative");
        return @as(u64, @intCast(n)) *| std.time.ns_per_s;
    }
    if (timeout.isBignum()) {
        const big = timeout.cast(RBignum);
        const ds = big.digits();
        if (ds.len == 1 and ds[0] <= @as(u64, std.math.maxInt(i64))) {
            if (big.isNegative()) return rt.raiseWith(rt.eArgumentError, "time interval must not be negative");
            return ds[0] *| std.time.ns_per_s;
        }
        if (big.isNegative() and ds.len == 1 and ds[0] == (@as(u64, 1) << 63)) {
            return rt.raiseWith(rt.eArgumentError, "time interval must not be negative");
        }
        return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'long'");
    }
    if (timeout.isFloat()) {
        return parseFloatTimeoutNs(rt, timeout.floatValue(), allow_inf);
    }
    if (timeout.isHeapObject() and rt.realClassOf(timeout) == rt.cRational) {
        const fv = try rt.callRuby(timeout, "to_f", &.{});
        if (fv.isFloat()) return parseFloatTimeoutNs(rt, fv.floatValue(), false);
    }
    return rt.raisef(rt.eTypeError, "can't convert {s} into time interval", .{rt.nameOfClassOf(timeout)});
}

pub fn builtinIoSetTimeout(rt: *Runtime, recv: Value, duration: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const recv_h = scope.holdRef(recv);
    const dur_h = scope.holdRef(duration);
    const ns = try parseTimeoutNs(rt, dur_h.get(), false);
    (try castIO(rt, recv_h.get())).timeout_ns = ns;
    return dur_h.get();
}

/// Parks until `rio.fd` is ready for `wants`, raising `IO::TimeoutError` past the IO's timeout.
pub fn parkIo(rt: *Runtime, rio: *const RIO, wants: Wants, comptime fail_msg: []const u8) Error!void {
    return parkWithTimeout(rt, rio, wants, fail_msg, "Blocking operation timed out!");
}

/// `parkIo` with the timeout message socket calls use.
pub fn parkSocket(rt: *Runtime, rio: *const RIO, wants: Wants, comptime fail_msg: []const u8) Error!void {
    return parkWithTimeout(rt, rio, wants, fail_msg, switch (wants) {
        .read => "Timed out waiting for IO to become readable!",
        .write => "Timed out waiting for IO to become writable!",
    });
}

/// Whether the current fiber leaves waiting to a fiber scheduler.
fn isScheduled(rt: *Runtime) Error!bool {
    if (!rt.scheduler.current.fiber_scheduled) return false;
    return !(try rt.callRuby(rt.cFiber, "current_scheduler", &.{})).isNil();
}

/// One read or write by the fiber scheduler's own hook. Null when there is no hook for it,
/// and otherwise the number of bytes, which is 0 at the end of the file.
fn scheduledTransput(rt: *Runtime, io_arg: Value, bytes: []u8, from: ?i64, write: bool) Error!?usize {
    if (!try isScheduled(rt)) return null;
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, io_arg);
    const from_v = if (from) |n| Value.fromInt(n) else Value.qnil;
    const string = scope.holdRef(if (write) try rt.newStringIn(bytes, .ascii_8bit) else Value.qnil);
    while (true) {
        // Reading a line takes one byte at a time. Those behind it wait in `pushback`.
        const ahead = !write and from == null and bytes.len == 1 and !io_h.ptr().regular;
        const want = if (ahead) 8192 else bytes.len;
        const result = if (write)
            try rt.callRuby(io_h.get(), "__scheduled_write", &.{ string.get(), from_v })
        else
            try rt.callRuby(io_h.get(), "__scheduled_read", &.{ Value.fromInt(@intCast(want)), from_v });
        if (result.isNil()) return null;
        if (result.isString()) {
            const got = result.cast(RString).slice();
            const n = @min(got.len, bytes.len);
            @memcpy(bytes[0..n], got[0..n]);
            if (got.len > n) {
                // Copied first, since making the String can move the one these are in.
                const behind = try rt.mem.dupe(u8, got[n..]);
                defer rt.mem.free(behind);
                std.mem.reverse(u8, behind);
                const rest = try rt.newStringIn(behind, .ascii_8bit);
                rt.heap.writeRef(io_h.get(), &io_h.ptr().pushback, rest);
            }
            return n;
        }
        const n = result.toInt();
        if (n >= 0) return @min(@as(usize, @intCast(n)), bytes.len);
        const e: std.c.E = @fromBackingInt(@intCast(-n));
        switch (e) {
            .INTR => {},
            .AGAIN => try parkIo(rt, io_h.ptr(), if (write) .write else .read, "IO wait failed"),
            else => return errno.raise(rt, e, null, null),
        }
        try rt.checkInterruptsBlocking();
        if (io_h.ptr().fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    }
}

/// Whether a read or write goes through `readFdBlocking` or `writeFdBlocking`.
fn isIndirect(rt: *Runtime, fd: i32) bool {
    return rt.scheduler.current.fiber_scheduled or isBlockingFd(fd);
}

fn parkWithTimeout(rt: *Runtime, rio: *const RIO, wants: Wants, comptime fail_msg: []const u8, timeout_msg: []const u8) Error!void {
    if (rt.scheduler.current.fiber_scheduled) {
        const scope = rt.newScope();
        defer scope.release();
        const io_h = scope.hold(RIO, Value.fromHeapPtr(@constCast(rio)));
        if (try isScheduled(rt)) {
            const events: i64 = if (wants == .read) 1 else 4;
            const timeout = try rt.callRuby(io_h.get(), "timeout", &.{});
            const ready = try rt.callRuby(io_h.get(), "__scheduled_wait", &.{ Value.fromInt(events), timeout });
            if (ready == Value.qfalse) return raiseIoConstError(rt, "TimeoutError", switch (wants) {
                .read => "Timed out waiting for IO to become readable!",
                .write => "Timed out waiting for IO to become writable!",
            });
            // No event came, so what couldn't be done still can't be.
            if (ready.isNil() or ready == Value.fromInt(0)) return errno.raise(rt, .AGAIN, null, null);
            return;
        }
        return parkNative(rt, io_h.ptr(), wants, fail_msg, timeout_msg);
    }
    return parkNative(rt, rio, wants, fail_msg, timeout_msg);
}

fn parkNative(rt: *Runtime, rio: *const RIO, wants: Wants, comptime fail_msg: []const u8, timeout_msg: []const u8) Error!void {
    if (rio.timeout_ns) |ns| {
        if (ns == 0) return raiseIoConstError(rt, "TimeoutError", timeout_msg);
    }
    const deadline: ?u64 = if (rio.timeout_ns) |ns| Scheduler.monotonicNs() +| ns else null;
    const ready = rt.scheduler.parkOnFdTimeout(rio.fd, wants, rio.fifo, deadline) catch
        return rt.raiseWith(rt.eIOError, fail_msg);
    if (!ready) return raiseIoConstError(rt, "TimeoutError", timeout_msg);
}

/// When a blocking fd has `IO#timeout` set, wait for readiness before dispatching
/// to the worker pool so the timeout is still enforced.
pub fn waitBeforeBlocking(rt: *Runtime, rio: *const RIO, wants: Wants, comptime fail_msg: []const u8, comptime socket: bool) Error!void {
    const ns = rio.timeout_ns orelse blk: {
        if (!rt.scheduler.current.fiber_scheduled) return;
        break :blk std.math.maxInt(u64);
    };
    var pfd = [_]std.posix.pollfd{.{
        .fd = rio.fd,
        .events = if (wants == .read) std.posix.POLL.IN else std.posix.POLL.OUT,
        .revents = 0,
    }};
    const ready_now = std.posix.poll(&pfd, 0) catch 0;
    if (ready_now > 0) return;
    if (ns == 0) {
        return raiseIoConstError(rt, "TimeoutError", if (socket) switch (wants) {
            .read => "Timed out waiting for IO to become readable!",
            .write => "Timed out waiting for IO to become writable!",
        } else "Blocking operation timed out!");
    }
    try rt.checkThreadInterrupt(true);
    if (socket) {
        try parkSocket(rt, rio, wants, fail_msg);
    } else {
        try parkIo(rt, rio, wants, fail_msg);
    }
    try rt.checkInterruptsBlocking();
}

pub fn builtinIoWait(rt: *Runtime, recv: Value, wants_write: Value, timeout_val: Value) Error!Value {
    _ = try castIO(rt, recv);
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const wants: Wants = if (wants_write.isTruthy()) .write else .read;
    const timeout_ns = try parseTimeoutNs(rt, timeout_val, false);
    const deadline: ?u64 = if (timeout_ns) |ns| Scheduler.monotonicNs() +| ns else null;

    const rio = io_h.ptr();
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    // Buffered input is ready now. True, not the IO, so `IO#wait` can tell.
    if (wants == .read and pushbackLen(rio) > 0) return Value.qtrue;

    if (timeout_ns == 0) {
        var pfd = [_]std.posix.pollfd{.{
            .fd = rio.fd,
            .events = if (wants == .read) std.posix.POLL.IN else std.posix.POLL.OUT,
            .revents = 0,
        }};
        const n = std.posix.poll(&pfd, 0) catch return rt.raiseWith(rt.eIOError, "poll failed");
        return if (n > 0) io_h.get() else Value.qnil;
    }

    try rt.checkThreadInterrupt(true);
    const ready = rt.scheduler.parkOnFdTimeout(rio.fd, wants, rio.fifo, deadline) catch
        return rt.raiseWith(rt.eIOError, "IO wait failed");
    try rt.checkInterruptsBlocking();
    return if (ready) io_h.get() else Value.qnil;
}

const ResolvedIoList = struct {
    orig: @import("handle.zig").Local(RArray),
    ios: @import("handle.zig").Local(RArray),
};

fn resolveIoList(rt: *Runtime, arg: Value, scope: anytype) Error!?ResolvedIoList {
    if (arg.isNil()) return null;
    if (!arg.isArray()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Array", .{rt.nameOfClassOf(arg)});
    }
    const ary_h = scope.hold(RArray, arg);
    const len = ary_h.ptr().slice().len;

    // Fast path: all elements are already IO objects (no `to_io` calls needed).
    var all_io = true;
    for (ary_h.ptr().slice()) |elem| {
        if (!elem.isIO()) {
            all_io = false;
            break;
        }
    }
    if (all_io) return .{ .orig = ary_h, .ios = ary_h };

    const out_h = scope.hold(RArray, try rt.newArray(len));
    const try_convert_id = try rt.intern("try_convert");
    for (0..len) |i| {
        const elem = ary_h.ptr().slice()[i];
        const io_v = if (elem.isIO()) elem else blk: {
            const each = rt.newScope();
            defer each.release();
            const elem_h = each.holdRef(elem);
            const res = try rt.funcall(rt.cIO, try_convert_id, &.{elem_h.get()});
            if (res.isNil()) {
                return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into IO", .{rt.nameOfClassOf(elem_h.get())});
            }
            break :blk res;
        };
        out_h.ptr().pushPresized(rt.heap, io_v);
    }
    return .{ .orig = ary_h, .ios = out_h };
}

fn addSelectPollFd(pfds: []std.posix.pollfd, count: *usize, fd: i32, events: i16) usize {
    for (pfds[0..count.*], 0..) |*p, idx| {
        if (p.fd == fd) {
            p.events |= events;
            return idx;
        }
    }
    const idx = count.*;
    pfds[idx] = .{ .fd = fd, .events = events, .revents = 0 };
    count.* = idx + 1;
    return idx;
}

fn readReady(io: Value, pfd: std.posix.pollfd, r_mask: i16) bool {
    return pfd.revents & r_mask != 0 or pushbackLen(io.cast(RIO)) > 0;
}

pub fn builtinIoSelect(rt: *Runtime, reads_arg: Value, writes_arg: Value, excepts_arg: Value, timeout_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const reads_h = scope.holdRef(reads_arg);
    const writes_h = scope.holdRef(writes_arg);
    const excepts_h = scope.holdRef(excepts_arg);

    const timeout_ns = try parseTimeoutNs(rt, timeout_val, true);
    const deadline: ?u64 = if (timeout_ns) |ns| Scheduler.monotonicNs() +| ns else null;

    const reads_l = try resolveIoList(rt, reads_h.get(), scope);
    const writes_l = try resolveIoList(rt, writes_h.get(), scope);
    const excepts_l = try resolveIoList(rt, excepts_h.get(), scope);

    const r_len: usize = if (reads_l) |l| l.ios.ptr().slice().len else 0;
    const w_len: usize = if (writes_l) |l| l.ios.ptr().slice().len else 0;
    const e_len: usize = if (excepts_l) |l| l.ios.ptr().slice().len else 0;
    const total = r_len + w_len + e_len;

    if (total == 0) {
        if (timeout_ns == null or timeout_ns.? > 0) {
            try rt.checkThreadInterrupt(true);
            rt.scheduler.sleepUntil(deadline, false);
            try rt.checkInterruptsBlocking();
        }
        return Value.qnil;
    }

    const pfds = try rt.mem.alloc(std.posix.pollfd, total);
    defer rt.mem.free(pfds);
    const pfd_map = try rt.mem.alloc(usize, total);
    defer rt.mem.free(pfd_map);
    const watches = try rt.mem.alloc(Reactor.Watch, r_len + w_len);
    defer rt.mem.free(watches);

    while (true) {
        var pfd_count: usize = 0;
        var map_idx: usize = 0;
        var w_idx: usize = 0;
        // Buffered input is readable now, so select doesn't wait.
        var pending: usize = 0;
        if (reads_l) |rl| {
            for (rl.ios.ptr().slice()) |v| {
                const fd = v.cast(RIO).fd;
                if (fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
                if (pushbackLen(v.cast(RIO)) > 0) pending += 1;
                pfd_map[map_idx] = addSelectPollFd(pfds, &pfd_count, fd, std.posix.POLL.IN);
                watches[w_idx] = .{ .fd = fd, .wants = .read };
                map_idx += 1;
                w_idx += 1;
            }
        }
        if (writes_l) |wl| {
            for (wl.ios.ptr().slice()) |v| {
                const fd = v.cast(RIO).fd;
                if (fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
                pfd_map[map_idx] = addSelectPollFd(pfds, &pfd_count, fd, std.posix.POLL.OUT);
                watches[w_idx] = .{ .fd = fd, .wants = .write };
                map_idx += 1;
                w_idx += 1;
            }
        }
        if (excepts_l) |el| {
            for (el.ios.ptr().slice()) |v| {
                const fd = v.cast(RIO).fd;
                if (fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
                pfd_map[map_idx] = addSelectPollFd(pfds, &pfd_count, fd, std.posix.POLL.PRI);
                map_idx += 1;
            }
        }

        const ready_count = std.posix.poll(pfds[0..pfd_count], 0) catch return rt.raiseWith(rt.eIOError, "poll failed");
        if (ready_count > 0 or pending > 0) ready: {
            var r_ready: usize = 0;
            var w_ready: usize = 0;
            var e_ready: usize = 0;
            const r_mask = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR;
            const w_mask = std.posix.POLL.OUT | std.posix.POLL.ERR;
            if (reads_l) |rl| {
                for (rl.ios.ptr().slice(), 0..) |v, i| if (readReady(v, pfds[pfd_map[i]], r_mask)) {
                    r_ready += 1;
                };
            }
            for (pfd_map[r_len..][0..w_len]) |pi| if (pfds[pi].revents & w_mask != 0) {
                w_ready += 1;
            };
            for (pfd_map[r_len + w_len ..][0..e_len]) |*pi| {
                const p = &pfds[pi.*];
                if (p.revents & std.posix.POLL.PRI != 0) {
                    // On Darwin poll(2), POLLIN and POLLPRI share EVFILT_READ so normal readable
                    // pipe data sets POLLPRI; verify with select(2) exceptfds.
                    if (comptime builtin.os.tag.isDarwin()) {
                        if (p.fd >= 0 and p.fd < 1024) {
                            const FdSet = extern struct { bits: [32]u32 = @splat(0) };
                            const c_select = struct {
                                extern "c" fn select(nfds: c_int, r: ?*FdSet, w: ?*FdSet, e: ?*FdSet, tv: ?*std.c.timeval) c_int;
                            }.select;
                            var eset: FdSet = .{};
                            eset.bits[@intCast(@divTrunc(p.fd, 32))] |= @as(u32, 1) << @intCast(@mod(p.fd, 32));
                            var tv: std.c.timeval = .{ .sec = 0, .usec = 0 };
                            if (c_select(p.fd + 1, null, null, &eset, &tv) <= 0) {
                                p.revents &= ~@as(i16, std.posix.POLL.PRI);
                                continue;
                            }
                        }
                    }
                    e_ready += 1;
                }
            }

            // Only a spurious POLLPRI: keep waiting.
            if (r_ready + w_ready + e_ready == 0) break :ready;
            const r_out = scope.holdRef(try rt.newArray(r_ready));
            const w_out = scope.holdRef(try rt.newArray(w_ready));
            const e_out = scope.holdRef(try rt.newArray(e_ready));

            if (reads_l) |rl| {
                const ra = r_out.get().cast(RArray);
                const ios = rl.ios.ptr().slice();
                for (rl.orig.ptr().slice(), 0..) |v, i| {
                    if (readReady(ios[i], pfds[pfd_map[i]], r_mask)) ra.pushPresized(rt.heap, v);
                }
            }
            if (writes_l) |wl| {
                const wa = w_out.get().cast(RArray);
                for (wl.orig.ptr().slice(), 0..) |v, i| {
                    if (pfds[pfd_map[r_len + i]].revents & w_mask != 0) wa.pushPresized(rt.heap, v);
                }
            }
            if (excepts_l) |el| {
                const ea = e_out.get().cast(RArray);
                for (el.orig.ptr().slice(), 0..) |v, i| {
                    if (pfds[pfd_map[r_len + w_len + i]].revents & std.posix.POLL.PRI != 0) ea.pushPresized(rt.heap, v);
                }
            }
            const res = try rt.newArray(3);
            const ra = res.cast(RArray);
            ra.pushPresized(rt.heap, r_out.get());
            ra.pushPresized(rt.heap, w_out.get());
            ra.pushPresized(rt.heap, e_out.get());
            return res;
        }

        if (timeout_ns == 0) return Value.qnil;
        if (deadline) |d| {
            if (Scheduler.monotonicNs() >= d) return Value.qnil;
        }

        if (watches.len == 0) {
            try rt.checkThreadInterrupt(true);
            rt.scheduler.sleepUntil(deadline, false);
            try rt.checkInterruptsBlocking();
            return Value.qnil;
        }

        try rt.checkThreadInterrupt(true);
        const ok = rt.scheduler.parkOnMany(watches, deadline) catch
            return rt.raiseWith(rt.eIOError, "IO.select failed");
        try rt.checkInterruptsBlocking();
        if (!ok) return Value.qnil;
    }
}

pub fn builtinIoSetSync(rt: *Runtime, recv: Value, val: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (val.isTruthy()) {
        const io = try builtinIoFlush(rt, recv);
        io.cast(RIO).buf_flags &= ~RIO.EXPLICIT_NOSYNC;
    } else {
        rio.buf_flags |= RIO.EXPLICIT_NOSYNC;
    }
    return Value.fromBool(val.isTruthy());
}

pub fn builtinIoFlush(rt: *Runtime, recv: Value) Error!Value {
    const rio0 = try castIO(rt, recv);
    if (rio0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    rio0.buf_flags &= ~(RIO.BUF_READ | RIO.BUF_WRITE);

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    try flushPending(rt, io_h);
    return io_h.get();
}

/// Write out what `sync = false` held back. Waiting lets other threads write to the IO or
/// close it, so its buffer is looked up again every time.
fn flushPending(rt: *Runtime, io_h: anytype) Error!void {
    const me = rt.scheduler.current;
    while (true) {
        const b = io_h.ptr().wbuf orelse return;
        if (b.pending().len == 0) return;
        const writer = b.writer orelse break;
        // A trap handler interrupted this fiber's own write, which goes on after it.
        if (writer == me and b.writer_fiber == me.fiber) return;
        // Parking would stop the scheduler's other fibers too, and one may have to read this.
        if (try isScheduled(rt)) {
            io_h.ptr().flush_awaited = true;
            _ = try rt.callRuby(io_h.get(), "__scheduled_flush_wait", &.{});
            if (io_h.ptr().fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
            continue;
        }
        // Nothing this thread could wait for here: the fiber that writes is its own.
        if (writer == me) return;
        try rt.checkThreadInterrupt(true);
        rt.scheduler.parkOnKey(b.key, null);
        try rt.checkInterruptsBlocking();
    }
    const key = io_h.ptr().wbuf.?.key;
    const fiber = me.fiber;
    io_h.ptr().wbuf.?.writer = me;
    io_h.ptr().wbuf.?.writer_fiber = fiber;
    defer {
        if (io_h.ptr().wbuf) |b| if (b.writer == me and b.writer_fiber == fiber) {
            b.writer = null;
            b.writer_fiber = null;
        };
        _ = rt.scheduler.wakeKey(key, std.math.maxInt(usize));
        if (io_h.ptr().flush_awaited) wakeFlushWaiters(rt, io_h);
    }
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        const b = rio.wbuf orelse return;
        const bytes = b.pending();
        if (bytes.len == 0) return;
        if (isIndirect(rt, rio.fd)) {
            const n = (try writeFdBlocking(rt, io_h, bytes[0..@min(bytes.len, 65536)])) orelse continue;
            if (io_h.ptr().wbuf) |now| now.consume(n);
            continue;
        }
        switch (writeOnceErrno(rio.fd, bytes)) {
            .ok => |n| b.consume(n),
            .again => {
                try rt.checkThreadInterrupt(true);
                try parkIo(rt, rio, .write, "IO write failed");
                try rt.checkInterruptsBlocking();
            },
            .err => |e| return errno.raise(rt, e, null, null),
        }
    }
}

/// Makes the fibers in `__scheduled_flush_wait` runnable.
fn wakeFlushWaiters(rt: *Runtime, io_h: anytype) void {
    const scope = rt.newScope();
    defer scope.release();
    const errinfo = scope.holdRef(rt.ec().errinfo);
    io_h.ptr().flush_awaited = false;
    _ = rt.callRuby(io_h.get(), "__scheduled_flush_done", &.{}) catch {};
    rt.ec().errinfo = errinfo.get();
}

/// `Primitive.rb_builtin_io_flushing_p(io)`: whether a fiber or thread is writing out what
/// `sync = false` held back.
pub fn builtinIoFlushingP(rt: *Runtime, recv: Value) Error!Value {
    const b = (try castIO(rt, recv)).wbuf orelse return Value.qfalse;
    return Value.fromBool(b.writer != null);
}

/// `Primitive.rb_builtin_io_drop_flush(io)`: forgets what another fiber of this thread was
/// writing out when closing the IO interrupted it.
pub fn builtinIoDropFlush(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    const b = rio.wbuf orelse return Value.qnil;
    const me = rt.scheduler.current;
    if (b.writer == me and b.writer_fiber != me.fiber) {
        rio.wbuf = null;
        b.destroy();
    }
    return Value.qnil;
}

/// `Primitive.rb_builtin_io_close(io, closed)`: `closed` when a fiber scheduler has
/// already closed the descriptor.
pub fn primIoClose(rt: *Runtime, recv: Value, closed: Value) Error!Value {
    return closeIo(rt, recv, closed.isTruthy());
}

pub fn builtinIoClose(rt: *Runtime, recv: Value) Error!Value {
    return closeIo(rt, recv, false);
}

fn closeIo(rt: *Runtime, recv: Value, fd_closed: bool) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    _ = try castIO(rt, recv);
    var flush_err: ?Error = null;
    if (!fd_closed and io_h.ptr().fd >= 0) flushPending(rt, io_h) catch |err| {
        flush_err = err;
    };
    if (io_h.ptr().wbuf) |b| {
        io_h.ptr().wbuf = null;
        b.destroy();
    }
    io_h.ptr().buf_flags &= ~(RIO.BUF_READ | RIO.BUF_WRITE);
    const fd = io_h.ptr().fd;
    // Disarm and wake parked waiters before closing `fd` so backend deletes
    // (especially Linux epoll on dup'd fds) execute while `fd` is still open.
    if (fd >= 0) rt.scheduler.wakeFd(fd);
    if (io_h.ptr().autoclose and !fd_closed) {
        io_h.ptr().closeFd();
    } else {
        io_h.ptr().fd = -1;
    }
    if (flush_err) |err| return err;
    const pid = io_h.ptr().pid;
    if (pid <= 0) return Value.qnil;
    io_h.ptr().pid = -1;
    const status = try reapChild(rt, pid) orelse return Value.qnil;
    return tuple(rt, &.{ Value.fromInt(pid), Value.fromInt(status) });
}

/// Parks until `pid` exits, then reaps it. Null when `waitpid` fails.
fn reapChild(rt: *Runtime, pid: std.c.pid_t) Error!?c_int {
    var status: c_int = 0;
    while (true) {
        try rt.checkInterruptsBlocking();
        const probe = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (probe > 0) return status;
        if (probe < 0) {
            if (std.c.errno(probe) == .INTR) {
                try rt.checkInterruptsBlocking();
                continue;
            }
            return null;
        }
        if (rt.scheduler.parkOnExit(pid)) |_| {
            try rt.checkInterruptsBlocking();
            continue;
        } else |_| {}
        const res = try @import("thread.zig").RProcess.waitpidBlocking(rt, pid, 0);
        if (res.err == .SUCCESS and res.reaped >= 0) return res.status;
        return null;
    }
}

pub fn builtinIoCloseRead(rt: *Runtime, recv: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const rio = try castIO(rt, recv);
    if (rio.fd < 0 or rio.closed_read) return Value.qnil;
    if (!rio.duplex) {
        if (rio.writable) return rt.raiseWith(rt.eIOError, "closing non-duplex IO for reading");
        return builtinIoClose(rt, io_h.get());
    }
    if (rio.closed_write) return builtinIoClose(rt, io_h.get());
    io_h.ptr().closed_read = true;
    io_h.ptr().readable = false;
    io_h.ptr().pushback = Value.qnil;
    _ = std.c.shutdown(io_h.ptr().fd, std.c.SHUT.RD);
    return Value.qnil;
}

pub fn builtinIoCloseWrite(rt: *Runtime, recv: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const rio = try castIO(rt, recv);
    if (rio.fd < 0 or rio.closed_write) return Value.qnil;
    if (!rio.duplex) {
        if (rio.readable) return rt.raiseWith(rt.eIOError, "closing non-duplex IO for writing");
        return builtinIoClose(rt, io_h.get());
    }
    if (rio.closed_read) return builtinIoClose(rt, io_h.get());
    try flushPending(rt, io_h);
    if (io_h.ptr().fd < 0) return Value.qnil;
    io_h.ptr().closed_write = true;
    io_h.ptr().writable = false;
    _ = std.c.shutdown(io_h.ptr().fd, std.c.SHUT.WR);
    return Value.qnil;
}

pub fn builtinIoPid(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (rio.pid <= 0) return Value.qnil;
    return Value.fromInt(rio.pid);
}

pub fn builtinIoIsatty(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    return Value.fromBool(std.c.isatty(rio.fd) == 1);
}

pub fn builtinIoClosed(rt: *Runtime, recv: Value) Error!Value {
    return Value.fromBool((try castIO(rt, recv)).fd < 0);
}

pub fn builtinIoFileno(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    return Value.fromInt(rio.fd);
}

pub fn builtinIoLineno(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!rio.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
    return Value.fromInt(rio.lineno);
}

pub fn builtinIoSetLineno(rt: *Runtime, recv: Value, val: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!rio.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
    if (!val.isFixnum()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(val)});
    }
    const n = std.math.cast(c_int, val.toInt()) orelse
        return rt.raiseWith(rt.eRangeError, "integer too big to convert to 'int'");
    rio.lineno = n;
    return val;
}

/// The kernel's position in the open file, which dups of `fd` and other processes share.
/// A copy kept here would miss what they read and write.
fn filePosition(fd: i32) i64 {
    return std.c.lseek(fd, 0, std.c.SEEK.CUR);
}

pub fn builtinIoPos(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (rio.hasPending()) return builtinIoPos(rt, try builtinIoFlush(rt, recv));
    const pb: i64 = @intCast(pushbackLen(rio));
    const rc = std.c.lseek(rio.fd, 0, std.c.SEEK.CUR);
    if (rc < 0) return errno.raise(rt, std.c.errno(rc), "rb_io_tell", null);
    return Value.fromInt(rc - pb);
}

pub fn builtinIoRewind(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (rio.hasPending()) return builtinIoRewind(rt, try builtinIoFlush(rt, recv));
    rio.pushback = Value.qnil;
    rio.buf_flags &= ~(RIO.BUF_READ | RIO.BUF_WRITE);
    rio.lineno = 0;
    const rc = std.c.lseek(rio.fd, 0, std.c.SEEK.SET);
    if (rc < 0) return errno.raise(rt, std.c.errno(rc), "lseek", null);
    return Value.fromInt(0);
}

fn seekCommon(rt: *Runtime, recv: Value, amount_arg: Value, whence_arg: Value, is_sysseek: bool) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!is_sysseek and rio.hasPending()) {
        const scope = rt.newScope();
        defer scope.release();
        const amount_h = scope.holdRef(amount_arg);
        const whence_h = scope.holdRef(whence_arg);
        const io = try builtinIoFlush(rt, recv);
        return seekCommon(rt, io, amount_h.get(), whence_h.get(), is_sysseek);
    }
    rio.buf_flags &= ~RIO.BUF_WRITE;
    if (is_sysseek and (pushbackLen(rio) > 0 or (rio.buf_flags & RIO.BUF_READ) != 0)) {
        return rt.raiseWith(rt.eIOError, "sysseek for buffered IO");
    }
    if (!is_sysseek) rio.buf_flags &= ~RIO.BUF_READ;
    if (!amount_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(amount_arg)});
    const amount: i64 = amount_arg.toInt();

    const whence: c_int = if (whence_arg.isFixnum()) blk: {
        const w = whence_arg.toInt();
        if (w != std.c.SEEK.SET and w != std.c.SEEK.CUR and w != std.c.SEEK.END) {
            return errno.raise(rt, .INVAL, "lseek", null);
        }
        break :blk @intCast(w);
    } else if (whence_arg.isSymbol()) blk: {
        const name = rt.symName(whence_arg);
        if (std.mem.eql(u8, name, "SET")) break :blk std.c.SEEK.SET;
        if (std.mem.eql(u8, name, "CUR")) break :blk std.c.SEEK.CUR;
        if (std.mem.eql(u8, name, "END")) break :blk std.c.SEEK.END;
        return rt.raiseWith(rt.eArgumentError, "invalid whence");
    } else {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(whence_arg)});
    };

    if (!is_sysseek) rio.pushback = Value.qnil;
    const rc: i64 = std.c.lseek(rio.fd, amount, whence);
    if (rc < 0) return errno.raise(rt, std.c.errno(rc), "lseek", null);
    return Value.fromInt(if (is_sysseek) rc else 0);
}

pub fn builtinIoSeek(rt: *Runtime, recv: Value, amount_arg: Value, whence_arg: Value) Error!Value {
    return seekCommon(rt, recv, amount_arg, whence_arg, false);
}

pub fn builtinIoSysseek(rt: *Runtime, recv: Value, amount_arg: Value, whence_arg: Value) Error!Value {
    return seekCommon(rt, recv, amount_arg, whence_arg, true);
}

pub fn builtinIoCloseOnExecP(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const flags = std.c.fcntl(rio.fd, std.c.F.GETFD, @as(c_int, 0));
    if (flags < 0) return errno.raise(rt, std.c.errno(flags), "fcntl", null);
    return Value.fromBool((flags & std.c.FD_CLOEXEC) != 0);
}

pub fn builtinIoSetCloseOnExec(rt: *Runtime, recv: Value, val: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const flags = std.c.fcntl(rio.fd, std.c.F.GETFD, @as(c_int, 0));
    if (flags < 0) return errno.raise(rt, std.c.errno(flags), "fcntl", null);
    const cloexec: c_int = std.c.FD_CLOEXEC;
    const new_flags: c_int = if (val.isTruthy()) (flags | cloexec) else (flags & ~cloexec);
    if (new_flags != flags) {
        const rc = std.c.fcntl(rio.fd, std.c.F.SETFD, new_flags);
        if (rc < 0) return errno.raise(rt, std.c.errno(rc), "fcntl", null);
    }
    return val;
}

pub fn builtinIoAdvise(rt: *Runtime, recv: Value, advice_v: Value, offset_v: Value, len_v: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (comptime builtin.os.tag == .linux) {
        const LinuxAdvise = struct {
            extern "c" fn posix_fadvise(fd: c_int, offset: i64, len: i64, advice: c_int) c_int;
        };
        const sym_name = rt.symName(advice_v);
        const advice: c_int = if (std.mem.eql(u8, sym_name, "normal"))
            0
        else if (std.mem.eql(u8, sym_name, "random"))
            1
        else if (std.mem.eql(u8, sym_name, "sequential"))
            2
        else if (std.mem.eql(u8, sym_name, "willneed"))
            3
        else if (std.mem.eql(u8, sym_name, "dontneed"))
            4
        else if (std.mem.eql(u8, sym_name, "noreuse"))
            5
        else
            return Value.qnil;
        const rv = LinuxAdvise.posix_fadvise(rio.fd, offset_v.toInt(), len_v.toInt(), advice);
        if (rv != 0 and rv != @backingInt(std.posix.E.NOSYS)) {
            return errno.raise(rt, @fromBackingInt(@intCast(rv)), "posix_fadvise", null);
        }
    }
    return Value.qnil;
}

const IoctlCode = @FieldType(std.Io.Operation.DeviceIoControl, "code");

// Direct posix.system.ioctl rather than rt.io.operate: Threaded.deviceIoControl
// retries EINTR internally and would not yield to Blocking.interrupt's signal.
const IoctlJob = struct {
    job: Job = .{ .run = run },
    fd: i32,
    code: IoctlCode,
    arg: ?*anyopaque,
    rc: i32 = 0,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *IoctlJob = @fieldParentPtr("job", j);
        while (true) {
            const rc = std.posix.system.ioctl(self.fd, @bitCast(self.code), @intFromPtr(self.arg));
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    self.rc = if (@TypeOf(rc) == usize) @bitCast(@as(u32, @truncate(rc))) else rc;
                    self.err = .SUCCESS;
                    return;
                },
                .INTR => {
                    if (j.isInterrupted()) {
                        self.err = .INTR;
                        return;
                    }
                    continue;
                },
                else => |e| {
                    self.err = @fromBackingInt(@intCast(@backingInt(e)));
                    return;
                },
            }
        }
    }
};

pub fn builtinIoIoctl(rt: *Runtime, recv: Value, cmd_v: Value, arg_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const arg_h = scope.holdRef(arg_v);

    const rio0 = try castIO(rt, io_h.get());
    if (rio0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    var staged: ?[]u8 = null;
    defer if (staged) |s| rt.mem.free(s);
    const arg_ptr: ?*anyopaque = if (arg_h.get().isNil() or arg_h.get() == Value.qfalse)
        null
    else if (arg_h.get() == Value.qtrue)
        @ptrFromInt(1)
    else if (arg_h.get().isFixnum()) blk: {
        const n: usize = @bitCast(@as(isize, @intCast(arg_h.get().toInt())));
        break :blk if (n == 0) null else @ptrFromInt(n);
    } else if (arg_h.get().isString()) blk: {
        const rs = arg_h.get().cast(RString);
        if (rs.byteLen() == 0) {
            try RString.resize(rt, arg_h.get(), 256);
            @memset(arg_h.get().cast(RString).mutablePtr()[0..256], 0);
        }
        staged = try rt.mem.dupe(u8, arg_h.get().cast(RString).slice());
        break :blk staged.?.ptr;
    } else {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(arg_h.get())});
    };

    const code: IoctlCode = @truncate(@as(u64, @bitCast(cmd_v.toInt())));
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        var job: IoctlJob = .{ .fd = rio.fd, .code = code, .arg = arg_ptr };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err == .INTR) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        if (staged) |s| {
            const cur_len = arg_h.get().cast(RString).byteLen();
            const n = @min(s.len, cur_len);
            if (n > 0) {
                try RString.resize(rt, arg_h.get(), cur_len);
                @memcpy(arg_h.get().cast(RString).mutablePtr()[0..n], s[0..n]);
            }
        }
        if (job.err != .SUCCESS) return errno.raise(rt, job.err, "ioctl", null);
        return Value.fromInt(job.rc);
    }
}

fn readOneByte(rt: *Runtime, io_h: anytype) Error!?u8 {
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        if (!rio.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
        if (rio.hasPending()) {
            try flushPending(rt, io_h);
            continue;
        }

        var byte: [1]u8 = undefined;
        const got: ?usize = if (popPushbackByte(rio)) |b| blk: {
            byte[0] = b;
            break :blk 1;
        } else if (rio.regular) blk: {
            break :blk try readRegular(rt, io_h, &byte);
        } else if (isIndirect(rt, rio.fd)) blk: {
            break :blk try readFdBlocking(rt, io_h, &byte);
        } else readOnceIo(rio, &byte) catch
            return errno.raise(rt, errno.last(), "read(2)", null);
        if (got) |n| {
            if (n == 0) return null;
            return byte[0];
        } else {
            try rt.checkThreadInterrupt(true);
            try parkIo(rt, io_h.ptr(), .read, "IO read failed");
            try rt.checkInterruptsBlocking();
        }
    }
}

pub fn builtinIoGetbyte(rt: *Runtime, recv: Value) Error!Value {
    _ = try castIO(rt, recv);
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const b = (try readOneByte(rt, io_h)) orelse return Value.qnil;
    return Value.fromInt(b);
}

pub fn builtinIoUngetbyte(rt: *Runtime, recv: Value, bytes_arg: Value) Error!Value {
    const rio0 = try castIO(rt, recv);
    if (rio0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!rio0.readable) return rt.raiseWith(rt.eIOError, "not opened for reading");
    if (bytes_arg.isNil()) return Value.qnil;

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const bytes_h = scope.holdRef(bytes_arg);

    const add_len = bytes_h.get().cast(RString).len;
    if (add_len == 0) return Value.qnil;

    const cur_len = pushbackLen(io_h.ptr());
    const new_s = try RString.initSizedBuffer(rt, cur_len + add_len, rt.cString);
    const new_rs = new_s.cast(RString);
    new_rs.len = cur_len + add_len;
    const dst: [*]u8 = @constCast(new_rs.slice().ptr);
    if (cur_len > 0) {
        @memcpy(dst[0..cur_len], io_h.ptr().pushback.cast(RString).slice());
    }
    const src_slice = bytes_h.get().cast(RString).slice();
    for (0..add_len) |i| {
        dst[cur_len + i] = src_slice[add_len - 1 - i];
    }
    io_h.ptr().pushback = new_s;
    return Value.qnil;
}

pub fn builtinIoGetc(rt: *Runtime, recv: Value) Error!Value {
    _ = try castIO(rt, recv);
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);

    const first = (try readOneByte(rt, io_h)) orelse return Value.qnil;
    var buf: [8]u8 = undefined;
    buf[0] = first;
    var len: usize = 1;

    const rio = io_h.ptr();
    const ext = rio.ext_enc orelse encoding.REncoding.indexOf(rt.shared.default_external_encoding) orelse .ascii_8bit;
    if (!rio.binmode and (rio.ecflags & transcode.NEWLINE_DECORATOR_MASK) != 0 and first == '\r') {
        if (rio.regular) {
            var next_b: [1]u8 = undefined;
            const got = try preadBlocking(rt, rio.fd, &next_b, filePosition(rio.fd));
            if (got == 1 and next_b[0] == '\n') {
                _ = std.c.lseek(io_h.ptr().fd, 1, std.c.SEEK.CUR);
                buf[1] = '\n';
                len = 2;
            }
        }
    } else if (ext == .utf_8 and first >= 0xC0) {
        const expected: usize = if (first < 0xE0) 2 else if (first < 0xF0) 3 else if (first < 0xF8) 4 else 1;
        while (len < expected) {
            const b = (try readOneByte(rt, io_h)) orelse break;
            buf[len] = b;
            len += 1;
        }
    } else if (encoding.Enc.of(ext) == null and (first >= 0x80 or !encoding.get(ext).asciiCompatible())) {
        // The transcoder is what knows where a character in `ext` ends.
        while (len < buf.len) {
            if (try transcode.allocateConvertedString(rt.mem, &rt.shared.transcoders, encoding.name(ext), "UTF-8", buf[0..len])) |one| {
                rt.mem.free(one);
                break;
            }
            buf[len] = (try readOneByte(rt, io_h)) orelse break;
            len += 1;
        }
    }
    return try decodeIoString(rt, io_h.ptr(), buf[0..len]);
}

fn copyIoState(dst: *RIO, src: *const RIO) void {
    dst.fifo = src.fifo;
    dst.regular = src.regular;
    dst.append = src.append;
    dst.readable = src.readable;
    dst.writable = src.writable;
    dst.duplex = src.duplex;
    dst.binmode = src.binmode;
    dst.textmode = src.textmode;
    dst.ext_enc = src.ext_enc;
    dst.int_enc = src.int_enc;
    dst.ecflags = src.ecflags;
    dst.ecopts = src.ecopts;
}

pub fn builtinIoDup(rt: *Runtime, recv: Value) Error!Value {
    const io = try builtinIoFlush(rt, recv);
    const rio = try castIO(rt, io);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const new_fd = std.c.fcntl(rio.fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
    if (new_fd < 0) return errno.raise(rt, std.c.errno(new_fd), "fcntl", null);
    const scope = rt.newScope();
    defer scope.release();
    const orig_h = scope.hold(RIO, io);
    const dup_v = try RIO.init(rt, rt.classOf(io), new_fd, true);
    copyIoState(dup_v.cast(RIO), orig_h.ptr());
    dup_v.cast(RIO).timeout_ns = orig_h.ptr().timeout_ns;
    return dup_v;
}

const FsyncJob = struct {
    job: Job = .{ .run = run },
    fd: i32,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *FsyncJob = @fieldParentPtr("job", j);
        while (true) {
            const rc = std.c.fsync(self.fd);
            if (rc == 0) {
                self.err = .SUCCESS;
                return;
            }
            const e = std.c.errno(rc);
            if (e != .INTR or j.isInterrupted()) {
                self.err = e;
                return;
            }
        }
    }
};

pub fn builtinIoFsync(rt: *Runtime, recv: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    _ = try castIO(rt, recv);
    try flushPending(rt, io_h);
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        var job: FsyncJob = .{ .fd = rio.fd };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err == .INTR) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        if (job.err != .SUCCESS and job.err != .INVAL and job.err != .ROFS and job.err != .OPNOTSUPP) {
            return errno.raise(rt, job.err, "fsync", null);
        }
        return Value.fromInt(0);
    }
}

pub fn builtinIoStdioName(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (stdioName(rio)) |name| return try rt.newString(name);
    return Value.qnil;
}

const Access = struct {
    read: bool,
    write: bool,

    fn of(rio: *const RIO) Access {
        // The standard streams keep their nominal direction: a terminal's fd is O_RDWR.
        if (!rio.autoclose and rio.fd <= 2) return .{ .read = rio.fd == 0, .write = rio.fd != 0 };
        const flags = std.c.fcntl(rio.fd, std.c.F.GETFL, @as(c_int, 0));
        if (flags < 0) return .{ .read = false, .write = false };
        const o: std.c.O = @bitCast(@as(u32, @intCast(flags)));
        return .{ .read = o.ACCMODE != .WRONLY, .write = o.ACCMODE != .RDONLY };
    }

    fn modeString(self: Access) []const u8 {
        if (self.read and self.write) return "r+";
        return if (self.write) "w" else "r";
    }
};

fn stdioName(rio: *const RIO) ?[]const u8 {
    if (rio.autoclose) return null;
    return switch (rio.fd) {
        0 => "<STDIN>",
        1 => "<STDOUT>",
        2 => "<STDERR>",
        else => null,
    };
}

/// Points `recv`'s fd at `other`'s open file. `adopt_class` is the `reopen(io)` form,
/// which also takes `other`'s class; the path form opens `other` itself and keeps it.
pub fn builtinIoReopen(rt: *Runtime, recv: Value, other: Value, adopt_class: Value) Error!Value {
    const rio = try castIO(rt, recv);
    const orig = try castIO(rt, other);
    if (rio == orig) return recv;
    if (rio.hasPending() or orig.hasPending()) {
        const scope = rt.newScope();
        defer scope.release();
        const io_h = scope.hold(RIO, recv);
        const orig_h = scope.hold(RIO, other);
        const adopt_h = scope.holdRef(adopt_class);
        try flushPending(rt, orig_h);
        try flushPending(rt, io_h);
        return builtinIoReopen(rt, io_h.get(), orig_h.get(), adopt_h.get());
    }
    if (orig.fd < 0 or (rio.fd < 0 and adopt_class.isTruthy())) return rt.raiseWith(rt.eIOError, "closed stream");
    if (rio.fd < 0) {
        rio.fd = std.c.fcntl(orig.fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "dup failed");
        copyIoState(rio, orig);
        return recv;
    }
    if (stdioName(rio)) |name| {
        const want = Access.of(rio);
        const have = Access.of(orig);
        if ((want.read and !have.read) or (want.write and !have.write))
            return rt.raisef(rt.eArgumentError, "{s} can't change access mode from \"{s}\" to \"{s}\"", .{ name, want.modeString(), have.modeString() });
    }
    if (rio.fd != orig.fd) {
        rt.scheduler.wakeFd(rio.fd);
        if (std.c.dup2(orig.fd, rio.fd) < 0) return rt.raiseWith(rt.eIOError, "dup2 failed");
    }
    // The next write finds out whether the new file is a terminal.
    if (rio.wbuf) |b| {
        rio.wbuf = null;
        b.destroy();
    }
    if (rio.fd > 2) _ = std.c.fcntl(rio.fd, std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC));
    copyIoState(rio, orig);
    if (adopt_class.isTruthy()) rio.header.class = rt.realClassOf(other);
    return recv;
}

/// The mode `reopen(path)` opens with when it isn't given one.
pub fn builtinIoAccessMode(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.append) {
        return try rt.newString(if (rio.readable) "a+" else "a");
    }
    return try rt.newString(Access.of(rio).modeString());
}

/// `mode` is a String like "r+" or an Integer of `File::Constants` flags, and the
/// Integer `flags` are ORed in; `perm` is the Integer mode a created file gets.
pub fn builtinFileOpen(rt: *Runtime, path_arg: Value, mode_arg: Value, flags_arg: Value, perm_arg: Value, raw_fd_arg: Value) Error!Value {
    if (!flags_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(flags_arg)});
    const extra: std.c.O = @bitCast(std.math.cast(u32, flags_arg.toInt()) orelse return rt.raiseWith(rt.eArgumentError, "invalid access mode"));
    const oflag: std.c.O = @bitCast(@as(u32, @bitCast(try parseModeVal(rt, mode_arg))) | @as(u32, @bitCast(extra)));
    if (!perm_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(perm_arg)});
    const perm: std.c.mode_t = @intCast(perm_arg.toInt() & 0o7777);
    const raw_fd = !raw_fd_arg.isIO() and raw_fd_arg.isTruthy();
    const scope = rt.newScope();
    defer scope.release();
    const target = scope.holdRef(raw_fd_arg);

    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try cPath(rt, path_arg, &pathbuf);

    var attempt: u8 = 0;
    while (true) {
        // A FIFO with no writer, or a slow filesystem, can block `open`.
        var job: OpenJob = .{ .path = @ptrCast(&pathbuf), .oflag = oflag, .perm = perm };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.fd >= 0) {
            if (raw_fd) return Value.fromInt(job.fd);
            const kind = setNonblockUnlessRegular(job.fd);
            const file = if (target.get().isIO()) blk: {
                errdefer _ = std.c.close(job.fd);
                if (target.get().cast(RIO).fd >= 0 and target.get().cast(RIO).hasPending()) {
                    const io_h = scope.hold(RIO, target.get());
                    try flushPending(rt, io_h);
                }
                const r = target.get().cast(RIO);
                if (r.fd >= 0) {
                    rt.scheduler.wakeFd(r.fd);
                    r.closeFd();
                }
                r.fd = job.fd;
                r.autoclose = true;
                r.ensureFinalizer(rt, target.get());
                break :blk target.get();
            } else try RIO.init(rt, rt.cFile, job.fd, true);
            const r = file.cast(RIO);
            r.fifo = kind == .fifo;
            r.regular = kind == .regular;
            r.append = oflag.APPEND;
            r.readable = oflag.ACCMODE != .WRONLY;
            r.writable = oflag.ACCMODE != .RDONLY;
            return file;
        }

        const e = job.err;
        if (e == .INTR) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        if ((e == .MFILE or e == .NFILE) and attempt < 3) {
            attempt += 1;
            rt.gcForFd();
            continue;
        }
        return errno.raise(rt, e, "rb_sysopen", path);
    }
}

const OpenJob = struct {
    job: Job = .{ .run = run },
    path: [*:0]const u8,
    oflag: std.c.O,
    perm: std.c.mode_t,
    fd: i32 = -1,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *OpenJob = @fieldParentPtr("job", j);
        while (true) {
            if (j.isInterrupted()) {
                self.err = .INTR;
                return;
            }
            self.fd = open(self.path, self.oflag, self.perm);
            if (self.fd >= 0) return;
            self.err = std.c.errno(self.fd);
            if (self.err != .INTR) return;
        }
    }
};

/// A FIFO, device, or socket opened by path reads and writes through the same chokepoints
/// as a pipe, so it has to park on `EAGAIN` rather than block the OS thread. The open
/// file description is fresh, so the flag reaches nobody else.
fn setNonblockUnlessRegular(fd: i32) enum { regular, fifo, other } {
    var st: Stat = undefined;
    if (statOf(.{ .fd = fd }, &st) != .SUCCESS) return .other;
    if (st.mode & std.c.S.IFMT == std.c.S.IFREG) return .regular;
    setNonblock(fd) catch {};
    return if (st.mode & std.c.S.IFMT == std.c.S.IFIFO) .fifo else .other;
}

/// A path argument copied into `buf` with the NUL a syscall needs. Answers the slice
/// for the message an error carries; the syscall takes `@ptrCast(buf)`.
pub fn tryCPath(rt: *Runtime, v: Value, buf: *[std.fs.max_path_bytes]u8) Error!?[]const u8 {
    if (!v.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(v)});
    const path = v.cast(RString).slice();
    if (std.mem.indexOfScalar(u8, path, 0) != null) return rt.raiseWith(rt.eArgumentError, "path name contains null byte");
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len];
}

pub fn cPath(rt: *Runtime, v: Value, buf: *[std.fs.max_path_bytes]u8) Error![]const u8 {
    return (try tryCPath(rt, v, buf)) orelse
        errno.raise(rt, .NAMETOOLONG, null, v.cast(RString).slice());
}

/// One `struct stat` field; `ino` and `dev` can need a Bignum.
fn statNum(rt: *Runtime, v: anytype) Error!Value {
    return @import("bignum.zig").RBignum.fromI128(rt, v);
}

const Timespec = struct { sec: i64, nsec: i64 };

/// The `struct stat` fields `File::Stat` reads, filled from whichever call the
/// platform has.
pub const Stat = struct {
    dev: u64,
    ino: u64,
    mode: u32,
    nlink: u64,
    uid: u32,
    gid: u32,
    rdev: u64,
    size: i64,
    blksize: i64,
    blocks: i64,
    atime: Timespec,
    mtime: Timespec,
    ctime: Timespec,
    birthtime: ?Timespec,
};

/// `lpath` doesn't follow a final symlink.
const StatTarget = union(enum) { path: [*:0]const u8, lpath: [*:0]const u8, fd: c_int };

/// `std.c.stat`/`fstat` are `void` on Linux (glibc inlines them over `__xstat`), so
/// Linux goes through the `statx` syscall, which also answers `birthtime`.
pub fn statOf(target: StatTarget, st: *Stat) std.c.E {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var stx: linux.Statx = undefined;
            const mask: linux.STATX = mask: {
                var m = linux.STATX.BASIC_STATS;
                m.BTIME = true;
                break :mask m;
            };
            const rc = switch (target) {
                .path => |p| linux.statx(linux.AT.FDCWD, p, 0, mask, &stx),
                .lpath => |p| linux.statx(linux.AT.FDCWD, p, linux.AT.SYMLINK_NOFOLLOW, mask, &stx),
                .fd => |fd| linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &stx),
            };
            const e = linux.errno(rc);
            if (e != .SUCCESS) return e;
            st.* = .{
                .dev = makedev(stx.dev_major, stx.dev_minor),
                .ino = stx.ino,
                .mode = stx.mode,
                .nlink = stx.nlink,
                .uid = stx.uid,
                .gid = stx.gid,
                .rdev = makedev(stx.rdev_major, stx.rdev_minor),
                .size = @bitCast(stx.size),
                .blksize = stx.blksize,
                .blocks = @bitCast(stx.blocks),
                .atime = .{ .sec = stx.atime.sec, .nsec = stx.atime.nsec },
                .mtime = .{ .sec = stx.mtime.sec, .nsec = stx.mtime.nsec },
                .ctime = .{ .sec = stx.ctime.sec, .nsec = stx.ctime.nsec },
                // Not every filesystem records a birth time; the mask says whether this one did.
                .birthtime = if (stx.mask.BTIME) .{ .sec = stx.btime.sec, .nsec = stx.btime.nsec } else null,
            };
            return .SUCCESS;
        },
        else => {
            var cst: std.c.Stat = undefined;
            const rc = switch (target) {
                .path => |p| std.c.stat(p, &cst),
                .lpath => |p| std.c.fstatat(std.c.AT.FDCWD, p, &cst, std.c.AT.SYMLINK_NOFOLLOW),
                .fd => |fd| std.c.fstat(fd, &cst),
            };
            if (rc != 0) return std.c.errno(rc);
            const birth: ?std.c.timespec = if (@hasDecl(std.c.Stat, "birthtime")) cst.birthtime() else null;
            st.* = .{
                .dev = @as(u32, @bitCast(cst.dev)),
                .ino = cst.ino,
                .mode = cst.mode,
                .nlink = cst.nlink,
                .uid = cst.uid,
                .gid = cst.gid,
                .rdev = @as(u32, @bitCast(cst.rdev)),
                .size = cst.size,
                .blksize = cst.blksize,
                .blocks = cst.blocks,
                .atime = .{ .sec = cst.atime().sec, .nsec = cst.atime().nsec },
                .mtime = .{ .sec = cst.mtime().sec, .nsec = cst.mtime().nsec },
                .ctime = .{ .sec = cst.ctime().sec, .nsec = cst.ctime().nsec },
                .birthtime = if (birth) |b| .{ .sec = b.sec, .nsec = b.nsec } else null,
            };
            return .SUCCESS;
        },
    }
}

/// glibc's `makedev`, which is how `stat` packs the major/minor pair `statx` splits.
fn makedev(major: u32, minor: u32) u64 {
    const ma: u64 = major;
    const mi: u64 = minor;
    return ((ma & 0xfffff000) << 32) | ((ma & 0xfff) << 8) | ((mi & 0xffffff00) << 12) | (mi & 0xff);
}

const StatJob = struct {
    job: Job = .{ .run = run },
    target: StatTarget,
    st: *Stat,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *StatJob = @fieldParentPtr("job", j);
        while (true) {
            self.err = statOf(self.target, self.st);
            if (self.err != .INTR or j.isInterrupted()) return;
        }
    }
};

pub fn statBlocking(rt: *Runtime, target: StatTarget, st: *Stat) Error!std.c.E {
    while (true) {
        var job: StatJob = .{ .target = target, .st = st };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err == .INTR) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        return job.err;
    }
}

/// A libc call that returns -1 and sets errno on failure, run on a worker by
/// `syscallBlocking`. errno is per OS thread, so the worker reads it.
fn SyscallJob(comptime f: anytype) type {
    return struct {
        job: Job = .{ .run = run },
        args: std.meta.ArgsTuple(@TypeOf(f)),
        rc: isize = -1,
        err: std.c.E = .INTR,

        fn run(j: *Job) void {
            const self: *@This() = @fieldParentPtr("job", j);
            while (true) {
                const rc = @call(.auto, f, self.args);
                self.err = std.c.errno(rc);
                if (self.err == .SUCCESS) {
                    self.rc = rc;
                    return;
                }
                if (self.err != .INTR or j.isInterrupted()) return;
            }
        }
    };
}

pub const SyscallResult = struct { rc: isize, err: std.c.E };

/// Runs `f(args...)` through the scheduler, so a file system call that blocks (a slow
/// or network mount, `flock` on a held lock) parks only the calling thread. Pointers
/// in `args` must stay put until it returns: point them at the caller's stack.
pub fn syscallBlocking(rt: *Runtime, comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) Error!SyscallResult {
    while (true) {
        var job: SyscallJob(f) = .{ .args = args };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err == .INTR) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        return .{ .rc = job.rc, .err = job.err };
    }
}

/// One `read` or `write` for `IO::Buffer`, at the position `at` unless it's null. Returns
/// the number of bytes, or the errno as a negative number. `bytes` must stay put.
pub fn transputOnce(rt: *Runtime, io_arg: Value, bytes: []u8, at: ?i64, write: bool) Error!i64 {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, io_arg);
    const rio = io_h.ptr();
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    // A regular file's position is one that this process keeps track of.
    const tracked = at == null and rio.regular and !(write and rio.append);
    const from = if (tracked) (try builtinIoPos(rt, io_arg)).toInt() + @as(i64, @intCast(pushbackLen(rio))) else at;
    const fd = io_h.ptr().fd;

    const result: SyscallResult = if (from) |offset|
        if (write)
            try syscallBlocking(rt, std.c.pwrite, .{ fd, bytes.ptr, bytes.len, offset })
        else
            try syscallBlocking(rt, std.c.pread, .{ fd, bytes.ptr, bytes.len, offset })
    else if (rio.regular or isBlockingFd(fd))
        if (write)
            try syscallBlocking(rt, std.c.write, .{ fd, bytes.ptr, bytes.len })
        else
            try syscallBlocking(rt, std.c.read, .{ fd, bytes.ptr, bytes.len })
    else while (true) {
        const rc = if (write) std.c.write(fd, bytes.ptr, bytes.len) else std.c.read(fd, bytes.ptr, bytes.len);
        const err = std.c.errno(rc);
        if (err != .INTR) break .{ .rc = rc, .err = err };
        try rt.checkInterruptsBlocking();
    };
    if (result.err != .SUCCESS) return -@as(i64, @backingInt(result.err));
    if (tracked) {
        // Input that was read ahead stays where it is.
        const pushback = scope.holdRef(io_h.ptr().pushback);
        const flags = io_h.ptr().buf_flags;
        _ = try seekCommon(rt, io_h.get(), Value.fromInt(from.? + result.rc), Value.fromInt(std.c.SEEK.SET), false);
        rt.heap.writeRef(io_h.get(), &io_h.ptr().pushback, pushback.get());
        io_h.ptr().buf_flags = flags;
    }
    return result.rc;
}

const PreadJob = struct {
    job: Job = .{ .run = run },
    fd: i32,
    buf: []u8,
    /// Null reads from the file's position and moves it.
    offset: ?i64,
    n: usize = 0,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *PreadJob = @fieldParentPtr("job", j);
        while (true) {
            const rc = if (self.offset) |off|
                std.c.pread(self.fd, self.buf.ptr, self.buf.len, off)
            else
                std.c.read(self.fd, self.buf.ptr, self.buf.len);
            if (rc >= 0) {
                self.n = @intCast(rc);
                self.err = .SUCCESS;
                return;
            }
            const e = std.c.errno(rc);
            if (e != .INTR or j.isInterrupted()) {
                self.err = e;
                return;
            }
        }
    }
};

fn readBlocking(rt: *Runtime, fd: i32, buf: []u8) Error!usize {
    return preadBlocking(rt, fd, buf, null);
}

/// Reads a regular file at its position.
fn readRegular(rt: *Runtime, io_h: anytype, buf: []u8) Error!usize {
    if (rt.scheduler.current.fiber_scheduled) {
        if (try scheduledTransput(rt, io_h.get(), buf, null, false)) |n| return n;
    }
    return readBlocking(rt, io_h.ptr().fd, buf);
}

/// Writes to a regular file at its position, or at its end when it's opened for appending.
fn writeRegular(rt: *Runtime, io_h: anytype, buf: []const u8) Error!usize {
    if (rt.scheduler.current.fiber_scheduled) {
        const staged = try rt.mem.dupe(u8, buf);
        defer rt.mem.free(staged);
        if (try scheduledTransput(rt, io_h.get(), staged, null, true)) |n| return n;
        return writeBlocking(rt, io_h.ptr().fd, staged);
    }
    return writeBlocking(rt, io_h.ptr().fd, buf);
}

fn preadBlocking(rt: *Runtime, fd: i32, buf: []u8, offset: ?i64) Error!usize {
    while (true) {
        var job: PreadJob = .{ .fd = fd, .buf = buf, .offset = offset };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err == .INTR) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        if (job.err != .SUCCESS) return errno.raise(rt, job.err, null, null);
        return job.n;
    }
}

const PwriteJob = struct {
    job: Job = .{ .run = run },
    fd: i32,
    buf: []const u8,
    /// Null writes at the file's position and moves it.
    offset: ?i64,
    n: usize = 0,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *PwriteJob = @fieldParentPtr("job", j);
        while (true) {
            const rc = if (self.offset) |off|
                std.c.pwrite(self.fd, self.buf.ptr, self.buf.len, off)
            else
                std.c.write(self.fd, self.buf.ptr, self.buf.len);
            if (rc >= 0) {
                self.n = @intCast(rc);
                self.err = .SUCCESS;
                return;
            }
            const e = std.c.errno(rc);
            if (e != .INTR or j.isInterrupted()) {
                self.err = e;
                return;
            }
        }
    }
};

fn writeBlocking(rt: *Runtime, fd: i32, buf: []const u8) Error!usize {
    return pwriteBlocking(rt, fd, buf, null);
}

const ReadFdJob = struct {
    job: Job = .{ .run = run },
    fd: i32,
    buf: []u8,
    n: usize = 0,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *ReadFdJob = @fieldParentPtr("job", j);
        while (true) {
            const rc = std.c.read(self.fd, self.buf.ptr, self.buf.len);
            if (rc >= 0) {
                self.n = @intCast(rc);
                self.err = .SUCCESS;
                return;
            }
            const e = std.c.errno(rc);
            if (e != .INTR or j.isInterrupted()) {
                self.err = e;
                return;
            }
        }
    }
};

/// One read of a nonblocking descriptor for a fiber that has a scheduler. Null after a wait.
fn readOrPark(rt: *Runtime, io_h: anytype, buf: []u8) Error!?usize {
    switch (readOnceErrno(io_h.ptr().fd, buf)) {
        .ok => |n| return n,
        .again => {
            try rt.checkThreadInterrupt(true);
            try parkIo(rt, io_h.ptr(), .read, "IO read failed");
        },
        .intr => {},
        .err => |e| {
            if (popenResetIsEof(io_h.ptr(), e)) return 0;
            return errno.raise(rt, e, "read(2)", null);
        },
    }
    try rt.checkInterruptsBlocking();
    return null;
}

fn readFdBlocking(rt: *Runtime, io_h: anytype, buf: []u8) Error!?usize {
    if (rt.scheduler.current.fiber_scheduled) {
        if (try scheduledTransput(rt, io_h.get(), buf, null, false)) |n| return n;
        if (io_h.ptr().fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        if (!isBlockingFd(io_h.ptr().fd)) return readOrPark(rt, io_h, buf);
    }
    try waitBeforeBlocking(rt, io_h.ptr(), .read, "IO read failed", false);
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        var job: ReadFdJob = .{ .fd = rio.fd, .buf = buf };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err == .INTR) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        if (job.err == .AGAIN) return null;
        if (popenResetIsEof(rio, job.err)) return 0;
        if (job.err != .SUCCESS) return errno.raise(rt, job.err, "read(2)", null);
        return job.n;
    }
}

fn writeFdBlocking(rt: *Runtime, io_h: anytype, buf: []const u8) Error!?usize {
    const staged = try rt.mem.dupe(u8, buf);
    defer rt.mem.free(staged);
    if (rt.scheduler.current.fiber_scheduled) {
        if (try scheduledTransput(rt, io_h.get(), staged, null, true)) |n| return n;
        if (io_h.ptr().fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        if (!isBlockingFd(io_h.ptr().fd)) switch (writeOnceErrno(io_h.ptr().fd, staged)) {
            .ok => |n| return n,
            .again => {
                try rt.checkThreadInterrupt(true);
                try parkIo(rt, io_h.ptr(), .write, "IO write failed");
                try rt.checkInterruptsBlocking();
                return null;
            },
            .err => |e| return errno.raise(rt, e, null, null),
        };
    }
    try waitBeforeBlocking(rt, io_h.ptr(), .write, "IO write failed", false);
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        var job: PwriteJob = .{ .fd = rio.fd, .buf = staged, .offset = null };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err == .INTR) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        if (job.err == .AGAIN) return null;
        if (job.err != .SUCCESS) {
            if (job.err == .PIPE and rio.fd == 1) {
                return rt.raiseException(try rt.callRuby(rt.eSignalException, "new", &.{Value.fromInt(@intCast(@backingInt(std.c.SIG.PIPE)))}));
            }
            return errno.raise(rt, job.err, "write(2)", null);
        }
        return job.n;
    }
}

fn pwriteBlocking(rt: *Runtime, fd: i32, buf: []const u8, offset: ?i64) Error!usize {
    const staged = try rt.mem.dupe(u8, buf);
    defer rt.mem.free(staged);
    while (true) {
        var job: PwriteJob = .{ .fd = fd, .buf = staged, .offset = offset };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err == .INTR) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        if (job.err != .SUCCESS) return rt.raiseWith(rt.eIOError, "IO write failed");
        return job.n;
    }
}

/// `Primitive.rb_file_size(file)`: flush pending writes on writable files, then
/// `fstat` the fd directly without building a `File::Stat`.
pub fn builtinFileSize(rt: *Runtime, recv: Value) Error!Value {
    const rio0 = try castIO(rt, recv);
    if (rio0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    if (io_h.ptr().writable) _ = try builtinIoFlush(rt, io_h.get());
    const fd = io_h.ptr().fd;
    if (fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    var st: Stat = undefined;
    const e = try statBlocking(rt, .{ .fd = fd }, &st);
    if (e != .SUCCESS) return errno.raise(rt, e, "rb_file_size", null);
    return statNum(rt, st.size);
}

/// `Primitive.rb_file_stat(path, follow, raise_on_err)`: the raw fields, of a symlink
/// itself when `follow` is false. When `raise_on_err` is false, stat errors and
/// overlong paths return `nil` without allocating an exception (closed IOs and invalid
/// paths still raise).
pub fn builtinFileStat(rt: *Runtime, path_arg: Value, follow: Value, raise_on_err: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const path_h = scope.holdRef(path_arg);

    var st: Stat = undefined;
    if (path_h.get().isIO()) {
        const rio = path_h.get().cast(RIO);
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        const e = try statBlocking(rt, .{ .fd = rio.fd }, &st);
        if (e != .SUCCESS) {
            if (!raise_on_err.isTruthy()) return Value.qnil;
            return errno.raise(rt, e, "rb_io_stat", null);
        }
    } else {
        const label = if (follow.isTruthy()) "rb_file_s_stat" else "rb_file_s_lstat";
        var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
        if ((try tryCPath(rt, path_h.get(), &pathbuf)) == null) {
            if (!raise_on_err.isTruthy()) return Value.qnil;
            return errno.raise(rt, .NAMETOOLONG, label, path_h.get().cast(RString).slice());
        }
        const e = if (follow.isTruthy())
            try statBlocking(rt, .{ .path = @ptrCast(&pathbuf) }, &st)
        else
            try statBlocking(rt, .{ .lpath = @ptrCast(&pathbuf) }, &st);
        if (e != .SUCCESS) {
            if (!raise_on_err.isTruthy()) return Value.qnil;
            return errno.raise(rt, e, label, path_h.get().cast(RString).slice());
        }
    }

    const fields = .{
        st.dev,       st.ino,        st.mode,      st.nlink,      st.uid,       st.gid,
        st.rdev,      st.size,       st.blksize,   st.blocks,     st.atime.sec, st.atime.nsec,
        st.mtime.sec, st.mtime.nsec, st.ctime.sec, st.ctime.nsec,
    };
    const arr = scope.holdRef(try RArray.init(rt, fields.len + 2, rt.cArray));
    inline for (fields) |f| {
        const v = try statNum(rt, f);
        arr.get().cast(RArray).pushPresized(rt.heap, v);
    }
    for ([_]?i64{ if (st.birthtime) |b| b.sec else null, if (st.birthtime) |b| b.nsec else null }) |b| {
        const v = if (b) |x| try statNum(rt, x) else Value.qnil;
        arr.get().cast(RArray).pushPresized(rt.heap, v);
    }
    return arr.get();
}

/// `Primitive.rb_file_stat_mode(file, follow)` -> the mode of `file` (of a symlink itself
/// when `follow` is false), or nil when the stat fails. CRuby's `File.directory?` and its
/// neighbors answer false for a path that is not there rather than raising, which is
/// `rb_stat` coming back negative; they never build a `File::Stat` either, so this hands
/// back the one field they read. `file` is a String path or an IO (`to_io`/`to_path`
/// coercion happens in Ruby).
pub fn builtinFileStatMode(rt: *Runtime, file: Value, follow: Value) Error!Value {
    var st: Stat = undefined;

    if (file.isIO()) {
        const rio = file.cast(RIO);
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        if (try statBlocking(rt, .{ .fd = rio.fd }, &st) != .SUCCESS) return Value.qnil;
        return statNum(rt, st.mode);
    }

    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    if ((try tryCPath(rt, file, &pathbuf)) == null) return Value.qnil;

    const z: [*:0]const u8 = @ptrCast(&pathbuf);
    const target: StatTarget = if (follow.isTruthy()) .{ .path = z } else .{ .lpath = z };
    if (try statBlocking(rt, target, &st) != .SUCCESS) return Value.qnil;
    return statNum(rt, st.mode);
}

/// `Primitive.rb_process_ids` -> `[uid, euid, gid, egid]`. The permission predicates
/// read it at the moment they answer, the way CRuby's `rb_stat_r` calls `geteuid()`,
/// rather than snapshotting it into the stat: a `setuid` between the two would change
/// the answer.
pub fn builtinProcessIds(rt: *Runtime) Error!Value {
    return tuple(rt, &.{
        try statNum(rt, std.c.getuid()),
        try statNum(rt, std.c.geteuid()),
        try statNum(rt, std.c.getgid()),
        try statNum(rt, std.c.getegid()),
    });
}

extern "c" fn getgroups(size: c_int, list: ?[*]std.c.gid_t) c_int;

/// `Primitive.rb_process_groups` -> the supplementary group ids, `Process.groups`.
pub fn builtinProcessGroups(rt: *Runtime) Error!Value {
    var list: [256]std.c.gid_t = undefined;
    const n = getgroups(list.len, &list);
    if (n < 0) return errno.raise(rt, std.c.errno(n), "getgroups", null);
    var vals: [256]Value = undefined;
    for (list[0..@intCast(n)], 0..) |g, i| vals[i] = try statNum(rt, g);
    return tuple(rt, vals[0..@intCast(n)]);
}

/// `Primitive.rb_group_member(gid)` -> whether the process belongs to `gid`, counting
/// the supplementary groups. CRuby's `rb_group_member`, which `File::Stat#grpowned?`
/// and the permission predicates go through. The syscall stays here so the Ruby side
/// does not have to carry a group list it would rebuild on every call.
pub fn builtinGroupMember(rt: *Runtime, gid_arg: Value) Error!Value {
    if (!gid_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(gid_arg)});
    const want = std.math.cast(std.c.gid_t, gid_arg.toInt()) orelse return Value.qfalse;
    if (std.c.getgid() == want or std.c.getegid() == want) return Value.qtrue;

    var list: [64]std.c.gid_t = undefined;
    const n = getgroups(list.len, &list);
    if (n < 0) return Value.qfalse;
    for (list[0..@intCast(n)]) |g| if (g == want) return Value.qtrue;
    return Value.qfalse;
}

/// `Primitive.rb_file_realpath(path, dir, strict)`. Not `strict` (`File.realdirpath`),
/// the last component need not exist.
pub fn builtinFileRealpath(rt: *Runtime, path_arg: Value, dir_arg: Value, strict: Value) Error!Value {
    if (!path_arg.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});

    // Both arguments are copied into the buffer before anything allocates, so the
    // result String cannot move what is still being read.
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_arg.cast(RString).slice();
    const base: ?[]const u8 = if (dir_arg.isString() and !std.fs.path.isAbsolute(path))
        dir_arg.cast(RString).slice()
    else
        null;

    var len: usize = 0;
    if (base) |dir| {
        if (dir.len + 1 + path.len >= pathbuf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
        @memcpy(pathbuf[0..dir.len], dir);
        pathbuf[dir.len] = '/';
        @memcpy(pathbuf[dir.len + 1 ..][0..path.len], path);
        len = dir.len + 1 + path.len;
    } else {
        if (path.len >= pathbuf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
        @memcpy(pathbuf[0..path.len], path);
        len = path.len;
    }
    pathbuf[len] = 0;

    var real: [std.fs.max_path_bytes]u8 = undefined;
    var job: RealpathJob = undefined;
    while (true) {
        job = .{ .path = pathbuf[0..len :0], .real = &real, .strict = strict.isTruthy() };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err != .INTR) break;
        try rt.checkInterruptsBlocking();
    }
    if (job.err != .SUCCESS) return switch (job.failed) {
        .path => errno.raise(rt, job.err, "rb_check_realpath_internal", pathbuf[0..len]),
        .getwd => errno.raise(rt, job.err, "rb_dir_getwd_ospath", null),
        .walk => errno.raise(rt, job.err, "rb_check_realpath_internal", real[0..job.len]),
    };
    return rt.newString(if (job.len == 0) "/" else real[0..job.len]);
}

/// Resolving touches the file system once per component, so it all happens on a worker.
const RealpathJob = struct {
    job: Job = .{ .run = run },
    path: [:0]const u8,
    real: *[std.fs.max_path_bytes]u8,
    strict: bool,
    len: usize = 0,
    err: std.c.E = .SUCCESS,
    failed: enum { path, getwd, walk } = .path,

    fn run(j: *Job) void {
        const self: *RealpathJob = @fieldParentPtr("job", j);
        if (self.strict) {
            if (std.c.realpath(self.path, self.real)) |resolved| {
                self.len = std.mem.len(resolved);
                return;
            }
            const err = errno.last();
            // glibc refuses `file/..` with ENOTDIR, and can say ENOENT for a path that exists
            // (`/dev/fd/5`), so those are walked one component at a time instead.
            var st: Stat = undefined;
            if (err != .NOTDIR and !(err == .NOENT and statOf(.{ .path = self.path }, &st) == .SUCCESS)) {
                self.err = err;
                return;
            }
        }
        if (self.path[0] != '/') {
            const dir = cwd(self.real) orelse {
                self.err = errno.last();
                self.failed = .getwd;
                return;
            };
            self.len = if (dir.len == 1) 0 else dir.len;
        }
        var links: u8 = 0;
        self.err = realpathWalk(self.real, &self.len, self.path, &links, self.strict, true);
        self.failed = .walk;
    }
};

/// Resolves `rest` onto `out[0..len.*]`, an absolute path without a trailing slash
/// (empty for the root). `..` drops the last component without checking that it is a
/// directory. Not `strict`, a missing component is allowed when nothing, not even a
/// slash, follows it in `rest` and `last` says `rest` was the final component of the
/// walk that reached it. Like CRuby, `last` looks only one level up. std has no
/// physical path walk, only the lexical `std.fs.path.resolve`.
fn realpathWalk(out: *[std.fs.max_path_bytes]u8, len: *usize, rest: []const u8, links: *u8, strict: bool, last: bool) std.c.E {
    var it = std.mem.tokenizeScalar(u8, rest, '/');
    while (it.next()) |name| {
        if (std.mem.eql(u8, name, ".")) continue;
        if (std.mem.eql(u8, name, "..")) {
            len.* = std.mem.lastIndexOfScalar(u8, out[0..len.*], '/') orelse 0;
            continue;
        }
        const parent = len.*;
        if (parent + 1 + name.len >= out.len) return .NAMETOOLONG;
        out[parent] = '/';
        @memcpy(out[parent + 1 ..][0..name.len], name);
        len.* = parent + 1 + name.len;
        out[len.*] = 0;

        var st: Stat = undefined;
        const e = statOf(.{ .lpath = @ptrCast(out) }, &st);
        const final = it.index >= rest.len;
        if (e == .NOENT and !strict and last and final) return .SUCCESS;
        if (e != .SUCCESS) return e;
        if (!std.posix.S.ISLNK(st.mode)) continue;

        links.* += 1;
        if (links.* > 40) return .LOOP;
        var target_buf: [std.fs.max_path_bytes]u8 = undefined;
        const target = readLink(@ptrCast(out), &target_buf) orelse return errno.last();
        len.* = if (target.len > 0 and target[0] == '/') 0 else parent;
        const sub = realpathWalk(out, len, target, links, strict, final);
        if (sub != .SUCCESS) return sub;
    }
    return .SUCCESS;
}

pub fn cwd(buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (std.c.getcwd(buf, buf.len) == null) return null;
    return std.mem.sliceTo(buf, 0);
}

pub fn builtinDirGetwd(rt: *Runtime) Error!Value {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = cwd(&buf) orelse return errno.raise(rt, errno.last(), "rb_dir_getwd_ospath", null);
    return rt.newString(dir);
}

/// `Primitive.rb_f_backquote(cmd)` -> `[stdout, pid, status]`, with `status` nil if the
/// reap failed.
///
/// FIXME: Always through `/bin/sh -c`
pub fn builtinBackquote(rt: *Runtime, cmd: Value) Error!Value {
    if (!cmd.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(cmd)});

    const scope = rt.newScope();
    defer scope.release();
    const cmd_h = scope.hold(RString, cmd);

    var attempt: u8 = 0;
    // `ENV`'s map is passed in, so it is locked across the spawn.
    var child = spawn: {
        rt.lockEnv();
        defer rt.unlockEnv();
        break :spawn while (true) {
            // Re-derived each pass: `gcForFd` below may move the String, as may waiting
            // for the lock. `spawn` itself copies argv out before it allocates anything.
            const argv = [_][]const u8{ "/bin/sh", "-c", cmd_h.ptr().slice() };
            break std.process.spawn(rt.io, .{
                .argv = &argv,
                .stdout = .pipe,
                // What `ENV` answers, rather than the environment Zig captured at startup.
                .environ_map = &rt.shared.environ_map,
            }) catch |err| switch (err) {
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => {
                    if (attempt < 3) {
                        attempt += 1;
                        rt.gcForFd();
                        continue;
                    }
                    return errno.raise(rt, if (err == error.ProcessFdQuotaExceeded) .MFILE else .NFILE, null, cmd_h.ptr().slice());
                },
                else => return rt.raisef(rt.eIOError, "cannot spawn {s} ({s})", .{ cmd_h.ptr().slice(), @errorName(err) }),
            };
        };
    };
    // Reaped by hand rather than with `child.wait`, which hides the raw status `$?` needs.
    const pid = child.id.?;
    var reaped = false;
    defer if (!reaped) {
        _ = reapChild(rt, pid) catch {};
    };

    const fd = child.stdout.?.handle;
    child.stdout = null;
    var wrapped = false;
    errdefer if (!wrapped) {
        _ = std.c.close(fd);
    };

    // Only our end goes non-blocking: the child's stdout is a separate file
    // description and stays the blocking one it expects.
    setNonblock(fd) catch return rt.raiseWith(rt.eIOError, "could not set O_NONBLOCK on pipe");

    const port = scope.hold(RIO, try RIO.init(rt, rt.cIO, fd, true));
    wrapped = true;
    defer port.ptr().closeFd();

    const out = scope.holdRef(try builtinIoRead(rt, port.get(), Value.qnil, Value.qnil));
    port.ptr().closeFd();
    reaped = true;
    const status = try reapChild(rt, pid);
    const arr = try RArray.init(rt, 3, rt.cArray);
    arr.cast(RArray).pushPresized(rt.heap, out.get());
    arr.cast(RArray).pushPresized(rt.heap, Value.fromInt(pid));
    arr.cast(RArray).pushPresized(rt.heap, if (status) |st| Value.fromInt(st) else Value.qnil);
    return arr;
}

fn tuple(rt: *Runtime, items: []const Value) Error!Value {
    const arr = try RArray.init(rt, items.len, rt.cArray);
    for (items) |v| arr.cast(RArray).pushPresized(rt.heap, v);
    return arr;
}

/// `Primitive.rb_builtin_io_pipe(duplex)`: two connected descriptors. The first one reads
/// what is written to the second, and with `duplex`, also the other way around.
pub fn builtinIoPipe(rt: *Runtime, duplex: Value) Error!Value {
    var fds: [2]i32 = undefined;
    var attempt: u8 = 0;
    while (true) {
        const rc = if (duplex.isTruthy())
            std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds)
        else
            std.c.pipe(&fds);
        if (rc == 0) break;

        const e = std.c.errno(rc);
        // A pipe needs two descriptors; like `File.open`, dead IOs may be holding the
        // ones we need, and only a collection runs their finalizers.
        if ((e == .MFILE or e == .NFILE) and attempt < 3) {
            attempt += 1;
            rt.gcForFd();
            continue;
        }
        return errno.raise(rt, e, null, null);
    }

    // Non-blocking from birth: this is the first IO in ZRuby that can actually park,
    // so both ends go through the reactor rather than stalling the whole process.
    setNonblock(fds[0]) catch {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
        return rt.raiseWith(rt.eIOError, "could not set O_NONBLOCK on pipe");
    };
    setNonblock(fds[1]) catch {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
        return rt.raiseWith(rt.eIOError, "could not set O_NONBLOCK on pipe");
    };
    // Like CRuby, children only get the ends they're explicitly handed.
    _ = std.c.fcntl(fds[0], std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC));
    _ = std.c.fcntl(fds[1], std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC));

    const ary = try rt.newArray(2);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, Value.fromInt(fds[0]));
    a.pushPresized(rt.heap, Value.fromInt(fds[1]));
    return ary;
}

pub fn builtinIoMarkPipe(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    rio.fifo = false;
    return recv;
}

fn parseModeVal(rt: *Runtime, mode_arg: Value) Error!std.c.O {
    if (mode_arg.isFixnum()) {
        return @bitCast(std.math.cast(u32, mode_arg.toInt()) orelse return rt.raiseWith(rt.eArgumentError, "invalid access mode"));
    }
    if (mode_arg.isString()) {
        return parseMode(mode_arg.cast(RString).slice()) orelse
            return rt.raisef(rt.eArgumentError, "invalid access mode {s}", .{mode_arg.cast(RString).slice()});
    }
    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(mode_arg)});
}

pub fn builtinIoForFd(rt: *Runtime, klass: Value, fd_or_io: Value, mode_arg: Value, autoclose_arg: Value, pid_arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const klass_h = scope.holdRef(klass);
    const fd_or_io_h = scope.holdRef(fd_or_io);
    const has_mode = !mode_arg.isNil();
    var oflag: std.c.O = if (has_mode) try parseModeVal(rt, mode_arg) else .{};
    const pid: std.c.pid_t = if (pid_arg.isFixnum()) @intCast(pid_arg.toInt()) else -1;
    const autoclose = autoclose_arg.isTruthy();

    var fd: i32 = -1;
    if (fd_or_io_h.get().isIO()) {
        const src_h = scope.hold(RIO, fd_or_io_h.get());
        if (src_h.ptr().fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        try flushPending(rt, src_h);
        const src = src_h.ptr();
        if (src.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        fd = src.fd;
        if (!has_mode) {
            const fl = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
            if (fl >= 0) oflag = @bitCast(@as(u32, @bitCast(fl)));
        }
        if (src.wbuf) |b| {
            src.wbuf = null;
            b.destroy();
        }
        src.fd = -1;
        src.autoclose = false;
    } else if (fd_or_io_h.get().isFixnum()) {
        fd = std.math.cast(i32, fd_or_io_h.get().toInt()) orelse return rt.raiseWith(rt.eArgumentError, "invalid file descriptor");
        if (fd < 0) return errno.raise(rt, .BADF, "rb_io_s_for_fd", null);
        const rc = std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0));
        if (rc < 0) return errno.raise(rt, std.c.errno(rc), "rb_io_s_for_fd", null);
        const fl = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        if (fl < 0) return errno.raise(rt, std.c.errno(fl), "rb_io_s_for_fd", null);
        const fd_o: std.c.O = @bitCast(@as(u32, @bitCast(fl)));
        if (!has_mode) {
            oflag = fd_o;
        } else if (fd_o.ACCMODE != .RDWR and fd_o.ACCMODE != oflag.ACCMODE) {
            return errno.raise(rt, .INVAL, "rb_io_s_for_fd", null);
        }
    } else {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(fd_or_io_h.get())});
    }

    const kind = setNonblockUnlessRegular(fd);
    const io_v = if (klass_h.get().isIO()) blk: {
        if (klass_h.get().cast(RIO).fd >= 0 and klass_h.get().cast(RIO).hasPending()) {
            const io_h = scope.hold(RIO, klass_h.get());
            try flushPending(rt, io_h);
        }
        const r = klass_h.get().cast(RIO);
        if (r.fd >= 0) {
            rt.scheduler.wakeFd(r.fd);
            r.closeFd();
        }
        r.fd = fd;
        r.autoclose = autoclose;
        if (autoclose) r.ensureFinalizer(rt, klass_h.get());
        break :blk klass_h.get();
    } else try RIO.init(rt, klass_h.get(), fd, autoclose);
    const rio = io_v.cast(RIO);
    rio.fifo = kind == .fifo;
    rio.regular = kind == .regular;
    rio.append = oflag.APPEND;
    rio.readable = oflag.ACCMODE != .WRONLY;
    rio.writable = oflag.ACCMODE != .RDONLY;
    rio.pid = pid;
    // Only `IO.popen` has a child here, and a socketpair to it if it's read-write.
    rio.duplex = pid > 0 and rio.readable and rio.writable;
    return io_v;
}

/// `Primitive.rb_builtin_io_popen(klass, path, argv, env, mode, options)`: run the program at
/// `path`, which is nil if there isn't one. `env` is a list of names and values to change.
/// With a mode this answers an IO of class `klass` connected to the child. With nil it answers
/// the child's pid, and with false it replaces this process (`Kernel#exec`).
///
/// If the program can't be started the answer is `[pid, errno, step]`, where `step` names what
/// failed and `pid` is that of the child that tried, or nil for `exec`. `IO.__exec_options`
/// makes `options`.
pub fn builtinIoPopen(rt: *Runtime, klass: Value, path_arg: Value, argv_arg: Value, env_arg: Value, mode_arg: Value, options_arg: Value) Error!Value {
    const is_exec = mode_arg == Value.qfalse;
    const piped = !mode_arg.isNil() and !is_exec;
    const oflag: std.c.O = if (piped) try parseModeVal(rt, mode_arg) else .{};
    const readable = piped and oflag.ACCMODE != .WRONLY;
    const writable = piped and oflag.ACCMODE != .RDONLY;

    const scope = rt.newScope();
    defer scope.release();
    const klass_h = scope.holdRef(klass);
    const env_h = scope.holdRef(env_arg);

    var arena_state = std.heap.ArenaAllocator.init(rt.mem);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Copied, so that nothing below minds if a collection moves the Strings.
    const args = argv_arg.cast(RArray).slice();
    const argv = try arena.allocSentinel(?[*:0]const u8, args.len + 1, null);
    argv[0] = null;
    for (args, argv[1..]) |arg, *slot| slot.* = try arena.dupeSentinel(u8, arg.cast(RString).slice(), 0);
    const path: ?[*:0]const u8 = if (path_arg.isNil()) null else try arena.dupeSentinel(u8, path_arg.cast(RString).slice(), 0);

    const chdir, const unsetenv, const close_others, const pgroup, const umask, const limits, const fds, const closes, const tty = options_arg.cast(RArray).slice()[0..9].*;
    var options: child_mod.Options = .{
        .chdir = if (chdir.isNil()) null else try arena.dupeSentinel(u8, chdir.cast(RString).slice(), 0),
        .pgroup = if (pgroup.isNil()) null else @intCast(pgroup.toInt()),
        .umask = if (umask.isNil()) null else @intCast(umask.toInt()),
        .limits = try @import("thread.zig").RProcess.childLimits(rt, arena, limits.cast(RArray).slice()),
        .tty = if (tty.isNil()) null else @intCast(tty.toInt()),
    };
    var redirects: std.ArrayList(child_mod.Redirect) = .empty;
    var pairs = std.mem.window(Value, fds.cast(RArray).slice(), 2, 2);
    while (pairs.next()) |pair| {
        if (pair.len == 2) try redirects.append(arena, .{ .to = @intCast(pair[0].toInt()), .from = @intCast(pair[1].toInt()) });
    }
    const to_close = try arena.alloc(std.c.fd_t, closes.cast(RArray).slice().len);
    for (closes.cast(RArray).slice(), to_close) |fd, *slot| slot.* = @intCast(fd.toInt());
    options.close = to_close;
    const wants_close_others = close_others.isTruthy();

    // Our pipes are nonblocking, which most children don't expect of their stdio. This is seen
    // through every copy of the descriptor, so like CRuby, leave the others as they are.
    for (redirects.items) |redirect| {
        if (redirect.to <= 2 and redirect.from > 2) clearNonblock(redirect.from);
    }
    if (options.tty) |fd| clearNonblock(fd);

    const env = env: {
        rt.lockEnv();
        defer rt.unlockEnv();
        const ours = &rt.shared.environ_map;
        if (!unsetenv.isTruthy() and env_h.get().isNil()) break :env try ours.createPosixBlock(arena, .{});
        var map = if (unsetenv.isTruthy()) std.process.Environ.Map.init(arena) else try ours.clone(arena);
        if (!env_h.get().isNil()) {
            var changes = std.mem.window(Value, env_h.get().cast(RArray).slice(), 2, 2);
            while (changes.next()) |change| {
                if (change.len < 2) break;
                const name = change[0].cast(RString).slice();
                if (change[1].isNil()) _ = map.swapRemove(name) else try map.put(name, change[1].cast(RString).slice());
            }
        }
        break :env try map.createPosixBlock(arena, .{});
    };

    var ends: [2]i32 = .{ -1, -1 };
    var attempt: u8 = 0;
    while (piped) {
        const rc = if (readable and writable)
            std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &ends)
        else
            std.c.pipe(&ends);
        if (rc == 0) break;
        const e = std.c.errno(rc);
        if ((e == .MFILE or e == .NFILE) and attempt < 3) {
            attempt += 1;
            rt.gcForFd();
            continue;
        }
        return errno.raise(rt, e, null, null);
    }
    const parent_fd = if (readable) ends[0] else ends[1];
    const child_fd = if (readable) ends[1] else ends[0];
    var child_closed = !piped;
    var parent_wrapped = !piped;
    defer {
        if (!child_closed) _ = std.c.close(child_fd);
        if (!parent_wrapped) _ = std.c.close(parent_fd);
    }
    if (piped) {
        for (ends) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC));
        // The child's end of the pipe is -1 in `fds`, which is made before the pipe is.
        for (redirects.items) |*redirect| {
            if (redirect.from < 0) redirect.from = child_fd;
        }
    }
    options.redirects = redirects.items;
    if (wants_close_others) options.close_others = child_mod.highestFd();

    const command: child_mod.Command = .{
        .path = path,
        .argv = argv,
        .env = env.slice.ptr,
        .options = options,
        .copies = try arena.alloc(std.c.fd_t, redirects.items.len),
    };
    if (is_exec) return startFailure(rt, .qnil, child_mod.replace(command));

    attempt = 0;
    const started = while (true) switch (child_mod.spawn(rt.io, command)) {
        .child => |started| break started,
        .err => |e| {
            if ((e == .MFILE or e == .NFILE) and attempt < 3) {
                attempt += 1;
                rt.gcForFd();
                continue;
            }
            return errno.raise(rt, e, null, "fork(2)");
        },
    };
    const pid = Value.fromInt(started.pid);
    if (started.failure) |failure| return startFailure(rt, pid, failure);
    if (!piped) return pid;

    _ = std.c.close(child_fd);
    child_closed = true;

    setNonblock(parent_fd) catch return rt.raiseWith(rt.eIOError, "could not set O_NONBLOCK on pipe");
    const io_v = try RIO.init(rt, klass_h.get(), parent_fd, true);
    parent_wrapped = true;
    const rio = io_v.cast(RIO);
    rio.pid = started.pid;
    rio.readable = readable;
    rio.writable = writable;
    rio.duplex = readable and writable;
    return io_v;
}

fn clearNonblock(fd: std.c.fd_t) void {
    const fl = std.c.fcntl(fd, std.c.F.GETFL);
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    if (fl >= 0 and fl & nonblock != 0) _ = std.c.fcntl(fd, std.c.F.SETFL, fl & ~nonblock);
}

fn startFailure(rt: *Runtime, pid: Value, failure: child_mod.Failure) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const step = scope.holdRef(try rt.newString(@tagName(failure.step)));
    // Not `tuple`, which would allocate with the String in hand.
    const out = try RArray.init(rt, 3, rt.cArray);
    for ([_]Value{ pid, Value.fromInt(@backingInt(failure.err)), step.get() }) |v| out.cast(RArray).pushPresized(rt.heap, v);
    return out;
}

pub fn castIO(rt: *Runtime, v: Value) Error!*RIO {
    if (!v.isIO()) return rt.raisef(rt.eTypeError, "not an IO: {s}", .{rt.nameOfClassOf(v)});
    return v.cast(RIO);
}

/// The platform's values for `File::Constants`, in the order `file.rb` unpacks them.
pub fn builtinFcntlConstants(rt: *Runtime) Error!Value {
    const O = std.c.O;
    const accmode: u32 = @as(u32, @bitCast(O{ .ACCMODE = .RDONLY })) |
        @as(u32, @bitCast(O{ .ACCMODE = .WRONLY })) |
        @as(u32, @bitCast(O{ .ACCMODE = .RDWR }));
    const vals = [_]i64{
        std.c.F.DUPFD,
        std.c.F.GETFD,
        std.c.F.SETFD,
        std.c.F.GETFL,
        std.c.F.SETFL,
        std.c.F.GETLK,
        std.c.F.SETLK,
        std.c.F.SETLKW,
        std.posix.FD_CLOEXEC,
        @as(u32, @bitCast(O{ .ACCMODE = .RDONLY })),
        @as(u32, @bitCast(O{ .ACCMODE = .WRONLY })),
        @as(u32, @bitCast(O{ .ACCMODE = .RDWR })),
        @as(u32, @bitCast(O{ .APPEND = true })),
        @as(u32, @bitCast(O{ .CREAT = true })),
        @as(u32, @bitCast(O{ .EXCL = true })),
        @as(u32, @bitCast(O{ .NONBLOCK = true })),
        @as(u32, @bitCast(O{ .TRUNC = true })),
        accmode,
    };
    const ary = try rt.newArray(vals.len);
    const a = ary.cast(RArray);
    for (vals) |v| a.pushPresized(rt.heap, Value.fromInt(v));
    return ary;
}

const FcntlSetlkwJob = struct {
    job: Job = .{ .run = run },
    fd: i32,
    cmd: c_int,
    arg: ?*anyopaque,
    rc: c_int = 0,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *FcntlSetlkwJob = @fieldParentPtr("job", j);
        while (true) {
            const rc = std.c.fcntl(self.fd, self.cmd, self.arg);
            if (rc >= 0) {
                self.rc = rc;
                self.err = .SUCCESS;
                return;
            }
            const e = std.c.errno(rc);
            if (e != .INTR or j.isInterrupted()) {
                self.err = e;
                return;
            }
        }
    }
};

pub fn builtinIoFcntl(rt: *Runtime, recv: Value, cmd_arg: Value, arg: Value) Error!Value {
    const rio0 = try castIO(rt, recv);
    if (rio0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const cmd: c_int = std.math.cast(c_int, cmd_arg.toInt()) orelse
        return rt.raiseWith(rt.eRangeError, "integer too big to convert to 'int'");
    if (cmd == std.c.F.SETLKW) {
        const scope = rt.newScope();
        defer scope.release();
        const io_h = scope.hold(RIO, recv);
        const arg_h = scope.holdRef(arg);
        var staged: ?[]u8 = null;
        defer if (staged) |s| rt.mem.free(s);
        const arg_ptr: ?*anyopaque = if (arg_h.get().isNil() or arg_h.get() == Value.qfalse)
            null
        else if (arg_h.get() == Value.qtrue)
            @ptrFromInt(1)
        else if (arg_h.get().isFixnum()) blk: {
            const v: usize = @bitCast(@as(isize, arg_h.get().toInt()));
            break :blk if (v == 0) null else @ptrFromInt(v);
        } else if (arg_h.get().isString()) blk: {
            staged = try rt.mem.dupe(u8, arg_h.get().cast(RString).slice());
            break :blk staged.?.ptr;
        } else return rt.raiseWith(rt.eTypeError, "no implicit conversion into Integer or String");

        while (true) {
            const rio = io_h.ptr();
            if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
            var job: FcntlSetlkwJob = .{ .fd = rio.fd, .cmd = cmd, .arg = arg_ptr };
            try rt.checkThreadInterrupt(true);
            rt.scheduler.runBlocking(&job.job);
            if (job.err == .INTR) {
                try rt.checkInterruptsBlocking();
                continue;
            }
            if (staged) |s| {
                const cur_len = arg_h.get().cast(RString).byteLen();
                const n = @min(s.len, cur_len);
                if (n > 0) {
                    try RString.resize(rt, arg_h.get(), cur_len);
                    @memcpy(arg_h.get().cast(RString).mutablePtr()[0..n], s[0..n]);
                }
            }
            if (job.err != .SUCCESS) return errno.raise(rt, job.err, "fcntl", null);
            return Value.fromInt(job.rc);
        }
    }
    const fd = rio0.fd;
    const rc: c_int = if (arg.isNil() or arg == Value.qfalse)
        std.c.fcntl(fd, cmd, @as(c_int, 0))
    else if (arg == Value.qtrue)
        std.c.fcntl(fd, cmd, @as(c_int, 1))
    else if (arg.isFixnum()) blk: {
        const v: usize = @bitCast(@as(isize, arg.toInt()));
        break :blk std.c.fcntl(fd, cmd, v);
    } else if (arg.isString()) blk: {
        const scope = rt.newScope();
        defer scope.release();
        const arg_h = scope.holdRef(arg);
        try RString.resize(rt, arg_h.get(), arg_h.get().cast(RString).byteLen());
        break :blk std.c.fcntl(fd, cmd, arg_h.get().cast(RString).mutablePtr());
    } else return rt.raiseWith(rt.eTypeError, "no implicit conversion into Integer or String");
    if (rc < 0) return errno.raise(rt, std.c.errno(rc), "fcntl", null);
    return Value.fromInt(rc);
}

pub fn builtinFileOflags(rt: *Runtime) Error!Value {
    const O = std.c.O;
    const flags = [_]O{
        .{ .ACCMODE = .RDONLY },                              .{ .ACCMODE = .WRONLY }, .{ .ACCMODE = .RDWR },
        .{ .APPEND = true },                                  .{ .CREAT = true },      .{ .EXCL = true },
        .{ .NONBLOCK = true },                                .{ .TRUNC = true },      .{ .NOCTTY = true },
        // Linux's `O_SYNC` carries the `O_DSYNC` bit too.
        .{ .SYNC = true, .DSYNC = builtin.os.tag == .linux }, .{ .DSYNC = true },      .{ .NOFOLLOW = true },
    };
    const ary = try rt.newArray(flags.len);
    const a = ary.cast(RArray);
    for (flags) |f| a.pushPresized(rt.heap, Value.fromInt(@as(u32, @bitCast(f))));
    return ary;
}

/// `access(2)` with the effective ids, which is what `File.readable?` and friends
/// mean: ACLs and mount options count, not just the permission bits.
/// `Primitive.rb_file_access(path, mode, effective)`: checked against the effective
/// ids, or the real ones for the `_real?` predicates.
pub fn builtinFileAccess(rt: *Runtime, path_arg: Value, mode_arg: Value, effective: Value) Error!Value {
    if (!mode_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(mode_arg)});
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    if ((try tryCPath(rt, path_arg, &pathbuf)) == null) return Value.qfalse;
    const flags: c_uint = if (effective.isTruthy()) at_eaccess else 0;
    const r = try syscallBlocking(rt, std.c.faccessat, .{ std.c.AT.FDCWD, @ptrCast(&pathbuf), @intCast(mode_arg.toInt()), flags });
    return Value.fromBool(r.err == .SUCCESS);
}

/// `std.os.linux.AT` has no `EACCESS`; the kernel's value is 0x200.
const at_eaccess: c_uint = if (@hasDecl(std.c.AT, "EACCESS")) std.c.AT.EACCESS else 0x200;

pub fn builtinFileUnlink(rt: *Runtime, path_arg: Value) Error!Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try cPath(rt, path_arg, &pathbuf);
    const r = try syscallBlocking(rt, std.c.unlink, .{@ptrCast(&pathbuf)});
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "apply2files", path);
    return Value.qnil;
}

/// The fd of an open IO argument, for the primitives that take a path or an IO.
fn openFd(rt: *Runtime, io: Value) Error!i32 {
    const fd = io.cast(RIO).fd;
    if (fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    return fd;
}

/// `Primitive.rb_file_chown(path_or_io, owner, group, follow)`; -1 leaves that id
/// alone. `follow` false changes a symlink's own owner.
pub fn builtinFileChown(rt: *Runtime, path_arg: Value, owner: Value, group: Value, follow: Value) Error!Value {
    const uid: std.c.uid_t = @bitCast(std.math.cast(i32, owner.toInt()) orelse
        return rt.raiseWith(rt.eRangeError, "integer out of range"));
    const gid: std.c.gid_t = @bitCast(std.math.cast(i32, group.toInt()) orelse
        return rt.raiseWith(rt.eRangeError, "integer out of range"));
    if (path_arg.isIO()) {
        const r = try syscallBlocking(rt, std.c.fchown, .{ try openFd(rt, path_arg), uid, gid });
        if (r.err != .SUCCESS) return errno.raise(rt, r.err, "rb_file_chown", null);
        return Value.qnil;
    }
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try cPath(rt, path_arg, &pathbuf);
    const flags: u32 = if (follow.isTruthy()) 0 else std.c.AT.SYMLINK_NOFOLLOW;
    const r = try syscallBlocking(rt, std.c.fchownat, .{ std.c.AT.FDCWD, @ptrCast(&pathbuf), uid, gid, flags });
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "apply2files", path);
    return Value.qnil;
}

/// Not in Zig's std.
extern "c" fn lchmod(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// `Primitive.rb_file_chmod(path_or_io, mode, follow)`. `follow` false changes a
/// symlink's own mode, which only some platforms can.
pub fn builtinFileChmod(rt: *Runtime, path_arg: Value, mode_arg: Value, follow: Value) Error!Value {
    if (!mode_arg.isFixnum()) return rt.raiseWith(rt.eRangeError, "integer out of range");
    const mode = std.math.cast(std.c.mode_t, mode_arg.toInt()) orelse
        return rt.raiseWith(rt.eRangeError, "integer out of range");
    if (path_arg.isIO()) {
        const r = try syscallBlocking(rt, std.c.fchmod, .{ try openFd(rt, path_arg), mode });
        if (r.err != .SUCCESS) return errno.raise(rt, r.err, "rb_file_chmod", null);
        return Value.qnil;
    }
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try cPath(rt, path_arg, &pathbuf);
    const r = if (follow.isTruthy())
        try syscallBlocking(rt, std.c.chmod, .{ @ptrCast(&pathbuf), mode })
    else if (builtin.os.tag == .linux)
        return rt.raiseWith(rt.eNotImplementedError, "lchmod() function is unimplemented on this machine")
    else
        try syscallBlocking(rt, lchmod, .{ @ptrCast(&pathbuf), mode });
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "apply2files", path);
    return Value.qnil;
}

/// `Primitive.rb_file_link(old, new, symbolic)`: `File.symlink`, or `File.link` for a
/// hard link.
pub fn builtinFileLink(rt: *Runtime, old_arg: Value, new_arg: Value, symbolic: Value) Error!Value {
    var oldbuf: [std.fs.max_path_bytes]u8 = undefined;
    const old_path = try cPath(rt, old_arg, &oldbuf);
    var newbuf: [std.fs.max_path_bytes]u8 = undefined;
    _ = try cPath(rt, new_arg, &newbuf);
    if (symbolic.isTruthy()) {
        const r = try syscallBlocking(rt, std.c.symlink, .{ @ptrCast(&oldbuf), @ptrCast(&newbuf) });
        if (r.err != .SUCCESS) return errno.raise(rt, r.err, "symlink_s", old_path);
    } else {
        const r = try syscallBlocking(rt, std.c.link, .{ @ptrCast(&oldbuf), @ptrCast(&newbuf) });
        if (r.err != .SUCCESS) return errno.raise(rt, r.err, "rb_file_s_link", old_path);
    }
    return Value.fromInt(0);
}

pub fn builtinFileRename(rt: *Runtime, old_arg: Value, new_arg: Value) Error!Value {
    var oldbuf: [std.fs.max_path_bytes]u8 = undefined;
    const old_path = try cPath(rt, old_arg, &oldbuf);
    var newbuf: [std.fs.max_path_bytes]u8 = undefined;
    _ = try cPath(rt, new_arg, &newbuf);
    const r = try syscallBlocking(rt, std.c.rename, .{ @ptrCast(&oldbuf), @ptrCast(&newbuf) });
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "rb_file_s_rename", old_path);
    return Value.fromInt(0);
}

/// Not in Zig's std.
extern "c" fn truncate(path: [*:0]const u8, length: std.c.off_t) c_int;

/// `Primitive.rb_file_truncate(path_or_io, length)`. An IO must be open for writing.
pub fn builtinFileTruncate(rt: *Runtime, path_arg: Value, len_arg: Value) Error!Value {
    const len = try offArg(rt, len_arg);
    if (path_arg.isIO()) {
        const fd = try openFd(rt, path_arg);
        if (!path_arg.cast(RIO).writable) return rt.raiseWith(rt.eIOError, "not opened for writing");
        const r = try syscallBlocking(rt, std.c.ftruncate, .{ fd, len });
        if (r.err != .SUCCESS) return errno.raise(rt, r.err, "rb_file_truncate", null);
        return Value.fromInt(0);
    }
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try cPath(rt, path_arg, &pathbuf);
    const r = try syscallBlocking(rt, truncate, .{ @ptrCast(&pathbuf), len });
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "rb_file_s_truncate", path);
    return Value.fromInt(0);
}

fn offArg(rt: *Runtime, v: Value) Error!std.c.off_t {
    if (!v.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(v)});
    return std.math.cast(std.c.off_t, v.toInt()) orelse rt.raiseWith(rt.eRangeError, "integer out of range");
}

/// `Primitive.rb_io_flock(io, operation)`, `File#flock`. A lock held elsewhere parks
/// only this thread; `LOCK_NB` answers false instead.
pub fn builtinIoFlock(rt: *Runtime, recv: Value, op_arg: Value) Error!Value {
    _ = try castIO(rt, recv);
    if (!op_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(op_arg)});
    const op = std.math.cast(c_int, op_arg.toInt()) orelse return rt.raiseWith(rt.eRangeError, "integer out of range");
    const r = try syscallBlocking(rt, std.c.flock, .{ try openFd(rt, recv), op });
    switch (r.err) {
        .SUCCESS => return Value.fromInt(0),
        .AGAIN => if (op & std.c.LOCK.NB != 0) return Value.qfalse,
        else => {},
    }
    return errno.raise(rt, r.err, "flock", null);
}

/// The link's target, or null with errno set.
fn readLink(path: [*:0]const u8, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    const n = std.c.readlink(path, buf, buf.len);
    if (n < 0) return null;
    return buf[0..@intCast(n)];
}

pub fn builtinFileReadlink(rt: *Runtime, path_arg: Value) Error!Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try cPath(rt, path_arg, &pathbuf);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const r = try syscallBlocking(rt, std.c.readlink, .{ @ptrCast(&pathbuf), &buf, buf.len });
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "rb_readlink", path);
    return rt.newString(buf[0..@intCast(r.rc)]);
}

/// Not in Zig's std.
extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

pub fn builtinFileMkfifo(rt: *Runtime, path_arg: Value, mode_arg: Value) Error!Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try cPath(rt, path_arg, &pathbuf);
    const mode = std.math.cast(std.c.mode_t, mode_arg.toInt()) orelse
        return rt.raiseWith(rt.eRangeError, "integer out of range");
    const r = try syscallBlocking(rt, mkfifo, .{ @ptrCast(&pathbuf), mode });
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "rb_file_s_mkfifo", path);
    return Value.fromInt(0);
}

/// `Primitive.rb_file_utime(path, atime, mtime, follow)`, each time a `[sec, nsec]`
/// pair since the epoch, or nil for now. `follow` false sets a symlink's own times.
pub fn builtinFileUtime(rt: *Runtime, path_arg: Value, atime: Value, mtime: Value, follow: Value) Error!Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try cPath(rt, path_arg, &pathbuf);
    const times = [2]std.c.timespec{ try utimeSpec(rt, atime), try utimeSpec(rt, mtime) };
    const flags: u32 = if (follow.isTruthy()) 0 else std.c.AT.SYMLINK_NOFOLLOW;
    const r = try syscallBlocking(rt, std.c.utimensat, .{ std.c.AT.FDCWD, @ptrCast(&pathbuf), &times, flags });
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "apply2files", path);
    return Value.qnil;
}

fn utimeSpec(rt: *Runtime, pair: Value) Error!std.c.timespec {
    if (pair.isNil()) return std.c.UTIME.NOW;
    const a = pair.cast(RArray);
    const sec = try a.get(0);
    const nsec = try a.get(1);
    if (!sec.isFixnum() or !nsec.isFixnum()) return rt.raiseWith(rt.eRangeError, "time out of range");
    return .{
        .sec = std.math.cast(@FieldType(std.c.timespec, "sec"), sec.toInt()) orelse return rt.raiseWith(rt.eRangeError, "time out of range"),
        .nsec = @intCast(nsec.toInt()),
    };
}

/// `Primitive.rb_dev_split(dev)` -> `[major, minor]`, the platform's `major()` and
/// `minor()` macros, which Zig's std does not have.
pub fn builtinDevSplit(rt: *Runtime, dev_arg: Value) Error!Value {
    const dev: u64 = @bitCast(dev_arg.toInt());
    const major: u64, const minor: u64 = switch (builtin.os.tag) {
        .linux => .{
            ((dev >> 8) & 0xfff) | ((dev >> 32) & ~@as(u64, 0xfff)),
            (dev & 0xff) | ((dev >> 12) & ~@as(u64, 0xff)),
        },
        else => .{ (dev >> 24) & 0xff, dev & 0xffffff },
    };
    return tuple(rt, &.{ try statNum(rt, major), try statNum(rt, minor) });
}

pub fn builtinFileUmask(rt: *Runtime, mask_arg: Value) Error!Value {
    if (mask_arg.isNil()) {
        const cur = std.c.umask(0);
        _ = std.c.umask(cur);
        return Value.fromInt(@intCast(cur));
    }
    const mode = std.math.cast(std.c.mode_t, mask_arg.toInt()) orelse {
        return rt.raiseWith(rt.eRangeError, "integer out of range");
    };
    const prev = std.c.umask(mode);
    return Value.fromInt(@intCast(prev));
}

const ParsedMode = struct {
    oflag: std.c.O,
    binmode: bool = false,
    textmode: bool = false,
    enc_spec: []const u8 = "",
};

fn parseModeFull(mode: []const u8) ?ParsedMode {
    const colon = std.mem.indexOfScalar(u8, mode, ':') orelse mode.len;
    const base = mode[0..colon];
    const enc_spec = if (colon < mode.len) mode[colon + 1 ..] else "";
    var is_bin = false;
    var is_text = false;
    var excl = false;
    var clean_buf: [3]u8 = undefined;
    var clean_len: usize = 0;
    for (base) |ch| {
        if (ch == 'b') {
            if (clean_len == 0 or is_bin or is_text) return null;
            is_bin = true;
        } else if (ch == 't') {
            if (clean_len == 0 or is_bin or is_text) return null;
            is_text = true;
        } else if (ch == 'x') {
            if (clean_len == 0 or clean_buf[0] != 'w' or excl) return null;
            excl = true;
        } else {
            if (clean_len >= clean_buf.len) return null;
            clean_buf[clean_len] = ch;
            clean_len += 1;
        }
    }
    const m = clean_buf[0..clean_len];
    const eql = std.mem.eql;
    var oflag: std.c.O = if (eql(u8, m, "r"))
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true }
    else if (eql(u8, m, "r+"))
        .{ .ACCMODE = .RDWR, .CLOEXEC = true }
    else if (eql(u8, m, "w"))
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }
    else if (eql(u8, m, "w+"))
        .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }
    else if (eql(u8, m, "a"))
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }
    else if (eql(u8, m, "a+"))
        .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .CLOEXEC = true }
    else
        return null;
    oflag.EXCL = excl;
    return .{ .oflag = oflag, .binmode = is_bin, .textmode = is_text, .enc_spec = enc_spec };
}

fn parseMode(mode: []const u8) ?std.c.O {
    return if (parseModeFull(mode)) |p| p.oflag else null;
}

fn resolveEncodingName(rt: *Runtime, n: []const u8) Error!?encoding.Index {
    if (std.mem.indexOfScalar(u8, n, 0) != null) {
        return rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{n});
    }
    if (std.ascii.eqlIgnoreCase(n, "locale")) {
        const charmap = rt.locale_charmap_str.cast(RString).slice();
        return encoding.fromName(charmap) orelse .utf_8;
    }
    if (std.ascii.eqlIgnoreCase(n, "external") or std.ascii.eqlIgnoreCase(n, "filesystem")) {
        return encoding.REncoding.indexOf(rt.shared.default_external_encoding);
    }
    if (std.ascii.eqlIgnoreCase(n, "internal")) {
        return encoding.REncoding.indexOf(rt.shared.default_internal_encoding);
    }
    return encoding.fromName(n) orelse
        rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{n});
}

fn resolveEncodingArg(rt: *Runtime, v: Value) Error!?encoding.Index {
    if (encoding.REncoding.indexOf(v)) |idx| return idx;
    const s = try encoding.REncoding.coerceToStr(rt, v);
    return try resolveEncodingName(rt, s.cast(RString).slice());
}

const EncSpec = struct {
    ext: ?encoding.Index = null,
    int: ?encoding.Index = null,
    explicit_no_int: bool = false,
    has_bom: bool = false,
};

fn parseEncSpecSlice(rt: *Runtime, spec: []const u8) Error!EncSpec {
    var out: EncSpec = .{};
    const colon = std.mem.indexOfScalar(u8, spec, ':');
    var ext_part = if (colon) |c| spec[0..c] else spec;
    const int_part = if (colon) |c| spec[c + 1 ..] else null;

    if (ext_part.len >= 4 and std.ascii.eqlIgnoreCase(ext_part[0..4], "bom|")) {
        out.has_bom = true;
        ext_part = ext_part[4..];
    }
    if (ext_part.len > 0) {
        out.ext = try resolveEncodingName(rt, ext_part);
    }
    if (int_part) |ip| {
        if (std.mem.eql(u8, ip, "-")) {
            out.explicit_no_int = true;
        } else if (ip.len > 0) {
            out.int = try resolveEncodingName(rt, ip);
        }
    }
    return out;
}

fn applyIoEncodingSpec(
    rt: *Runtime,
    io_v: Value,
    spec: EncSpec,
    use_default_int_when_nil: bool,
    binmode_default: bool,
    opts_v: Value,
) Error!void {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, io_v);
    const opts_h = scope.holdRef(opts_v);

    var final_ext: ?encoding.Index = null;
    var final_int: ?encoding.Index = null;

    if (spec.ext) |ext| {
        final_ext = ext;
        if (ext == .ascii_8bit) {
            final_int = null;
        } else if (spec.explicit_no_int) {
            final_int = null;
        } else if (spec.int) |int| {
            final_int = if (int == ext) null else int;
        } else if (use_default_int_when_nil) {
            const def_int = encoding.REncoding.indexOf(rt.shared.default_internal_encoding);
            final_int = if (def_int != null and def_int.? != ext) def_int.? else null;
        } else {
            final_int = null;
        }
    } else if (binmode_default and spec.int == null and !spec.explicit_no_int) {
        final_ext = .ascii_8bit;
        final_int = null;
    } else {
        const def_ext = encoding.REncoding.indexOf(rt.shared.default_external_encoding) orelse .ascii_8bit;
        const def_int = if (spec.explicit_no_int) null else (spec.int orelse encoding.REncoding.indexOf(rt.shared.default_internal_encoding));
        if (def_ext != .ascii_8bit and def_int != null) {
            final_ext = def_ext;
            final_int = if (def_int.? == def_ext) null else def_int.?;
        } else {
            final_ext = null;
            final_int = if (spec.int != null and !spec.explicit_no_int) spec.int else null;
        }
    }

    var ecflags: u32 = io_h.ptr().ecflags;
    if (final_int != null and !io_h.ptr().binmode) {
        ecflags |= transcode.UNIVERSAL_NEWLINE_DECORATOR;
    }
    if (!opts_h.get().isNil()) {
        const ec = try encoding.REncoding.prepareOptions(rt, scope, opts_h, ecflags);
        ecflags = ec.flags;
    }

    const rio = io_h.ptr();
    if (rio.binmode and (ecflags & transcode.NEWLINE_DECORATOR_MASK) != 0) {
        return rt.raiseWith(rt.eArgumentError, "newline decorator with binary mode");
    }
    const check_ext = final_ext orelse encoding.REncoding.indexOf(rt.shared.default_external_encoding) orelse .ascii_8bit;
    if (rio.readable and !rio.binmode and final_int == null and !encoding.get(check_ext).asciiCompatible()) {
        return rt.raiseWith(rt.eArgumentError, "ASCII incompatible encoding needs binmode");
    }

    rio.ext_enc = final_ext;
    rio.int_enc = final_int;
    rio.ecflags = ecflags;
    rio.ecopts = opts_h.get();
}

pub fn builtinIoExternalEncoding(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.ext_enc) |idx| return encoding.REncoding.of(rt, idx);
    if (rio.readable and !rio.writable) return rt.shared.default_external_encoding;
    return Value.qnil;
}

pub fn builtinIoInternalEncoding(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.int_enc) |idx| return encoding.REncoding.of(rt, idx);
    return Value.qnil;
}

pub fn builtinIoBinmode(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    rio.binmode = true;
    rio.textmode = false;
    rio.ext_enc = .ascii_8bit;
    rio.int_enc = null;
    rio.ecflags &= ~transcode.NEWLINE_DECORATOR_MASK;
    return recv;
}

pub fn builtinIoBinmodeP(rt: *Runtime, recv: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    return Value.fromBool(rio.binmode);
}

pub fn builtinIoSetEncoding(rt: *Runtime, recv: Value, v1: Value, has_v2: Value, v2: Value, opts_v: Value) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const v1_h = scope.holdRef(v1);
    const v2_h = scope.holdRef(v2);
    const opts_h = scope.holdRef(opts_v);

    var spec: EncSpec = .{};
    var use_default_int_when_nil = false;

    if (has_v2.isTruthy()) {
        use_default_int_when_nil = true;
        if (v1_h.get().isNil()) {
            if (!v2_h.get().isNil()) {
                return rt.raisef(rt.eTypeError, "no implicit conversion of nil into String", .{});
            }
        } else {
            spec.ext = try resolveEncodingArg(rt, v1_h.get());
            if (!v2_h.get().isNil()) {
                if (encoding.REncoding.indexOf(v2_h.get())) |idx| {
                    spec.int = idx;
                } else {
                    const s2 = try encoding.REncoding.coerceToStr(rt, v2_h.get());
                    const slice2 = s2.cast(RString).slice();
                    if (std.mem.eql(u8, slice2, "-")) {
                        spec.explicit_no_int = true;
                    } else {
                        spec.int = try resolveEncodingName(rt, slice2);
                    }
                }
            }
        }
    } else if (!v1_h.get().isNil()) {
        use_default_int_when_nil = true;
        if (encoding.REncoding.indexOf(v1_h.get())) |idx| {
            spec.ext = idx;
        } else {
            const s1 = try encoding.REncoding.coerceToStr(rt, v1_h.get());
            const slice1 = s1.cast(RString).slice();
            if (std.mem.indexOfScalar(u8, slice1, ':') != null) {
                spec = try parseEncSpecSlice(rt, slice1);
            } else {
                spec.ext = try resolveEncodingName(rt, slice1);
            }
        }
    }

    try applyIoEncodingSpec(rt, io_h.get(), spec, use_default_int_when_nil, false, opts_h.get());
    return io_h.get();
}

pub fn builtinIoSetEncodingByBom(rt: *Runtime, recv: Value) Error!Value {
    return setEncodingByBomInternal(rt, recv, false);
}

fn setEncodingByBomInternal(rt: *Runtime, recv: Value, from_open_opts: bool) Error!Value {
    const rio = try castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    // IO#set_encoding_by_bom needs binmode. A "bom|" open mode checks for a BOM
    // in text mode too, and only an ASCII-incompatible one needs binmode there.
    if (!from_open_opts) {
        if (!rio.binmode) return rt.raiseWith(rt.eArgumentError, "ASCII incompatible encoding needs binmode");
        if (rio.int_enc != null) return rt.raiseWith(rt.eArgumentError, "encoding conversion is set");
        if (rio.ext_enc) |ext| {
            if (ext != .ascii_8bit) {
                return rt.raisef(rt.eArgumentError, "encoding is set to {s} already", .{encoding.name(ext)});
            }
        }
    }
    if (!rio.readable) return Value.qnil;

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);

    var buf: [4]u8 = undefined;
    var n: usize = 0;
    if (io_h.ptr().regular) {
        const start = filePosition(io_h.ptr().fd);
        while (n < buf.len) {
            const got = try preadBlocking(rt, io_h.ptr().fd, buf[n..], start + @as(i64, @intCast(n)));
            if (got == 0) break;
            n += got;
        }
    } else {
        return Value.qnil;
    }

    var bom_len: usize = 0;
    var bom_enc: ?encoding.Index = null;
    if (n >= 3 and buf[0] == 0xEF and buf[1] == 0xBB and buf[2] == 0xBF) {
        bom_len = 3;
        bom_enc = .utf_8;
    } else if (n >= 4 and buf[0] == 0xFF and buf[1] == 0xFE and buf[2] == 0x00 and buf[3] == 0x00) {
        bom_len = 4;
        bom_enc = .utf_32le;
    } else if (n >= 2 and buf[0] == 0xFF and buf[1] == 0xFE) {
        bom_len = 2;
        bom_enc = .utf_16le;
    } else if (n >= 2 and buf[0] == 0xFE and buf[1] == 0xFF) {
        bom_len = 2;
        bom_enc = .utf_16be;
    } else if (n >= 4 and buf[0] == 0x00 and buf[1] == 0x00 and buf[2] == 0xFE and buf[3] == 0xFF) {
        bom_len = 4;
        bom_enc = .utf_32be;
    }

    if (bom_enc) |enc_idx| {
        if (!io_h.ptr().binmode and !encoding.get(enc_idx).asciiCompatible()) {
            return rt.raiseWith(rt.eArgumentError, "ASCII incompatible encoding needs binmode");
        }
        _ = std.c.lseek(io_h.ptr().fd, @intCast(bom_len), std.c.SEEK.CUR);
        io_h.ptr().ext_enc = enc_idx;
        return encoding.REncoding.of(rt, enc_idx);
    }
    return Value.qnil;
}

pub fn builtinIoApplyOpenOpts(rt: *Runtime, recv: Value, mode_arg: Value, opts_arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const mode_h = scope.holdRef(mode_arg);
    const opts_h = scope.holdRef(opts_arg);

    var spec: EncSpec = .{};
    var binmode = false;
    var textmode = false;
    var mode_has_enc = false;
    var mode_has_bt = false;

    if (mode_h.get().isString()) {
        if (parseModeFull(mode_h.get().cast(RString).slice())) |pm| {
            binmode = pm.binmode;
            textmode = pm.textmode;
            mode_has_bt = pm.binmode or pm.textmode;
            if (pm.enc_spec.len > 0) {
                mode_has_enc = true;
                spec = try parseEncSpecSlice(rt, pm.enc_spec);
            }
        }
    }

    if (!opts_h.get().isNil() and opts_h.get().isHash()) {
        const RHash = @import("hash.zig").RHash;
        const id_binmode = try rt.intern("binmode");
        const id_textmode = try rt.intern("textmode");
        const id_encoding = try rt.intern("encoding");
        const id_ext = try rt.intern("external_encoding");
        const id_int = try rt.intern("internal_encoding");
        const bin_opt = try opts_h.get().cast(RHash).get(rt, rt.id2sym(id_binmode));
        const has_bin_opt = bin_opt != null;
        if (bin_opt) |v| {
            if (v.isTruthy()) binmode = true;
        }
        const txt_opt = try opts_h.get().cast(RHash).get(rt, rt.id2sym(id_textmode));
        const has_txt_opt = txt_opt != null;
        if (txt_opt) |v| {
            if (v.isTruthy()) textmode = true;
        }
        if (mode_has_bt and (has_bin_opt or has_txt_opt)) {
            return rt.raiseWith(rt.eArgumentError, "binmode specified twice");
        }
        if (binmode and textmode) {
            return rt.raiseWith(rt.eArgumentError, "both textmode and binmode specified");
        }
        const enc_opt = try opts_h.get().cast(RHash).get(rt, rt.id2sym(id_encoding));
        const enc_h = scope.holdRef(enc_opt orelse Value.qnil);
        const has_enc = enc_opt != null;
        const ext_opt = try opts_h.get().cast(RHash).get(rt, rt.id2sym(id_ext));
        const ext_h = scope.holdRef(ext_opt orelse Value.qnil);
        const has_ext = ext_opt != null;
        const int_opt = try opts_h.get().cast(RHash).get(rt, rt.id2sym(id_int));
        const int_h = scope.holdRef(int_opt orelse Value.qnil);
        if (mode_has_enc and (has_enc or has_ext or int_opt != null)) {
            return rt.raiseWith(rt.eArgumentError, "encoding specified twice");
        }
        const has_int = int_opt != null;
        if (has_enc and (has_ext or has_int)) {
            const ev = enc_h.get();
            if (!ev.isNil()) {
                const used = if (has_ext) "external_encoding" else "internal_encoding";
                const enc_str = if (encoding.REncoding.indexOf(ev)) |idx|
                    encoding.get(idx).name
                else blk: {
                    const s = try encoding.REncoding.coerceToStr(rt, ev);
                    break :blk s.cast(RString).slice();
                };
                const msg = try std.fmt.allocPrint(rt.mem, "Ignoring encoding parameter '{s}': {s} is used", .{ enc_str, used });
                defer rt.mem.free(msg);
                try rt.warn(null, null, msg);
            }
        } else if (has_enc) {
            const v = enc_h.get();
            if (!v.isNil()) {
                if (encoding.REncoding.indexOf(v)) |idx| {
                    spec.ext = idx;
                } else {
                    const s = try encoding.REncoding.coerceToStr(rt, v);
                    spec = try parseEncSpecSlice(rt, s.cast(RString).slice());
                }
            }
        }
        if (has_ext) {
            const v = ext_h.get();
            if (!v.isNil()) {
                spec.ext = try resolveEncodingArg(rt, v);
            }
        }
        if (has_int) {
            const v = int_h.get();
            if (!v.isNil()) {
                if (encoding.REncoding.indexOf(v)) |idx| {
                    spec.int = idx;
                } else {
                    const s = try encoding.REncoding.coerceToStr(rt, v);
                    const sl = s.cast(RString).slice();
                    if (std.mem.eql(u8, sl, "-")) {
                        spec.explicit_no_int = true;
                    } else {
                        spec.int = try resolveEncodingName(rt, sl);
                    }
                }
            }
        }
    }

    io_h.ptr().binmode = binmode;
    io_h.ptr().textmode = textmode;

    try applyIoEncodingSpec(rt, io_h.get(), spec, true, binmode, opts_h.get());
    if (spec.has_bom and io_h.ptr().readable and io_h.ptr().regular) {
        _ = try setEncodingByBomInternal(rt, io_h.get(), true);
    }
    return io_h.get();
}

pub fn builtinStrEndsWithNl(_: *Runtime, str: Value) Error!Value {
    const s = str.cast(RString).slice();
    return Value.fromBool(s.len > 0 and s[s.len - 1] == '\n');
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const expectInts = @import("array.zig").expectInts;

/// A scratch directory to stat, and the Ruby literals for paths inside it. All of
/// `std.fs` is `std.Io` now, so every call takes the testing `Io` instance.
pub const Scratch = struct {
    mem: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: [:0]u8,

    pub fn init(mem: std.mem.Allocator) !Scratch {
        var tmp = testing.tmpDir(.{});
        return .{
            .mem = mem,
            .tmp = tmp,
            .root = try tmp.dir.realPathFileAlloc(testing.io, ".", mem),
        };
    }

    pub fn deinit(self: *Scratch) void {
        self.mem.free(self.root);
        self.tmp.cleanup();
    }

    /// One path inside the directory, quoted for a Ruby source string. A cache path
    /// holds no quotes, so nothing needs escaping.
    pub fn lit(self: Scratch, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.mem, "\"{s}/{s}\"", .{ self.root, name });
    }

    pub fn write(self: *Scratch, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    pub fn makeDir(self: *Scratch, name: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, name);
    }

    pub fn symlink(self: *Scratch, target: []const u8, name: []const u8) !void {
        try self.tmp.dir.symLink(testing.io, target, name, .{});
    }
};

test "the mode bits `File::Stat` holds are the ones the platform reports" {
    // `src/builtin/file.rb` writes these as literals, so a platform that disagreed
    // would quietly answer the wrong `ftype`. POSIX fixes them; this is the pin.
    const S = std.c.S;
    try testing.expectEqual(@as(u32, 0o170000), S.IFMT);
    try testing.expectEqual(@as(u32, 0o100000), S.IFREG);
    try testing.expectEqual(@as(u32, 0o040000), S.IFDIR);
    try testing.expectEqual(@as(u32, 0o120000), S.IFLNK);
    try testing.expectEqual(@as(u32, 0o020000), S.IFCHR);
    try testing.expectEqual(@as(u32, 0o060000), S.IFBLK);
    try testing.expectEqual(@as(u32, 0o010000), S.IFIFO);
    try testing.expectEqual(@as(u32, 0o140000), S.IFSOCK);
    try testing.expectEqual(@as(u32, 0o4000), S.ISUID);
    try testing.expectEqual(@as(u32, 0o2000), S.ISGID);
    try testing.expectEqual(@as(u32, 0o1000), S.ISVTX);
    try testing.expectEqual(@as(u32, 0o111), S.IXUSR | S.IXGRP | S.IXOTH);
}

test "File.write replaces or appends, stringifies, and returns the bytes written" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try scratch.lit("f");
    defer mem.free(path);
    const src = try std.fmt.allocPrint(mem,
        \\n = File.write({0s}, "hello")
        \\File.write({0s}, "bye")
        \\File.write({0s}, 42, mode: "a")
        \\[n, File.read({0s})].inspect
    , .{path});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[5, \"bye42\"]", out.cast(RString).slice());
}

test "IO#pos tracks reads and writes, and File.size reads a path or an IO" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("f", "hello world");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try scratch.lit("f");
    defer mem.free(path);
    const src = try std.fmt.allocPrint(mem,
        \\out = [File.size({0s})]
        \\File.open({0s}) {{ |io| out << io.pos; io.read(3); out << io.tell << File.size(io) }}
        \\File.open({0s}, "w") {{ |io| io.write "abcdef"; out << io.pos }}
        \\File.open({0s}, "a") {{ |io| out << io.pos; io.write "gh"; out << io.pos }}
        \\out << File.size({0s})
        \\out.inspect
    , .{path});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[11, 0, 3, 11, 6, 0, 8, 8]", out.cast(RString).slice());

    _ = try vm.expectRaises(mem, vm.eIOError(), "r, w = IO.pipe; r.close; r.pos");
    _ = try vm.expectRaises(mem, vm.eTypeError(), "File.size(42)");
}

test "File.stat answers the fields of the file it names" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("f", "hello");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try scratch.lit("f");
    defer mem.free(path);
    // Each answer folded to a digit, so what a predicate said and that it said
    // anything at all both show in one array.
    const src = try std.fmt.allocPrint(mem,
        \\st = File.stat({s})
        \\out = []
        \\out << st.size
        \\out << st.size?
        \\out << st.nlink
        \\out << (st.file? ? 1 : 0)
        \\out << (st.directory? ? 1 : 0)
        \\out << (st.symlink? ? 1 : 0)
        \\out << (st.pipe? ? 1 : 0)
        \\out << (st.zero? ? 1 : 0)
        \\out << (st.setuid? ? 1 : 0)
        \\out << (st.readable? ? 1 : 0)
        \\out << (st.ftype == "file" ? 1 : 0)
        \\out << (st.mode & 0o170000)
        \\out
    , .{path});
    defer mem.free(src);

    try expectInts(&.{ 5, 5, 1, 1, 0, 0, 0, 0, 0, 1, 1, 0o100000 }, try vm.evalString(mem, src));
}

test "File.chmod sets the permission bits of each path and returns the count" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("a", "");
    try scratch.write("b", "");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const a = try scratch.lit("a");
    defer mem.free(a);
    const b = try scratch.lit("b");
    defer mem.free(b);
    const src = try std.fmt.allocPrint(mem,
        \\n = File.chmod(0o640, {s}, {s})
        \\[n, File.stat({s}).mode & 0o777, File.stat({s}).mode & 0o777, File.chmod(0o600)]
    , .{ a, b, a, b });
    defer mem.free(src);

    try expectInts(&.{ 2, 0o640, 0o640, 0 }, try vm.evalString(mem, src));
}

test "File.lstat, File.link, File.utime and File::Stat times see the file system" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("a", "");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const a = try scratch.lit("a");
    defer mem.free(a);
    const src = try std.fmt.allocPrint(mem,
        \\a = {s}
        \\File.symlink(a, a + ".sym")
        \\File.link(a, a + ".hard")
        \\File.utime(1000, 2000, a)
        \\st = File.stat(a)
        \\[File.lstat(a + ".sym").symlink? ? 1 : 0, File.stat(a + ".sym").symlink? ? 1 : 0, st.nlink,
        \\ st.atime.to_i, st.mtime.to_i, st.mtime.is_a?(Time) ? 1 : 0, st.dev_major.is_a?(Integer) ? 1 : 0,
        \\ Process.uid == st.uid ? 1 : 0, File.readable_real?(a) ? 1 : 0]
    , .{a});
    defer mem.free(src);

    try expectInts(&.{ 1, 0, 2, 1000, 2000, 1, 1, 1, 1 }, try vm.evalString(mem, src));
}

test "File.mtime and File#mtime return the times File::Stat reads" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("a", "");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const a = try scratch.lit("a");
    defer mem.free(a);
    const src = try std.fmt.allocPrint(mem,
        \\a = {s}
        \\File.utime(1000, 2000, a)
        \\f = File.open(a)
        \\r = [File.atime(a).to_i, File.mtime(a).to_i, File.mtime(f).to_i, f.atime.to_i, f.mtime.to_i,
        \\     File.ctime(a) == f.ctime ? 1 : 0]
        \\f.close
        \\r
    , .{a});
    defer mem.free(src);

    try expectInts(&.{ 1000, 2000, 2000, 1000, 2000, 1 }, try vm.evalString(mem, src));
}

test "File.stat reads a directory as one, and an empty file as zero-sized" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.makeDir("d");
    try scratch.write("empty", "");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const dir = try scratch.lit("d");
    defer mem.free(dir);
    const empty = try scratch.lit("empty");
    defer mem.free(empty);
    const src = try std.fmt.allocPrint(mem,
        \\d = File.stat({s})
        \\e = File.stat({s})
        \\out = []
        \\out << (d.directory? ? 1 : 0)
        \\out << (d.file? ? 1 : 0)
        \\out << (d.ftype == "directory" ? 1 : 0)
        \\out << (e.zero? ? 1 : 0)
        \\out << e.size
        \\out << (e.size?.nil? ? 1 : 0)
        \\out
    , .{ dir, empty });
    defer mem.free(src);

    // `size?` is nil for an empty file, which is the whole reason it sits next to
    // `size`.
    try expectInts(&.{ 1, 0, 1, 1, 0, 1 }, try vm.evalString(mem, src));
}

test "File.stat raises for a path that is not there" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\begin
        \\  File.stat("/nonexistent/zruby/path")
        \\rescue Errno::ENOENT => e
        \\  [e.class, e.errno, e.message].inspect
        \\end
    );
    try testing.expectEqualStrings(
        \\[Errno::ENOENT, 2, "No such file or directory @ rb_file_s_stat - /nonexistent/zruby/path"]
    , v.cast(RString).slice());
}

test "stat on a pipe returns its inode even past the Fixnum range" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // macOS hands pipes inode numbers above 2**62.
    const v = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\st = r.stat
        \\[st.pipe?, st.ino.is_a?(Integer), st.ino > 0].inspect
    );
    try testing.expectEqualStrings("[true, true, true]", v.cast(RString).slice());
}

test "a stat compares against a stat, and against nothing else" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("f", "x");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try scratch.lit("f");
    defer mem.free(path);
    const src = try std.fmt.allocPrint(mem,
        \\st = File.stat({s})
        \\out = []
        \\out << (st <=> st)
        \\out << ((st <=> "not a stat").nil? ? 1 : 0)
        \\out << ((st <=> File.stat({s})) == 0 ? 1 : 0)
        \\out
    , .{ path, path });
    defer mem.free(src);

    // `rb_stat_cmp` orders by mtime, so the same file twice over ties.
    try expectInts(&.{ 0, 1, 1 }, try vm.evalString(mem, src));
}

test "File.directory? answers false where File.stat would raise" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.makeDir("d");
    try scratch.write("f", "x");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const dir = try scratch.lit("d");
    defer mem.free(dir);
    const file = try scratch.lit("f");
    defer mem.free(file);
    const src = try std.fmt.allocPrint(mem,
        \\out = []
        \\out << (File.directory?({s}) ? 1 : 0)
        \\out << (File.directory?({s}) ? 1 : 0)
        \\out << (File.directory?("/nonexistent/zruby/path") ? 1 : 0)
        \\out << (File.directory?("") ? 1 : 0)
        \\out << (File.directory?({s} + "/notadir") ? 1 : 0)
        \\out
    , .{ dir, file, file });
    defer mem.free(src);

    // `rb_file_directory_p` reads a failed stat as false, so a missing path, an empty
    // one and a path that walks through a file all answer the same way.
    try expectInts(&.{ 1, 0, 0, 0, 0 }, try vm.evalString(mem, src));
}

test "File.directory? takes an open IO, and refuses a closed one" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.makeDir("d");
    try scratch.write("f", "x");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const dir = try scratch.lit("d");
    defer mem.free(dir);
    const file = try scratch.lit("f");
    defer mem.free(file);
    const src = try std.fmt.allocPrint(mem,
        \\out = []
        \\d = File.open({s})
        \\out << (File.directory?(d) ? 1 : 0)
        \\d.close
        \\f = File.open({s})
        \\out << (File.directory?(f) ? 1 : 0)
        \\f.close
        \\out
    , .{ dir, file });
    defer mem.free(src);

    // CRuby's `rb_stat` fstats an IO rather than taking a path, so an open directory
    // answers through the fd.
    try expectInts(&.{ 1, 0 }, try vm.evalString(mem, src));

    const closed = try std.fmt.allocPrint(mem, "f = File.open({s}); f.close; File.directory?(f)", .{file});
    defer mem.free(closed);
    _ = try vm.expectRaises(mem, vm.eIOError(), closed);
    _ = try vm.expectRaises(mem, vm.eTypeError(), "File.directory?(42)");
}

test "IO#flush hands the stream back, and refuses a closed one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Writes are unbuffered, so what a caller can observe of `flush` is the receiver
    // coming back — from a pipe, from a File, and from the standard streams.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ r, w = IO.pipe
        \\ ok = w.flush.equal?(w) && r.flush.equal?(r) && $stdout.flush.equal?($stdout)
        \\ w.close
        \\ r.close
        \\ ok
    ));

    const ex = try vm.expectRaises(mem, vm.eIOError(),
        \\ r, w = IO.pipe
        \\ w.close
        \\ r.close
        \\ w.flush
    );
    try testing.expectEqualStrings("closed stream", ex.getMessage().?.slice());
}

test "Dir.pwd answers the process's current directory" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const here = cwd(&buf) orelse return error.NoCurrentDirectory;

    // `getcwd` hands back an absolute, symlink-free path, so there is nothing for the
    // Ruby side to normalize — and `getwd` is the same answer under its POSIX name.
    try testing.expectEqualStrings(here, (try vm.evalString(mem, "Dir.pwd")).cast(RString).slice());
    try testing.expectEqualStrings(here, (try vm.evalString(mem, "Dir.getwd")).cast(RString).slice());

    // A fresh unfrozen String per call, as in CRuby, so mutating one answer cannot
    // reach the next.
    try expectInts(&.{ 0, 0 }, try vm.evalString(mem,
        \\out = []
        \\out << (Dir.pwd.equal?(Dir.pwd) ? 1 : 0)
        \\out << (Dir.pwd.frozen? ? 1 : 0)
        \\out
    ));
}

test "realpathWalk steps out of a file with .. and follows symlinks" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("f", "x");
    try scratch.makeDir("d");
    try scratch.symlink("d", "dlink");
    try scratch.symlink("/nonexistent", "abs");
    try scratch.symlink("loop", "loop");

    const Case = struct { rest: []const u8, want: ?[]const u8, err: std.c.E = .SUCCESS };
    const cases = [_]Case{
        .{ .rest = "f/..", .want = "" },
        .{ .rest = "f/../d/./", .want = "/d" },
        .{ .rest = "dlink/../f", .want = "/f" },
        .{ .rest = "dlink", .want = "/d" },
        .{ .rest = "abs", .want = null, .err = .NOENT },
        .{ .rest = "loop", .want = null, .err = .LOOP },
    };
    const root_z = try mem.dupeSentinel(u8, scratch.root, 0);
    defer mem.free(root_z);
    for (cases) |c| {
        var out: [std.fs.max_path_bytes]u8 = undefined;
        // The scratch root may itself sit behind a symlink (`/tmp` on macOS).
        const root_len = std.mem.span(std.c.realpath(root_z, &out).?).len;
        var len = root_len;
        var links: u8 = 0;
        try testing.expectEqual(c.err, realpathWalk(&out, &len, c.rest, &links, true, true));
        if (c.want) |w| try testing.expectEqualStrings(w, out[root_len..len]);
    }
}

test "File.realpath resolves symlinks and `..` through the file system" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("f", "x");
    try scratch.makeDir("d");
    try scratch.symlink("f", "link");
    try scratch.symlink("d", "dlink");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Each source names the scratch root once, as `{s}`, and each answer is a path
    // inside it.
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        // A symlink answers its target, and the target's own path is already real.
        .{ .src = "File.realpath(\"{s}/link\")", .want = "/f" },
        .{ .src = "File.realpath(\"{s}/f\")", .want = "/f" },
        // `..` is walked physically: `dlink` is a link to a directory in the root, so
        // stepping out of it lands back in the root rather than one level above it.
        .{ .src = "File.realpath(\"{s}/dlink/../f\")", .want = "/f" },
        // A relative path resolves against `basedir`.
        .{ .src = "File.realpath(\"link\", \"{s}\")", .want = "/f" },
        // An absolute path ignores `basedir`, the way `expand_path` does.
        .{ .src = "File.realpath(\"{s}/f\", \"/nonexistent\")", .want = "/f" },
    };

    // `inline` so each template stays a comptime format string.
    inline for (cases) |c| {
        const src = try std.fmt.allocPrint(mem, c.src, .{scratch.root});
        defer mem.free(src);
        const want = try std.fmt.allocPrint(mem, "{s}{s}", .{ scratch.root, c.want });
        defer mem.free(want);
        try testing.expectEqualStrings(want, (try vm.evalString(mem, src)).cast(RString).slice());
    }

    // The cwd is the base when no `basedir` is given.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const here = cwd(&buf) orelse return error.NoCurrentDirectory;
    try testing.expectEqualStrings(here, (try vm.evalString(mem, "File.realpath(\".\")")).cast(RString).slice());

    // Every component has to exist, which is what separates `realpath` from
    // `expand_path`; `~` is not expanded, so it is just a missing directory.
    const nope = try scratch.lit("nope");
    defer mem.free(nope);
    const missing = try std.fmt.allocPrint(mem,
        \\[{s}, "", "~"].map do |path|
        \\  File.realpath(path)
        \\rescue SystemCallError => e
        \\  e.class
        \\end.inspect
    , .{nope});
    defer mem.free(missing);
    try testing.expectEqualStrings("[Errno::ENOENT, Errno::ENOENT, Errno::ENOENT]", (try vm.evalString(mem, missing)).cast(RString).slice());
    _ = try vm.expectRaises(mem, vm.eTypeError(), "File.realpath(42)");
}

test "backticks answer the command's stdout" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings("hello\n", (try vm.evalString(mem, "`echo hello`")).cast(RString).slice());
    try testing.expectEqualStrings("hi there\n", (try vm.evalString(mem,
        \\x = "hi"
        \\%x(echo #{x} there)
    )).cast(RString).slice());
    // A failing command still answers what it wrote.
    try testing.expectEqualStrings("out\n", (try vm.evalString(mem, "`echo out; echo err >/dev/null; exit 3`")).cast(RString).slice());
    // Bigger than a pipe buffer, so the read has to park and come back.
    try expectInts(&.{200000}, try vm.evalString(mem, "[`yes | head -c 200000`.size]"));
}

test "backticks set $? to the command's exit status" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings("[\"out\\n\", 3, false, true]", (try vm.evalString(mem,
        \\out = `echo out; exit 3`
        \\st = $?
        \\`true`
        \\[out, st.exitstatus, st.success?, $?.success?].inspect
    )).cast(RString).slice());
}

test "backticks hand the child what ENV holds" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try vm.setEnv("ZRUBY_BACKTICK_TEST", "from-env");
    try testing.expectEqualStrings("from-env\n", (try vm.evalString(mem, "`echo $ZRUBY_BACKTICK_TEST`")).cast(RString).slice());
}

test "other threads keep running while a popen close waits on the child" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The child closes its stdout and keeps running, so the read sees EOF at once and
    // `close` has to wait for the exit. A parked wait leaves the main thread passing
    // for the rest of the second; a `waitpid` that blocked the OS thread would hold it
    // from the first pass until the child exits. Backticks close their pipe the same way.
    const v = try vm.evalString(mem,
        \\t = Thread.new do
        \\  io = IO.popen("exec >&-; sleep 1")
        \\  io.read
        \\  $reaping = true
        \\  io.close
        \\  $done = true
        \\  $?.success?
        \\end
        \\Thread.pass until $reaping
        \\n = 0
        \\until $done
        \\  Thread.pass
        \\  n += 1
        \\end
        \\[n >= 3, t.value, `echo hi`].inspect
    );
    try testing.expectEqualStrings("[true, true, \"hi\\n\"]", v.cast(RString).slice());
}

test "File.file? and File.directory? take a path, anything with to_path, or an open IO" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\o = Object.new
        \\def o.to_path = "/etc/hosts"
        \\[File.file?("/etc/hosts"), File.file?("/etc"), File.file?("/nope"), File.file?(o), File.file?(File.open("/etc/hosts")),
        \\ t { File.file?(nil) }, t { File.file?(1) }, File.directory?("/etc"), File.directory?(File.open("/etc/hosts"))].inspect
    );
    try testing.expectEqualStrings(
        \\[true, false, false, true, true, [TypeError, "no implicit conversion of nil into String"], [TypeError, "no implicit conversion of Integer into String"], true, false]
    , v.cast(RString).slice());
}

test "File.executable? asks access(2), and is false for a missing path" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\o = Object.new
        \\def o.to_path = "/bin/ls"
        \\[File.executable?("/bin/ls"), File.executable?("/etc/hosts"), File.executable?("/nope"), File.executable?("/etc"), File.executable?(o),
        \\ t { File.executable?(nil) }].inspect
    );
    try testing.expectEqualStrings(
        \\[true, false, false, true, true, [TypeError, "no implicit conversion of nil into String"]]
    , v.cast(RString).slice());
}

test "File.exist? is true for anything stat can find, file or directory" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\o = Object.new
        \\def o.to_path = "/etc"
        \\[File.exist?("/etc/hosts"), File.exist?("/etc"), File.exist?("/nope"), File.exist?(o), File.exist?(File.open("/etc/hosts")), t { File.exist?(nil) }].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, false, true, true, [TypeError, "no implicit conversion of nil into String"]]
    , v.cast(RString).slice());
}

test "IO#puts and IO#print write to their receiver, and tty? asks the fd" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\w.puts "a", 1, nil
        \\w.puts
        \\w.print "b", 2
        \\tty = [w.tty?, w.isatty]
        \\w.close
        \\[r.read.bytes, tty, (begin; w.tty?; rescue IOError => e; e.message; end)].inspect
    );
    try testing.expectEqualStrings(
        \\[[97, 10, 49, 10, 10, 10, 98, 50], [false, false], "closed stream"]
    , v.cast(RString).slice());
}

test "IO#<< writes the to_s of its argument and returns the receiver" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\same = (w << "a" << 1 << :b).equal?(w)
        \\w.close
        \\[r.read, same].inspect
    );
    try testing.expectEqualStrings("[\"a1b\", true]", v.cast(RString).slice());
}

test "printf writes the formatted string to $stdout, or to the IO it is given first" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class Sink
        \\  attr_reader :got
        \\  def write(s) = (@got = s)
        \\end
        \\sink = Sink.new
        \\[printf(sink, "%d-%s", 1, :x), sink.got, printf, File.path("a/b")].inspect
    );
    try testing.expectEqualStrings("[nil, \"1-x\", nil, \"a/b\"]", v.cast(RString).slice());
}

test "IO#reopen points the stream at another IO's file and takes its class" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try scratch.lit("f");
    defer mem.free(path);
    const src = try std.fmt.allocPrint(mem,
        \\r, w = IO.pipe
        \\f = File.open({0s}, "w")
        \\f.sync = true
        \\same = w.reopen(f).equal?(w)
        \\w.write "via pipe"
        \\info = [same, w.class, w.sync, w.reopen(w).equal?(w)]
        \\w.close; f.close
        \\g = File.open({0s})
        \\g.close
        \\closed = begin; r.reopen(g); rescue IOError => e; e.message; end
        \\[info, File.read({0s}), closed].inspect
    , .{path});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[[true, File, true, true], \"via pipe\", \"closed stream\"]", out.cast(RString).slice());
}

test "IO#reopen with a path opens it in the stream's own mode unless given one" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("in", "hello");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const in = try scratch.lit("in");
    defer mem.free(in);
    const out_path = try scratch.lit("out");
    defer mem.free(out_path);
    const src = try std.fmt.allocPrint(mem,
        \\r, w = IO.pipe
        \\w.reopen({1s})
        \\w.write "written"
        \\w.close
        \\r.reopen({0s}, "r")
        \\[r.read, r.class, File.read({1s})].inspect
    , .{ in, out_path });
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[\"hello\", IO, \"written\"]", out.cast(RString).slice());
}

test "a standard stream refuses to reopen onto an IO it can't use the same way" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\[
        \\  (begin; $stdin.reopen(w); rescue ArgumentError => e; e.message; end),
        \\  (begin; $stderr.reopen(r); rescue ArgumentError => e; e.message; end),
        \\  (begin; $stdout.reopen(42); rescue TypeError => e; e.message; end),
        \\].inspect
    );
    try testing.expectEqualStrings(
        \\["<STDIN> can't change access mode from \"r\" to \"w\"", "<STDERR> can't change access mode from \"w\" to \"r\"", "no implicit conversion of Integer into String"]
    , v.cast(RString).slice());
}

test "File.open takes File::Constants flags and a perm, and File.unlink removes the file" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try scratch.lit("made");
    defer mem.free(path);
    const src = try std.fmt.allocPrint(mem,
        \\f = File.open({0s}, File::WRONLY | File::CREAT | File::EXCL, 0o600)
        \\f.write "x"
        \\f.close
        \\again = begin; File.open({0s}, IO::WRONLY | IO::CREAT | IO::EXCL); rescue Errno::EEXIST; :eexist; end
        \\mode = File.stat({0s}).mode & 0o777
        \\missing = begin; File.delete("/nonexistent/zruby"); rescue Errno::ENOENT => e; e.message; end
        \\[again, mode, File.read({0s}), File.unlink({0s}), File.exist?({0s}), missing].inspect
    , .{path});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings(
        "[:eexist, 384, \"x\", 1, false, \"No such file or directory @ apply2files - /nonexistent/zruby\"]",
        out.cast(RString).slice(),
    );
}

test "an IO with a named external encoding reads UTF-8 and writes that encoding" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try scratch.lit("sjis");
    defer mem.free(path);
    const src = try std.fmt.allocPrint(mem,
        \\File.open({0s}, "w:Shift_JIS") {{ |f| f.write "あ\n"; f.puts "い" }}
        \\raw = File.open({0s}, "rb") {{ |f| f.read }}
        \\line = File.open({0s}, "r:Shift_JIS") {{ |f| f.gets }}
        \\chars = File.open({0s}, "r:Shift_JIS") {{ |f| [f.getc, f.ungetc("う"), f.read] }}
        \\set = File.open({0s}) {{ |f| f.set_encoding("Shift_JIS"); [f.external_encoding, f.read] }}
        \\[raw.bytes, raw.encoding, line, line.encoding, chars, set].inspect
    , .{path});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings(
        "[[130, 160, 10, 130, 162, 10], #<Encoding:BINARY (ASCII-8BIT)>, \"あ\\n\", #<Encoding:UTF-8>, [\"あ\", nil, \"う\\nい\\n\"], [#<Encoding:Shift_JIS>, \"あ\\nい\\n\"]]",
        out.cast(RString).slice(),
    );
}

test "File.readable?, writable? and executable? ask access(2) about the path" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    try scratch.write("plain", "");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const plain = try scratch.lit("plain");
    defer mem.free(plain);
    const dir = try scratch.lit("");
    defer mem.free(dir);
    const src = try std.fmt.allocPrint(mem,
        \\[File.readable?({0s}), File.writable?({0s}), File.executable?({0s}),
        \\ File.writable?({1s}), File.readable?("/nonexistent/zruby")].inspect
    , .{ plain, dir });
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[true, true, false, true, false]", out.cast(RString).slice());
}

test "IO#fileno returns the descriptor and dup gets a fresh one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\d = r.dup
        \\res = [STDIN.fileno, STDOUT.to_i, r.fileno == d.fileno, d.fileno > w.fileno]
        \\r.close
        \\res.inspect
    );
    try testing.expectEqualStrings("[0, 1, false, true]", out.cast(RString).slice());

    const closed = try vm.expectRaises(mem, vm.eIOError(), "r, w = IO.pipe; r.close; r.fileno");
    try testing.expectEqualStrings("closed stream", closed.getMessage().?.slice());
}

test "IO#read with a length returns up to that many binary bytes, and nil at EOF" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\w.write "abc"
        \\a = r.read(1)
        \\b = r.read(1)
        \\w.close
        \\c = r.read(5)
        \\[a, b, b.encoding, c, r.read(1), r.read, r.read(0)].inspect
    );
    try testing.expectEqualStrings("[\"a\", \"b\", #<Encoding:BINARY (ASCII-8BIT)>, \"c\", nil, \"\", \"\"]", out.cast(RString).slice());

    const neg = try vm.expectRaises(mem, vm.eArgumentError(), "r, w = IO.pipe; r.read(-1)");
    try testing.expectEqualStrings("negative length -1 given", neg.getMessage().?.slice());
    const bad = try vm.expectRaises(mem, vm.eTypeError(), "r, w = IO.pipe; r.read('1')");
    try testing.expectEqualStrings("no implicit conversion of String into Integer", bad.getMessage().?.slice());
}

test "IO#read with a length parks until the bytes arrive" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\t = Thread.new { r.read(4) }
        \\Thread.pass
        \\status = t.status
        \\w.write "ab"
        \\RubyVM::TestSupport.settle
        \\still = t.alive?
        \\w.write "cd"
        \\[status, still, t.value].inspect
    );
    try testing.expectEqualStrings("[\"sleep\", true, \"abcd\"]", out.cast(RString).slice());
}

test "IO#timeout raises IO::TimeoutError from blocking reads and carries over to dup" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\errs = [Float::NAN, Float::INFINITY, -Float::INFINITY, -1, 1e30, 1 << 100, -(1 << 100), -(1r/2), "1"].map do |v|
        \\  begin; r.timeout = v; rescue => e; e.class; end
        \\end
        \\wait_inf = begin; w.wait_writable(Float::INFINITY); rescue => e; e.class; end
        \\wait_rat = w.wait_writable(1r/50) == w
        \\sel_inf = IO.select([], [w], [], Float::INFINITY) == [[], [w], []]
        \\r.timeout = 1r/50
        \\reads = [-> { r.read(1) }, -> { r.gets }, -> { r.getc }, -> { r.dup.read(1) }].map do |blk|
        \\  begin; blk.call; rescue IO::TimeoutError => e; e.message; end
        \\end
        \\copy = r.dup.timeout
        \\r2, w2 = IO.pipe
        \\r.reopen(r2)
        \\reopen_timeout = [r.timeout, (begin; r.read(1); rescue => e; e.class; end)]
        \\r.nonblock = false
        \\nb_false = [
        \\  (begin; r.read(1); rescue => e; e.class; end),
        \\  (begin; r.gets; rescue => e; e.class; end),
        \\  (begin; r.eof?; rescue => e; e.class; end),
        \\]
        \\r.timeout = nil
        \\eof_t = Thread.new { r.eof? }
        \\Thread.pass
        \\w2 << "ok\n"
        \\eof_false = eof_t.value
        \\line = r.gets
        \\[r, w, r2, w2].each(&:close)
        \\[errs, wait_inf, wait_rat, sel_inf, reads.uniq, copy, reopen_timeout, nb_false.uniq, eof_false, line].inspect
    );
    try testing.expectEqualStrings(
        "[[RangeError, RangeError, ArgumentError, ArgumentError, RangeError, RangeError, RangeError, ArgumentError, TypeError], RangeError, true, true, [\"Blocking operation timed out!\"], (1/50), [(1/50), IO::TimeoutError], [IO::TimeoutError], false, \"ok\\n\"]",
        out.cast(RString).slice(),
    );
}

test "IO.sysopen returns a file descriptor and IO.for_fd wraps it" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try scratch.lit("sysopen.txt");
    defer mem.free(path);
    const src = try std.fmt.allocPrint(mem,
        \\fd = IO.sysopen({0s}, "w", 0o600)
        \\io = IO.for_fd(fd, "w")
        \\io.write("hello")
        \\io.close
        \\[fd.is_a?(Integer), fd > 2, File.read({0s})].inspect
    , .{path});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[true, true, \"hello\"]", out.cast(RString).slice());
}

test "IO.popen runs a command, tracks pid, sets $? on close, and supports r+" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r = IO.popen("echo hi")
        \\pid = r.pid
        \\body = r.read
        \\r.close
        \\s1 = $?.exitstatus
        \\rw = IO.popen(["/bin/cat"], "r+")
        \\rw.write("ping")
        \\got = rw.read(4)
        \\rw.close
        \\e = IO.popen({"FOO" => "bar"}, ["/bin/sh", "-c", "echo $FOO"], &:read)
        \\[pid.is_a?(Integer), body, s1, got, e].inspect
    );
    try testing.expectEqualStrings("[true, \"hi\\n\", 0, \"ping\", \"bar\\n\"]", out.cast(RString).slice());
}

test "system returns true, false, or nil and sets $?" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\ok = system("true")
        \\bad = system("exit 3")
        \\code = $?.exitstatus
        \\missing = system("nonexistent_zruby_cmd")
        \\pair = system(["true", "argv0"])
        \\shell = system({"FOO" => "1"}, "test \"$FOO\" = 1")
        \\raised = begin; system("false", exception: true); rescue => e; e.message; end
        \\[ok, bad, code, missing, pair, shell, raised].inspect
    );
    try testing.expectEqualStrings("[true, false, 3, nil, true, true, \"Command failed with exit 1: false\"]", out.cast(RString).slice());
}

test "fsync, ioctl, and fcntl F_SETLKW run through the blocking pool" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try scratch.lit("lock_fsync.txt");
    defer mem.free(path);

    var wrlck = std.mem.zeroes(std.c.Flock);
    wrlck.type = std.c.F.WRLCK;
    wrlck.whence = std.c.SEEK.SET;
    var unlck = std.mem.zeroes(std.c.Flock);
    unlck.type = std.c.F.UNLCK;
    unlck.whence = std.c.SEEK.SET;
    const wrlck_bytes = std.mem.asBytes(&wrlck);
    const unlck_bytes = std.mem.asBytes(&unlck);

    var wrlck_hex: [wrlck_bytes.len * 2]u8 = undefined;
    var unlck_hex: [unlck_bytes.len * 2]u8 = undefined;
    for (wrlck_bytes, 0..) |b, i| _ = std.fmt.bufPrint(wrlck_hex[i * 2 ..][0..2], "{x:0>2}", .{b}) catch unreachable;
    for (unlck_bytes, 0..) |b, i| _ = std.fmt.bufPrint(unlck_hex[i * 2 ..][0..2], "{x:0>2}", .{b}) catch unreachable;

    const fionread: u64 = if (@hasDecl(std.c.T, "FIONREAD")) std.c.T.FIONREAD else 0x4004667f;
    const src = try std.fmt.allocPrint(mem,
        \\require "fcntl"
        \\wrlck = ["{s}"].pack("H*")
        \\unlck = ["{s}"].pack("H*")
        \\File.write({s}, "data")
        \\
        \\r, w = IO.pipe
        \\w.write("abcd")
        \\buf = "\0\0\0\0".b
        \\t_io = Thread.new do
        \\  f = File.open({s}, "r+")
        \\  fsync_rc = f.fsync
        \\  f.close
        \\  ioctl_rc = r.ioctl({d}, buf)
        \\  [fsync_rc, ioctl_rc, buf.unpack1("i")]
        \\end
        \\io_res = t_io.value
        \\r.close
        \\w.close
        \\
        \\ready_r, ready_w = IO.pipe
        \\rel_r, rel_w = IO.pipe
        \\child = Process.fork do
        \\  ready_r.close
        \\  rel_w.close
        \\  cf = File.open({s}, "r+")
        \\  cf.fcntl(Fcntl::F_SETLKW, wrlck)
        \\  ready_w.write("L")
        \\  ready_w.close
        \\  rel_r.read
        \\  cf.fcntl(Fcntl::F_SETLKW, unlck)
        \\  cf.close
        \\  exit! 0
        \\end
        \\ready_w.close
        \\rel_r.close
        \\ready_r.read(1)
        \\ready_r.close
        \\
        \\pf = File.open({s}, "r+")
        \\locker = Thread.new {{ pf.fcntl(Fcntl::F_SETLKW, wrlck) }}
        \\Thread.pass
        \\other_ran = true
        \\rel_w.close
        \\lock_rc = locker.value
        \\pf.fcntl(Fcntl::F_SETLKW, unlck)
        \\pf.close
        \\Process.waitpid(child)
        \\
        \\[io_res, other_ran, lock_rc].inspect
    , .{ wrlck_hex, unlck_hex, path, path, fionread, path, path });
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[[0, 0, 4], true, 0]", out.cast(RString).slice());
}

test "IO.select returns an IO with buffered input without waiting" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\w << "a\nb\n"
        \\r.gets
        \\out = [IO.select([r], [w], nil, 0).map(&:size)]
        \\r.gets
        \\out << IO.select([r], nil, nil, 0)
        \\r.ungetc("x")
        \\out << IO.select([r, r], nil, nil).map(&:size)
        \\out.inspect
    );
    try testing.expectEqualStrings("[[1, 1, 0], nil, [2, 0, 0]]", v.cast(RString).slice());
}

test "IO#wait returns the ready events, or the IO in its older forms" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\out = [r.wait(IO::READABLE, 0), r.wait(0), w.wait(IO::READABLE | IO::WRITABLE, 0), w.wait(:w).equal?(w)]
        \\w << "x"
        \\out += [r.wait(IO::READABLE | IO::PRIORITY, 0), r.wait(:read, 0).equal?(r), r.wait_priority(0), IO.select(nil, nil, [r], 0)]
        \\r.read(1)
        \\r.ungetc("z")
        \\out += [r.wait_readable(0), r.wait(IO::READABLE | IO::WRITABLE, 0)]
        \\out << (r.wait(:x) rescue $!.message)
        \\out.inspect
    );
    try testing.expectEqualStrings("[nil, nil, 4, true, 1, true, nil, nil, true, 1, \"unsupported mode: x\"]", v.cast(RString).slice());
}
