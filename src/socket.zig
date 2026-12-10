const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const io = @import("io.zig");
const RIO = io.RIO;
const errno = @import("errno.zig");
const Job = @import("blocking.zig").Job;

const E = std.c.E;

fn setCloexec(fd: i32) !void {
    if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0) return error.FcntlFailed;
}

pub fn makeNonblockCloexec(fd: i32) !void {
    try io.setNonblock(fd);
    try setCloexec(fd);
}

fn createSocketFd(rt: *Runtime, domain: c_uint, sock_type: c_uint, protocol: c_uint) Error!i32 {
    const extra: c_uint = if (builtin.os.tag == .linux) std.c.SOCK.NONBLOCK | std.c.SOCK.CLOEXEC else 0;
    var attempt: u8 = 0;
    while (true) {
        const fd = std.c.socket(domain, sock_type | extra, protocol);
        if (fd >= 0) {
            if (builtin.os.tag != .linux) {
                makeNonblockCloexec(fd) catch {
                    _ = std.c.close(fd);
                    return rt.raiseWith(rt.eIOError, "failed to configure socket");
                };
            }
            return fd;
        }
        const e = errno.last();
        if ((e == .MFILE or e == .NFILE) and attempt < 3) {
            attempt += 1;
            rt.gcForFd();
            continue;
        }
        return errno.raise(rt, e, "socket(2)", null);
    }
}

fn intArg(rt: *Runtime, v: Value) Error!i64 {
    if (!v.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(v)});
    return v.toInt();
}

fn cIntArg(rt: *Runtime, v: Value) Error!c_int {
    const n = try intArg(rt, v);
    return std.math.cast(c_int, n) orelse rt.raiseWith(rt.eRangeError, "integer out of range");
}

fn cUintArg(rt: *Runtime, v: Value) Error!c_uint {
    const n = try intArg(rt, v);
    return std.math.cast(c_uint, n) orelse rt.raiseWith(rt.eRangeError, "integer out of range");
}

const min_sockaddr_len: usize = @offsetOf(std.c.sockaddr, "family") + @sizeOf(std.c.sa_family_t);

fn unixSockaddrPath(un: *const std.c.sockaddr.un, bytes_len: usize) []const u8 {
    const path_off = @offsetOf(std.c.sockaddr.un, "path");
    if (bytes_len <= path_off) return "";
    const max_len = @min(bytes_len - path_off, un.path.len);
    return std.mem.trimEnd(u8, un.path[0..max_len], "\x00");
}

fn portString(rt: *Runtime, port_val: Value, buf: *[32]u8, flags_ptr: ?*std.c.AI) Error!?[*:0]const u8 {
    if (port_val.isNil()) return null;
    if (port_val.isFixnum()) {
        const p = port_val.toInt();
        const s = std.fmt.bufPrint(buf, "{d}\x00", .{p}) catch
            return rt.raiseWith(rt.eArgumentError, "service name too long");
        if (flags_ptr) |f| f.NUMERICSERV = true;
        return @ptrCast(s.ptr);
    }
    if (port_val.isString()) {
        const s = port_val.cast(RString).slice();
        if (std.mem.indexOfScalar(u8, s, 0) != null) return rt.raiseWith(rt.eArgumentError, "string contains null byte");
        if (s.len >= buf.len) return rt.raiseWith(rt.eArgumentError, "service name too long");
        @memcpy(buf[0..s.len], s);
        buf[s.len] = 0;
        return @ptrCast(buf);
    }
    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(port_val)});
}

fn hostString(rt: *Runtime, host_val: Value, buf: *[256]u8, flags_ptr: ?*std.c.AI) Error!?[*:0]const u8 {
    if (host_val.isNil()) return null;
    if (host_val.isFixnum()) {
        const n = host_val.toInt();
        const ip: u32 = @truncate(@as(u64, @bitCast(n)));
        const s = std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}\x00", .{
            (ip >> 24) & 0xff,
            (ip >> 16) & 0xff,
            (ip >> 8) & 0xff,
            ip & 0xff,
        }) catch unreachable;
        if (flags_ptr) |f| f.NUMERICHOST = true;
        return @ptrCast(s.ptr);
    }
    if (!host_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(host_val)});
    }
    const s = host_val.cast(RString).slice();
    if (std.mem.indexOfScalar(u8, s, 0) != null) return rt.raiseWith(rt.eArgumentError, "string contains null byte");
    if (s.len == 0 or std.mem.eql(u8, s, "<any>")) {
        const any = "0.0.0.0\x00";
        @memcpy(buf[0..any.len], any);
        if (flags_ptr) |f| f.NUMERICHOST = true;
        return @ptrCast(buf);
    }
    if (std.mem.eql(u8, s, "<broadcast>")) {
        const bcast = "255.255.255.255\x00";
        @memcpy(buf[0..bcast.len], bcast);
        if (flags_ptr) |f| f.NUMERICHOST = true;
        return @ptrCast(buf);
    }
    if (s.len >= buf.len) return rt.raiseWith(rt.eArgumentError, "hostname too long");
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return @ptrCast(buf);
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

fn parseNumericPort(service: ?[*:0]const u8) ?u16 {
    const s_ptr = service orelse return 0;
    const s = std.mem.span(s_ptr);
    if (s.len == 0) return 0;
    if (!isAllDigits(s)) return null;
    return std.fmt.parseInt(u16, s, 10) catch null;
}

fn pushAddrinfoEntry(
    rt: *Runtime,
    out: anytype,
    family: i64,
    socktype: i64,
    protocol: i64,
    sa_bytes: []const u8,
    canonname: ?[]const u8,
) Error!void {
    const scope = rt.newScope();
    defer scope.release();
    const sa_h = scope.holdRef(try rt.newStringIn(sa_bytes, .ascii_8bit));
    const canon_h = scope.holdRef(if (canonname) |cn| blk: {
        const sv = try rt.newString(cn);
        sv.freeze();
        break :blk sv;
    } else Value.qnil);
    const entry_h = scope.hold(RArray, try RArray.init(rt, 5, rt.cArray));
    entry_h.ptr().pushPresized(rt.heap, Value.fromInt(family));
    entry_h.ptr().pushPresized(rt.heap, Value.fromInt(socktype));
    entry_h.ptr().pushPresized(rt.heap, Value.fromInt(protocol));
    entry_h.ptr().pushPresized(rt.heap, sa_h.get());
    entry_h.ptr().pushPresized(rt.heap, canon_h.get());
    try out.ptr().push(rt, entry_h.get());
}

/// Heap-allocated and detachable: it owns copies of its strings, and frees whatever
/// it resolved if nobody takes it.
const AddrInfoJob = struct {
    job: Job = .{ .run = run, .destroy = destroy },
    node_buf: [256]u8 = undefined,
    service_buf: [32]u8 = undefined,
    node: ?[*:0]const u8 = null,
    service: ?[*:0]const u8 = null,
    hints: std.c.addrinfo,
    res: ?*std.c.addrinfo = null,
    err: std.c.EAI = @enumFromInt(0),
    ran: bool = false,

    fn create(node: ?[*:0]const u8, service: ?[*:0]const u8, hints: std.c.addrinfo) Error!*AddrInfoJob {
        const self = try std.heap.c_allocator.create(AddrInfoJob);
        self.* = .{ .hints = hints };
        if (node) |n| self.node = copyZ(&self.node_buf, std.mem.span(n));
        if (service) |sv| self.service = copyZ(&self.service_buf, std.mem.span(sv));
        return self;
    }

    fn copyZ(buf: []u8, s: []const u8) [*:0]const u8 {
        @memcpy(buf[0..s.len], s);
        buf[s.len] = 0;
        return @ptrCast(buf.ptr);
    }

    fn destroy(j: *Job) void {
        const self: *AddrInfoJob = @fieldParentPtr("job", j);
        if (self.res) |r| std.c.freeaddrinfo(r);
        std.heap.c_allocator.destroy(self);
    }

    fn run(j: *Job) void {
        const self: *AddrInfoJob = @fieldParentPtr("job", j);
        self.err = std.c.getaddrinfo(self.node, self.service, &self.hints, &self.res);
        self.ran = true;
    }
};

fn resolveAddrInfo(
    rt: *Runtime,
    node: ?[*:0]const u8,
    service: ?[*:0]const u8,
    hints: std.c.addrinfo,
) Error!*std.c.addrinfo {
    while (true) {
        try rt.checkThreadInterrupt(true);
        const job = try AddrInfoJob.create(node, service, hints);
        if (!rt.scheduler.runBlockingDns(&job.job)) {
            try rt.checkInterruptsBlocking();
            continue;
        }
        defer AddrInfoJob.destroy(&job.job);
        try rt.checkInterruptsBlocking();
        if (!job.ran) continue;

        if (@intFromEnum(job.err) != 0) {
            const msg = std.mem.span(std.c.gai_strerror(job.err));
            return raiseResolutionError(rt, job.err, msg);
        }
        const res = job.res orelse return raiseSocketError(rt, "getaddrinfo returned no addresses");
        job.res = null;
        return res;
    }
}

pub fn builtinSocketGetaddrinfo(
    rt: *Runtime,
    _: Value,
    host_val: Value,
    port_val: Value,
    family_val: Value,
    socktype_val: Value,
    protocol_val: Value,
    flags_val: Value,
    socktype_hack_val: Value,
) Error!Value {
    var host_buf: [256]u8 = undefined;
    var port_buf: [32]u8 = undefined;
    var hints = std.mem.zeroes(std.c.addrinfo);
    if (!family_val.isNil()) hints.family = try cIntArg(rt, family_val);
    if (!socktype_val.isNil()) hints.socktype = try cIntArg(rt, socktype_val);
    if (!protocol_val.isNil()) hints.protocol = try cIntArg(rt, protocol_val);
    if (!flags_val.isNil()) hints.flags = @bitCast(try cIntArg(rt, flags_val));

    const node = try hostString(rt, host_val, &host_buf, &hints.flags);
    const service = try portString(rt, port_val, &port_buf, &hints.flags);

    if (socktype_hack_val.isTruthy() and hints.socktype == 0) {
        if (service) |sv| {
            if (isAllDigits(std.mem.span(sv))) {
                hints.socktype = std.c.SOCK.DGRAM;
            }
        }
    }

    const scope = rt.newScope();
    defer scope.release();

    // Fast path for numeric IP + numeric/empty port, avoiding DNS worker threads and
    // allowing SOCK_RAW with any IPPROTO.
    if (node != null and !hints.flags.CANONNAME) {
        if (parseNumericPort(service)) |port| {
            const node_slice = std.mem.span(node.?);
            const entries = [_]struct { socktype: i32, protocol: i32 }{
                .{ .socktype = std.c.SOCK.STREAM, .protocol = std.c.IPPROTO.TCP },
                .{ .socktype = std.c.SOCK.DGRAM, .protocol = std.c.IPPROTO.UDP },
                .{ .socktype = std.c.SOCK.RAW, .protocol = 0 },
            };
            const out = scope.hold(RArray, try RArray.init(rt, 3, rt.cArray));
            var matched = false;
            if (hints.family == std.c.AF.UNSPEC or hints.family == std.c.AF.INET6) {
                if (std.Io.net.Ip6Address.parse(node_slice, port)) |ip6| {
                    var sa6 = std.mem.zeroes(std.c.sockaddr.in6);
                    if (@hasField(std.c.sockaddr.in6, "len")) sa6.len = @sizeOf(std.c.sockaddr.in6);
                    sa6.family = std.c.AF.INET6;
                    sa6.port = std.mem.nativeToBig(u16, port);
                    sa6.addr = ip6.bytes;
                    for (entries) |e| {
                        if ((hints.socktype == 0 or hints.socktype == e.socktype) and
                            (hints.protocol == 0 or e.protocol == 0 or hints.protocol == e.protocol))
                        {
                            const proto: i64 = if (hints.protocol != 0) hints.protocol else e.protocol;
                            try pushAddrinfoEntry(rt, out, std.c.AF.INET6, e.socktype, proto, std.mem.asBytes(&sa6), null);
                            matched = true;
                        }
                    }
                } else |_| {}
            }
            if (!matched and (hints.family == std.c.AF.UNSPEC or hints.family == std.c.AF.INET)) {
                if (std.Io.net.Ip4Address.parse(node_slice, port)) |ip4| {
                    var sa4 = std.mem.zeroes(std.c.sockaddr.in);
                    if (@hasField(std.c.sockaddr.in, "len")) sa4.len = @sizeOf(std.c.sockaddr.in);
                    sa4.family = std.c.AF.INET;
                    sa4.port = std.mem.nativeToBig(u16, port);
                    sa4.addr = @bitCast(ip4.bytes);
                    for (entries) |e| {
                        if ((hints.socktype == 0 or hints.socktype == e.socktype) and
                            (hints.protocol == 0 or e.protocol == 0 or hints.protocol == e.protocol))
                        {
                            const proto: i64 = if (hints.protocol != 0) hints.protocol else e.protocol;
                            try pushAddrinfoEntry(rt, out, std.c.AF.INET, e.socktype, proto, std.mem.asBytes(&sa4), null);
                            matched = true;
                        }
                    }
                } else |_| {}
            }
            if (matched) return out.get();
        }
    }

    const res = try resolveAddrInfo(rt, node, service, hints);
    defer std.c.freeaddrinfo(res);

    const out = scope.hold(RArray, try RArray.init(rt, 4, rt.cArray));
    var cur: ?*std.c.addrinfo = res;
    while (cur) |ai| : (cur = ai.next) {
        const addr = ai.addr orelse continue;
        const sa_bytes: [*]const u8 = @ptrCast(addr);
        const canon: ?[]const u8 = if (ai.canonname) |cn| std.mem.span(cn) else null;
        try pushAddrinfoEntry(rt, out, @intCast(ai.family), @intCast(ai.socktype), @intCast(ai.protocol), sa_bytes[0..ai.addrlen], canon);
    }
    return out.get();
}

pub fn builtinSocketGetnameinfo(rt: *Runtime, sa_val: Value, flags_val: Value) Error!Value {
    if (!sa_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(sa_val)});
    }
    const bytes = sa_val.cast(RString).slice();
    if (bytes.len == 0 or bytes.len > @sizeOf(std.c.sockaddr.storage)) {
        return rt.raiseWith(rt.eTypeError, "sockaddr size differs");
    }
    var storage = std.mem.zeroes(std.c.sockaddr.storage);
    const dst: [*]u8 = @ptrCast(&storage);
    @memcpy(dst[0..bytes.len], bytes);

    const flags: std.c.NI = @bitCast(try cIntArg(rt, flags_val));
    const sa: *std.c.sockaddr = @ptrCast(&storage);
    var len: std.c.socklen_t = @intCast(bytes.len);
    // BSD netmask sockaddrs can omit trailing zero bytes; zero-pad to full struct length.
    if (bytes.len >= @offsetOf(std.c.sockaddr, "family") + @sizeOf(std.c.sa_family_t)) {
        if (sa.family == std.c.AF.INET and bytes.len < @sizeOf(std.c.sockaddr.in)) {
            len = @sizeOf(std.c.sockaddr.in);
            if (@hasField(std.c.sockaddr, "len")) sa.len = @intCast(len);
        } else if (sa.family == std.c.AF.INET6 and bytes.len < @sizeOf(std.c.sockaddr.in6)) {
            len = @sizeOf(std.c.sockaddr.in6);
            if (@hasField(std.c.sockaddr, "len")) sa.len = @intCast(len);
        }
    }

    var host_buf: [1025]u8 = undefined;
    var serv_buf: [32]u8 = undefined;
    var host_len: usize = 0;
    var serv_len: usize = 0;

    if (flags.NUMERICHOST and flags.NUMERICSERV) {
        var job: NameInfoJob = .init(sa, len, flags);
        NameInfoJob.run(&job.job);
        if (@intFromEnum(job.err) != 0) {
            return raiseResolutionError(rt, job.err, std.mem.span(std.c.gai_strerror(job.err)));
        }
        const h = std.mem.sliceTo(&job.host, 0);
        const sv = std.mem.sliceTo(&job.serv, 0);
        @memcpy(host_buf[0..h.len], h);
        @memcpy(serv_buf[0..sv.len], sv);
        host_len = h.len;
        serv_len = sv.len;
    } else {
        while (true) {
            try rt.checkThreadInterrupt(true);
            const job = try NameInfoJob.create(sa, len, flags);
            if (!rt.scheduler.runBlockingDns(&job.job)) {
                try rt.checkInterruptsBlocking();
                continue;
            }
            defer NameInfoJob.destroy(&job.job);
            try rt.checkInterruptsBlocking();
            if (!job.ran) continue;
            if (@intFromEnum(job.err) != 0) {
                return raiseResolutionError(rt, job.err, std.mem.span(std.c.gai_strerror(job.err)));
            }
            const h = std.mem.sliceTo(&job.host, 0);
            const sv = std.mem.sliceTo(&job.serv, 0);
            @memcpy(host_buf[0..h.len], h);
            @memcpy(serv_buf[0..sv.len], sv);
            host_len = h.len;
            serv_len = sv.len;
            break;
        }
    }

    const scope = rt.newScope();
    defer scope.release();
    const host_v = scope.holdRef(try rt.newString(host_buf[0..host_len]));
    const serv_v = scope.holdRef(try rt.newString(serv_buf[0..serv_len]));
    const ary = try rt.newArray(2);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, host_v.get());
    a.pushPresized(rt.heap, serv_v.get());
    return ary;
}

pub fn builtinSocketSockname(rt: *Runtime, recv: Value, peer_val: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    var storage: std.c.sockaddr.storage = undefined;
    var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
    const is_peer = peer_val.isTruthy();
    const rc = if (is_peer)
        std.c.getpeername(rio.fd, @ptrCast(&storage), &len)
    else
        std.c.getsockname(rio.fd, @ptrCast(&storage), &len);
    if (rc < 0) {
        return errno.raise(rt, errno.last(), if (is_peer) "getpeername(2)" else "getsockname(2)", null);
    }
    const clamped: usize = @min(@as(usize, @intCast(len)), @sizeOf(std.c.sockaddr.storage));
    const ptr: [*]const u8 = @ptrCast(&storage);
    return rt.newStringIn(ptr[0..clamped], .ascii_8bit);
}

pub fn builtinSocketSockaddrInfo(rt: *Runtime, sa_val: Value) Error!Value {
    if (!sa_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(sa_val)});
    }
    const bytes = sa_val.cast(RString).slice();
    const family_end = @offsetOf(std.c.sockaddr, "family") + @sizeOf(std.c.sa_family_t);

    const scope = rt.newScope();
    defer scope.release();

    if (bytes.len < family_end) {
        const ary = try rt.newArray(4);
        const a = ary.cast(RArray);
        a.pushPresized(rt.heap, Value.fromInt(std.c.AF.UNSPEC));
        a.pushPresized(rt.heap, Value.qnil);
        a.pushPresized(rt.heap, Value.qnil);
        a.pushPresized(rt.heap, Value.fromInt(0));
        return ary;
    }

    var storage = std.mem.zeroes(std.c.sockaddr.storage);
    const n = @min(bytes.len, @sizeOf(std.c.sockaddr.storage));
    const dst: [*]u8 = @ptrCast(&storage);
    @memcpy(dst[0..n], bytes[0..n]);
    const sa: *const std.c.sockaddr = @ptrCast(&storage);
    const af: i64 = @intCast(sa.family);

    var port_v: Value = Value.qnil;
    const data_h = scope.holdRef(Value.qnil);
    var expected_len: i64 = 0;

    switch (sa.family) {
        std.c.AF.INET => {
            expected_len = @sizeOf(std.c.sockaddr.in);
            const in: *const std.c.sockaddr.in = @ptrCast(&storage);
            const port_end = @offsetOf(std.c.sockaddr.in, "port") + @sizeOf(std.c.in_port_t);
            if (bytes.len >= port_end) {
                port_v = Value.fromInt(@intCast(std.mem.bigToNative(u16, in.port)));
            }
            const addr_off = @offsetOf(std.c.sockaddr.in, "addr");
            if (bytes.len > addr_off) {
                const avail = @min(bytes.len - addr_off, 4);
                const addr_bytes = std.mem.asBytes(&in.addr);
                data_h.set(try rt.newStringIn(addr_bytes[0..avail], .ascii_8bit));
            }
        },
        std.c.AF.INET6 => {
            expected_len = @sizeOf(std.c.sockaddr.in6);
            const in6: *const std.c.sockaddr.in6 = @ptrCast(&storage);
            const port_end = @offsetOf(std.c.sockaddr.in6, "port") + @sizeOf(std.c.in_port_t);
            if (bytes.len >= port_end) {
                port_v = Value.fromInt(@intCast(std.mem.bigToNative(u16, in6.port)));
            }
            if (bytes.len >= @sizeOf(std.c.sockaddr.in6)) {
                data_h.set(try rt.newStringIn(&in6.addr, .ascii_8bit));
            }
        },
        std.c.AF.UNIX => {
            const un: *const std.c.sockaddr.un = @ptrCast(&storage);
            expected_len = un.path.len;
            const path_off = @offsetOf(std.c.sockaddr.un, "path");
            if (bytes.len >= path_off) {
                data_h.set(try rt.newString(unixSockaddrPath(un, bytes.len)));
            }
        },
        else => {},
    }

    const ary = try rt.newArray(4);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, Value.fromInt(af));
    a.pushPresized(rt.heap, port_v);
    a.pushPresized(rt.heap, data_h.get());
    a.pushPresized(rt.heap, Value.fromInt(expected_len));
    return ary;
}

fn raiseSocketError(rt: *Runtime, msg: []const u8) Error {
    const scope = rt.newScope();
    defer scope.release();
    const err_id = try rt.intern("SocketError");
    const cls = scope.holdRef(rt.cObject.cast(RClass).constGet(err_id) orelse rt.eStandardError);
    const s = scope.holdRef(try rt.newString(msg));
    const new_id = try rt.intern("new");
    const exc = try rt.funcall(cls.get(), new_id, &.{s.get()});
    return rt.raiseException(exc);
}

fn raiseResolutionError(rt: *Runtime, err: std.c.EAI, msg: []const u8) Error {
    const scope = rt.newScope();
    defer scope.release();
    const sock_id = try rt.intern("Socket");
    const sock_h = scope.holdRef(rt.cObject.cast(RClass).constGet(sock_id) orelse Value.qnil);
    const res_id = try rt.intern("ResolutionError");
    const res_cls = if (!sock_h.get().isNil()) sock_h.get().cast(RClass).constGet(res_id) else null;
    const err_id = try rt.intern("SocketError");
    const cls = scope.holdRef(res_cls orelse rt.cObject.cast(RClass).constGet(err_id) orelse rt.eStandardError);
    const s = scope.holdRef(try rt.newString(msg));
    const code = Value.fromInt(@intCast(@intFromEnum(err)));
    const new_id = try rt.intern("new");
    const exc = try rt.funcall(cls.get(), new_id, &.{ s.get(), code });
    return rt.raiseException(exc);
}

const RClass = @import("class.zig").RClass;

/// Detachable when heap-allocated through `create`: it owns a copy of the address.
const NameInfoJob = struct {
    job: Job = .{ .run = run },
    addr: std.c.sockaddr.storage = undefined,
    addrlen: std.c.socklen_t,
    host: [1025]u8 = undefined,
    serv: [32]u8 = undefined,
    flags: std.c.NI,
    err: std.c.EAI = @enumFromInt(0),
    ran: bool = false,

    fn init(sa: *const std.c.sockaddr, len: std.c.socklen_t, flags: std.c.NI) NameInfoJob {
        var self: NameInfoJob = .{ .addrlen = len, .flags = flags };
        const n = @min(@as(usize, @intCast(len)), @sizeOf(std.c.sockaddr.storage));
        @memcpy(std.mem.asBytes(&self.addr)[0..n], @as([*]const u8, @ptrCast(sa))[0..n]);
        return self;
    }

    fn create(sa: *const std.c.sockaddr, len: std.c.socklen_t, flags: std.c.NI) Error!*NameInfoJob {
        const self = try std.heap.c_allocator.create(NameInfoJob);
        self.* = .init(sa, len, flags);
        self.job.destroy = destroy;
        return self;
    }

    fn destroy(j: *Job) void {
        std.heap.c_allocator.destroy(@as(*NameInfoJob, @fieldParentPtr("job", j)));
    }

    fn run(j: *Job) void {
        const self: *NameInfoJob = @fieldParentPtr("job", j);
        self.err = std.c.getnameinfo(
            @ptrCast(&self.addr),
            self.addrlen,
            &self.host,
            self.host.len,
            &self.serv,
            self.serv.len,
            self.flags,
        );
        self.ran = true;
    }
};

fn formatIpAddrArray(
    rt: *Runtime,
    sa: *const std.c.sockaddr,
    len: std.c.socklen_t,
    reverse: bool,
) Error!Value {
    const family: c_int = @intCast(sa.family);
    const af_name: []const u8 = switch (family) {
        std.c.AF.INET => "AF_INET",
        std.c.AF.INET6 => "AF_INET6",
        std.c.AF.UNIX => return formatUnixAddrArray(rt, sa, len),
        else => "AF_UNSPEC",
    };

    var num_job: NameInfoJob = .init(sa, len, .{ .NUMERICHOST = true, .NUMERICSERV = true });
    NameInfoJob.run(&num_job.job);
    if (@intFromEnum(num_job.err) != 0) {
        return raiseSocketError(rt, std.mem.span(std.c.gai_strerror(num_job.err)));
    }
    const ip_slice = std.mem.sliceTo(&num_job.host, 0);
    const serv_slice = std.mem.sliceTo(&num_job.serv, 0);
    const port_num = std.fmt.parseInt(i64, serv_slice, 10) catch 0;

    var host_buf: [1025]u8 = undefined;
    var host_slice: []const u8 = ip_slice;
    if (reverse) {
        while (true) {
            try rt.checkThreadInterrupt(true);
            const job = try NameInfoJob.create(sa, len, .{ .NUMERICSERV = true });
            if (!rt.scheduler.runBlockingDns(&job.job)) {
                try rt.checkInterruptsBlocking();
                continue;
            }
            defer NameInfoJob.destroy(&job.job);
            try rt.checkInterruptsBlocking();
            if (!job.ran) continue;
            if (@intFromEnum(job.err) == 0) {
                const h = std.mem.sliceTo(&job.host, 0);
                @memcpy(host_buf[0..h.len], h);
                host_slice = host_buf[0..h.len];
            }
            break;
        }
    }

    const scope = rt.newScope();
    defer scope.release();
    const af_v = scope.holdRef(try rt.newString(af_name));
    const host_v = scope.holdRef(try rt.newString(host_slice));
    const ip_v = scope.holdRef(try rt.newString(ip_slice));
    const ary = try rt.newArray(4);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, af_v.get());
    a.pushPresized(rt.heap, Value.fromInt(port_num));
    a.pushPresized(rt.heap, host_v.get());
    a.pushPresized(rt.heap, ip_v.get());
    return ary;
}

fn formatUnixAddrArray(rt: *Runtime, sa: *const std.c.sockaddr, len: std.c.socklen_t) Error!Value {
    const un: *const std.c.sockaddr.un = @ptrCast(@alignCast(sa));
    const path = unixSockaddrPath(un, @intCast(len));

    const scope = rt.newScope();
    defer scope.release();
    const af_v = scope.holdRef(try rt.newString("AF_UNIX"));
    const path_v = scope.holdRef(try rt.newString(path));
    const ary = try rt.newArray(2);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, af_v.get());
    a.pushPresized(rt.heap, path_v.get());
    return ary;
}

const ConnectJob = struct {
    job: Job = .{ .run = run },
    fd: i32,
    addr: std.c.sockaddr.storage = undefined,
    addrlen: std.c.socklen_t,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *ConnectJob = @fieldParentPtr("job", j);
        const rc = std.c.connect(self.fd, @ptrCast(&self.addr), self.addrlen);
        self.err = if (rc == 0) .SUCCESS else errno.last();
    }
};

fn connectFd(
    rt: *Runtime,
    io_h: anytype,
    addr: *const std.c.sockaddr,
    addrlen: std.c.socklen_t,
) Error!void {
    var started = false;
    var restored_flags: ?c_int = null;
    defer if (restored_flags) |flags| {
        const cur = io_h.ptr();
        if (cur.fd >= 0) _ = std.c.fcntl(cur.fd, std.c.F.SETFL, flags);
    };
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        const blocking = io.isBlockingFd(rio.fd);
        if (blocking and rio.timeout_ns != null and restored_flags == null) {
            const flags = std.c.fcntl(rio.fd, std.c.F.GETFL, @as(c_int, 0));
            if (flags >= 0) {
                io.setNonblock(rio.fd) catch {};
                restored_flags = flags;
            }
        }
        const e: std.c.E = if (blocking and restored_flags == null) blk: {
            var job: ConnectJob = .{ .fd = rio.fd, .addrlen = addrlen };
            const n = @min(@as(usize, @intCast(addrlen)), @sizeOf(std.c.sockaddr.storage));
            @memcpy(@as([*]u8, @ptrCast(&job.addr))[0..n], @as([*]const u8, @ptrCast(addr))[0..n]);
            try rt.checkThreadInterrupt(true);
            rt.scheduler.runBlocking(&job.job);
            break :blk job.err;
        } else blk: {
            const rc = std.c.connect(rio.fd, addr, addrlen);
            break :blk if (rc == 0) .SUCCESS else errno.last();
        };
        if (e == .SUCCESS) return;
        switch (e) {
            .INTR => {
                started = true;
                try rt.checkInterruptsBlocking();
                continue;
            },
            .ISCONN => {
                if (started) return;
                return errno.raise(rt, e, "connect(2)", null);
            },
            .INPROGRESS, .ALREADY => {
                started = true;
                try rt.checkThreadInterrupt(true);
                try io.parkSocket(rt, io_h.ptr(), .write, "socket connect failed");
                try rt.checkInterruptsBlocking();

                const rio2 = io_h.ptr();
                if (rio2.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
                var so_err: c_int = 0;
                var so_len: std.c.socklen_t = @sizeOf(c_int);
                if (std.c.getsockopt(rio2.fd, std.c.SOL.SOCKET, std.c.SO.ERROR, &so_err, &so_len) < 0) {
                    return errno.raise(rt, errno.last(), "getsockopt(2)", null);
                }
                if (so_err != 0) {
                    return errno.raise(rt, @enumFromInt(so_err), "connect(2)", null);
                }
                // Re-call connect(2): on Linux this transitions SS_CONNECTING -> SS_CONNECTED
                // (returning 0), on BSD it returns EISCONN (accepted because `started` is true),
                // and if a trap woke `parkSocket` early it returns EALREADY and waits again.
                continue;
            },
            else => return errno.raise(rt, e, "connect(2)", null),
        }
    }
}

fn buildUnixSockaddr(rt: *Runtime, path_val: Value) Error!struct { addr: std.c.sockaddr.un, len: std.c.socklen_t } {
    if (!path_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_val)});
    }
    const path = path_val.cast(RString).slice();
    var un: std.c.sockaddr.un = .{
        .family = std.c.AF.UNIX,
        .path = @splat(0),
    };
    const abstract = builtin.os.tag == .linux and path.len > 0 and path[0] == 0;
    if (path.len > un.path.len or (path.len == un.path.len and !abstract)) {
        return rt.raisef(rt.eArgumentError, "too long unix socket path ({d} bytes given but {d} bytes max)", .{ path.len, un.path.len });
    }
    @memcpy(un.path[0..path.len], path);
    // Linux autobinds an empty path, and abstract names are length-delimited (unix(7)).
    const len: std.c.socklen_t = if (builtin.os.tag == .linux and path.len == 0)
        @sizeOf(std.c.sa_family_t)
    else if (abstract)
        @intCast(@offsetOf(std.c.sockaddr.un, "path") + path.len)
    else
        @sizeOf(std.c.sockaddr.un);
    if (@hasField(std.c.sockaddr.un, "len")) {
        un.len = @intCast(len);
    }
    return .{ .addr = un, .len = len };
}

fn defineStructConsts(rt: *Runtime, mod_h: anytype, comptime prefix: []const u8, comptime T: type) Error!void {
    if (T == void) return;
    inline for (@typeInfo(T).@"struct".decl_names) |decl_name| {
        if (decl_name.len == 0 or decl_name[0] == '_') continue;
        // Zig's Darwin SOCK.CLOEXEC / SOCK.NONBLOCK are synthetic shims, and
        // AF.SYS_CONTROL is a PF_SYSTEM sub-protocol (= 2 = AF_INET), not an AF/PF.
        if (comptime T == std.c.SOCK and builtin.os.tag.isDarwin() and
            (std.mem.eql(u8, decl_name, "CLOEXEC") or std.mem.eql(u8, decl_name, "NONBLOCK")))
        {
            continue;
        }
        if (comptime (T == std.c.AF or T == std.c.PF) and builtin.os.tag.isDarwin() and
            std.mem.eql(u8, decl_name, "SYS_CONTROL"))
        {
            continue;
        }
        // Not defined by CRuby, and glibc's getaddrinfo accepts them where Addrinfo specs expect SocketError.
        if (comptime T == std.c.IPPROTO and
            (std.mem.eql(u8, decl_name, "SCTP") or std.mem.eql(u8, decl_name, "UDPLITE")))
        {
            continue;
        }
        const val = @field(T, decl_name);
        const VT = @TypeOf(val);
        if (VT == comptime_int or @typeInfo(VT) == .int) {
            if (comptime val >= -(1 << 61) and val <= (1 << 61) - 1) {
                const id = try rt.intern(prefix ++ decl_name);
                try rt.constSet(mod_h.get(), id, Value.fromInt(@intCast(val)));
            }
        }
    }
}

fn defineBitpackConsts(rt: *Runtime, mod_h: anytype, comptime prefix: []const u8, comptime T: type) Error!void {
    if (T == void) return;
    const info = @typeInfo(T).@"struct";
    const Backing = info.backing_integer orelse return;
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (field_name.len == 0 or field_name[0] == '_' or field_type != bool) continue;
        var bits: T = @bitCast(@as(Backing, 0));
        @field(bits, field_name) = true;
        const val: Backing = @bitCast(bits);
        const id = try rt.intern(prefix ++ field_name);
        try rt.constSet(mod_h.get(), id, Value.fromInt(@intCast(val)));
    }
}

fn defineEnumConsts(rt: *Runtime, mod_h: anytype, comptime prefix: []const u8, comptime T: type) Error!void {
    if (T == void) return;
    const info = @typeInfo(T).@"enum";
    inline for (info.field_names, info.field_values) |field_name, field_value| {
        if (field_name.len == 0 or field_name[0] == '_') continue;
        const id = try rt.intern(prefix ++ field_name);
        try rt.constSet(mod_h.get(), id, Value.fromInt(@intCast(field_value)));
    }
}

pub fn builtinSocketConstants(rt: *Runtime, mod: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const mod_h = scope.holdRef(mod);

    try defineStructConsts(rt, mod_h, "AF_", std.c.AF);
    try defineStructConsts(rt, mod_h, "PF_", std.c.PF);
    try defineStructConsts(rt, mod_h, "SOCK_", std.c.SOCK);
    try defineStructConsts(rt, mod_h, "SOL_", std.c.SOL);
    try defineStructConsts(rt, mod_h, "SO_", std.c.SO);
    try defineStructConsts(rt, mod_h, "IPPROTO_", std.c.IPPROTO);
    try defineStructConsts(rt, mod_h, "IP_", std.c.IP);
    try defineStructConsts(rt, mod_h, "IPV6_", std.c.IPV6);
    try defineStructConsts(rt, mod_h, "TCP_", std.c.TCP);
    if (builtin.os.tag == .linux) {
        try defineStructConsts(rt, mod_h, "UDP_", std.os.linux.UDP);
    }
    try defineStructConsts(rt, mod_h, "SCM_", std.c.SCM);
    if (builtin.os.tag == .linux) {
        // std only names these with an _OLD suffix; glibc's SO_TIMESTAMP* and SCM_TIMESTAMP* are the _OLD values.
        const SO = std.os.linux.SO;
        const timestamps = [_]struct { []const u8, i64 }{
            .{ "SO_TIMESTAMP", SO.TIMESTAMP_OLD },
            .{ "SO_TIMESTAMPNS", SO.TIMESTAMPNS_OLD },
            .{ "SO_TIMESTAMPING", SO.TIMESTAMPING_OLD },
            .{ "SCM_TIMESTAMP", SO.TIMESTAMP_OLD },
            .{ "SCM_TIMESTAMPNS", SO.TIMESTAMPNS_OLD },
            .{ "SCM_TIMESTAMPING", SO.TIMESTAMPING_OLD },
        };
        for (timestamps) |entry| {
            const id = try rt.intern(entry[0]);
            try rt.constSet(mod_h.get(), id, Value.fromInt(entry[1]));
        }
    }
    try defineStructConsts(rt, mod_h, "MSG_", std.c.MSG);
    try defineStructConsts(rt, mod_h, "SHUT_", std.c.SHUT);
    try defineBitpackConsts(rt, mod_h, "AI_", std.c.AI);
    try defineBitpackConsts(rt, mod_h, "NI_", std.c.NI);
    try defineEnumConsts(rt, mod_h, "EAI_", std.c.EAI);

    const extras = [_]struct { []const u8, i64 }{
        .{ "SOMAXCONN", std.c.SOMAXCONN },
        .{ "NI_MAXHOST", 1025 },
        .{ "NI_MAXSERV", 32 },
        .{ "INADDR_ANY", 0x00000000 },
        .{ "INADDR_BROADCAST", 0xffffffff },
        .{ "INADDR_LOOPBACK", 0x7f000001 },
        .{ "INADDR_NONE", 0xffffffff },
        .{ "INADDR_UNSPEC_GROUP", 0xe0000000 },
        .{ "INADDR_ALLHOSTS_GROUP", 0xe0000001 },
        .{ "INADDR_MAX_LOCAL_GROUP", 0xe00000ff },
    };
    for (extras) |entry| {
        const id = try rt.intern(entry[0]);
        try rt.constSet(mod_h.get(), id, Value.fromInt(entry[1]));
    }
    if (!@hasDecl(std.c.IPPROTO, "HOPOPTS")) {
        const id = try rt.intern("IPPROTO_HOPOPTS");
        try rt.constSet(mod_h.get(), id, Value.fromInt(0));
    }
    if (!@hasDecl(std.c.IPPROTO, "IGMP")) {
        const id = try rt.intern("IPPROTO_IGMP");
        try rt.constSet(mod_h.get(), id, Value.fromInt(2));
    }
    if (builtin.os.tag == .linux) {
        try defineBitpackConsts(rt, mod_h, "IFF_", std.os.linux.IFF);
    } else if (builtin.os.tag.isDarwin()) {
        // std.c doesn't expose Darwin <net/if.h> IFF_* flags.
        const darwin_iff = [_]struct { []const u8, i64 }{
            .{ "IFF_UP", 0x1 },
            .{ "IFF_BROADCAST", 0x2 },
            .{ "IFF_DEBUG", 0x4 },
            .{ "IFF_LOOPBACK", 0x8 },
            .{ "IFF_POINTOPOINT", 0x10 },
            .{ "IFF_NOTRAILERS", 0x20 },
            .{ "IFF_RUNNING", 0x40 },
            .{ "IFF_NOARP", 0x80 },
            .{ "IFF_PROMISC", 0x100 },
            .{ "IFF_ALLMULTI", 0x200 },
            .{ "IFF_OACTIVE", 0x400 },
            .{ "IFF_SIMPLEX", 0x800 },
            .{ "IFF_LINK0", 0x1000 },
            .{ "IFF_LINK1", 0x2000 },
            .{ "IFF_LINK2", 0x4000 },
            .{ "IFF_MULTICAST", 0x8000 },
        };
        for (darwin_iff) |entry| {
            const id = try rt.intern(entry[0]);
            try rt.constSet(mod_h.get(), id, Value.fromInt(entry[1]));
        }
    }
    return Value.qnil;
}

fn fdFamily(fd: i32) c_int {
    if (fd < 0) return std.c.AF.UNSPEC;
    var storage: std.c.sockaddr.storage = undefined;
    var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
    if (std.c.getsockname(fd, @ptrCast(&storage), &len) < 0) {
        return std.c.AF.UNSPEC;
    }
    const sa: *const std.c.sockaddr = @ptrCast(&storage);
    return @intCast(sa.family);
}

pub fn builtinSocketFamily(rt: *Runtime, recv: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    return Value.fromInt(fdFamily(rio.fd));
}

fn initSocketObj(rt: *Runtime, cls: Value, fd: i32) Error!Value {
    const v = try RIO.init(rt, cls, fd, true);
    const rio = v.cast(RIO);
    rio.duplex = true;
    rio.binmode = true;
    rio.ext_enc = .ascii_8bit;
    return v;
}

pub fn builtinSocketForFd(rt: *Runtime, cls: Value, fd_val: Value) Error!Value {
    const fd = try cIntArg(rt, fd_val);
    if (fd < 0) return rt.raiseWith(rt.eArgumentError, "invalid file descriptor");
    makeNonblockCloexec(fd) catch return errno.raise(rt, errno.last(), "fcntl(2)", null);
    return initSocketObj(rt, cls, fd);
}

pub fn builtinSocketCreate(rt: *Runtime, cls: Value, domain_val: Value, type_val: Value, proto_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const cls_h = scope.holdRef(cls);

    const domain: c_uint = @bitCast(try cIntArg(rt, domain_val));
    const sock_type: c_uint = @bitCast(try cIntArg(rt, type_val));
    const proto: c_uint = @bitCast(try cIntArg(rt, proto_val));
    const fd = try createSocketFd(rt, domain, sock_type, proto);
    errdefer _ = std.c.close(fd);
    return initSocketObj(rt, cls_h.get(), fd);
}

pub fn builtinSocketPair(rt: *Runtime, cls: Value, domain_val: Value, type_val: Value, proto_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const cls_h = scope.holdRef(cls);

    const domain: c_uint = @bitCast(try cIntArg(rt, domain_val));
    const sock_type: c_uint = @bitCast(try cIntArg(rt, type_val));
    const proto: c_uint = @bitCast(try cIntArg(rt, proto_val));
    const extra: c_uint = if (builtin.os.tag == .linux) std.c.SOCK.NONBLOCK | std.c.SOCK.CLOEXEC else 0;

    var fds: [2]std.c.fd_t = undefined;
    var attempt: u8 = 0;
    while (true) {
        if (std.c.socketpair(domain, sock_type | extra, proto, &fds) == 0) break;
        const e = errno.last();
        if ((e == .MFILE or e == .NFILE) and attempt < 3) {
            attempt += 1;
            rt.gcForFd();
            continue;
        }
        return errno.raise(rt, e, "socketpair(2)", null);
    }
    errdefer {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
    }
    if (builtin.os.tag != .linux) {
        for (fds) |fd| {
            makeNonblockCloexec(fd) catch return rt.raiseWith(rt.eIOError, "failed to configure socketpair");
        }
    }
    const s0 = scope.holdRef(try initSocketObj(rt, cls_h.get(), fds[0]));
    const s1 = scope.holdRef(try initSocketObj(rt, cls_h.get(), fds[1]));
    const ary = try rt.newArray(2);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, s0.get());
    a.pushPresized(rt.heap, s1.get());
    return ary;
}

pub fn builtinSocketBind(rt: *Runtime, recv: Value, addr_val: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!addr_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(addr_val)});
    }
    const bytes = addr_val.cast(RString).slice();
    if (bytes.len < min_sockaddr_len or bytes.len > @sizeOf(std.c.sockaddr.storage)) {
        return rt.raiseWith(rt.eArgumentError, "invalid sockaddr");
    }
    var storage: std.c.sockaddr.storage = undefined;
    const dst: [*]u8 = @ptrCast(&storage);
    @memcpy(dst[0..bytes.len], bytes);
    if (std.c.bind(rio.fd, @ptrCast(&storage), @intCast(bytes.len)) < 0) {
        return errno.raise(rt, errno.last(), "bind(2)", null);
    }
    return Value.fromInt(0);
}

pub fn builtinSocketListen(rt: *Runtime, recv: Value, backlog_val: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const backlog = try cUintArg(rt, backlog_val);
    if (std.c.listen(rio.fd, backlog) < 0) {
        return errno.raise(rt, errno.last(), "listen(2)", null);
    }
    return Value.fromInt(0);
}

fn fdSocktype(fd: i32) c_int {
    var st: c_int = 0;
    var len: std.c.socklen_t = @sizeOf(c_int);
    if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.TYPE, &st, &len) < 0) return 0;
    return st;
}

fn finishAccept(rt: *Runtime, cls_h: anytype, fd: i32, mode: i64, storage: *const std.c.sockaddr.storage, addrlen: std.c.socklen_t) Error!Value {
    makeNonblockCloexec(fd) catch {
        _ = std.c.close(fd);
        return rt.raiseWith(rt.eIOError, "failed to configure accepted socket");
    };
    if (mode == 3) return Value.fromInt(fd);
    if (mode == 0) {
        return initSocketObj(rt, cls_h.get(), fd) catch |e| {
            _ = std.c.close(fd);
            return e;
        };
    }
    const scope = rt.newScope();
    defer scope.release();
    const first_h = scope.holdRef(if (mode == 2)
        Value.fromInt(fd)
    else
        initSocketObj(rt, cls_h.get(), fd) catch |e| {
            _ = std.c.close(fd);
            return e;
        });
    const clamped: usize = @min(@as(usize, @intCast(addrlen)), @sizeOf(std.c.sockaddr.storage));
    const ptr: [*]const u8 = @ptrCast(storage);
    const sa_h = scope.holdRef(try rt.newStringIn(ptr[0..clamped], .ascii_8bit));
    const ary = try rt.newArray(2);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, first_h.get());
    a.pushPresized(rt.heap, sa_h.get());
    return ary;
}

const AcceptJob = struct {
    job: Job = .{ .run = run },
    fd: i32,
    want_addr: bool,
    storage: std.c.sockaddr.storage = std.mem.zeroes(std.c.sockaddr.storage),
    addrlen: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage),
    out_fd: i32 = -1,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *AcceptJob = @fieldParentPtr("job", j);
        const fd = std.c.accept(
            self.fd,
            if (self.want_addr) @ptrCast(&self.storage) else null,
            if (self.want_addr) &self.addrlen else null,
        );
        if (fd >= 0) {
            self.out_fd = fd;
            self.err = .SUCCESS;
        } else {
            self.out_fd = -1;
            self.err = errno.last();
        }
    }
};

pub fn builtinSocketAccept(rt: *Runtime, recv: Value, client_cls: Value, mode_val: Value) Error!Value {
    _ = try io.castIO(rt, recv);
    const mode = try intArg(rt, mode_val);
    const want_addr = mode == 1 or mode == 2;

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const cls_h = scope.holdRef(client_cls);

    var attempt: u8 = 0;
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

        var storage = std.mem.zeroes(std.c.sockaddr.storage);
        var addrlen: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
        var e: std.c.E = .SUCCESS;
        const fd: i32 = if (io.isBlockingFd(rio.fd)) blk: {
            try io.waitBeforeBlocking(rt, rio, .read, "accept failed", true);
            const cur = io_h.ptr();
            if (cur.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
            var job: AcceptJob = .{ .fd = cur.fd, .want_addr = want_addr };
            try rt.checkThreadInterrupt(true);
            rt.scheduler.runBlocking(&job.job);
            storage = job.storage;
            addrlen = job.addrlen;
            e = job.err;
            break :blk job.out_fd;
        } else blk: {
            const res = std.c.accept(
                rio.fd,
                if (want_addr) @ptrCast(&storage) else null,
                if (want_addr) &addrlen else null,
            );
            if (res < 0) e = errno.last();
            break :blk res;
        };
        if (fd >= 0) {
            return finishAccept(rt, cls_h, fd, mode, &storage, addrlen);
        }

        switch (e) {
            .AGAIN => {
                try rt.checkThreadInterrupt(true);
                try io.parkSocket(rt, io_h.ptr(), .read, "accept failed");
                try rt.checkInterruptsBlocking();
            },
            .INTR => try rt.checkInterruptsBlocking(),
            .MFILE, .NFILE => {
                if (attempt >= 3) return errno.raise(rt, e, "accept(2)", null);
                attempt += 1;
                rt.gcForFd();
            },
            else => return errno.raise(rt, e, "accept(2)", null),
        }
    }
}

pub fn builtinSocketConnect(rt: *Runtime, recv: Value, addr_val: Value) Error!Value {
    _ = try io.castIO(rt, recv);
    if (!addr_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(addr_val)});
    }

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const addr_h = scope.hold(RString, addr_val);

    // Copy sockaddr into a stable buffer since `connectFd` can park and move `addr_h`.
    var storage: std.c.sockaddr.storage = undefined;
    const bytes = addr_h.ptr().slice();
    if (bytes.len < min_sockaddr_len or bytes.len > @sizeOf(std.c.sockaddr.storage)) {
        return rt.raiseWith(rt.eArgumentError, "invalid sockaddr");
    }
    const dst: [*]u8 = @ptrCast(&storage);
    @memcpy(dst[0..bytes.len], bytes);
    try connectFd(rt, io_h, @ptrCast(&storage), @intCast(bytes.len));
    return Value.fromInt(0);
}

pub fn builtinSocketTcpConnect(
    rt: *Runtime,
    cls: Value,
    host_val: Value,
    port_val: Value,
    local_host_val: Value,
    local_port_val: Value,
) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const cls_h = scope.holdRef(cls);

    var host_buf: [256]u8 = undefined;
    var port_buf: [32]u8 = undefined;
    var hints = std.mem.zeroes(std.c.addrinfo);
    hints.family = std.c.AF.UNSPEC;
    hints.socktype = std.c.SOCK.STREAM;
    const node = try hostString(rt, host_val, &host_buf, &hints.flags);
    const service = try portString(rt, port_val, &port_buf, &hints.flags);
    const res = try resolveAddrInfo(rt, node, service, hints);
    defer std.c.freeaddrinfo(res);

    var local_res: ?*std.c.addrinfo = null;
    defer if (local_res) |lr| std.c.freeaddrinfo(lr);
    if (!local_host_val.isNil() or !local_port_val.isNil()) {
        var lh_buf: [256]u8 = undefined;
        var lp_buf: [32]u8 = undefined;
        var lhints = std.mem.zeroes(std.c.addrinfo);
        lhints.family = std.c.AF.UNSPEC;
        lhints.socktype = std.c.SOCK.STREAM;
        const lnode = try hostString(rt, local_host_val, &lh_buf, &lhints.flags);
        const lserv = try portString(rt, local_port_val, &lp_buf, &lhints.flags);
        local_res = try resolveAddrInfo(rt, lnode, lserv, lhints);
    }

    var last_err: ?E = null;
    var cur: ?*std.c.addrinfo = res;
    while (cur) |ai| : (cur = ai.next) {
        const addr = ai.addr orelse continue;
        const fd = createSocketFd(rt, @intCast(ai.family), @intCast(ai.socktype), @intCast(ai.protocol)) catch |e| {
            if (e == error.RubyException) {
                last_err = errno.last();
                continue;
            }
            return e;
        };
        const sock_v = initSocketObj(rt, cls_h.get(), fd) catch |e| {
            _ = std.c.close(fd);
            return e;
        };
        const sock_h = scope.hold(RIO, sock_v);

        if (local_res) |lres| {
            var lcur: ?*std.c.addrinfo = lres;
            var bound = false;
            while (lcur) |lai| : (lcur = lai.next) {
                if (lai.family != ai.family) continue;
                const laddr = lai.addr orelse continue;
                if (std.c.bind(sock_h.ptr().fd, laddr, lai.addrlen) == 0) {
                    bound = true;
                    break;
                }
            }
            if (!bound) {
                last_err = errno.last();
                sock_h.ptr().closeFd();
                continue;
            }
        }

        connectFd(rt, sock_h, addr, ai.addrlen) catch |e| {
            if (e == error.RubyException and ai.next != null) {
                sock_h.ptr().closeFd();
                continue;
            }
            sock_h.ptr().closeFd();
            return e;
        };
        return sock_h.get();
    }

    if (last_err) |e| return errno.raise(rt, e, "connect(2)", null);
    return raiseSocketError(rt, "failed to connect");
}

pub fn builtinSocketTcpServer(rt: *Runtime, cls: Value, host_val: Value, port_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const cls_h = scope.holdRef(cls);

    var host_buf: [256]u8 = undefined;
    var port_buf: [32]u8 = undefined;
    var hints = std.mem.zeroes(std.c.addrinfo);
    hints.family = std.c.AF.UNSPEC;
    hints.socktype = std.c.SOCK.STREAM;
    hints.flags = .{ .PASSIVE = true };
    const node = try hostString(rt, host_val, &host_buf, &hints.flags);
    const service = (try portString(rt, port_val, &port_buf, &hints.flags)) orelse "0";
    const res = try resolveAddrInfo(rt, node, service, hints);
    defer std.c.freeaddrinfo(res);

    var last_err: E = .ADDRNOTAVAIL;
    var cur: ?*std.c.addrinfo = res;
    while (cur) |ai| : (cur = ai.next) {
        const addr = ai.addr orelse continue;
        const fd = createSocketFd(rt, @intCast(ai.family), @intCast(ai.socktype), @intCast(ai.protocol)) catch |e| {
            if (e == error.RubyException) {
                last_err = errno.last();
                continue;
            }
            return e;
        };

        var yes: c_int = 1;
        _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, &yes, @sizeOf(c_int));

        if (std.c.bind(fd, addr, ai.addrlen) < 0) {
            last_err = errno.last();
            _ = std.c.close(fd);
            continue;
        }
        if (std.c.listen(fd, std.c.SOMAXCONN) < 0) {
            last_err = errno.last();
            _ = std.c.close(fd);
            continue;
        }
        return initSocketObj(rt, cls_h.get(), fd);
    }

    return errno.raise(rt, last_err, "bind(2)", null);
}

pub fn builtinSocketUnixConnect(rt: *Runtime, cls: Value, path_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const cls_h = scope.holdRef(cls);
    const un = try buildUnixSockaddr(rt, path_val);

    const fd = try createSocketFd(rt, std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    const sock_v = initSocketObj(rt, cls_h.get(), fd) catch |e| {
        _ = std.c.close(fd);
        return e;
    };
    const sock_h = scope.hold(RIO, sock_v);
    connectFd(rt, sock_h, @ptrCast(&un.addr), un.len) catch |e| {
        sock_h.ptr().closeFd();
        return e;
    };
    return sock_h.get();
}

pub fn builtinSocketUnixServer(rt: *Runtime, cls: Value, path_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const cls_h = scope.holdRef(cls);
    const un = try buildUnixSockaddr(rt, path_val);

    const fd = try createSocketFd(rt, std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    errdefer _ = std.c.close(fd);

    if (std.c.bind(fd, @ptrCast(&un.addr), un.len) < 0) {
        return errno.raise(rt, errno.last(), "bind(2)", null);
    }
    if (std.c.listen(fd, std.c.SOMAXCONN) < 0) {
        return errno.raise(rt, errno.last(), "listen(2)", null);
    }
    return initSocketObj(rt, cls_h.get(), fd);
}

pub fn builtinSocketShutdown(rt: *Runtime, recv: Value, how_val: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const how = try cIntArg(rt, how_val);
    if (std.c.shutdown(rio.fd, how) < 0) {
        return errno.raise(rt, errno.last(), "shutdown(2)", null);
    }
    return Value.fromInt(0);
}

fn finishRecv(
    rt: *Runtime,
    fd: i32,
    data: []const u8,
    mode: i64,
    storage: *const std.c.sockaddr.storage,
    addrlen: std.c.socklen_t,
    out_h: anytype,
) Error!Value {
    if (data.len == 0 and fdSocktype(fd) == std.c.SOCK.STREAM) {
        return Value.qnil;
    }
    const scope = rt.newScope();
    defer scope.release();
    const str_v = scope.holdRef(if (out_h) |oh|
        try io.writeOutbuf(rt, oh, data)
    else
        try rt.newStringIn(data, .ascii_8bit));
    if (mode == 0) return str_v.get();

    const addr_v = scope.holdRef(if (addrlen > 0) blk: {
        if (mode == 2) {
            const clamped: usize = @min(@as(usize, @intCast(addrlen)), @sizeOf(std.c.sockaddr.storage));
            const ptr: [*]const u8 = @ptrCast(storage);
            break :blk try rt.newStringIn(ptr[0..clamped], .ascii_8bit);
        }
        break :blk try formatIpAddrArray(rt, @ptrCast(storage), addrlen, mode == 3);
    } else Value.qnil);
    const ary = try rt.newArray(2);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, str_v.get());
    a.pushPresized(rt.heap, addr_v.get());
    return ary;
}

pub fn builtinSocketRecv(rt: *Runtime, recv: Value, maxlen_val: Value, flags_val: Value, mode_val: Value, outbuf_val: Value) Error!Value {
    _ = try io.castIO(rt, recv);
    const maxlen_i = try intArg(rt, maxlen_val);
    if (maxlen_i < 0) return rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)");
    const maxlen: usize = @intCast(maxlen_i);
    const flags = try cIntArg(rt, flags_val);
    const mode = try intArg(rt, mode_val);
    const with_addr = mode != 0;
    if (!outbuf_val.isNil() and !outbuf_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(outbuf_val)});
    }
    if (!outbuf_val.isNil() and outbuf_val.isFrozen()) {
        return rt.raiseFrozen(outbuf_val);
    }

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const out_h = if (!outbuf_val.isNil()) scope.holdRef(outbuf_val) else null;

    var buf = try rt.mem.alloc(u8, @max(maxlen, 1));
    defer rt.mem.free(buf);

    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

        var storage = std.mem.zeroes(std.c.sockaddr.storage);
        var addrlen: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
        const n = std.c.recvfrom(
            rio.fd,
            buf.ptr,
            maxlen,
            @bitCast(flags | std.c.MSG.DONTWAIT),
            if (with_addr) @ptrCast(&storage) else null,
            if (with_addr) &addrlen else null,
        );
        if (n >= 0) {
            return finishRecv(rt, rio.fd, buf[0..@intCast(n)], mode, &storage, addrlen, out_h);
        }

        const e = errno.last();
        switch (e) {
            .AGAIN => {
                try rt.checkThreadInterrupt(true);
                try io.parkSocket(rt, rio, .read, "recv failed");
                try rt.checkInterruptsBlocking();
            },
            .INTR => try rt.checkInterruptsBlocking(),
            else => return errno.raise(rt, e, "recvfrom(2)", null),
        }
    }
}

pub fn builtinSocketSend(rt: *Runtime, recv: Value, mesg_val: Value, flags_val: Value, dest_val: Value) Error!Value {
    _ = try io.castIO(rt, recv);
    if (!mesg_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(mesg_val)});
    }
    const flags = try cIntArg(rt, flags_val);

    var has_dest = false;
    var storage: std.c.sockaddr.storage = undefined;
    var dest_len: std.c.socklen_t = 0;
    if (!dest_val.isNil()) {
        if (!dest_val.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(dest_val)});
        }
        const dbytes = dest_val.cast(RString).slice();
        if (dbytes.len < min_sockaddr_len or dbytes.len > @sizeOf(std.c.sockaddr.storage)) {
            return rt.raiseWith(rt.eArgumentError, "invalid sockaddr");
        }
        const dst: [*]u8 = @ptrCast(&storage);
        @memcpy(dst[0..dbytes.len], dbytes);
        dest_len = @intCast(dbytes.len);
        has_dest = true;
    }

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const msg_h = scope.hold(RString, mesg_val);

    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        const bytes = msg_h.ptr().slice();

        const n = std.c.sendto(
            rio.fd,
            bytes.ptr,
            bytes.len,
            @bitCast(flags | std.c.MSG.DONTWAIT),
            if (has_dest) @ptrCast(&storage) else null,
            dest_len,
        );
        if (n >= 0) return Value.fromInt(@intCast(n));

        const e = errno.last();
        switch (e) {
            .AGAIN => {
                try rt.checkThreadInterrupt(true);
                try io.parkSocket(rt, rio, .write, "send failed");
                try rt.checkInterruptsBlocking();
            },
            .INTR => try rt.checkInterruptsBlocking(),
            else => return errno.raise(rt, e, "sendto(2)", null),
        }
    }
}

pub fn builtinSocketUdpSend(
    rt: *Runtime,
    recv: Value,
    mesg_val: Value,
    flags_val: Value,
    host_val: Value,
    port_val: Value,
) Error!Value {
    _ = try io.castIO(rt, recv);
    if (!mesg_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(mesg_val)});
    }
    const flags = try cIntArg(rt, flags_val);

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const msg_h = scope.hold(RString, mesg_val);

    const rio_init = io_h.ptr();
    if (rio_init.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    var host_buf: [256]u8 = undefined;
    var port_buf: [32]u8 = undefined;
    var hints = std.mem.zeroes(std.c.addrinfo);
    hints.family = fdFamily(rio_init.fd);
    hints.socktype = std.c.SOCK.DGRAM;
    const node = try hostString(rt, host_val, &host_buf, &hints.flags);
    const service = try portString(rt, port_val, &port_buf, &hints.flags);
    const res = try resolveAddrInfo(rt, node, service, hints);
    defer std.c.freeaddrinfo(res);

    const addr = res.addr orelse return raiseSocketError(rt, "no address found");
    var storage: std.c.sockaddr.storage = undefined;
    const dst: [*]u8 = @ptrCast(&storage);
    const src: [*]const u8 = @ptrCast(addr);
    @memcpy(dst[0..res.addrlen], src[0..res.addrlen]);
    const dest_len = res.addrlen;

    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        const bytes = msg_h.ptr().slice();

        const n = std.c.sendto(rio.fd, bytes.ptr, bytes.len, @bitCast(flags | std.c.MSG.DONTWAIT), @ptrCast(&storage), dest_len);
        if (n >= 0) return Value.fromInt(@intCast(n));

        const e = errno.last();
        switch (e) {
            .AGAIN => {
                try rt.checkThreadInterrupt(true);
                try io.parkSocket(rt, rio, .write, "sendto failed");
                try rt.checkInterruptsBlocking();
            },
            .INTR => try rt.checkInterruptsBlocking(),
            else => return errno.raise(rt, e, "sendto(2)", null),
        }
    }
}

pub fn builtinSocketUdpBind(rt: *Runtime, recv: Value, host_val: Value, port_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    _ = try io.castIO(rt, recv);

    const rio_init = io_h.ptr();
    if (rio_init.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    var host_buf: [256]u8 = undefined;
    var port_buf: [32]u8 = undefined;
    var hints = std.mem.zeroes(std.c.addrinfo);
    hints.family = fdFamily(rio_init.fd);
    hints.socktype = std.c.SOCK.DGRAM;
    hints.flags = .{ .PASSIVE = true };
    const node = try hostString(rt, host_val, &host_buf, &hints.flags);
    const service = (try portString(rt, port_val, &port_buf, &hints.flags)) orelse "0";
    const res = try resolveAddrInfo(rt, node, service, hints);
    defer std.c.freeaddrinfo(res);

    const rio = io_h.ptr();
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    var last_err: E = .ADDRNOTAVAIL;
    var cur: ?*std.c.addrinfo = res;
    while (cur) |ai| : (cur = ai.next) {
        const addr = ai.addr orelse continue;
        if (std.c.bind(rio.fd, addr, ai.addrlen) == 0) return Value.fromInt(0);
        last_err = errno.last();
    }
    return errno.raise(rt, last_err, "bind(2)", null);
}

pub fn builtinSocketUdpConnect(rt: *Runtime, recv: Value, host_val: Value, port_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    _ = try io.castIO(rt, recv);

    const rio_init = io_h.ptr();
    if (rio_init.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    var host_buf: [256]u8 = undefined;
    var port_buf: [32]u8 = undefined;
    var hints = std.mem.zeroes(std.c.addrinfo);
    hints.family = fdFamily(rio_init.fd);
    hints.socktype = std.c.SOCK.DGRAM;
    const node = try hostString(rt, host_val, &host_buf, &hints.flags);
    const service = try portString(rt, port_val, &port_buf, &hints.flags);
    const res = try resolveAddrInfo(rt, node, service, hints);
    defer std.c.freeaddrinfo(res);

    const addr = res.addr orelse return raiseSocketError(rt, "no address found");
    var storage: std.c.sockaddr.storage = undefined;
    const dst: [*]u8 = @ptrCast(&storage);
    const src: [*]const u8 = @ptrCast(addr);
    @memcpy(dst[0..res.addrlen], src[0..res.addrlen]);
    try connectFd(rt, io_h, @ptrCast(&storage), res.addrlen);
    return Value.fromInt(0);
}

pub fn builtinSocketSetsockopt(rt: *Runtime, recv: Value, level_val: Value, optname_val: Value, optval: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const level = try cIntArg(rt, level_val);
    const optname: u32 = @bitCast(try cIntArg(rt, optname_val));

    if (optval.isFixnum() or optval.isTrue() or optval.isFalse()) {
        var v: c_int = if (optval.isTrue()) 1 else if (optval.isFalse()) 0 else try cIntArg(rt, optval);
        if (std.c.setsockopt(rio.fd, level, optname, &v, @sizeOf(c_int)) < 0) {
            return errno.raise(rt, errno.last(), "setsockopt(2)", null);
        }
        return Value.fromInt(0);
    }
    if (optval.isString()) {
        const s = optval.cast(RString).slice();
        if (std.c.setsockopt(rio.fd, level, optname, s.ptr, @intCast(s.len)) < 0) {
            return errno.raise(rt, errno.last(), "setsockopt(2)", null);
        }
        return Value.fromInt(0);
    }
    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(optval)});
}

pub fn builtinSocketGetsockopt(rt: *Runtime, recv: Value, level_val: Value, optname_val: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const level = try cIntArg(rt, level_val);
    const optname: u32 = @bitCast(try cIntArg(rt, optname_val));

    var buf: [1024]u8 = undefined;
    var len: std.c.socklen_t = buf.len;
    if (std.c.getsockopt(rio.fd, level, optname, &buf, &len) < 0) {
        return errno.raise(rt, errno.last(), "getsockopt(2)", null);
    }
    const clamped: usize = @min(@as(usize, @intCast(len)), buf.len);
    return rt.newStringIn(buf[0..clamped], .ascii_8bit);
}

pub fn builtinSocketAddr(rt: *Runtime, recv: Value, peer_val: Value, reverse_val: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    var storage: std.c.sockaddr.storage = undefined;
    var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
    const rc = if (peer_val.isTruthy())
        std.c.getpeername(rio.fd, @ptrCast(&storage), &len)
    else
        std.c.getsockname(rio.fd, @ptrCast(&storage), &len);
    if (rc < 0) {
        return errno.raise(rt, errno.last(), if (peer_val.isTruthy()) "getpeername(2)" else "getsockname(2)", null);
    }
    return formatIpAddrArray(rt, @ptrCast(&storage), len, reverse_val.isTruthy());
}

pub fn builtinSocketUnixAddr(rt: *Runtime, recv: Value, peer_val: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    var storage: std.c.sockaddr.storage = undefined;
    var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
    const rc = if (peer_val.isTruthy())
        std.c.getpeername(rio.fd, @ptrCast(&storage), &len)
    else
        std.c.getsockname(rio.fd, @ptrCast(&storage), &len);
    if (rc < 0) {
        return errno.raise(rt, errno.last(), if (peer_val.isTruthy()) "getpeername(2)" else "getsockname(2)", null);
    }
    return formatUnixAddrArray(rt, @ptrCast(&storage), len);
}

pub fn builtinSocketPackSockaddrIn(rt: *Runtime, port_val: Value, host_val: Value) Error!Value {
    var host_buf: [256]u8 = undefined;
    var port_buf: [32]u8 = undefined;
    var hints = std.mem.zeroes(std.c.addrinfo);
    hints.family = std.c.AF.UNSPEC;
    hints.socktype = std.c.SOCK.STREAM;
    const node = try hostString(rt, host_val, &host_buf, &hints.flags);
    const service = try portString(rt, port_val, &port_buf, &hints.flags);
    const res = try resolveAddrInfo(rt, node, service, hints);
    defer std.c.freeaddrinfo(res);

    const addr = res.addr orelse return raiseSocketError(rt, "no address found");
    const ptr: [*]const u8 = @ptrCast(addr);
    return rt.newStringIn(ptr[0..res.addrlen], .ascii_8bit);
}

pub fn builtinSocketUnpackSockaddrIn(rt: *Runtime, addr_val: Value) Error!Value {
    if (!addr_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(addr_val)});
    }
    const bytes = addr_val.cast(RString).slice();
    if (bytes.len < @sizeOf(std.c.sockaddr)) return rt.raiseWith(rt.eArgumentError, "not an AF_INET/AF_INET6 sockaddr");

    var storage: std.c.sockaddr.storage = undefined;
    if (bytes.len > @sizeOf(std.c.sockaddr.storage)) return rt.raiseWith(rt.eArgumentError, "invalid sockaddr");
    const dst: [*]u8 = @ptrCast(&storage);
    @memcpy(dst[0..bytes.len], bytes);
    const sa: *const std.c.sockaddr = @ptrCast(&storage);
    if (sa.family != std.c.AF.INET and sa.family != std.c.AF.INET6) {
        return rt.raiseWith(rt.eArgumentError, "not an AF_INET/AF_INET6 sockaddr");
    }

    var job: NameInfoJob = .init(sa, @intCast(bytes.len), .{ .NUMERICHOST = true, .NUMERICSERV = true });
    NameInfoJob.run(&job.job);
    if (@intFromEnum(job.err) != 0) {
        return raiseSocketError(rt, std.mem.span(std.c.gai_strerror(job.err)));
    }
    const ip_slice = std.mem.sliceTo(&job.host, 0);
    const serv_slice = std.mem.sliceTo(&job.serv, 0);
    const port_num = std.fmt.parseInt(i64, serv_slice, 10) catch 0;

    const scope = rt.newScope();
    defer scope.release();
    const ip_v = scope.holdRef(try rt.newString(ip_slice));
    const ary = try rt.newArray(2);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, Value.fromInt(port_num));
    a.pushPresized(rt.heap, ip_v.get());
    return ary;
}

pub fn builtinSocketPackSockaddrUn(rt: *Runtime, path_val: Value) Error!Value {
    const un = try buildUnixSockaddr(rt, path_val);
    const ptr: [*]const u8 = @ptrCast(&un.addr);
    return rt.newStringIn(ptr[0..un.len], .ascii_8bit);
}

pub fn builtinSocketUnpackSockaddrUn(rt: *Runtime, addr_val: Value) Error!Value {
    if (!addr_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(addr_val)});
    }
    const bytes = addr_val.cast(RString).slice();
    if (bytes.len < min_sockaddr_len) return rt.raiseWith(rt.eArgumentError, "too short sockaddr");
    if (bytes.len > @sizeOf(std.c.sockaddr.un)) {
        return rt.raisef(rt.eTypeError, "too long sockaddr_un - {d} longer than {d}", .{ bytes.len, @sizeOf(std.c.sockaddr.un) });
    }

    var storage = std.mem.zeroes(std.c.sockaddr.storage);
    const dst: [*]u8 = @ptrCast(&storage);
    @memcpy(dst[0..bytes.len], bytes);
    const sa: *const std.c.sockaddr = @ptrCast(&storage);
    if (sa.family != std.c.AF.UNIX) {
        return rt.raiseWith(rt.eArgumentError, "not an AF_UNIX sockaddr");
    }
    const un: *const std.c.sockaddr.un = @ptrCast(@alignCast(&storage));
    return rt.newString(unixSockaddrPath(un, bytes.len));
}

pub fn builtinSocketAcceptNonblock(rt: *Runtime, recv: Value, client_cls: Value, mode_val: Value, exception_val: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const mode = try intArg(rt, mode_val);
    const want_addr = mode == 1 or mode == 2;
    const raise_exc = exception_val.isTruthy();

    const scope = rt.newScope();
    defer scope.release();
    const cls_h = scope.holdRef(client_cls);
    const io_h = scope.hold(RIO, recv);

    var attempt: u8 = 0;
    while (true) {
        const cur = io_h.ptr();
        if (cur.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        io.setNonblock(cur.fd) catch {};
        var storage = std.mem.zeroes(std.c.sockaddr.storage);
        var addrlen: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
        const fd = std.c.accept(
            cur.fd,
            if (want_addr) @ptrCast(&storage) else null,
            if (want_addr) &addrlen else null,
        );
        if (fd >= 0) {
            return finishAccept(rt, cls_h, fd, mode, &storage, addrlen);
        }
        const e = errno.last();
        switch (e) {
            .AGAIN => {
                if (!raise_exc) return Value.fromSymbolId(try rt.intern("wait_readable"));
                return io.raiseIoConstError(rt, "EAGAINWaitReadable", "accept(2) would block");
            },
            .INTR => try rt.checkInterruptsBlocking(),
            .MFILE, .NFILE => {
                if (attempt >= 3) return errno.raise(rt, e, "accept(2)", null);
                attempt += 1;
                rt.gcForFd();
            },
            else => return errno.raise(rt, e, "accept(2)", null),
        }
    }
}

pub fn builtinSocketConnectNonblock(rt: *Runtime, recv: Value, addr_val: Value, exception_val: Value) Error!Value {
    const rio0 = try io.castIO(rt, recv);
    if (rio0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!addr_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(addr_val)});
    }
    const bytes = addr_val.cast(RString).slice();
    if (bytes.len < min_sockaddr_len or bytes.len > @sizeOf(std.c.sockaddr.storage)) {
        return rt.raiseWith(rt.eArgumentError, "invalid sockaddr");
    }
    var storage: std.c.sockaddr.storage = undefined;
    const dst: [*]u8 = @ptrCast(&storage);
    @memcpy(dst[0..bytes.len], bytes);
    const raise_exc = exception_val.isTruthy();

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);

    io.setNonblock(rio0.fd) catch {};
    while (true) {
        const rio = io_h.ptr();
        if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        const rc = std.c.connect(rio.fd, @ptrCast(&storage), @intCast(bytes.len));
        if (rc == 0) return Value.fromInt(0);
        const e = errno.last();
        switch (e) {
            .ISCONN => {
                if (!raise_exc) return Value.fromInt(0);
                return errno.raise(rt, e, "connect(2)", null);
            },
            .INPROGRESS, .ALREADY => {
                if (!raise_exc) return Value.fromSymbolId(try rt.intern("wait_writable"));
                return io.raiseIoConstError(rt, "EINPROGRESSWaitWritable", "connect(2) would block");
            },
            .INTR => try rt.checkInterruptsBlocking(),
            else => return errno.raise(rt, e, "connect(2)", null),
        }
    }
}

pub fn builtinSocketRecvNonblock(
    rt: *Runtime,
    recv: Value,
    maxlen_val: Value,
    flags_val: Value,
    mode_val: Value,
    outbuf_val: Value,
    exception_val: Value,
) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    const maxlen_i = try intArg(rt, maxlen_val);
    if (maxlen_i < 0) return rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)");
    const maxlen: usize = @intCast(maxlen_i);
    const flags = try cIntArg(rt, flags_val);
    const mode = try intArg(rt, mode_val);
    const with_addr = mode != 0;
    const raise_exc = exception_val.isTruthy();
    if (!outbuf_val.isNil() and !outbuf_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(outbuf_val)});
    }
    if (!outbuf_val.isNil() and outbuf_val.isFrozen()) {
        return rt.raiseFrozen(outbuf_val);
    }

    const scope = rt.newScope();
    defer scope.release();
    const out_h = if (!outbuf_val.isNil()) scope.holdRef(outbuf_val) else null;
    const io_h = scope.hold(RIO, recv);

    const buf = try rt.mem.alloc(u8, @max(maxlen, 1));
    defer rt.mem.free(buf);

    while (true) {
        const cur = io_h.ptr();
        if (cur.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        if (builtin.os.tag != .linux) io.setNonblock(cur.fd) catch {};
        var storage = std.mem.zeroes(std.c.sockaddr.storage);
        var addrlen: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
        const n = std.c.recvfrom(
            cur.fd,
            buf.ptr,
            maxlen,
            @bitCast(flags | std.c.MSG.DONTWAIT),
            if (with_addr) @ptrCast(&storage) else null,
            if (with_addr) &addrlen else null,
        );
        if (n >= 0) {
            return finishRecv(rt, cur.fd, buf[0..@intCast(n)], mode, &storage, addrlen, out_h);
        }
        const e = errno.last();
        switch (e) {
            .AGAIN => {
                if (!raise_exc) return Value.fromSymbolId(try rt.intern("wait_readable"));
                return io.raiseIoConstError(rt, "EAGAINWaitReadable", "recvfrom(2) would block");
            },
            .INTR => try rt.checkInterruptsBlocking(),
            else => return errno.raise(rt, e, "recvfrom(2)", null),
        }
    }
}

pub fn builtinSocketGetHostname(rt: *Runtime, _: Value) Error!Value {
    var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const name = std.posix.gethostname(&buf) catch |err| {
        return rt.raisef(rt.eSystemCallError, "gethostname: {s}", .{@errorName(err)});
    };
    return try rt.newString(name);
}

// std.c doesn't expose getservbyname/getservbyport/getifaddrs.
const Servent = extern struct {
    s_name: [*:0]u8,
    s_aliases: [*]?[*:0]u8,
    s_port: c_int,
    s_proto: [*:0]u8,
};

extern "c" fn getservbyname(name: [*:0]const u8, proto: ?[*:0]const u8) ?*Servent;
extern "c" fn getservbyport(port: c_int, proto: ?[*:0]const u8) ?*Servent;

const Ifaddrs = extern struct {
    ifa_next: ?*Ifaddrs,
    ifa_name: [*:0]u8,
    ifa_flags: c_uint,
    ifa_addr: ?*std.c.sockaddr,
    ifa_netmask: ?*std.c.sockaddr,
    ifa_dstaddr: ?*std.c.sockaddr,
    ifa_data: ?*anyopaque,
};

extern "c" fn getifaddrs(ifap: *?*Ifaddrs) c_int;
extern "c" fn freeifaddrs(ifa: *Ifaddrs) void;

pub fn builtinSocketGetservbyname(rt: *Runtime, name_val: Value, proto_val: Value) Error!Value {
    if (!name_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(name_val)});
    }
    var name_buf: [256]u8 = undefined;
    const ns = name_val.cast(RString).slice();
    if (std.mem.indexOfScalar(u8, ns, 0) != null) return rt.raiseWith(rt.eArgumentError, "string contains null byte");
    if (ns.len >= name_buf.len) return rt.raiseWith(rt.eArgumentError, "service name too long");
    @memcpy(name_buf[0..ns.len], ns);
    name_buf[ns.len] = 0;

    var proto_buf: [64]u8 = undefined;
    const proto_ptr: ?[*:0]const u8 = if (proto_val.isNil()) null else blk: {
        if (!proto_val.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(proto_val)});
        }
        const ps = proto_val.cast(RString).slice();
        if (std.mem.indexOfScalar(u8, ps, 0) != null) return rt.raiseWith(rt.eArgumentError, "string contains null byte");
        if (ps.len >= proto_buf.len) return rt.raiseWith(rt.eArgumentError, "protocol name too long");
        @memcpy(proto_buf[0..ps.len], ps);
        proto_buf[ps.len] = 0;
        break :blk @ptrCast(&proto_buf);
    };

    const se = getservbyname(@ptrCast(&name_buf), proto_ptr) orelse
        return raiseSocketError(rt, "no such service");
    const port_u16: u16 = @truncate(@as(u32, @bitCast(se.s_port)));
    return Value.fromInt(@intCast(std.mem.bigToNative(u16, port_u16)));
}

pub fn builtinSocketGetservbyport(rt: *Runtime, port_val: Value, proto_val: Value) Error!Value {
    const port_i = try intArg(rt, port_val);
    const port_u16 = std.math.cast(u16, port_i) orelse
        return rt.raisef(rt.eRangeError, "integer {d} out of range for port", .{port_i});
    const net_port: c_int = @intCast(std.mem.nativeToBig(u16, port_u16));

    var proto_buf: [64]u8 = undefined;
    const proto_ptr: ?[*:0]const u8 = if (proto_val.isNil()) null else blk: {
        if (!proto_val.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(proto_val)});
        }
        const ps = proto_val.cast(RString).slice();
        if (std.mem.indexOfScalar(u8, ps, 0) != null) return rt.raiseWith(rt.eArgumentError, "string contains null byte");
        if (ps.len >= proto_buf.len) return rt.raiseWith(rt.eArgumentError, "protocol name too long");
        @memcpy(proto_buf[0..ps.len], ps);
        proto_buf[ps.len] = 0;
        break :blk @ptrCast(&proto_buf);
    };

    const se = getservbyport(net_port, proto_ptr) orelse
        return raiseSocketError(rt, "no such service for port");
    return rt.newString(std.mem.span(se.s_name));
}

fn sockaddrBytesLen(sa: *const std.c.sockaddr) usize {
    if (@hasField(std.c.sockaddr, "len") and sa.len != 0) {
        return sa.len;
    }
    return switch (sa.family) {
        std.c.AF.INET => @sizeOf(std.c.sockaddr.in),
        std.c.AF.INET6 => @sizeOf(std.c.sockaddr.in6),
        std.c.AF.UNIX => @sizeOf(std.c.sockaddr.un),
        else => @offsetOf(std.c.sockaddr, "family") + @sizeOf(std.c.sa_family_t),
    };
}

fn copyIfaSockaddr(rt: *Runtime, maybe_sa: ?*std.c.sockaddr) Error!Value {
    const sa = maybe_sa orelse return Value.qnil;
    const len = sockaddrBytesLen(sa);
    if (len == 0) return Value.qnil;

    // KAME/Darwin embeds link-local IPv6 interface index in bytes 2..3 of sin6_addr.
    if (builtin.os.tag.isDarwin() and sa.family == std.c.AF.INET6 and len >= @sizeOf(std.c.sockaddr.in6)) {
        var sa6: std.c.sockaddr.in6 = undefined;
        const src: [*]const u8 = @ptrCast(sa);
        @memcpy(std.mem.asBytes(&sa6), src[0..@sizeOf(std.c.sockaddr.in6)]);
        if (sa6.addr[0] == 0xfe and (sa6.addr[1] & 0xc0) == 0x80 and
            sa6.scope_id == 0 and (sa6.addr[2] != 0 or sa6.addr[3] != 0))
        {
            sa6.scope_id = (@as(u32, sa6.addr[2]) << 8) | sa6.addr[3];
            sa6.addr[2] = 0;
            sa6.addr[3] = 0;
        }
        return rt.newStringIn(std.mem.asBytes(&sa6), .ascii_8bit);
    }

    const src: [*]const u8 = @ptrCast(sa);
    return rt.newStringIn(src[0..len], .ascii_8bit);
}

pub fn builtinSocketGetifaddrs(rt: *Runtime) Error!Value {
    var head: ?*Ifaddrs = null;
    if (getifaddrs(&head) < 0) {
        return errno.raise(rt, errno.last(), "getifaddrs(3)", null);
    }
    defer if (head) |h| freeifaddrs(h);

    const scope = rt.newScope();
    defer scope.release();
    const out = scope.hold(RArray, try RArray.init(rt, 8, rt.cArray));

    const iff_broadcast: c_uint = 0x2;
    const iff_pointopoint: c_uint = 0x10;

    var cur = head;
    while (cur) |ifa| : (cur = ifa.ifa_next) {
        const inner = rt.newScope();
        defer inner.release();

        const name_h = inner.holdRef(try rt.newString(std.mem.span(ifa.ifa_name)));
        const idx = std.c.if_nametoindex(ifa.ifa_name);
        const addr_h = inner.holdRef(try copyIfaSockaddr(rt, ifa.ifa_addr));
        const netmask_h = inner.holdRef(try copyIfaSockaddr(rt, ifa.ifa_netmask));
        const broad_h = inner.holdRef(if ((ifa.ifa_flags & iff_broadcast) != 0)
            try copyIfaSockaddr(rt, ifa.ifa_dstaddr)
        else
            Value.qnil);
        const dst_h = inner.holdRef(if ((ifa.ifa_flags & iff_pointopoint) != 0)
            try copyIfaSockaddr(rt, ifa.ifa_dstaddr)
        else
            Value.qnil);

        const entry_h = inner.hold(RArray, try RArray.init(rt, 7, rt.cArray));
        entry_h.ptr().pushPresized(rt.heap, name_h.get());
        entry_h.ptr().pushPresized(rt.heap, Value.fromInt(@intCast(idx)));
        entry_h.ptr().pushPresized(rt.heap, Value.fromInt(@intCast(ifa.ifa_flags)));
        entry_h.ptr().pushPresized(rt.heap, addr_h.get());
        entry_h.ptr().pushPresized(rt.heap, netmask_h.get());
        entry_h.ptr().pushPresized(rt.heap, broad_h.get());
        entry_h.ptr().pushPresized(rt.heap, dst_h.get());
        try out.ptr().push(rt, entry_h.get());
    }
    return out.get();
}

// Zig std.c does not expose BSD/Darwin getpeereid(3).
extern "c" fn getpeereid(fd: c_int, euid: *std.c.uid_t, egid: *std.c.gid_t) c_int;

pub fn builtinSocketGetpeereid(rt: *Runtime, recv: Value) Error!Value {
    const rio = try io.castIO(rt, recv);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    var euid: std.c.uid_t = 0;
    var egid: std.c.gid_t = 0;
    if (builtin.os.tag == .linux) {
        const Ucred = extern struct {
            pid: std.c.pid_t,
            uid: std.c.uid_t,
            gid: std.c.gid_t,
        };
        var cred: Ucred = std.mem.zeroes(Ucred);
        var len: std.c.socklen_t = @sizeOf(Ucred);
        if (std.c.getsockopt(rio.fd, std.c.SOL.SOCKET, std.c.SO.PEERCRED, &cred, &len) < 0) {
            return errno.raise(rt, errno.last(), "getsockopt(SO_PEERCRED)", null);
        }
        euid = cred.uid;
        egid = cred.gid;
    } else {
        if (getpeereid(rio.fd, &euid, &egid) < 0) {
            return errno.raise(rt, errno.last(), "getpeereid(3)", null);
        }
    }

    const ary = try rt.newArray(2);
    const a = ary.cast(RArray);
    a.pushPresized(rt.heap, Value.fromInt(@intCast(euid)));
    a.pushPresized(rt.heap, Value.fromInt(@intCast(egid)));
    return ary;
}

fn cmsgAlign(len: usize) usize {
    return std.mem.alignForward(usize, len, std.c.cmsg_align);
}

fn cmsgLen(len: usize) usize {
    return cmsgAlign(@sizeOf(std.c.cmsghdr)) + len;
}

fn cmsgSpace(len: usize) usize {
    return cmsgAlign(@sizeOf(std.c.cmsghdr)) + cmsgAlign(len);
}

fn discardCmsgRights(ctrl_buf: []const u8, ctrl_len: usize, is_peek: bool) void {
    // BSD/Darwin kernels do not allocate new fds on recvmsg(..., MSG_PEEK).
    if (is_peek and builtin.os.tag != .linux) return;
    const hdr_aligned = cmsgAlign(@sizeOf(std.c.cmsghdr));
    var off: usize = 0;
    while (off + @sizeOf(std.c.cmsghdr) <= ctrl_len) {
        const cmh: *const std.c.cmsghdr = @ptrCast(@alignCast(ctrl_buf.ptr + off));
        const clen: usize = @intCast(cmh.len);
        if (clen < hdr_aligned) break;
        const data_start = off + hdr_aligned;
        const data_end = @min(off + clen, ctrl_len);
        if (cmh.level == std.c.SOL.SOCKET and cmh.type == std.c.SCM.RIGHTS and data_start < data_end) {
            var pos = data_start;
            while (pos + @sizeOf(c_int) <= data_end) : (pos += @sizeOf(c_int)) {
                const fd = std.mem.bytesToValue(c_int, ctrl_buf[pos .. pos + @sizeOf(c_int)]);
                _ = std.c.close(fd);
            }
        }
        off += cmsgAlign(clen);
    }
}

pub fn builtinSocketSendmsg(
    rt: *Runtime,
    recv: Value,
    mesg_val: Value,
    flags_val: Value,
    dest_val: Value,
    controls_val: Value,
    blocking_val: Value,
    exception_val: Value,
) Error!Value {
    const rio0 = try io.castIO(rt, recv);
    if (rio0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    if (!mesg_val.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(mesg_val)});
    }
    const flags = try cIntArg(rt, flags_val);
    const blocking = blocking_val.isTruthy();
    const raise_exc = exception_val.isTruthy();

    var dest_storage: [128]u8 align(@alignOf(std.c.sockaddr)) = undefined;
    var dest_len: usize = 0;
    if (!dest_val.isNil()) {
        if (!dest_val.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(dest_val)});
        }
        const dbytes = dest_val.cast(RString).slice();
        if (dbytes.len < min_sockaddr_len or dbytes.len > dest_storage.len) {
            return rt.raiseWith(rt.eArgumentError, "invalid sockaddr");
        }
        @memcpy(dest_storage[0..dbytes.len], dbytes);
        dest_len = dbytes.len;
    }

    var ctrl_buf: ?[]align(@alignOf(std.c.cmsghdr)) u8 = null;
    defer if (ctrl_buf) |b| rt.mem.free(b);
    if (!controls_val.isNil()) {
        if (!controls_val.isArray()) {
            return rt.raiseWith(rt.eTypeError, "controls must be an Array");
        }
        const controls = controls_val.cast(RArray).slice();
        var total_space: usize = 0;
        for (controls) |c| {
            if (!c.isArray()) return rt.raiseWith(rt.eTypeError, "control entry must be an Array");
            const tuple = c.cast(RArray).slice();
            if (tuple.len != 3 or !tuple[2].isString()) {
                return rt.raiseWith(rt.eTypeError, "invalid control entry");
            }
            total_space += cmsgSpace(tuple[2].cast(RString).byteLen());
        }
        if (total_space > 0) {
            const buf = try rt.mem.alignedAlloc(u8, .fromByteUnits(@alignOf(std.c.cmsghdr)), total_space);
            ctrl_buf = buf;
            @memset(buf, 0);
            const hdr_aligned = cmsgAlign(@sizeOf(std.c.cmsghdr));
            var off: usize = 0;
            for (controls) |c| {
                const tuple = c.cast(RArray).slice();
                const level = try cIntArg(rt, tuple[0]);
                const ctype = try cIntArg(rt, tuple[1]);
                const data = tuple[2].cast(RString).slice();
                const hdr: *std.c.cmsghdr = @ptrCast(@alignCast(buf.ptr + off));
                hdr.* = std.mem.zeroes(std.c.cmsghdr);
                hdr.len = @intCast(cmsgLen(data.len));
                hdr.level = level;
                hdr.type = ctype;
                if (data.len > 0) {
                    @memcpy(buf[off + hdr_aligned .. off + hdr_aligned + data.len], data);
                }
                off += cmsgSpace(data.len);
            }
        }
    }

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);
    const mesg_h = scope.hold(RString, mesg_val);

    while (true) {
        const cur_io = io_h.ptr();
        if (cur_io.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
        const mbytes = mesg_h.ptr().slice();
        var iov = std.c.iovec_const{ .base = mbytes.ptr, .len = mbytes.len };
        var mh = std.mem.zeroes(std.c.msghdr_const);
        mh.iov = @ptrCast(&iov);
        mh.iovlen = 1;
        if (dest_len > 0) {
            mh.name = @ptrCast(&dest_storage);
            mh.namelen = @intCast(dest_len);
        }
        if (ctrl_buf) |b| {
            mh.control = b.ptr;
            mh.controllen = @intCast(b.len);
        }
        if (!blocking and builtin.os.tag != .linux) io.setNonblock(cur_io.fd) catch {};
        const n = std.c.sendmsg(cur_io.fd, &mh, @bitCast(flags | std.c.MSG.DONTWAIT));
        if (n >= 0) return Value.fromInt(@intCast(n));
        const e = errno.last();
        switch (e) {
            .AGAIN => {
                if (blocking) {
                    try rt.checkThreadInterrupt(true);
                    try io.parkSocket(rt, cur_io, .write, "IO wait failed");
                    try rt.checkInterruptsBlocking();
                } else {
                    if (!raise_exc) return Value.fromSymbolId(try rt.intern("wait_writable"));
                    return io.raiseIoConstError(rt, "EAGAINWaitWritable", "sendmsg(2) would block");
                }
            },
            .INTR => try rt.checkInterruptsBlocking(),
            else => return errno.raise(rt, e, "sendmsg(2)", null),
        }
    }
}

pub fn builtinSocketRecvmsg(
    rt: *Runtime,
    recv: Value,
    maxdatlen_val: Value,
    flags_val: Value,
    maxctllen_val: Value,
    scm_rights_val: Value,
    blocking_val: Value,
    exception_val: Value,
) Error!Value {
    const rio0 = try io.castIO(rt, recv);
    if (rio0.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    const grow_data = maxdatlen_val.isNil();
    const grow_ctrl = maxctllen_val.isNil();
    var maxdatlen: usize = if (grow_data) 4096 else blk: {
        const n = try intArg(rt, maxdatlen_val);
        if (n < 0) return rt.raiseWith(rt.eArgumentError, "negative string size");
        break :blk @intCast(n);
    };
    var maxctllen: usize = if (grow_ctrl) 4096 else blk: {
        const n = try intArg(rt, maxctllen_val);
        if (n < 0) return rt.raiseWith(rt.eArgumentError, "negative control length");
        break :blk @intCast(n);
    };
    const orig_flags = try cIntArg(rt, flags_val);
    const request_scm_rights = scm_rights_val.isTruthy();
    const blocking = blocking_val.isTruthy();
    const raise_exc = exception_val.isTruthy();

    var grow_buffer = grow_data or grow_ctrl;
    var cur_flags = orig_flags;

    const scope = rt.newScope();
    defer scope.release();
    const io_h = scope.hold(RIO, recv);

    var dat_buf = try rt.mem.alloc(u8, @max(maxdatlen, 1));
    defer rt.mem.free(dat_buf);
    var ctrl_buf = try rt.mem.alignedAlloc(u8, .fromByteUnits(@alignOf(std.c.cmsghdr)), @max(maxctllen, 1));
    defer rt.mem.free(ctrl_buf);

    var name_storage: std.c.sockaddr.storage = undefined;
    var got: usize = 0;
    var namelen: std.c.socklen_t = 0;
    var rflags: u32 = 0;
    var ctrl_len: usize = 0;
    var final_peek: bool = false;

    while (true) {
        if (maxdatlen > dat_buf.len) {
            const next = try rt.mem.alloc(u8, maxdatlen);
            rt.mem.free(dat_buf);
            dat_buf = next;
        }
        if (maxctllen > ctrl_buf.len) {
            const next = try rt.mem.alignedAlloc(u8, .fromByteUnits(@alignOf(std.c.cmsghdr)), maxctllen);
            rt.mem.free(ctrl_buf);
            ctrl_buf = next;
        }

        const cur_io = io_h.ptr();
        if (cur_io.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

        name_storage = std.mem.zeroes(std.c.sockaddr.storage);
        var iov = std.c.iovec{ .base = dat_buf.ptr, .len = maxdatlen };
        var mh = std.mem.zeroes(std.c.msghdr);
        mh.name = @ptrCast(&name_storage);
        mh.namelen = @sizeOf(std.c.sockaddr.storage);
        mh.iov = @ptrCast(&iov);
        mh.iovlen = 1;
        mh.control = if (maxctllen > 0) ctrl_buf.ptr else null;
        mh.controllen = @intCast(maxctllen);

        const call_flags: c_int = if (grow_buffer) (cur_flags | std.c.MSG.PEEK) else cur_flags;
        const is_peek = (call_flags & std.c.MSG.PEEK) != 0;
        if (!blocking and builtin.os.tag != .linux) io.setNonblock(cur_io.fd) catch {};
        const n = std.c.recvmsg(cur_io.fd, &mh, @bitCast(call_flags | std.c.MSG.DONTWAIT));
        if (n == 0 and fdSocktype(cur_io.fd) == std.c.SOCK.STREAM) {
            if (mh.controllen > 0) discardCmsgRights(ctrl_buf, @intCast(mh.controllen), is_peek);
            return Value.qnil;
        }
        if (n < 0) {
            const e = errno.last();
            switch (e) {
                .AGAIN => {
                    if (blocking) {
                        try rt.checkThreadInterrupt(true);
                        try io.parkSocket(rt, cur_io, .read, "IO wait failed");
                        try rt.checkInterruptsBlocking();
                        continue;
                    } else {
                        if (!raise_exc) return Value.fromSymbolId(try rt.intern("wait_readable"));
                        return io.raiseIoConstError(rt, "EAGAINWaitReadable", "recvmsg(2) would block");
                    }
                },
                .INTR => {
                    try rt.checkInterruptsBlocking();
                    continue;
                },
                else => return errno.raise(rt, e, "recvmsg(2)", null),
            }
        }

        const n_u: usize = @intCast(n);
        const clen_u: usize = @intCast(mh.controllen);
        if (grow_buffer) {
            var grown = false;
            if (grow_data and n_u == maxdatlen and maxdatlen < 16 * 1024 * 1024) {
                maxdatlen *= 2;
                grown = true;
            }
            if (grow_ctrl and (mh.flags & std.c.MSG.CTRUNC) != 0 and maxctllen < 16 * 1024 * 1024) {
                maxctllen *= 2;
                grown = true;
            }
            if (grown) {
                if (clen_u > 0) discardCmsgRights(ctrl_buf, clen_u, is_peek);
                continue;
            }
            grow_buffer = false;
            if (call_flags != orig_flags) {
                if (clen_u > 0) discardCmsgRights(ctrl_buf, clen_u, is_peek);
                cur_flags = orig_flags;
                continue;
            }
        }

        got = n_u;
        namelen = mh.namelen;
        rflags = mh.flags;
        ctrl_len = clen_u;
        final_peek = is_peek;
        break;
    }

    const data_h = scope.holdRef(try rt.newStringIn(dat_buf[0..got], .ascii_8bit));
    const clamped_name: usize = @min(@as(usize, @intCast(namelen)), @sizeOf(std.c.sockaddr.storage));
    const name_bytes: [*]const u8 = @ptrCast(&name_storage);
    const sa_h = scope.holdRef(try rt.newStringIn(name_bytes[0..clamped_name], .ascii_8bit));
    const ctls_h = scope.hold(RArray, try RArray.init(rt, 0, rt.cArray));

    const hdr_aligned = cmsgAlign(@sizeOf(std.c.cmsghdr));
    var off: usize = 0;
    while (off + @sizeOf(std.c.cmsghdr) <= ctrl_len) {
        const cmh: *const std.c.cmsghdr = @ptrCast(@alignCast(ctrl_buf.ptr + off));
        const clen: usize = @intCast(cmh.len);
        if (clen < hdr_aligned) break;
        const data_start = off + hdr_aligned;
        const data_end = @min(off + clen, ctrl_len);
        const cdata = if (data_start < data_end) ctrl_buf[data_start..data_end] else ctrl_buf[0..0];

        const inner = rt.newScope();
        defer inner.release();
        const cdata_h = inner.holdRef(try rt.newStringIn(cdata, .ascii_8bit));
        var rights_v: Value = Value.qnil;

        if (cmh.level == std.c.SOL.SOCKET and cmh.type == std.c.SCM.RIGHTS and cdata.len >= @sizeOf(c_int)) {
            if (request_scm_rights and !final_peek) {
                const count = cdata.len / @sizeOf(c_int);
                const r_h = inner.hold(RArray, try RArray.init(rt, count, rt.cArray));
                var pos: usize = 0;
                while (pos + @sizeOf(c_int) <= cdata.len) : (pos += @sizeOf(c_int)) {
                    const fd = std.mem.bytesToValue(c_int, cdata[pos .. pos + @sizeOf(c_int)]);
                    setCloexec(fd) catch {};
                    r_h.ptr().pushPresized(rt.heap, Value.fromInt(@intCast(fd)));
                }
                rights_v = r_h.get();
            } else if (!final_peek or builtin.os.tag == .linux) {
                var pos: usize = 0;
                while (pos + @sizeOf(c_int) <= cdata.len) : (pos += @sizeOf(c_int)) {
                    const fd = std.mem.bytesToValue(c_int, cdata[pos .. pos + @sizeOf(c_int)]);
                    _ = std.c.close(fd);
                }
            }
        }

        const rights_h = inner.holdRef(rights_v);
        const tuple_h = inner.hold(RArray, try RArray.init(rt, 4, rt.cArray));
        tuple_h.ptr().pushPresized(rt.heap, Value.fromInt(@intCast(cmh.level)));
        tuple_h.ptr().pushPresized(rt.heap, Value.fromInt(@intCast(cmh.type)));
        tuple_h.ptr().pushPresized(rt.heap, cdata_h.get());
        tuple_h.ptr().pushPresized(rt.heap, rights_h.get());
        try ctls_h.ptr().push(rt, tuple_h.get());

        off += cmsgAlign(clen);
    }

    const out = try rt.newArray(4);
    const a = out.cast(RArray);
    a.pushPresized(rt.heap, data_h.get());
    a.pushPresized(rt.heap, sa_h.get());
    a.pushPresized(rt.heap, Value.fromInt(@intCast(rflags)));
    a.pushPresized(rt.heap, ctls_h.get());
    return out;
}

const testing = std.testing;
const Process = @import("process.zig").Process;

test "TCPSocket and TCPServer exchange data across green threads" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\server = TCPServer.new("127.0.0.1", 0)
        \\port = server.addr[1]
        \\t = Thread.new do
        \\  client = server.accept
        \\  msg = client.recv(100)
        \\  client.write("echo:" + msg)
        \\  client.close
        \\end
        \\sock = TCPSocket.new("127.0.0.1", port)
        \\sock.write("hello")
        \\reply = sock.read
        \\sock.close
        \\t.join
        \\server.close
        \\[reply, sock.closed?, server.closed?].inspect
    );
    try testing.expectEqualStrings("[\"echo:hello\", true, true]", v.cast(RString).slice());
}

test "UNIXSocket.pair communicates across green threads using non-blocking fds" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s1, s2 = UNIXSocket.pair
        \\received = nil
        \\t = Thread.new { received = s1.recv(64) }
        \\Thread.pass
        \\s2.send("ping", 0)
        \\t.join
        \\s1.close
        \\s2.close
        \\received.inspect
    );
    try testing.expectEqualStrings("\"ping\"", v.cast(RString).slice());
}

test "UDPSocket sends and receives datagrams" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\srv = UDPSocket.new
        \\srv.bind("127.0.0.1", 0)
        \\port = srv.addr[1]
        \\cli = UDPSocket.new
        \\cli.send("udp!", 0, "127.0.0.1", port)
        \\data, from = srv.recvfrom(64)
        \\srv.close
        \\cli.close
        \\[data, from[0], from[3]].inspect
    );
    try testing.expectEqualStrings("[\"udp!\", \"AF_INET\", \"127.0.0.1\"]", v.cast(RString).slice());
}

test "Socket.pack_sockaddr_in and unpack_sockaddr_in round-trip" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\packed = Socket.pack_sockaddr_in(8080, "127.0.0.1")
        \\Socket.unpack_sockaddr_in(packed).inspect
    );
    try testing.expectEqualStrings("[8080, \"127.0.0.1\"]", v.cast(RString).slice());
}

test "sockets are always O_NONBLOCK and Thread#kill interrupts a blocked accept" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const srv = try vm.evalString(mem, "$srv = TCPServer.new('127.0.0.1', 0); $srv");
    const flags = std.c.fcntl(srv.cast(RIO).fd, std.c.F.GETFL, @as(c_int, 0));
    const nonblock: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    try testing.expect((flags & nonblock) != 0);

    const v = try vm.evalString(mem,
        \\t = Thread.new { $srv.accept }
        \\Thread.pass
        \\t.kill
        \\r = t.value
        \\$srv.close
        \\[r, t.status].inspect
    );
    try testing.expectEqualStrings("[nil, false]", v.cast(RString).slice());
}

test "Thread#raise and #kill reach a thread in a slow getaddrinfo, and teardown doesn't wait for it" {
    // mDNSResponder takes about five seconds to give up on a `.local` name nobody has.
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        \\t = Thread.new { Addrinfo.getaddrinfo("zruby-no-such-host-1.local", 80) rescue $!.message }
        \\sleep 0.1
        \\t.raise "boom"
        \\u = Thread.new { Addrinfo.getaddrinfo("zruby-no-such-host-2.local", 80) }
        \\sleep 0.1
        \\u.kill
        \\u.join
        \\Thread.new { Addrinfo.getaddrinfo("zruby-no-such-host-3.local", 80) }
        \\sleep 0.1
        \\[t.value, u.alive?, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0 < 2].inspect
    );
    try testing.expectEqualStrings("[\"boom\", false, true]", v.cast(RString).slice());
}

test "*_nonblock methods return :wait_readable/:wait_writable or raise IO::Wait* without blocking" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\srv = TCPServer.new("127.0.0.1", 0)
        \\port = srv.addr[1]
        \\a1 = srv.accept_nonblock(exception: false)
        \\a2 = begin
        \\  srv.accept_nonblock
        \\rescue IO::WaitReadable => e
        \\  e.class
        \\end
        \\s1, s2 = UNIXSocket.pair
        \\r1 = s1.recv_nonblock(10, 0, exception: false)
        \\r2 = s1.read_nonblock(10, exception: false)
        \\s2.write_nonblock("hi")
        \\got = s1.read_nonblock(10)
        \\s1.close
        \\s2.close
        \\srv.close
        \\[a1, a2 == IO::EAGAINWaitReadable, r1, r2, got].inspect
    );
    try testing.expectEqualStrings("[:wait_readable, true, :wait_readable, :wait_readable, \"hi\"]", v.cast(RString).slice());
}

test "IO#wait_readable and IO.select support timeouts and multi-fd readiness across green threads" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s1, s2 = UNIXSocket.pair
        \\s3, s4 = UNIXSocket.pair
        \\t_out = s1.wait_readable(0.01)
        \\sel_out = IO.select([s1, s3], nil, nil, 0.01)
        \\t = Thread.new do
        \\  Thread.pass
        \\  s4.write("ready")
        \\end
        \\res = IO.select([s1, s3], nil, nil, 1)
        \\w = s3.wait_readable(1)
        \\got = s3.read_nonblock(10)
        \\t.join
        \\[s1, s2, s3, s4].each(&:close)
        \\[t_out, sel_out, res[0].length, res[0][0].equal?(s3), w.equal?(s3), got].inspect
    );
    try testing.expectEqualStrings("[nil, nil, 1, true, true, \"ready\"]", v.cast(RString).slice());
}

test "Socket.new and Socket.pair accept Symbol and String domains and types" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s1 = Socket.new(:INET, :DGRAM)
        \\s2 = Socket.new("AF_INET", "SOCK_STREAM")
        \\a, b = Socket.pair(:UNIX, :STREAM)
        \\a.write("ok")
        \\got = b.read(2)
        \\[s1, s2, a, b].each(&:close)
        \\[s1.is_a?(Socket), s2.is_a?(Socket), got].inspect
    );
    try testing.expectEqualStrings("[true, true, \"ok\"]", v.cast(RString).slice());

    _ = try vm.expectRaises(mem, vm.eTypeError(), "Socket.new(:INET, :STREAM, :TCP)");
}

test "Socket::Option and BasicSocket#getsockopt/#setsockopt round-trip options" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s = Socket.new(:INET, :STREAM)
        \\s.setsockopt(:SOCKET, :REUSEADDR, true)
        \\reuse = s.getsockopt(:SOCKET, :REUSEADDR)
        \\s.setsockopt(Socket::Option.linger(true, 5))
        \\linger = s.getsockopt(:SOCKET, :LINGER)
        \\type_opt = s.getsockopt(Socket::SOL_SOCKET, Socket::SO_TYPE)
        \\err_cls = begin
        \\  s.getsockopt(Socket::SOL_SOCKET, -1)
        \\rescue SystemCallError => e
        \\  e.class
        \\end
        \\s.close
        \\[
        \\  reuse.class == Socket::Option,
        \\  reuse.bool,
        \\  linger.linger,
        \\  linger.inspect,
        \\  type_opt.int == Socket::SOCK_STREAM,
        \\  err_cls == Errno::ENOPROTOOPT,
        \\  Socket::Constants.const_defined?(:SO_LINGER, false),
        \\  Socket::Constants.const_defined?(:SCM_RIGHTS, false),
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, [true, 5], \"#<Socket::Option: INET SOCKET LINGER on 5sec>\", true, true, true, true]",
        v.cast(RString).slice(),
    );
}

test "Addrinfo predicates, marshal round-trip, and BasicSocket address methods" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\srv = TCPServer.new("0.0.0.0", 0)
        \\ca = srv.connect_address
        \\cli = ca.connect
        \\acc = srv.accept
        \\local_a = cli.local_address
        \\remote_a = cli.remote_address
        \\marshaled = Marshal.load(Marshal.dump(Addrinfo.tcp("127.0.0.1", 80)))
        \\v4 = Addrinfo.ip("::ffff:192.168.1.5").ipv6_to_ipv4
        \\cli.close
        \\acc.close
        \\srv.close
        \\[
        \\  ca.ip_address,
        \\  remote_a.ip_port == ca.ip_port,
        \\  local_a.socktype == Socket::SOCK_STREAM,
        \\  marshaled.inspect,
        \\  v4.ip_address,
        \\  v4.ipv4_private?,
        \\  Addrinfo.ip("127.0.0.1").ipv4_loopback?,
        \\  Addrinfo.ip("::1").ipv6_loopback?,
        \\  Addrinfo.unix("/tmp/test.sock").inspect,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[\"127.0.0.1\", true, true, \"#<Addrinfo: 127.0.0.1:80 TCP>\", \"192.168.1.5\", true, true, true, \"#<Addrinfo: /tmp/test.sock SOCK_STREAM>\"]",
        v.cast(RString).slice(),
    );
}

test "Socket resolution, ifaddrs, accept/recvfrom, and tcp/udp server helpers" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\ai = Socket.getaddrinfo("127.0.0.1", "discard", :INET, :STREAM, Socket::IPPROTO_TCP)[0]
        \\ni = Socket.getnameinfo(["AF_INET", 9, "127.0.0.1"], Socket::NI_NUMERICHOST | Socket::NI_NUMERICSERV)
        \\serv_p = Socket.getservbyname("discard", "tcp")
        \\serv_n = Socket.getservbyport(514, "udp")
        \\ifas = Socket.getifaddrs
        \\ips = Socket.ip_address_list
        \\res_err = begin
        \\  Socket.getaddrinfo("127.0.0.1", 80, "AF_UNIX")
        \\rescue Socket::ResolutionError => e
        \\  e.error_code.is_a?(Integer)
        \\end
        \\srv_socks = Socket.tcp_server_sockets("127.0.0.1", 0)
        \\port = srv_socks[0].local_address.ip_port
        \\msg = Socket.tcp("127.0.0.1", port) do |cli|
        \\  acc, peer = srv_socks[0].accept
        \\  cli.write("ping")
        \\  got = acc.recv(4)
        \\  acc.close
        \\  [got, peer.is_a?(Addrinfo), cli.binmode?]
        \\end
        \\srv_socks.each(&:close)
        \\u1 = Socket.new(:INET, :DGRAM)
        \\u1.bind(Socket.sockaddr_in(0, "127.0.0.1"))
        \\u2 = Socket.new(:INET, :DGRAM)
        \\u2.send("udp", 0, u1.local_address)
        \\d, from = u1.recvfrom(16)
        \\u1.close
        \\u2.close
        \\[
        \\  ai[0..3],
        \\  ni,
        \\  serv_p,
        \\  serv_n,
        \\  ifas.any? { |i| i.is_a?(Socket::Ifaddr) && i.ifindex > 0 },
        \\  ips.any?(&:ipv4_loopback?),
        \\  res_err,
        \\  msg,
        \\  d,
        \\  from.ip_address,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[[\"AF_INET\", 9, \"127.0.0.1\", \"127.0.0.1\"], [\"127.0.0.1\", \"9\"], 9, \"syslog\", true, true, true, [\"ping\", true, true], \"udp\", \"127.0.0.1\"]",
        v.cast(RString).slice(),
    );
}

test "BasicSocket, IPSocket, TCPSocket, UDPSocket, and UNIXSocket Group 4 behavior" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\srv = TCPServer.new("127.0.0.1", 0)
        \\gets_err = begin; srv.gets; rescue SystemCallError => e; e.class; end
        \\srv.close_read
        \\half_closed = srv.closed?
        \\srv.close_write
        \\fully_closed = srv.closed?
        \\
        \\u1 = UDPSocket.new
        \\u1.bind("127.0.0.1", 0)
        \\u2 = UDPSocket.new
        \\u2.send("hello", 0, u1.getsockname)
        \\u_msg, u_from = u1.recvfrom(16)
        \\u_insp = u1.inspect
        \\u1.close
        \\u2.close
        \\
        \\p1, p2 = UNIXSocket.pair
        \\p1.write("ux")
        \\ux_res = p2.recvfrom(8)
        \\euid, egid = p1.getpeereid
        \\p1.close
        \\p2.close
        \\
        \\[
        \\  gets_err == Errno::ENOTCONN,
        \\  half_closed,
        \\  fully_closed,
        \\  IPSocket.getaddress("127.0.0.1"),
        \\  u_msg,
        \\  u_from[0],
        \\  u_insp.start_with?("#<UDPSocket:fd ") && u_insp.include?(", AF_INET, 127.0.0.1, "),
        \\  ux_res,
        \\  euid == Process.euid && egid == Process.egid,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[true, false, true, \"127.0.0.1\", \"hello\", \"AF_INET\", true, [\"ux\", [\"AF_UNIX\", \"\"]], true]",
        v.cast(RString).slice(),
    );
}

test "Socket::AncillaryData, sendmsg/recvmsg, and UNIXSocket#send_io/#recv_io" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\p4 = Socket::AncillaryData.ip_pktinfo(Addrinfo.ip("127.0.0.1"), 4, Addrinfo.ip("127.0.0.5"))
        \\a4, idx4, sd4 = p4.ip_pktinfo
        \\p6 = Socket::AncillaryData.ipv6_pktinfo(Addrinfo.ip("::1"), 4)
        \\
        \\u1 = Socket.new(:INET, :DGRAM)
        \\u1.bind(Socket.sockaddr_in(0, "127.0.0.1"))
        \\u2 = Socket.new(:INET, :DGRAM)
        \\sent = u2.sendmsg("msg", 0, u1.local_address)
        \\m, from, fl = u1.recvmsg
        \\u1.close
        \\u2.close
        \\
        \\r, w = IO.pipe
        \\w.write("passed")
        \\w.close
        \\s1, s2 = UNIXSocket.pair
        \\s1.send_io(r)
        \\r.close
        \\got_io = s2.recv_io
        \\passed_data = got_io.read
        \\got_io.close
        \\s1.close
        \\s2.close
        \\
        \\[
        \\  a4.ip_address,
        \\  idx4,
        \\  sd4.ip_address,
        \\  p6.ipv6_pktinfo_addr.ip_address,
        \\  p6.ipv6_pktinfo_ifindex,
        \\  p6.cmsg_is?(:IPV6, :PKTINFO),
        \\  sent,
        \\  m,
        \\  from.ip_address,
        \\  fl.is_a?(Integer),
        \\  passed_data,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[\"127.0.0.1\", 4, \"127.0.0.5\", \"::1\", 4, true, 3, \"msg\", \"127.0.0.1\", true, \"passed\"]",
        v.cast(RString).slice(),
    );
}

test "IO#timeout= with Socket#connect and Socket#ioctl with unsigned request codes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s = Socket.new(:INET, :DGRAM)
        \\t0 = s.timeout
        \\s.timeout = 0.5
        \\t1 = s.timeout
        \\s.timeout = nil
        \\t2 = s.timeout
        \\neg_err = begin; s.timeout = -1; rescue ArgumentError => e; e.class; end
        \\str_err = begin; s.timeout = "1"; rescue TypeError => e; e.class; end
        \\s.close
        \\[t0, t1, t2, neg_err == ArgumentError, str_err == TypeError].inspect
    );
    try testing.expectEqualStrings("[nil, 0.5, nil, true, true]", v.cast(RString).slice());
}

test "IO#timeout raises IO::TimeoutError from socket waits" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\a, b = UNIXSocket.pair
        \\a.timeout = 0.02
        \\recv = begin; a.recv(1); rescue IO::TimeoutError => e; e.message; end
        \\srv = TCPServer.new("127.0.0.1", 0)
        \\srv.timeout = 0.02
        \\accept = begin; srv.accept; rescue IO::TimeoutError => e; e.message; end
        \\srv.nonblock = false
        \\accept_blk = begin; srv.accept; rescue IO::TimeoutError => e; e.message; end
        \\still_blk = !srv.nonblock?
        \\s = Socket.new(:INET, :STREAM)
        \\sa = Socket.sockaddr_in(srv.addr[1], "127.0.0.1")
        \\s.timeout = 1r/2
        \\c1 = s.connect(sa)
        \\c2 = begin; s.connect(sa); rescue => e; e.class; end
        \\[a, b, s, srv].each(&:close)
        \\[recv, accept, accept_blk, still_blk, c1, c2].inspect
    );
    try testing.expectEqualStrings(
        "[\"Timed out waiting for IO to become readable!\", \"Timed out waiting for IO to become readable!\", \"Timed out waiting for IO to become readable!\", true, 0, Errno::EISCONN]",
        v.cast(RString).slice(),
    );
}

test "Socket.unpack_sockaddr_un preserves leading NUL and getservbyport validates port range" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\sa = Socket.pack_sockaddr_un("\0foo")
        \\unpacked = Socket.unpack_sockaddr_un(sa)
        \\ai_path = Addrinfo.unix("\0foo").unix_path
        \\hi = begin; Socket.getservbyport(65536 + 80); rescue => e; e.class; end
        \\lo = begin; Socket.getservbyport(-1); rescue => e; e.class; end
        \\nul_svc = begin; Socket.getservbyname("http\0x"); rescue => e; e.class; end
        \\nul_host = begin; Addrinfo.getaddrinfo("127.0.0.1\0x", 80); rescue => e; e.class; end
        \\[unpacked == "\0foo", ai_path == "\0foo", hi, lo, nul_svc, nul_host].inspect
    );
    try testing.expectEqualStrings("[true, true, RangeError, RangeError, ArgumentError, ArgumentError]", v.cast(RString).slice());
}

test "Linux abstract unix socket names keep their leading NUL" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\name = "\0zruby-abstract-#{Process.pid}"
        \\srv = UNIXServer.new(name)
        \\cli = UNIXSocket.new(name)
        \\out = [
        \\  Addrinfo.unix(name).unix_path == name,
        \\  Socket.unpack_sockaddr_un(Socket.pack_sockaddr_un(name)) == name,
        \\  srv.path == name,
        \\  cli.peeraddr == ["AF_UNIX", name],
        \\  srv.local_address.unix_path == name,
        \\  cli.remote_address.unix_path == name,
        \\]
        \\cli.close
        \\srv.close
        \\out.inspect
    );
    try testing.expectEqualStrings("[true, true, true, true, true, true]", v.cast(RString).slice());
}

test "nonblock = false on sockets and pipes does not stall other green threads" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\srv = TCPServer.new("127.0.0.1", 0)
        \\srv.nonblock = false
        \\port = srv.addr[1]
        \\t_accept = Thread.new do
        \\  c = srv.accept
        \\  c.nonblock = false
        \\  m = c.recv(4)
        \\  c.close
        \\  m
        \\end
        \\Thread.pass
        \\cli = TCPSocket.new("127.0.0.1", port)
        \\cli.nonblock = false
        \\cli.send("hi!", 0)
        \\cli.close
        \\got_sock = t_accept.value
        \\srv.close
        \\
        \\r, w = IO.pipe
        \\r.nonblock = false
        \\w.nonblock = false
        \\t_pipe = Thread.new { r.gets }
        \\Thread.pass
        \\w.write("pipe\n")
        \\w.close
        \\got_pipe = t_pipe.value
        \\r.close
        \\
        \\[got_sock, got_pipe].inspect
    );
    try testing.expectEqualStrings("[\"hi!\", \"pipe\\n\"]", v.cast(RString).slice());
}
