//! The Onigmo binding.
//!
//! `onigmo/` is CRuby's copy of Onigmo, vendored and compiled with `RUBY`
//! undefined; `onigmo/PATCHES.md` lists what was changed. Onigmo allocates with
//! libc, never the Zig heap, so no `onig_*` call can move a Ruby object — a
//! subject-string pointer handed to `search` stays valid for the whole call.

const std = @import("std");
const encoding = @import("encoding.zig");
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Heap = @import("heap.zig").Heap;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const handle = @import("handle.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

pub const onig = @import("encoding/onig.zig");
pub const c = onig.c;

/// Onigmo owns the character tables for every encoding; see `encoding/onig.zig`.
pub const encodingFor = onig.encodingFor;
pub const init = onig.init;
const utf8_enc = &onig.OnigEncodingUTF_8;

/// The literal's flags, in the bit positions `Regexp#options` reports. The low
/// three are Onigmo's own; the upper two are Ruby's and never reach `onig_new`.
pub const Options = packed struct(u8) {
    ignorecase: bool = false,
    extended: bool = false,
    multiline: bool = false,
    _pad: u1 = 0,
    /// `/u /e /s`, or a pattern whose own bytes settle the encoding. Such a
    /// regexp refuses to re-read itself in the subject's encoding.
    fixed_encoding: bool = false,
    /// `/n`. Not the same as `fixed_encoding`: a `/n` regexp still matches a
    /// UTF-8 subject, it just started out as ASCII-8BIT.
    encoding_none: bool = false,
    _rest: u2 = 0,

    pub fn toOnig(self: Options) c.OnigOptionType {
        var o: c.OnigOptionType = c.ONIG_OPTION_NONE;
        if (self.ignorecase) o |= c.ONIG_OPTION_IGNORECASE;
        if (self.extended) o |= c.ONIG_OPTION_EXTEND;
        if (self.multiline) o |= c.ONIG_OPTION_MULTILINE;
        return o;
    }
};

/// `onig_new`, with the error code turned into a message. The caller owns the
/// result and must `onig_free` it.
///
/// `pattern` is read but not retained, so it may point into a heap string as
/// long as nothing allocates before the call returns.
pub fn compile(
    pattern: []const u8,
    enc: *const c.OnigEncodingType,
    options: Options,
    err: *[c.ONIG_MAX_ERROR_MESSAGE_LEN]u8,
) ![]const u8 {
    init();
    var reg: c.OnigRegex = undefined;
    var einfo: c.OnigErrorInfo = undefined;
    const r = c.onig_new(
        &reg,
        pattern.ptr,
        pattern.ptr + pattern.len,
        options.toOnig(),
        @constCast(enc),
        &c.OnigSyntaxRuby,
        &einfo,
    );
    if (r == c.ONIG_NORMAL) {
        compiled = reg;
        return &.{};
    }
    const n = c.onig_error_code_to_str(err, r, &einfo);
    return err[0..@intCast(n)];
}

/// Where `compile` leaves its result. Single-threaded, and read immediately.
var compiled: c.OnigRegex = null;

pub const RRegexp = struct {
    header: ObjectHeader,
    /// The pattern source: a frozen `String`, carrying the encoding.
    src: Value,
    /// `onig_new`'s result. libc memory, freed by `finalize`.
    ptr: c.OnigRegex,

    /// Compile `src` and wrap it. Raises `RegexpError` if Onigmo rejects the
    /// pattern or if we have no vtable for the string's encoding.
    pub fn init(rt: *Runtime, src: Value, opts: Options) Error!Value {
        const idx = src.encodingIndex();
        const enc = encodingFor(idx) orelse {
            return rt.raisef(rt.eRegexpError, "regexp encoding {s} is not supported yet", .{encoding.name(idx)});
        };

        // Compiled before the cell is allocated: `compile` holds a pointer into
        // `src`'s inline bytes, and `allocCell` can move it.
        var buf: [c.ONIG_MAX_ERROR_MESSAGE_LEN]u8 = undefined;
        const msg = compile(src.cast(RString).slice(), enc, opts, &buf) catch |err| return err;
        if (msg.len != 0) return raiseBadPattern(rt, msg, src, opts);
        const reg = compiled;

        const scope = rt.heap.scope();
        defer scope.release();
        const held = scope.holdRef(src);

        const words = rt.heap.allocCell(@sizeOf(RRegexp)) catch |err| {
            c.onig_free(reg);
            return err;
        };
        const obj: *RRegexp = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{
                .bits = .{
                    .layout = .regexp,
                    .payload = .{ .regexp = .{ .options = @bitCast(opts), .enc = @backingInt(idx) } },
                },
                .class = rt.cRegexp,
            },
            .src = held.get(),
            .ptr = reg,
        };
        const v = Value.fromHeapPtr(obj);
        rt.heap.registerFinalizer(v);
        return v;
    }

    pub fn options(self: *const RRegexp) Options {
        return @bitCast(self.header.bits.payload.regexp.options);
    }

    /// The encoding the compiled pattern currently reads its subject in. Starts
    /// as `src`'s and follows `prepare` from there.
    pub fn encIndex(self: *const RRegexp) encoding.Index {
        return @fromBackingInt(@intCast(self.header.bits.payload.regexp.enc));
    }

    /// Point the compiled pattern at the encoding `subject` needs, recompiling
    /// if it is not already there. This is CRuby's `rb_reg_prepare_re`: a
    /// pattern written in pure ASCII is US-ASCII until something asks it to read
    /// UTF-8, and only a `fixed_encoding?` regexp refuses.
    ///
    /// Allocates nothing on the Zig heap, so a subject slice taken before the
    /// call is still good after it.
    pub fn prepare(self: *RRegexp, rt: *Runtime, subject: Value) Error!void {
        const want = try self.matchEncoding(rt, subject);
        if (want == self.encIndex()) return;

        const enc = encodingFor(want) orelse {
            return rt.raisef(rt.eRegexpError, "regexp encoding {s} is not supported yet", .{encoding.name(want)});
        };
        var buf: [c.ONIG_MAX_ERROR_MESSAGE_LEN]u8 = undefined;
        const msg = try compile(self.src.cast(RString).slice(), enc, self.options(), &buf);
        if (msg.len != 0) return raiseBadPattern(rt, msg, self.src, self.options());

        if (self.ptr) |old| c.onig_free(old);
        self.ptr = compiled;
        self.header.bits.payload.regexp.enc = @backingInt(want);
    }

    /// Which encoding to read `subject` in — `rb_reg_prepare_enc`.
    fn matchEncoding(self: *const RRegexp, rt: *Runtime, subject: Value) Error!encoding.Index {
        const cr = subject.coderange();
        const sub = subject.encodingIndex();
        if (cr == .broken) {
            return rt.raisef(rt.eArgumentError, "invalid byte sequence in {s}", .{encoding.name(sub)});
        }

        const mine = self.encIndex();
        if (sub == mine) return mine;
        // A seven-bit subject reads the same either way, so a US-ASCII pattern
        // stays put rather than recompiling once per encoding it meets.
        if (cr == .seven_bit and mine == .us_ascii) return mine;
        if (!encoding.get(sub).asciiCompatible()) return self.encError(rt, subject);
        if (self.options().fixed_encoding) {
            if (!encoding.get(mine).asciiCompatible() or cr != .seven_bit) return self.encError(rt, subject);
            return mine;
        }
        return sub;
    }

    fn encError(self: *const RRegexp, rt: *Runtime, subject: Value) Error {
        return rt.raisef(rt.eCompatibilityError, "incompatible encoding regexp match ({s} regexp with {s} string)", .{
            encoding.name(self.encIndex()),
            encoding.name(subject.encodingIndex()),
        });
    }

    /// Byte offset of the first match at or after the start of `subject`, or
    /// null. `region` collects the group offsets.
    ///
    /// `subject` must be re-derived from its handle immediately before this
    /// call. Onigmo allocates with libc, so nothing inside the search can move
    /// the string, but anything between deriving and calling can.
    pub fn search(self: *const RRegexp, subject: []const u8, region: ?*c.OnigRegion) ?usize {
        const start = subject.ptr;
        const end = subject.ptr + subject.len;
        const pos = c.onig_search(self.ptr, start, end, start, end, region, c.ONIG_OPTION_NONE);
        if (pos < 0) return null;
        return @intCast(pos);
    }

    pub fn finalize(v: Value) void {
        const re = v.cast(RRegexp);
        if (re.ptr) |p| {
            c.onig_free(p);
            re.ptr = null;
        }
    }

    /// Search `subject` and build the `MatchData`, or nil. Also what sets `$~`,
    /// so every entry point that Ruby says updates the backref goes through here.
    pub fn matchAgainst(rt: *Runtime, re_val: Value, subject: Value, from: usize) Error!Value {
        const re = try castRegexp(rt, re_val);
        try re.prepare(rt, subject);

        var region: c.OnigRegion = undefined;
        c.onig_region_init(&region);
        defer c.onig_region_free(&region, 0);

        // Derived last: `prepare` can raise, but nothing it does moves a cell.
        const bytes = subject.cast(RString).slice();
        if (from > bytes.len) return try rt.setBackref(Value.qnil);
        const pos = c.onig_search(
            re.ptr,
            bytes.ptr,
            bytes.ptr + bytes.len,
            bytes.ptr + from,
            bytes.ptr + bytes.len,
            &region,
            c.ONIG_OPTION_NONE,
        );
        if (pos < 0) return try rt.setBackref(Value.qnil);
        return try rt.setBackref(try RMatchData.init(rt, re_val, subject, &region));
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.cRegexp = try rt.defineClass("Regexp", rt.cObject);
        // No `Regexp.allocate`: an uncompiled Regexp has no valid state, which
        // is why CRuby undefines it too.
        try rt.undefAllocFunc(rt.cRegexp);
        try rt.defineMethod(rt.cRegexp, "source", reSource);
        try rt.defineMethod(rt.cRegexp, "options", reOptions);
        try rt.defineMethod(rt.cRegexp, "match?", reMatchP);
        try rt.defineMethod(rt.cRegexp, "match", reMatch);
        try rt.defineMethod(rt.cRegexp, "===", reCaseEq);
        try rt.defineMethod(rt.cRegexp, "=~", reMatchOp);
    }
};

/// `MatchData`. The group offsets are `(begin, end)` byte pairs stored inline
/// after the header, the way `RISeq` carries its instruction words; group 0 is
/// the whole match, so there is always at least one pair. An unset group is
/// `ONIG_REGION_NOTPOS` (-1) in both halves, which is what `nil` comes from.
pub const RMatchData = struct {
    /// What `OnigRegion.beg`/`.end` point at.
    pub const Offset = @typeInfo(@TypeOf(@as(c.OnigRegion, undefined).beg)).pointer.child;

    header: ObjectHeader,
    /// The subject, copied and frozen: `pre_match` and `post_match` read it
    /// long after the caller may have changed the string it came from.
    str: Value = Value.absent,
    regexp: Value = Value.absent,
    num_regs: usize,

    pub fn init(rt: *Runtime, re: Value, subject: Value, region: *const c.OnigRegion) Error!Value {
        const n: usize = @intCast(region.num_regs);

        const scope = rt.heap.scope();
        defer scope.release();
        const held_re = scope.holdRef(re);
        // Frozen up front, so the cell below is the only one that has to be held
        // across an allocation.
        const held_str = scope.holdRef(try rt.dupFrozenString(subject));

        const cell = try rt.heap.allocCell(cellSize(n));
        const obj: *RMatchData = @ptrCast(cell.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .match_data }, .class = rt.cMatchData },
            .num_regs = n,
        };
        for (0..n) |i| {
            obj.offsets()[2 * i] = region.beg[i];
            obj.offsets()[2 * i + 1] = region.end[i];
        }
        const v = Value.fromHeapPtr(obj);
        rt.heap.writeRef(v, &obj.str, held_str.get());
        rt.heap.writeRef(v, &obj.regexp, held_re.get());
        return v;
    }

    /// `2 * num_regs` byte offsets, `begin` then `end` per group. Onigmo's own
    /// width, so the copy in is a plain store.
    pub fn offsets(self: *RMatchData) [*]Offset {
        return @ptrFromInt(@intFromPtr(self) + @sizeOf(RMatchData));
    }

    pub fn cellSize(n: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(RMatchData) + 2 * n * @sizeOf(Offset), @alignOf(RMatchData));
    }

    /// The byte range of group `i`, or null when the group did not participate.
    pub fn range(self: *RMatchData, i: usize) ?struct { usize, usize } {
        if (i >= self.num_regs) return null;
        const beg = self.offsets()[2 * i];
        const end = self.offsets()[2 * i + 1];
        if (beg < 0 or end < 0) return null;
        return .{ @intCast(beg), @intCast(end) };
    }

    /// Group `i` as a String, or nil.
    pub fn group(self: *RMatchData, rt: *Runtime, i: usize) Error!Value {
        const beg, const end = self.range(i) orelse return Value.qnil;
        return RString.substr(rt, self.str, beg, end - beg);
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.cMatchData = try rt.defineClass("MatchData", rt.cObject);
        // Same reason as `Regexp`: there is no valid empty `MatchData`.
        try rt.undefAllocFunc(rt.cMatchData);
        try rt.defineMethod(rt.cMatchData, "[]", mdAref);
        try rt.defineMethod(rt.cMatchData, "size", mdSize);
        try rt.defineMethod(rt.cMatchData, "length", mdSize);
        try rt.defineMethod(rt.cMatchData, "to_a", mdToA);
        try rt.defineMethod(rt.cMatchData, "captures", mdCaptures);
        try rt.defineMethod(rt.cMatchData, "to_s", mdToS);
        try rt.defineMethod(rt.cMatchData, "pre_match", mdPreMatch);
        try rt.defineMethod(rt.cMatchData, "post_match", mdPostMatch);
        try rt.defineMethod(rt.cMatchData, "begin", mdBegin);
        try rt.defineMethod(rt.cMatchData, "end", mdEnd);
        try rt.defineMethod(rt.cMatchData, "string", mdString);
        try rt.defineMethod(rt.cMatchData, "regexp", mdRegexp);
    }
};

/// `RegexpError`, worded the way CRuby does it: the engine's complaint, then the
/// pattern it was about.
fn raiseBadPattern(rt: *Runtime, msg: []const u8, src: Value, opts: Options) Error {
    return rt.raisef(rt.eRegexpError, "{s}: /{s}/{s}{s}{s}", .{
        msg,
        src.cast(RString).slice(),
        if (opts.multiline) "m" else "",
        if (opts.ignorecase) "i" else "",
        if (opts.extended) "x" else "",
    });
}

pub fn isRegexp(v: Value) bool {
    return v.isHeapObject() and v.header().bits.layout == .regexp;
}

/// What `String#=~`, `#match` and `#match?` want out of a search. Same work,
/// three answers.
pub const MatchWant = enum { offset, match_data, boolean };

/// The `String`-side spelling: the pattern is the argument. A String pattern is
/// compiled on the spot, which is what makes `"ab".match("a")` work.
pub fn reverseMatch(rt: *Runtime, pattern: Value, subject: Value, want: MatchWant) Error!Value {
    const re = if (isRegexp(pattern)) pattern else blk: {
        if (!pattern.isString()) {
            return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Regexp)", .{rt.nameOfClassOf(pattern)});
        }
        const scope = rt.heap.scope();
        defer scope.release();
        const held = scope.holdRef(subject);
        const src = try rt.dupFrozenString(pattern);
        break :blk try RRegexp.init(rt, src, .{ .fixed_encoding = !held.get().asciiOnly() });
    };

    // `match?` is the one that does not touch `$~`, so it takes the short path.
    if (want == .boolean) {
        const r = try castRegexp(rt, re);
        try r.prepare(rt, subject);
        return if (r.search(subject.cast(RString).slice(), null) != null) Value.qtrue else Value.qfalse;
    }

    const m = try RRegexp.matchAgainst(rt, re, subject, 0);
    if (want == .match_data or m.isNil()) return m;
    const beg, _ = m.cast(RMatchData).range(0).?;
    return Value.fromInt(@intCast(beg));
}

/// Which piece of `$~` a backref global names. `$1`..`$9` and `$&` are groups;
/// the rest are the text around the match and the last group that matched.
pub const Backref = packed struct(u16) {
    pub const Kind = enum(u8) { group, pre, post, last };

    kind: Kind,
    /// The group number, for `.group`. Zero is `$&`.
    n: u8 = 0,
};

/// Read a backref global. `nil` whenever there is no match, or the group did not
/// participate — these never raise.
pub fn readBackref(rt: *Runtime, which: Backref) Error!Value {
    const m = rt.backref();
    if (!m.isHeapObject()) return Value.qnil;
    return switch (which.kind) {
        .group => m.cast(RMatchData).group(rt, which.n),
        .pre => mdPreMatch(rt, m),
        .post => mdPostMatch(rt, m),
        .last => blk: {
            // `$+`: the highest-numbered group that took part.
            const md = m.cast(RMatchData);
            var i = md.num_regs;
            while (i > 1) {
                i -= 1;
                if (md.range(i) != null) break :blk md.group(rt, i);
            }
            break :blk Value.qnil;
        },
    };
}

/// Where the next match is, for the `sub`/`gsub`/`scan`/`split` family. A
/// String pattern is a literal substring in Ruby, not a pattern, so the two
/// cases are different searches over the same loop.
const Matcher = union(enum) {
    re: *RRegexp,
    lit: []const u8,

    /// Byte range of the match at or after `from`, plus the group offsets when
    /// there are any. `region` is reused across calls.
    fn next(self: Matcher, hay: []const u8, from: usize, region: *c.OnigRegion) ?struct { usize, usize } {
        switch (self) {
            .re => |r| {
                const pos = c.onig_search(
                    r.ptr,
                    hay.ptr,
                    hay.ptr + hay.len,
                    hay.ptr + from,
                    hay.ptr + hay.len,
                    region,
                    c.ONIG_OPTION_NONE,
                );
                if (pos < 0) return null;
                return .{ @intCast(region.beg[0]), @intCast(region.end[0]) };
            },
            .lit => |needle| {
                // An empty literal matches at every position, as an empty pattern does.
                if (needle.len == 0) return .{ from, from };
                const at = std.mem.indexOfPos(u8, hay, from, needle) orelse return null;
                return .{ at, at + needle.len };
            },
        }
    }

    fn groupCount(self: Matcher, region: *const c.OnigRegion) usize {
        return switch (self) {
            .re => @intCast(region.num_regs),
            .lit => 1,
        };
    }

    /// Byte range of group `g`, or null when it did not participate. A literal
    /// has only group 0, and the region's arrays are unset for it.
    fn group(self: Matcher, region: *const c.OnigRegion, g: usize, whole: [2]usize) ?[2]usize {
        switch (self) {
            .re => {
                const b = region.beg[g];
                const e = region.end[g];
                if (b < 0 or e < 0) return null;
                return .{ @intCast(b), @intCast(e) };
            },
            .lit => return if (g == 0) whole else null,
        }
    }
};

/// Resolve a `sub`/`scan`/`split` pattern argument. A `Regexp` is prepared for
/// `subject`'s encoding; a `String` stays a literal.
fn matcherFor(rt: *Runtime, pattern: Value, subject: Value) Error!Matcher {
    if (isRegexp(pattern)) {
        const r = pattern.cast(RRegexp);
        try r.prepare(rt, subject);
        return .{ .re = r };
    }
    if (pattern.isString()) {
        _ = try encoding.check(rt, subject, pattern);
        return .{ .lit = pattern.cast(RString).slice() };
    }
    return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Regexp)", .{rt.nameOfClassOf(pattern)});
}

/// How far to step after an empty match, so the loop makes progress without
/// splitting a character in half.
fn stepOver(hay: []const u8, at: usize, idx: encoding.Index, cr: encoding.CodeRange) usize {
    if (at >= hay.len) return 1;
    return encoding.chars.Walker.init(idx, cr).charLen(hay[at..]);
}

/// `String#sub` and `#gsub` with a String replacement. The whole result is built
/// in `rt.mem`, not the object heap, so the subject's bytes cannot move under
/// the loop.
pub fn subst(rt: *Runtime, recv: Value, pattern: Value, repl: Value, global: bool) Error!Value {
    if (!repl.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(repl)});
    }
    const m = try matcherFor(rt, pattern, recv);

    var region: c.OnigRegion = undefined;
    c.onig_region_init(&region);
    defer c.onig_region_free(&region, 0);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);

    const hay = recv.cast(RString).slice();
    const idx = recv.encodingIndex();
    const cr = recv.coderange();
    var pos: usize = 0;
    var last: ?usize = null;

    while (pos <= hay.len) {
        const beg, const end = m.next(hay, pos, &region) orelse break;
        try out.appendSlice(rt.mem, hay[pos..beg]);
        try expand(rt, &out, repl.cast(RString).slice(), hay, m, &region, .{ beg, end });
        last = beg;

        if (end == beg) {
            // Empty match: emit the character it sat on so the loop advances.
            const step = stepOver(hay, end, idx, cr);
            const stop = @min(hay.len, end + step);
            try out.appendSlice(rt.mem, hay[end..stop]);
            pos = stop;
            if (end >= hay.len) break;
        } else {
            pos = end;
        }
        if (!global) break;
    }
    if (pos < hay.len) try out.appendSlice(rt.mem, hay[pos..]);

    // `$~` is the last match, which needs a search of its own: the region above
    // is reused and gone by now.
    if (last) |at| {
        if (isRegexp(pattern)) _ = try RRegexp.matchAgainst(rt, pattern, recv, at);
    } else {
        _ = try rt.setBackref(Value.qnil);
    }
    return rt.newStringIn(out.items, idx);
}

/// Write `repl` into `out`, substituting `\0`-`\9`, `\&` and `\\`. Anything else
/// after a backslash is passed through, as CRuby does.
fn expand(
    rt: *Runtime,
    out: *std.ArrayList(u8),
    repl: []const u8,
    hay: []const u8,
    m: Matcher,
    region: *const c.OnigRegion,
    whole: [2]usize,
) !void {
    const ngroups = m.groupCount(region);
    var i: usize = 0;
    while (i < repl.len) : (i += 1) {
        if (repl[i] != '\\' or i + 1 == repl.len) {
            try out.append(rt.mem, repl[i]);
            continue;
        }
        i += 1;
        const g: usize = switch (repl[i]) {
            '1'...'9' => blk: {
                // Ruby turns numbered backrefs off in a replacement once the
                // pattern has named groups: `\1` then expands to nothing.
                switch (m) {
                    .re => |r| if (c.onig_noname_group_capture_is_active(r.ptr) == 0) continue,
                    .lit => {},
                }
                break :blk repl[i] - '0';
            },
            '0', '&' => 0,
            '`' => {
                try out.appendSlice(rt.mem, hay[0..whole[0]]);
                continue;
            },
            '\'' => {
                try out.appendSlice(rt.mem, hay[whole[1]..]);
                continue;
            },
            '+' => blk: {
                // The highest-numbered group that took part.
                var n = ngroups;
                while (n > 1) {
                    n -= 1;
                    if (m.group(region, n, whole) != null) break :blk n;
                }
                continue;
            },
            'k' => blk: {
                // `\k<name>`. Anything else after `\k` is passed through.
                if (i + 1 >= repl.len or repl[i + 1] != '<') {
                    try out.appendSlice(rt.mem, "\\k");
                    continue;
                }
                const close = std.mem.indexOfScalarPos(u8, repl, i + 2, '>') orelse
                    return rt.raisef(rt.eRuntimeError, "invalid group name reference format", .{});
                const name = repl[i + 2 .. close];
                i = close;
                switch (m) {
                    .re => |r| {
                        const n = c.onig_name_to_backref_number(r.ptr, name.ptr, name.ptr + name.len, null);
                        if (n < 1) return rt.raisef(rt.eIndexError, "undefined group name reference: {s}", .{name});
                        break :blk @intCast(n);
                    },
                    .lit => return rt.raisef(rt.eIndexError, "undefined group name reference: {s}", .{name}),
                }
            },
            '\\' => {
                try out.append(rt.mem, '\\');
                continue;
            },
            else => {
                try out.append(rt.mem, '\\');
                try out.append(rt.mem, repl[i]);
                continue;
            },
        };
        if (g >= ngroups) continue;
        const r = m.group(region, g, whole) orelse continue;
        try out.appendSlice(rt.mem, hay[r[0]..r[1]]);
    }
}

/// `String#scan` with no block: every match, as a String when the pattern has no
/// groups and an Array of them when it does.
pub fn scan(rt: *Runtime, recv: Value, pattern: Value) Error!Value {
    const m = try matcherFor(rt, pattern, recv);

    var region: c.OnigRegion = undefined;
    c.onig_region_init(&region);
    defer c.onig_region_free(&region, 0);

    // Byte ranges first, then the strings: building them as we go would allocate
    // inside the loop and move `hay` out from under it.
    var found: std.ArrayList([2]usize) = .empty;
    defer found.deinit(rt.mem);
    var groups: std.ArrayList([2]usize) = .empty;
    defer groups.deinit(rt.mem);

    const hay = recv.cast(RString).slice();
    const idx = recv.encodingIndex();
    const cr = recv.coderange();
    var pos: usize = 0;
    var ngroups: usize = 1;

    while (pos <= hay.len) {
        const beg, const end = m.next(hay, pos, &region) orelse break;
        ngroups = m.groupCount(&region);
        try found.append(rt.mem, .{ beg, end });
        for (1..ngroups) |g| {
            // An unset group is a null range, which becomes nil below.
            const r = m.group(&region, g, .{ beg, end }) orelse [2]usize{ 1, 0 };
            try groups.append(rt.mem, r);
        }
        pos = if (end == beg) end + stepOver(hay, end, idx, cr) else end;
    }

    const scope = rt.heap.scope();
    defer scope.release();
    const subject = scope.holdRef(recv);
    const arr = scope.holdRef(try rt.newArray(found.items.len));

    for (found.items, 0..) |range, i| {
        const item = if (ngroups == 1)
            try RString.substr(rt, subject.get(), range[0], range[1] - range[0])
        else blk: {
            const inner = scope.holdRef(try rt.newArray(ngroups - 1));
            for (groups.items[i * (ngroups - 1) ..][0 .. ngroups - 1]) |g| {
                const v = if (g[0] > g[1]) Value.qnil else try RString.substr(rt, subject.get(), g[0], g[1] - g[0]);
                try inner.get().cast(RArray).push(&rt.heap, v);
            }
            break :blk inner.get();
        };
        try arr.get().cast(RArray).push(&rt.heap, item);
    }
    return arr.get();
}

/// `String#split`. `limit` is Ruby's: positive caps the field count and keeps
/// the remainder whole, zero or absent drops trailing empty fields, negative
/// keeps them.
pub fn split(rt: *Runtime, recv: Value, pattern: Value, limit: i64) Error!Value {
    const hay = recv.cast(RString).slice();

    var found: std.ArrayList([2]usize) = .empty;
    defer found.deinit(rt.mem);

    if (isAwkPattern(pattern)) {
        try awkSplit(rt, &found, hay, limit);
    } else {
        try patternSplit(rt, &found, recv, pattern, limit);
    }

    // A limit of zero (or none) drops the empty fields at the end.
    if (limit == 0) {
        while (found.items.len > 0) {
            const last = found.items[found.items.len - 1];
            if (last[0] < last[1]) break;
            _ = found.pop();
        }
    }
    const scope = rt.heap.scope();
    defer scope.release();
    const subject = scope.holdRef(recv);
    const arr = scope.holdRef(try rt.newArray(found.items.len));
    for (found.items) |r| {
        const v = if (r[0] > r[1]) Value.qnil else try RString.substr(rt, subject.get(), r[0], r[1] - r[0]);
        try arr.get().cast(RArray).push(&rt.heap, v);
    }
    return arr.get();
}

/// `nil` and a literal `" "` both mean awk mode: split on runs of whitespace,
/// with the leading run ignored.
fn isAwkPattern(pattern: Value) bool {
    if (pattern.isNil()) return true;
    if (!pattern.isString()) return false;
    return std.mem.eql(u8, pattern.cast(RString).slice(), " ");
}

fn isSpace(ch: u8) bool {
    return switch (ch) {
        ' ', '\t', '\n', 0x0b, 0x0c, '\r' => true,
        else => false,
    };
}

fn awkSplit(rt: *Runtime, out: *std.ArrayList([2]usize), hay: []const u8, limit: i64) !void {
    var i: usize = 0;
    while (i < hay.len) {
        while (i < hay.len and isSpace(hay[i])) i += 1;
        if (i == hay.len) break;
        if (limit > 0 and out.items.len + 1 == @as(usize, @intCast(limit))) {
            try out.append(rt.mem, .{ i, hay.len });
            return;
        }
        const start = i;
        while (i < hay.len and !isSpace(hay[i])) i += 1;
        try out.append(rt.mem, .{ start, i });
    }
}

/// The Regexp and literal-String cases, which share `rb_str_split_m`'s handling
/// of an empty match: it advances one character rather than looping forever, and
/// an empty pattern therefore splits into characters.
fn patternSplit(rt: *Runtime, out: *std.ArrayList([2]usize), recv: Value, pattern: Value, limit: i64) !void {
    const m = try matcherFor(rt, pattern, recv);
    var region: c.OnigRegion = undefined;
    c.onig_region_init(&region);
    defer c.onig_region_free(&region, 0);

    const hay = recv.cast(RString).slice();
    const idx = recv.encodingIndex();
    const cr = recv.coderange();

    var beg: usize = 0;
    var start: usize = 0;
    var last_null = false;

    while (start <= hay.len) {
        if (limit > 0 and out.items.len + 1 == @as(usize, @intCast(limit))) break;
        const mb, const me = m.next(hay, start, &region) orelse break;

        if (start == me and mb == me) {
            if (hay.len == 0) {
                try out.append(rt.mem, .{ 0, 0 });
                break;
            } else if (last_null) {
                const step = stepOver(hay, beg, idx, cr);
                try out.append(rt.mem, .{ beg, @min(hay.len, beg + step) });
                beg = start;
            } else {
                start += if (start == hay.len) 1 else stepOver(hay, start, idx, cr);
                last_null = true;
                continue;
            }
        } else {
            try out.append(rt.mem, .{ beg, mb });
            beg = me;
            start = if (me == start) me + 1 else me;
        }
        last_null = false;

        for (1..m.groupCount(&region)) |g| {
            // Unlike `scan`, `split` leaves a group that did not participate out
            // of the result rather than pushing nil.
            const r = m.group(&region, g, .{ mb, me }) orelse continue;
            try out.append(rt.mem, r);
        }
    }
    if (beg <= hay.len) try out.append(rt.mem, .{ beg, hay.len });
}

fn castRegexp(rt: *Runtime, v: Value) Error!*RRegexp {
    if (!v.isHeapObject() or v.header().bits.layout != .regexp) {
        return rt.raisef(rt.eTypeError, "not a Regexp: {s}", .{rt.nameOfClassOf(v)});
    }
    return v.cast(RRegexp);
}

fn reSource(rt: *Runtime, recv: Value) Error!Value {
    return (try castRegexp(rt, recv)).src;
}

fn reOptions(rt: *Runtime, recv: Value) Error!Value {
    // The whole byte, not just `toOnig`'s three bits: `Regexp#options` reports
    // the encoding flags too.
    const o: u8 = @bitCast((try castRegexp(rt, recv)).options());
    return Value.fromInt(o);
}

fn castMatchData(rt: *Runtime, v: Value) Error!*RMatchData {
    if (!v.isHeapObject() or v.header().bits.layout != .match_data) {
        return rt.raisef(rt.eTypeError, "not a MatchData: {s}", .{rt.nameOfClassOf(v)});
    }
    return v.cast(RMatchData);
}

/// The subject a `Regexp` method was handed. `nil` is not an error — it just
/// never matches — but anything that is not a String is.
fn matchSubject(rt: *Runtime, arg: Value) Error!?Value {
    if (arg.isNil()) return null;
    if (!arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(arg)});
    }
    return arg;
}

fn reMatch(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const subject = try matchSubject(rt, arg) orelse return rt.setBackref(Value.qnil);
    return RRegexp.matchAgainst(rt, recv, subject, 0);
}

/// `=~` answers the byte offset rather than the `MatchData`, but sets `$~` the
/// same way.
fn reMatchOp(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const m = try reMatch(rt, recv, arg);
    if (m.isNil()) return Value.qnil;
    const beg, _ = m.cast(RMatchData).range(0).?;
    return Value.fromInt(@intCast(beg));
}

fn mdAref(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const md = try castMatchData(rt, recv);
    if (arg.isFixnum()) {
        const i = arg.toInt();
        const n: i64 = @intCast(md.num_regs);
        // A negative index counts back from the last group, as for an Array.
        const idx = if (i < 0) i + n else i;
        if (idx < 0 or idx >= n) return Value.qnil;
        return md.group(rt, @intCast(idx));
    }
    const name = try nameArg(rt, arg);
    return md.group(rt, try groupNumber(rt, md, name));
}

/// A `String` or `Symbol` group name, as `MatchData#[]` accepts both.
fn nameArg(rt: *Runtime, arg: Value) Error![]const u8 {
    if (arg.isString()) return arg.cast(RString).slice();
    if (arg.isSymbol()) return rt.symbols.nameOf(arg.toSymbolId());
    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(arg)});
}

fn groupNumber(rt: *Runtime, md: *RMatchData, name: []const u8) Error!usize {
    const re = md.regexp.cast(RRegexp);
    const n = c.onig_name_to_backref_number(re.ptr, name.ptr, name.ptr + name.len, null);
    if (n < 0) return rt.raisef(rt.eIndexError, "undefined group name reference: {s}", .{name});
    return @intCast(n);
}

fn mdSize(rt: *Runtime, recv: Value) Error!Value {
    return Value.fromInt(@intCast((try castMatchData(rt, recv)).num_regs));
}

fn mdToA(rt: *Runtime, recv: Value) Error!Value {
    return groupArray(rt, try castMatchData(rt, recv), 0);
}

fn mdCaptures(rt: *Runtime, recv: Value) Error!Value {
    return groupArray(rt, try castMatchData(rt, recv), 1);
}

/// Groups `first..` as an Array. Held across each `substr`, which allocates.
fn groupArray(rt: *Runtime, md: *RMatchData, first: usize) Error!Value {
    const n = md.num_regs;
    const scope = rt.heap.scope();
    defer scope.release();
    const held_md = scope.holdRef(Value.fromHeapPtr(md));
    const out = scope.holdRef(try rt.newArray(n - @min(n, first)));

    var i = first;
    while (i < n) : (i += 1) {
        const s = try held_md.get().cast(RMatchData).group(rt, i);
        try out.get().cast(RArray).push(&rt.heap, s);
    }
    return out.get();
}

fn mdToS(rt: *Runtime, recv: Value) Error!Value {
    return (try castMatchData(rt, recv)).group(rt, 0);
}

fn mdPreMatch(rt: *Runtime, recv: Value) Error!Value {
    const md = try castMatchData(rt, recv);
    const beg, _ = md.range(0).?;
    return RString.substr(rt, md.str, 0, beg);
}

fn mdPostMatch(rt: *Runtime, recv: Value) Error!Value {
    const md = try castMatchData(rt, recv);
    _, const end = md.range(0).?;
    return RString.substr(rt, md.str, end, md.str.cast(RString).len - end);
}

fn mdBegin(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    return edge(rt, recv, arg, true);
}

fn mdEnd(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    return edge(rt, recv, arg, false);
}

/// `#begin`/`#end` answer a *character* offset, not a byte one, so the prefix
/// has to be counted in the subject's encoding.
fn edge(rt: *Runtime, recv: Value, arg: Value, want_begin: bool) Error!Value {
    const md = try castMatchData(rt, recv);
    const i = if (arg.isFixnum()) arg.toInt() else @as(i64, @intCast(try groupNumber(rt, md, try nameArg(rt, arg))));
    if (i < 0 or i >= @as(i64, @intCast(md.num_regs))) {
        return rt.raisef(rt.eIndexError, "index {d} out of matches", .{i});
    }
    const beg, const end = md.range(@intCast(i)) orelse return Value.qnil;
    const off = if (want_begin) beg else end;
    const bytes = md.str.cast(RString).slice();
    const walker = encoding.chars.Walker.init(md.str.encodingIndex(), md.str.coderange());
    return Value.fromInt(@intCast(walker.count(bytes[0..off])));
}

fn mdString(rt: *Runtime, recv: Value) Error!Value {
    return (try castMatchData(rt, recv)).str;
}

fn mdRegexp(rt: *Runtime, recv: Value) Error!Value {
    return (try castMatchData(rt, recv)).regexp;
}

/// `Regexp#===`, which is what `case`/`when` uses. Unlike `match?` it sets `$~`,
/// and a non-String argument is false rather than a TypeError.
fn reCaseEq(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    if (!arg.isString()) return Value.qfalse;
    const m = try RRegexp.matchAgainst(rt, recv, arg, 0);
    return if (m.isNil()) Value.qfalse else Value.qtrue;
}

fn reMatchP(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const re = try castRegexp(rt, recv);
    if (arg.isNil()) return Value.qfalse;
    if (!arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(arg)});
    }
    try re.prepare(rt, arg);
    // Derived last: `prepare` can raise, but nothing it does moves a cell.
    return if (re.search(arg.cast(RString).slice(), null) != null) Value.qtrue else Value.qfalse;
}

/// Test helper: compile `pattern` as UTF-8 outside any `Runtime`.
fn compileUtf8(pattern: []const u8) !c.OnigRegex {
    var buf: [c.ONIG_MAX_ERROR_MESSAGE_LEN]u8 = undefined;
    const msg = try compile(pattern, utf8_enc, .{}, &buf);
    if (msg.len != 0) return error.CompileFailed;
    return compiled;
}

fn search(reg: c.OnigRegex, s: []const u8, region: *c.OnigRegion) i64 {
    return c.onig_search(reg, s.ptr, s.ptr + s.len, s.ptr, s.ptr + s.len, region, c.ONIG_OPTION_NONE);
}

const testing = std.testing;

test "finds a group's bytes" {
    const reg = try compileUtf8("a(b)c");
    defer c.onig_free(reg);
    const region = c.onig_region_new();
    defer c.onig_region_free(region, 1);

    try testing.expectEqual(1, search(reg, "xabcx", region));
    try testing.expectEqual(2, region.*.beg[1]);
    try testing.expectEqual(3, region.*.end[1]);
}

test "a named group resolves to its number" {
    // The name table is the one place we compile a path CRuby never does: with
    // `USE_ST_LIBRARY` off, `regparse.c` uses its linear-scan table instead.
    const reg = try compileUtf8("(?<word>\\w+)");
    defer c.onig_free(reg);
    const region = c.onig_region_new();
    defer c.onig_region_free(region, 1);

    try testing.expectEqual(1, c.onig_number_of_names(reg));
    try testing.expectEqual(2, search(reg, "  hello  ", region));

    const name = "word";
    const n = c.onig_name_to_backref_number(reg, name.ptr, name.ptr + name.len, region);
    try testing.expectEqual(1, n);
    try testing.expectEqual(7, region.*.end[@intCast(n)]);
}

test "a Unicode property matches beyond Latin-1" {
    // `\p{Alpha}` is the half of the vtable zruby's Zig encoding layer has no
    // data for; it comes from the vendored `name2ctype.h`.
    const reg = try compileUtf8("\\p{Alpha}+");
    defer c.onig_free(reg);
    const region = c.onig_region_new();
    defer c.onig_region_free(region, 1);

    try testing.expectEqual(3, search(reg, "123\u{e9}\u{c9} ", region));
    try testing.expectEqual(7, region.*.end[0]);
}

test "case-insensitive matching folds across the whole equivalence class" {
    const reg = try compileUtf8("(?i)k");
    defer c.onig_free(reg);
    const region = c.onig_region_new();
    defer c.onig_region_free(region, 1);

    try testing.expectEqual(0, search(reg, "\u{212a}", region)); // KELVIN SIGN
    try testing.expectEqual(0, search(reg, "K", region));
    try testing.expectEqual(-1, search(reg, "q", region)); // ONIG_MISMATCH
}

test "a bad pattern reports failure rather than crashing" {
    try testing.expectError(error.CompileFailed, compileUtf8("(unclosed"));
    try testing.expectError(error.CompileFailed, compileUtf8("*"));
}

test "every registered encoding resolves to a vtable that agrees with the table" {
    for (0..encoding.count) |i| {
        const idx: encoding.Index = @fromBackingInt(@intCast(i));
        const enc = encodingFor(idx) orelse {
            std.debug.print("no vtable for {s}\n", .{encoding.name(idx)});
            return error.MissingVtable;
        };
        // A replica borrows its base's vtable, and so does the second or third
        // encoding an `enc/*.c` defines, so only a `real` encoding with no base
        // has to match by name. All of them have to agree on the character
        // widths, or a Regexp would walk the subject differently than the rest
        // of zruby.
        const e = encoding.get(idx);
        if (e.kind == .real and e.base == null) {
            try testing.expectEqualStrings(e.name, std.mem.span(enc.name));
        }
        try testing.expectEqual(e.min_len, enc.min_enc_len);
        try testing.expectEqual(e.max_len, enc.max_enc_len);
    }
}

const bootedRuntime = runtime.bootedRuntime;

/// A `Regexp` from a UTF-8 pattern, the way the compiler will build a literal.
/// A `Regexp` held against the collector. Every test here needs one: a bare
/// `Value` local is not a GC root, and under `-Dgc-stress` the next allocation
/// sweeps it and `onig_free`s the pattern out from under the test.
fn newRe(scope: handle.Scope, rt: *Runtime, pattern: []const u8, opts: Options) !handle.Ref {
    return scope.holdRef(try RRegexp.init(rt, try rt.newFrozenString(pattern), opts));
}

test "a Regexp holds its source and answers match?" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const r = try newRe(scope, rt, "a(b)c", .{});
    try testing.expectEqualStrings("a(b)c", r.get().cast(RRegexp).src.cast(RString).slice());
    try testing.expect(r.get().cast(RRegexp).src.isFrozen());

    const subj1 = scope.holdRef(try rt.newString("xabcx"));
    try testing.expectEqual(Value.qtrue, try reMatchP(rt, r.get(), subj1.get()));
    const subj2 = scope.holdRef(try rt.newString("xacx"));
    try testing.expectEqual(Value.qfalse, try reMatchP(rt, r.get(), subj2.get()));
    try testing.expectEqual(Value.qfalse, try reMatchP(rt, r.get(), Value.qnil));
}

test "the options round-trip through the header payload" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const plain = try newRe(scope, rt, "k", .{});
    try testing.expectEqual(Options{}, plain.get().cast(RRegexp).options());
    const subj3 = scope.holdRef(try rt.newString("K"));
    try testing.expectEqual(Value.qfalse, try reMatchP(rt, plain.get(), subj3.get()));

    const ci = try newRe(scope, rt, "k", .{ .ignorecase = true });
    try testing.expectEqual(true, ci.get().cast(RRegexp).options().ignorecase);
    const subj4 = scope.holdRef(try rt.newString("K"));
    try testing.expectEqual(Value.qtrue, try reMatchP(rt, ci.get(), subj4.get()));
    // Folding is the whole equivalence class, not just ASCII.
    const subj5 = scope.holdRef(try rt.newString("\u{212a}"));
    try testing.expectEqual(Value.qtrue, try reMatchP(rt, ci.get(), subj5.get()));

    const both = try newRe(scope, rt, "a b", .{ .ignorecase = true, .extended = true });
    try testing.expectEqual(Options{ .ignorecase = true, .extended = true }, both.get().cast(RRegexp).options());
    const subj6 = scope.holdRef(try rt.newString("AB"));
    try testing.expectEqual(Value.qtrue, try reMatchP(rt, both.get(), subj6.get()));
}

test "a bad pattern raises RegexpError rather than building a half-object" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    try testing.expectError(error.RubyException, newRe(scope, rt, "(unclosed", .{}));
    try testing.expectEqual(rt.eRegexpError, rt.errinfo.header().class);
}

test "matching a subject in an incompatible encoding raises" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    // Non-ASCII in the pattern is what pins it, so this is `/\u{e9}/` as the
    // compiler would build it.
    const r = try newRe(scope, rt, "\u{e9}", .{ .fixed_encoding = true });
    const subject = scope.holdRef(try rt.newStringIn("\xe9", .ascii_8bit));
    try testing.expectError(error.RubyException, reMatchP(rt, r.get(), subject.get()));
    try testing.expectEqual(rt.eCompatibilityError, rt.errinfo.header().class);

    // A seven-bit subject is compatible with anything, so this one goes through.
    const subj7 = scope.holdRef(try rt.newStringIn("abc", .ascii_8bit));
    try testing.expectEqual(Value.qfalse, try reMatchP(rt, r.get(), subj7.get()));
}

test "an unpinned pattern re-reads itself in the subject's encoding" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    // `/[[:alpha:]]+/` is US-ASCII, but Ruby matches it against a UTF-8 subject
    // as UTF-8 — so the accented letter counts.
    const r = scope.holdRef(try RRegexp.init(rt, try rt.newFrozenStringIn("[[:alpha:]]+", .us_ascii), .{}));
    try testing.expectEqual(encoding.Index.us_ascii, r.get().cast(RRegexp).encIndex());

    // A seven-bit subject leaves it where it is; there is nothing to gain.
    const subj8 = scope.holdRef(try rt.newString("abc"));
    try testing.expectEqual(Value.qtrue, try reMatchP(rt, r.get(), subj8.get()));
    try testing.expectEqual(encoding.Index.us_ascii, r.get().cast(RRegexp).encIndex());

    const subj9 = scope.holdRef(try rt.newString("123\u{e9}"));
    try testing.expectEqual(Value.qtrue, try reMatchP(rt, r.get(), subj9.get()));
    try testing.expectEqual(encoding.Index.utf_8, r.get().cast(RRegexp).encIndex());

    // And back again, rather than staying on the last encoding it saw.
    const subj10 = scope.holdRef(try rt.newStringIn("123\xe9", .ascii_8bit));
    try testing.expectEqual(Value.qfalse, try reMatchP(rt, r.get(), subj10.get()));
    try testing.expectEqual(encoding.Index.ascii_8bit, r.get().cast(RRegexp).encIndex());
}

test "a broken subject is an ArgumentError, not a wrong answer" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const r = try newRe(scope, rt, "a", .{});
    const subj11 = scope.holdRef(try rt.newString("a\xffb"));
    try testing.expectError(error.RubyException, reMatchP(rt, r.get(), subj11.get()));
    try testing.expectEqual(rt.eArgumentError, rt.errinfo.header().class);
}

test "a swept Regexp frees its compiled pattern" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();

    // Unreachable the moment it is built. Under `-Dgc-stress` the collection
    // that reclaims it runs inside the loop, so a missing `registerFinalizer`
    // or a double free shows up here as a leak or a crash rather than silently.
    for (0..64) |_| _ = try RRegexp.init(rt, try rt.newFrozenString("(a|b)+c"), .{});
    _ = rt.gc.collect(&rt.heap, rt);
}

/// The bytes of array element `i`, for the tests below.
fn elem(a: Value, i: i64) ![]const u8 {
    return (try a.cast(RArray).get(i)).cast(RString).slice();
}

test "MatchData reports its groups, its edges, and the text around the match" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const r = try newRe(scope, rt, "(\\d+)-(\\d+)", .{});
    const subj12 = scope.holdRef(try rt.newString("tel 555-1234 x"));
    const md = scope.holdRef(try RRegexp.matchAgainst(rt, r.get(), subj12.get(), 0));
    try testing.expect(!md.get().isNil());
    // Also what `$~` holds: every match method goes through `setBackref`.
    try testing.expectEqual(md.get().raw(), rt.backref().raw());

    try testing.expectEqualStrings("555-1234", (try md.get().cast(RMatchData).group(rt, 0)).cast(RString).slice());
    try testing.expectEqualStrings("555", (try md.get().cast(RMatchData).group(rt, 1)).cast(RString).slice());
    try testing.expectEqualStrings("1234", (try md.get().cast(RMatchData).group(rt, 2)).cast(RString).slice());
    try testing.expectEqual(Value.qnil, try md.get().cast(RMatchData).group(rt, 3));

    try testing.expectEqualStrings("tel ", (try mdPreMatch(rt, md.get())).cast(RString).slice());
    try testing.expectEqualStrings(" x", (try mdPostMatch(rt, md.get())).cast(RString).slice());
    try testing.expectEqual(Value.fromInt(4), try mdBegin(rt, md.get(), Value.fromInt(0)));
    try testing.expectEqual(Value.fromInt(12), try mdEnd(rt, md.get(), Value.fromInt(0)));
}

test "begin and end count characters, not bytes" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const r = try newRe(scope, rt, "b", .{});
    const subj13 = scope.holdRef(try rt.newString("\u{e9}\u{e9}b"));
    const md = scope.holdRef(try RRegexp.matchAgainst(rt, r.get(), subj13.get(), 0));
    try testing.expectEqual(Value.fromInt(2), try mdBegin(rt, md.get(), Value.fromInt(0)));
}

test "gsub expands backreferences and makes progress on an empty match" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const subject = scope.holdRef(try rt.newString("a1b22c"));
    const re = try newRe(scope, rt, "([a-z])(\\d+)", .{});
    const repl = scope.holdRef(try rt.newString("<\\2\\1>"));
    try testing.expectEqualStrings("<1a><22b>c", (try subst(rt, subject.get(), re.get(), repl.get(), true)).cast(RString).slice());

    // An empty pattern matches between every pair of characters and must not spin.
    const abc = scope.holdRef(try rt.newString("abc"));
    const empty = try newRe(scope, rt, "", .{});
    const dash = scope.holdRef(try rt.newString("-"));
    try testing.expectEqualStrings("-a-b-c-", (try subst(rt, abc.get(), empty.get(), dash.get(), true)).cast(RString).slice());

    // `sub` stops after one, and a String pattern is a literal, not a pattern.
    const dotted = scope.holdRef(try rt.newString("a.c.d"));
    const dot = scope.holdRef(try rt.newString("."));
    const bang = scope.holdRef(try rt.newString("!"));
    try testing.expectEqualStrings("a!c.d", (try subst(rt, dotted.get(), dot.get(), bang.get(), false)).cast(RString).slice());

    // No match leaves the string alone and clears the backref.
    const xyz = scope.holdRef(try rt.newString("xyz"));
    const q = try newRe(scope, rt, "q", .{});
    try testing.expectEqualStrings("xyz", (try subst(rt, xyz.get(), q.get(), bang.get(), true)).cast(RString).slice());
    try testing.expectEqual(Value.qnil, rt.backref());
}

test "an empty match in gsub steps a whole character, not a byte" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    // Stepping one byte here would cut the two-byte 'é' in half and leave a
    // broken string behind.
    const subject = scope.holdRef(try rt.newString("\u{e9}x"));
    const re = try newRe(scope, rt, "", .{});
    const dash = scope.holdRef(try rt.newString("-"));
    try testing.expectEqualStrings("-\u{e9}-x-", (try subst(rt, subject.get(), re.get(), dash.get(), true)).cast(RString).slice());
}

test "scan gives strings without groups and arrays with them" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const digits = try newRe(scope, rt, "\\d", .{});
    const s1 = scope.holdRef(try rt.newString("a1b2c3"));
    const flat = scope.holdRef(try scan(rt, s1.get(), digits.get()));
    try testing.expectEqual(@as(usize, 3), flat.get().cast(RArray).len());
    try testing.expectEqualStrings("2", try elem(flat.get(), 1));

    const pairs = try newRe(scope, rt, "([a-z])(\\d+)", .{});
    const s2 = scope.holdRef(try rt.newString("a1b22c"));
    const nested = scope.holdRef(try scan(rt, s2.get(), pairs.get()));
    try testing.expectEqual(@as(usize, 2), nested.get().cast(RArray).len());
    const second = try nested.get().cast(RArray).get(1);
    try testing.expectEqualStrings("b", try elem(second, 0));
    try testing.expectEqualStrings("22", try elem(second, 1));

    // A group that did not participate is nil, unlike in `split`.
    const alt = try newRe(scope, rt, "(a)|(z)", .{});
    const s3 = scope.holdRef(try rt.newString("a"));
    const opt = scope.holdRef(try scan(rt, s3.get(), alt.get()));
    try testing.expectEqual(Value.qnil, try (try opt.get().cast(RArray).get(0)).cast(RArray).get(1));
}

test "split drops trailing empties unless a limit says otherwise" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const comma = scope.holdRef(try rt.newString(","));
    const s = scope.holdRef(try rt.newString(",a,,b,"));
    try testing.expectEqual(@as(usize, 4), (try split(rt, s.get(), comma.get(), 0)).cast(RArray).len());
    try testing.expectEqual(@as(usize, 5), (try split(rt, s.get(), comma.get(), -1)).cast(RArray).len());

    const abc = scope.holdRef(try rt.newString("a,b,c"));
    const capped = scope.holdRef(try split(rt, abc.get(), comma.get(), 2));
    try testing.expectEqual(@as(usize, 2), capped.get().cast(RArray).len());
    try testing.expectEqualStrings("b,c", try elem(capped.get(), 1));

    // An empty pattern splits into characters.
    const empty = try newRe(scope, rt, "", .{});
    const hei = scope.holdRef(try rt.newString("h\u{e9}i"));
    const chars = scope.holdRef(try split(rt, hei.get(), empty.get(), 0));
    try testing.expectEqual(@as(usize, 3), chars.get().cast(RArray).len());
    try testing.expectEqualStrings("\u{e9}", try elem(chars.get(), 1));

    // Groups in the pattern come through in the result; nil is left out.
    const alt = try newRe(scope, rt, "(\\d)|(x)", .{});
    const a1b = scope.holdRef(try rt.newString("a1b"));
    const grouped = scope.holdRef(try split(rt, a1b.get(), alt.get(), 0));
    try testing.expectEqual(@as(usize, 3), grouped.get().cast(RArray).len());
    try testing.expectEqualStrings("1", try elem(grouped.get(), 1));
}

test "split on nil or a single space is awk mode" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    // Runs of whitespace, with the leading run ignored — not the same as `/ /`.
    const padded = scope.holdRef(try rt.newString("  a \t b  c "));
    const words = scope.holdRef(try split(rt, padded.get(), Value.qnil, 0));
    try testing.expectEqual(@as(usize, 3), words.get().cast(RArray).len());
    try testing.expectEqualStrings("a", try elem(words.get(), 0));
    try testing.expectEqualStrings("c", try elem(words.get(), 2));

    const abc = scope.holdRef(try rt.newString(" a b c "));
    const space = scope.holdRef(try rt.newString(" "));
    try testing.expectEqual(@as(usize, 3), (try split(rt, abc.get(), space.get(), 0)).cast(RArray).len());

    const bare = scope.holdRef(try rt.newString("a b c"));
    const two = scope.holdRef(try split(rt, bare.get(), Value.qnil, 2));
    try testing.expectEqual(@as(usize, 2), two.get().cast(RArray).len());
    try testing.expectEqualStrings("b c", try elem(two.get(), 1));
}

test "a replacement understands the whole backslash vocabulary" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const subject = scope.holdRef(try rt.newString("a-b"));
    const named = try newRe(scope, rt, "(?<x>\\w)-(?<y>\\w)", .{});
    const swap = scope.holdRef(try rt.newString("\\k<y>-\\k<x>"));
    try testing.expectEqualStrings("b-a", (try subst(rt, subject.get(), named.get(), swap.get(), false)).cast(RString).slice());

    // Named groups turn numbered backrefs off, so `\1` expands to nothing.
    const mixed = try newRe(scope, rt, "(?<x>\\w)-(\\w)", .{});
    const one = scope.holdRef(try rt.newString("[\\1]"));
    try testing.expectEqualStrings("[]", (try subst(rt, subject.get(), mixed.get(), one.get(), false)).cast(RString).slice());

    const hello = scope.holdRef(try rt.newString("hello"));
    const el = try newRe(scope, rt, "l", .{});
    const pre = scope.holdRef(try rt.newString("[\\`]"));
    try testing.expectEqualStrings("he[he]lo", (try subst(rt, hello.get(), el.get(), pre.get(), false)).cast(RString).slice());
    const post = scope.holdRef(try rt.newString("[\\']"));
    try testing.expectEqualStrings("he[lo]lo", (try subst(rt, hello.get(), el.get(), post.get(), false)).cast(RString).slice());

    // `\+` is the last group that took part; `\q` is not an escape at all.
    const ab = scope.holdRef(try rt.newString("ab"));
    const two = try newRe(scope, rt, "(a)(b)", .{});
    const plus = scope.holdRef(try rt.newString("\\+"));
    try testing.expectEqualStrings("b", (try subst(rt, ab.get(), two.get(), plus.get(), false)).cast(RString).slice());

    const abc = scope.holdRef(try rt.newString("abc"));
    const bee = try newRe(scope, rt, "b", .{});
    const qq = scope.holdRef(try rt.newString("\\q"));
    try testing.expectEqualStrings("a\\qc", (try subst(rt, abc.get(), bee.get(), qq.get(), false)).cast(RString).slice());
}

test "=== sets the backref, and is false rather than a TypeError off a non-String" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const r = try newRe(scope, rt, "e(l+)", .{});
    const subj14 = scope.holdRef(try rt.newString("hello"));
    try testing.expectEqual(Value.qtrue, try reCaseEq(rt, r.get(), subj14.get()));
    try testing.expectEqualStrings("ell", (try rt.backref().cast(RMatchData).group(rt, 0)).cast(RString).slice());
    try testing.expectEqual(Value.qfalse, try reCaseEq(rt, r.get(), Value.fromInt(7)));
}

test "a backref global is nil when nothing matched" {
    const rt = try bootedRuntime(testing.allocator);
    defer rt.deinit();
    const scope = rt.heap.scope();
    defer scope.release();

    const r = try newRe(scope, rt, "(a)(z)?", .{});
    const subj15 = scope.holdRef(try rt.newString("xay"));
    _ = try RRegexp.matchAgainst(rt, r.get(), subj15.get(), 0);
    try testing.expectEqualStrings("a", (try readBackref(rt, .{ .kind = .group, .n = 1 })).cast(RString).slice());
    try testing.expectEqualStrings("x", (try readBackref(rt, .{ .kind = .pre })).cast(RString).slice());
    try testing.expectEqualStrings("y", (try readBackref(rt, .{ .kind = .post })).cast(RString).slice());
    // `$+` skips the group that did not participate.
    try testing.expectEqualStrings("a", (try readBackref(rt, .{ .kind = .last })).cast(RString).slice());
    try testing.expectEqual(Value.qnil, try readBackref(rt, .{ .kind = .group, .n = 2 }));

    const subj16 = scope.holdRef(try rt.newString("qqq"));
    _ = try RRegexp.matchAgainst(rt, r.get(), subj16.get(), 0);
    try testing.expectEqual(Value.qnil, try readBackref(rt, .{ .kind = .group, .n = 0 }));
    try testing.expectEqual(Value.qnil, try readBackref(rt, .{ .kind = .pre }));
}
