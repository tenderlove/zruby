const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RNumeric = @import("numeric.zig").RNumeric;
const RBignum = @import("bignum.zig").RBignum;
const Digit = @import("bignum.zig").Digit;
const RData = @import("data.zig").RData;
const DataType = @import("data.zig").DataType;

/// MT19937, matching CRuby's `missing/mt19937.c` so a seed gives the same
/// sequence on both.
pub const MT = struct {
    pub const N = 624;
    const M = 397;

    state: [N]u32 = undefined,
    /// Words left before the next twist; 0 until seeded.
    left: u32 = 0,

    pub fn seeded(mt: *const MT) bool {
        return mt.left != 0;
    }

    pub fn initGenrand(mt: *MT, s: u32) void {
        mt.state[0] = s;
        for (1..N) |j| {
            const prev = mt.state[j - 1];
            mt.state[j] = 1812433253 *% (prev ^ (prev >> 30)) +% @as(u32, @intCast(j));
        }
        mt.left = 1;
    }

    pub fn initByArray(mt: *MT, key: []const u32) void {
        mt.initGenrand(19650218);
        var i: usize = 1;
        var j: usize = 0;
        var k = @max(N, key.len);
        while (k > 0) : (k -= 1) {
            const prev = mt.state[i - 1];
            mt.state[i] = (mt.state[i] ^ ((prev ^ (prev >> 30)) *% 1664525)) +% key[j] +% @as(u32, @intCast(j));
            i += 1;
            j += 1;
            if (i >= N) {
                mt.state[0] = mt.state[N - 1];
                i = 1;
            }
            if (j >= key.len) j = 0;
        }
        k = N - 1;
        while (k > 0) : (k -= 1) {
            const prev = mt.state[i - 1];
            mt.state[i] = (mt.state[i] ^ ((prev ^ (prev >> 30)) *% 1566083941)) -% @as(u32, @intCast(i));
            i += 1;
            if (i >= N) {
                mt.state[0] = mt.state[N - 1];
                i = 1;
            }
        }
        mt.state[0] = 0x80000000;
    }

    fn twist(u: u32, v: u32) u32 {
        const mix = (u & 0x80000000) | (v & 0x7fffffff);
        return (mix >> 1) ^ (if (v & 1 != 0) @as(u32, 0x9908b0df) else 0);
    }

    fn nextState(mt: *MT) void {
        const s = &mt.state;
        mt.left = N;
        for (0..N - M) |p| s[p] = s[p + M] ^ twist(s[p], s[p + 1]);
        for (N - M..N - 1) |p| s[p] = s[p + M - N] ^ twist(s[p], s[p + 1]);
        s[N - 1] = s[M - 1] ^ twist(s[N - 1], s[0]);
    }

    pub fn int32(mt: *MT) u32 {
        mt.left -= 1;
        if (mt.left == 0) mt.nextState();
        var y = mt.state[N - mt.left];
        y ^= y >> 11;
        y ^= (y << 7) & 0x9d2c5680;
        y ^= (y << 15) & 0xefc60000;
        y ^= y >> 18;
        return y;
    }

    /// A Float in `0.0...1.0`, or `0.0..1.0` when `!excl`, from 53 random bits.
    pub fn real(mt: *MT, excl: bool) f64 {
        const a = mt.int32();
        const b = mt.int32();
        const scale = 1.0 / @as(f64, 1 << 53);
        if (excl) return (@as(f64, @floatFromInt(a >> 5)) * (1 << 26) + @as(f64, @floatFromInt(b >> 6))) * scale;
        const x = (@as(u128, a) << 32) | b;
        const r: u64 = @truncate((x * ((1 << 53) | 1)) >> 64);
        return @as(f64, @floatFromInt(r)) * scale;
    }

    /// A value in `0..limit`, drawing 32 bits at a time from the top and starting
    /// over as soon as the prefix passes `limit`.
    pub fn limited(mt: *MT, limit: u64) u64 {
        if (limit == 0) return 0;
        const mask = maskOf(limit);
        if (limit > 0xffffffff) {
            retry: while (true) {
                var val: u64 = 0;
                var i: u6 = 2;
                while (i > 0) {
                    i -= 1;
                    const shift = @as(u6, i) * 32;
                    if ((mask >> shift) & 0xffffffff != 0) {
                        val |= @as(u64, mt.int32()) << shift;
                        val &= mask;
                        if (limit < val) continue :retry;
                    }
                }
                return val;
            }
        }
        while (true) {
            const val = mt.int32() & mask;
            if (val <= limit) return val;
        }
    }

    /// `limited` for a limit wider than 64 bits, as 32-bit words least significant
    /// first. Fills `out`, the same length.
    pub fn limitedWords(mt: *MT, limit: []const u32, out: []u32) void {
        retry: while (true) {
            var mask: u32 = 0;
            var boundary = true;
            var i = limit.len;
            while (i > 0) {
                i -= 1;
                const lim = limit[i];
                var r: u32 = 0;
                mask = if (mask != 0) 0xffffffff else @truncate(maskOf(lim));
                if (mask != 0) {
                    r = mt.int32() & mask;
                    if (boundary) {
                        if (lim < r) continue :retry;
                        if (r < lim) boundary = false;
                    }
                }
                out[i] = r;
            }
            return;
        }
    }

    /// Little-endian, four bytes per draw; a short tail still takes a whole draw.
    pub fn bytes(mt: *MT, out: []u8) void {
        var i: usize = 0;
        while (i < out.len) {
            var r = mt.int32();
            const end = @min(i + 4, out.len);
            while (i < end) : (i += 1) {
                out[i] = @truncate(r);
                r >>= 8;
            }
        }
    }

    fn maskOf(x: u64) u64 {
        if (x == 0) return 0;
        return @as(u64, std.math.maxInt(u64)) >> @intCast(@clz(x));
    }
};

/// A `Random` instance's payload. The seed is an Integer the object owns, so it
/// is reported to the collector.
const Generator = struct {
    mem: std.mem.Allocator,
    mt: MT = .{},
    seed: Value = Value.fromInt(0),
};

fn mark(data: *anyopaque, ctx: *anyopaque, visit: @import("data.zig").VisitSlot) callconv(.c) void {
    const g: *Generator = @ptrCast(@alignCast(data));
    visit(ctx, &g.seed);
}

fn free(data: *anyopaque) callconv(.c) void {
    const g: *Generator = @ptrCast(@alignCast(data));
    g.mem.destroy(g);
}

fn size(_: *const anyopaque) callconv(.c) usize {
    return @sizeOf(Generator);
}

const data_type: DataType = .{ .name = "random/MT", .mark = mark, .free = free, .size = size };

fn allocate(rt: *Runtime, class: Value) Error!Value {
    const g = try rt.mem.create(Generator);
    g.* = .{ .mem = rt.mem };
    errdefer rt.mem.destroy(g);
    return RData.init(rt, class, &data_type, g);
}

pub fn initialize_class(rt: *Runtime) !void {
    try rt.defineAllocFunc(rt.cRandom, allocate);
}

/// The generator behind `rng`: `Random` itself names this Ractor's default one.
const Rng = struct {
    mt: *MT,
    seed: *Value,
    /// The object owning `seed`, for the write barrier; absent for the default.
    owner: Value,

    fn setSeed(self: Rng, rt: *Runtime, seed: Value) void {
        if (self.owner.isAbsent()) {
            self.seed.* = seed;
        } else {
            rt.heap.writeRef(self.owner, self.seed, seed);
        }
    }
};

fn resolve(rt: *Runtime, rng: Value) Error!Rng {
    if (rng == rt.cRandom) return .{ .mt = &rt.random_mt, .seed = &rt.random_seed, .owner = .absent };
    const p = RData.unwrap(rng, &data_type) orelse
        return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Random)", .{rt.nameOfClassOf(rng)});
    const g: *Generator = @ptrCast(@alignCast(p));
    return .{ .mt = &g.mt, .seed = &g.seed, .owner = rng };
}

/// `resolve`, seeding a generator nothing has seeded yet from the OS.
fn started(rt: *Runtime, rng: Value) Error!Rng {
    const r = try resolve(rt, rng);
    if (r.mt.seeded()) return r;
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(rng);
    const seed = try seedDefault(rt, r.mt);
    const again = try resolve(rt, held.get());
    again.setSeed(rt, seed);
    return again;
}

/// Seeds `mt` from four OS-random words and returns the seed Integer for them.
fn seedDefault(rt: *Runtime, mt: *MT) Error!Value {
    var buf: [4]u32 = undefined;
    rt.io.randomSecure(std.mem.asBytes(&buf)) catch return rt.raiseWith(rt.eRuntimeError, "failed to get urandom");
    mt.initByArray(&buf);
    return seedValue(rt, &buf);
}

/// The Integer for seed words, with a guard word of 1 on top when the top word is
/// 0 or 1, so reseeding from it unpacks the same words.
fn seedValue(rt: *Runtime, words: []const u32) Error!Value {
    var buf: [6]u32 = @splat(0);
    @memcpy(buf[0..words.len], words);
    var n = words.len;
    if (buf[n - 1] <= 1) {
        buf[n] = 1;
        n += 1;
    }
    return fromWords(rt, buf[0..n]);
}

/// Seeds `mt` from the Integer `seed`, whose magnitude is split into 32-bit words.
fn seedFrom(rt: *Runtime, mt: *MT, seed: Value) Error!void {
    const words = try absWords(rt, seed);
    defer rt.mem.free(words);
    if (words.len == 1) return mt.initGenrand(words[0]);
    var key = words;
    if (key[key.len - 1] == 1) key = key[0 .. key.len - 1];
    mt.initByArray(key);
}

/// `|v|` as 32-bit words, least significant first, without leading zero words
/// but at least one word. Owned by the caller.
fn absWords(rt: *Runtime, v: Value) Error![]u32 {
    var digits_buf: [1]Digit = undefined;
    const digits: []const Digit = if (v.isFixnum()) blk: {
        digits_buf[0] = @abs(v.toInt());
        break :blk &digits_buf;
    } else v.cast(RBignum).digits();
    const words = try rt.mem.alloc(u32, digits.len * 2);
    for (digits, 0..) |d, i| {
        words[2 * i] = @truncate(d);
        words[2 * i + 1] = @truncate(d >> 32);
    }
    var n = words.len;
    while (n > 1 and words[n - 1] == 0) n -= 1;
    return rt.mem.realloc(words, n);
}

fn fromWords(rt: *Runtime, words: []const u32) Error!Value {
    const digits = try rt.mem.alloc(Digit, (words.len + 1) / 2);
    defer rt.mem.free(digits);
    for (digits, 0..) |*d, i| {
        const hi: Digit = if (2 * i + 1 < words.len) words[2 * i + 1] else 0;
        d.* = (hi << 32) | words[2 * i];
    }
    return RBignum.fromDigits(rt, digits, false);
}

/// `Primitive.rb_random_urandom(n)` -> an `n`-byte binary String from the OS.
pub fn builtinRandomUrandom(rt: *Runtime, n_arg: Value) Error!Value {
    if (!n_arg.isFixnum()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(n_arg)});
    }
    const n = n_arg.toInt();
    if (n < 0) return rt.raiseWith(rt.eArgumentError, "negative string size");
    if (n == 0) return rt.newStringIn("", .ascii_8bit);

    const buf = try rt.mem.alloc(u8, @intCast(n));
    defer rt.mem.free(buf);
    rt.io.randomSecure(buf) catch return rt.raiseWith(rt.eRuntimeError, "failed to get urandom");
    return rt.newStringIn(buf, .ascii_8bit);
}

/// `Primitive.rb_random_seed_set(rng, seed)` -> the previous seed, after
/// reseeding `rng` from the Integer `seed`, or from the OS when it is nil.
pub fn builtinRandomSeedSet(rt: *Runtime, rng: Value, seed: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held_rng = scope.holdRef(rng);
    const held_seed = scope.holdRef(seed);
    // `srand` reports the default generator's seed even when nothing drew from it
    // yet, so that one starts first.
    const prev = scope.holdRef((if (rng == rt.cRandom) try started(rt, rng) else try resolve(rt, rng)).seed.*);
    const r = try resolve(rt, held_rng.get());
    const new_seed = if (held_seed.get().isNil())
        try seedDefault(rt, r.mt)
    else blk: {
        try seedFrom(rt, r.mt, held_seed.get());
        break :blk held_seed.get();
    };
    (try resolve(rt, held_rng.get())).setSeed(rt, new_seed);
    return prev.get();
}

/// `Primitive.rb_random_seed(rng)` -> the Integer `rng` was seeded from.
pub fn builtinRandomSeed(rt: *Runtime, rng: Value) Error!Value {
    return (try started(rt, rng)).seed.*;
}

/// `Primitive.rb_random_ulong_limited(rng, limit)` -> an Integer in
/// `0..limit`, for an Integer `limit` of zero or more.
pub fn builtinRandomUlongLimited(rt: *Runtime, rng: Value, limit: Value) Error!Value {
    if (!limit.isInteger() or (if (limit.isFixnum()) limit.toInt() < 0 else limit.cast(RBignum).isNegative())) {
        return rt.raisef(rt.eArgumentError, "invalid limit for random number", .{});
    }
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(limit);
    const mt = (try started(rt, rng)).mt;
    const lim = held.get();
    if (lim.isFixnum()) return Value.fromInt(@intCast(mt.limited(@intCast(lim.toInt()))));
    const ds = lim.cast(RBignum).digits();
    if (ds.len == 1) return RBignum.fromDigits(rt, &.{mt.limited(ds[0])}, false);
    const words = try absWords(rt, lim);
    defer rt.mem.free(words);
    const out = try rt.mem.alloc(u32, words.len);
    defer rt.mem.free(out);
    mt.limitedWords(words, out);
    return fromWords(rt, out);
}

/// `Primitive.rb_random_real(rng, excl)` -> a Float in `0.0...1.0`, or
/// `0.0..1.0` when `excl` is false.
pub fn builtinRandomReal(rt: *Runtime, rng: Value, excl: Value) Error!Value {
    const mt = (try started(rt, rng)).mt;
    return RNumeric.newFloat(rt, mt.real(!excl.isFalse()));
}

/// `Primitive.rb_random_bytes(rng, n)` -> `n` random bytes as a binary String.
pub fn builtinRandomBytes(rt: *Runtime, rng: Value, n_arg: Value) Error!Value {
    if (!n_arg.isFixnum()) return rt.raisef(rt.eRangeError, "bignum too big to convert into 'long'", .{});
    const n = n_arg.toInt();
    if (n < 0) return rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)");
    const mt = (try started(rt, rng)).mt;
    const buf = try rt.mem.alloc(u8, @intCast(n));
    defer rt.mem.free(buf);
    mt.bytes(buf);
    return rt.newStringIn(buf, .ascii_8bit);
}

/// `Primitive.rb_random_equal(a, b)` -> whether `b` is a generator of `a`'s
/// class in the same position. The seeds are left to the caller.
pub fn builtinRandomEqual(rt: *Runtime, a: Value, b: Value) Error!Value {
    if (rt.realClassOf(a) != rt.realClassOf(b)) return Value.qfalse;
    const x = (try resolve(rt, a)).mt;
    const y = (try resolve(rt, b)).mt;
    return Value.fromBool(x.left == y.left and std.mem.eql(u32, &x.state, &y.state));
}

/// `Primitive.rb_random_copy(dst, src)` -> `dst`, now in `src`'s position with
/// its seed.
pub fn builtinRandomCopy(rt: *Runtime, dst: Value, src: Value) Error!Value {
    const d = try resolve(rt, dst);
    const s = try resolve(rt, src);
    d.mt.* = s.mt.*;
    d.setSeed(rt, s.seed.*);
    return dst;
}

/// `Primitive.rb_random_state(rng)` -> the 624 state words as one Integer,
/// least significant word first.
pub fn builtinRandomState(rt: *Runtime, rng: Value) Error!Value {
    const mt = (try resolve(rt, rng)).mt;
    return fromWords(rt, &mt.state);
}

/// `Primitive.rb_random_left(rng)` -> how many draws are left before the next twist.
pub fn builtinRandomLeft(rt: *Runtime, rng: Value) Error!Value {
    return Value.fromInt((try resolve(rt, rng)).mt.left);
}

/// `Primitive.rb_random_restore(rng, state, left, seed)` -> `rng`, in the position
/// `rb_random_state` and `rb_random_left` gave. `left` is in `1..624`.
pub fn builtinRandomRestore(rt: *Runtime, rng: Value, state: Value, left: Value, seed: Value) Error!Value {
    const words = try absWords(rt, state);
    defer rt.mem.free(words);
    const r = try resolve(rt, rng);
    const n = @min(words.len, MT.N);
    @memcpy(r.mt.state[0..n], words[0..n]);
    @memset(r.mt.state[n..], 0);
    r.mt.left = @intCast(left.toInt());
    r.setSeed(rt, seed);
    return rng;
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

test "MT19937 matches the reference output for init_by_array {0x123, 0x234, 0x345, 0x456}" {
    var mt: MT = .{};
    mt.initByArray(&.{ 0x123, 0x234, 0x345, 0x456 });
    const expected = [_]u32{ 1067595299, 955945823, 477289528, 4107218783, 4228976476 };
    for (expected) |e| try testing.expectEqual(e, mt.int32());
}

test "Random.urandom answers the asked-for number of binary bytes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ s = Random.urandom(16)
        \\ s.is_a?(String) && s.length.equal?(16) && s.encoding.to_s == "ASCII-8BIT"
    ));
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "Random.urandom(0).length"));

    // Not a proof of randomness — a pin against handing back a fixed buffer, which
    // 32 bytes agreeing twice would mean.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\ Random.urandom(32) == Random.urandom(32)
    ));
}

test "Random.urandom refuses a negative length and a non-Integer" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const neg = try vm.expectRaises(mem, vm.eArgumentError(), "Random.urandom(-1)");
    try testing.expectEqualStrings("negative string size", neg.getMessage().?.slice());
    const bad = try vm.expectRaises(mem, vm.eTypeError(), "Random.urandom('x')");
    try testing.expectEqualStrings("no implicit conversion of String into Integer", bad.getMessage().?.slice());
}

test "rand returns an Integer below its bound or a Float below 1.0" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\ints = 200.times.map { rand(7) }
        \\floats = 50.times.map { rand }
        \\[ints.all? { |i| Integer === i && i >= 0 && i < 7 }, ints.any? { |i| i != ints[0] },
        \\ floats.all? { |f| Float === f && f >= 0.0 && f < 1.0 }, Random.rand(1)].inspect
    );
    try testing.expectEqualStrings("[true, true, true, 0]", out.cast(RString).slice());
}

test "srand returns the previous seed and replays the sequence a seed starts" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\boot = srand(7)
        \\a = 5.times.map { rand(1000) }
        \\srand(7)
        \\b = 5.times.map { rand(1000) }
        \\srand(boot)
        \\c = rand
        \\srand(boot)
        \\bad = begin
        \\  srand("x")
        \\rescue TypeError => e
        \\  e.message
        \\end
        \\[boot.is_a?(Integer), a == b, c == rand, Random.srand(2**100) == boot, Random.srand(1.9), srand, bad].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, true, true, 1267650600228229401496703205376, 1, "no implicit conversion of String into Integer"]
    , out.cast(RString).slice());
}

test "a seed gives the same numbers as Ruby's generator" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\srand(1234)
        \\[rand, rand, rand(10), rand(1000), srand(2**100), rand(2**70)].inspect
    );
    try testing.expectEqualStrings(
        \\[0.1915194503788923, 0.6221087710398319, 4, 664, 1234, 388866174638180416591]
    , out.cast(RString).slice());
}

test "a Random keeps its own seed and position, and a copy carries both" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\a = Random.new(2**100)
        \\b = a.dup
        \\c = Random.new(2**100)
        \\c.bytes(1)
        \\[a.seed == 2**100, a == b, a == c, a.bytes(3) == b.bytes(3), Random.new(33).bytes(2), Random.new(42) == Random.new(42.5)].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, false, true, "\x14\\", true]
    , out.cast(RString).slice());
}
