//! The Onigmo binding.
//!
//! `onigmo/` is CRuby's copy of Onigmo, vendored and compiled with `-DRUBY`
//! against `onigmo-shim/` headers and `src/onigmo_shim.zig`. Onigmo allocates
//! with libc, never the Zig heap, so no `onig_*` call can move a Ruby object —
//! a subject-string pointer handed to `search` stays valid for the whole call.

const std = @import("std");
comptime {
    _ = @import("onigmo_shim.zig");
}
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
const Scheduler = @import("scheduler.zig").Scheduler;

pub const onig = @import("encoding/onig.zig");
pub const c = onig.c;

/// Onigmo owns the character tables for every encoding; see `encoding/onig.zig`.
pub const encodingFor = onig.encodingFor;
pub const init = onig.init;
const utf8_enc = &onig.OnigEncodingUTF_8;

/// The literal's flags, in the bit positions `Regexp#options` reports. The low
/// three are Onigmo's own; the upper two are Ruby's and never reach `onig_new`.
pub const Options = bitpack struct(u8) {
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

/// `onig_new`, with the error code turned into a message. On success the
/// pattern is stored in `out`; the caller owns it and must `onig_free` it.
///
/// `pattern` is read but not retained, so it may point into a heap string as
/// long as nothing allocates before the call returns.
pub fn compile(
    pattern: []const u8,
    enc: *const c.OnigEncodingType,
    options: Options,
    out: *c.OnigRegex,
    err: *[c.ONIG_MAX_ERROR_MESSAGE_LEN]u8,
) ![]const u8 {
    init();
    const mem = std.heap.c_allocator;
    var rewritten: std.ArrayList(u8) = .empty;
    defer rewritten.deinit(mem);
    const src = if (!needsPreprocess(pattern)) pattern else blk: {
        preprocess(mem, pattern, options.extended, &rewritten) catch |e| {
            const msg: []const u8 = switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidEscape => "invalid Unicode escape",
                error.InvalidList => "invalid Unicode list",
                error.InvalidRange => "invalid Unicode range",
                error.TooShort => "too short escape sequence",
                error.TooShortMeta => "too short meta escape",
                error.TooShortControl => "too short control escape",
                error.DuplicateMeta => "duplicate meta escape",
                error.DuplicateControl => "duplicate control escape",
                error.InvalidHex => "invalid hex escape",
                error.InvalidCode => "invalid escape code",
                error.UnexpectedEscape => "unexpected escape sequence",
            };
            @memcpy(err[0..msg.len], msg);
            return err[0..msg.len];
        };
        break :blk rewritten.items;
    };

    var reg: c.OnigRegex = undefined;
    var einfo: c.OnigErrorInfo = undefined;
    const r = c.onig_new(
        &reg,
        src.ptr,
        src.ptr + src.len,
        options.toOnig(),
        @constCast(enc),
        &c.OnigSyntaxRuby,
        &einfo,
    );
    if (r == c.ONIG_NORMAL) {
        out.* = reg;
        return &.{};
    }
    const n = c.onig_error_code_to_str(err, r, &einfo);
    return err[0..@intCast(n)];
}

/// Whether the pattern names anything outside ASCII: a raw byte, an escape
/// that decodes above 0x7f, or `\p{...}`, which reads the source encoding's
/// property tables. Escapes are walked so that `\\p` — a literal backslash
/// then a `p` — does not count.
pub fn pinsEncoding(src: []const u8) bool {
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        if (src[i] >= 0x80) return true;
        if (src[i] != '\\' or i + 1 == src.len) continue;
        i += 1;
        switch (src[i]) {
            'p', 'P' => return true,
            'u' => {
                // `\uHHHH` or `\u{H ...}`: only a code point past ASCII pins.
                var j = i + 1;
                const list = j < src.len and src[j] == '{';
                if (list) j += 1;
                while (j < src.len) {
                    while (list and j < src.len and std.ascii.isWhitespace(src[j])) j += 1;
                    const start = j;
                    while (j < src.len and std.ascii.isHex(src[j]) and (list or j - start < 4)) j += 1;
                    if (j == start) break;
                    const cp = std.fmt.parseInt(u32, src[start..j], 16) catch return true;
                    if (cp >= 0x80) return true;
                    if (!list) break;
                }
            },
            'x' => {
                // `\xHH`: only the high half of the range pins.
                if (i + 1 == src.len) continue;
                const hi = std.fmt.charToDigit(src[i + 1], 16) catch continue;
                if (hi >= 8) return true;
            },
            'M' => if (i + 1 < src.len and src[i + 1] == '-') return true,
            '2'...'7' => {
                // Octal `\200` and up. `\0`/`\1` are NUL and a backreference.
                if (i + 2 < src.len and std.ascii.isDigit(src[i + 1]) and std.ascii.isDigit(src[i + 2])) return true;
            },
            else => {},
        }
    }
    return false;
}

fn needsPreprocess(pattern: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, pattern, i, '\\')) |at| {
        if (at + 1 == pattern.len) return false;
        switch (pattern[at + 1]) {
            'u', 'M', 'C', 'c' => return true,
            else => i = at + 2,
        }
    }
    return false;
}

const PreprocessError = error{
    OutOfMemory,
    InvalidEscape,
    InvalidList,
    InvalidRange,
    TooShort,
    TooShortMeta,
    TooShortControl,
    DuplicateMeta,
    DuplicateControl,
    InvalidHex,
    InvalidCode,
    UnexpectedEscape,
};

/// Rewrites the escapes Onigmo reads differently from Ruby. Onigmo is built with
/// `RUBY` defined, which turns off its own `\u` parsing, so `\uHHHH` and
/// `\u{H ...}` become `\xHH` for ASCII, so it stays a literal, and UTF-8 bytes
/// otherwise. `\M-`, `\C-` and `\c` name a byte, where Onigmo would read a code
/// point, so they become `\xHH`. Comments are copied untouched, so an escape
/// in one is never checked.
fn preprocess(mem: std.mem.Allocator, pattern: []const u8, extended_option: bool, out: *std.ArrayList(u8)) PreprocessError!void {
    // Extended mode outside each open group, restored at its `)`.
    var outer: std.ArrayList(bool) = .empty;
    defer outer.deinit(mem);
    var extended = extended_option;
    var class_depth: usize = 0;
    var i: usize = 0;
    while (i < pattern.len) {
        var end = i + 1;
        switch (pattern[i]) {
            '\\' => {
                if (i + 1 == pattern.len) return error.TooShort;
                switch (pattern[i + 1]) {
                    'u' => {
                        i = try unescapeUnicode(mem, pattern, i + 2, out);
                        continue;
                    },
                    'M', 'C', 'c' => {
                        var j = i;
                        const byte = try readEscapedByte(pattern, &j);
                        var buf: [4]u8 = undefined;
                        try out.appendSlice(mem, std.fmt.bufPrint(&buf, "\\x{X:0>2}", .{byte}) catch unreachable);
                        i = j;
                        continue;
                    },
                    // Whole, so `\\u` stays a backslash and a `u`.
                    else => end = i + 2,
                }
            },
            '[' => class_depth += 1,
            ']' => class_depth -|= 1,
            '#' => if (extended and class_depth == 0) {
                end = if (std.mem.indexOfScalarPos(u8, pattern, i, '\n')) |nl| nl + 1 else pattern.len;
            },
            ')' => if (class_depth == 0) {
                if (outer.pop()) |e| extended = e;
            },
            '(' => if (class_depth == 0) {
                if (std.mem.startsWith(u8, pattern[i + 1 ..], "?#")) {
                    // `(?#...)`, where `\` escapes the next byte.
                    end = i + 3;
                    while (end < pattern.len and pattern[end] != ')') end += if (pattern[end] == '\\') 2 else 1;
                    end = @min(end + 1, pattern.len);
                } else if (std.mem.startsWith(u8, pattern[i + 1 ..], "?")) {
                    // `(?imx-imx)` changes the rest of the group, `(?imx-imx:...)` only its own.
                    var j = i + 2;
                    var invert = false;
                    var local: ?bool = null;
                    const kind: enum { rest, group, other } = while (j < pattern.len) : (j += 1) switch (pattern[j]) {
                        'x' => local = !invert,
                        '-' => invert = true,
                        'i', 'm', 'a', 'd', 'u' => {},
                        ')' => break .rest,
                        ':' => break .group,
                        else => break .other,
                    } else .other;
                    switch (kind) {
                        .rest => {
                            if (local) |l| extended = l;
                            end = j + 1;
                        },
                        .group => {
                            try outer.append(mem, extended);
                            if (local) |l| extended = l;
                            end = j + 1;
                        },
                        .other => try outer.append(mem, extended),
                    }
                } else try outer.append(mem, extended);
            },
            else => {},
        }
        try out.appendSlice(mem, pattern[i..end]);
        i = end;
    }
}

/// `\uHHHH` or `\u{H ...}` starting at `i`, just past the `u`. Returns the index after it.
fn unescapeUnicode(mem: std.mem.Allocator, pattern: []const u8, start_at: usize, out: *std.ArrayList(u8)) PreprocessError!usize {
    var i = start_at;
    if (i == pattern.len) return error.TooShort;
    if (pattern[i] != '{') {
        if (i + 4 > pattern.len) return error.InvalidEscape;
        for (pattern[i..][0..4]) |d| if (!std.ascii.isHex(d)) return error.InvalidEscape;
        try appendCodepoint(mem, out, std.fmt.parseInt(u32, pattern[i..][0..4], 16) catch unreachable);
        return i + 4;
    }
    i += 1;
    var any = false;
    while (true) {
        while (i < pattern.len and std.ascii.isWhitespace(pattern[i])) i += 1;
        const start = i;
        while (i < pattern.len and std.ascii.isHex(pattern[i])) i += 1;
        if (i == start) break;
        if (i - start > 6) return error.InvalidRange;
        try appendCodepoint(mem, out, std.fmt.parseInt(u32, pattern[start..i], 16) catch unreachable);
        any = true;
    }
    if (!any or i == pattern.len or pattern[i] != '}') return error.InvalidList;
    return i + 1;
}

/// One escape naming a byte, with any `\M-`, `\C-` or `\c` prefixes, starting at
/// the backslash at `p.*`. Leaves `p.*` past it.
fn readEscapedByte(pattern: []const u8, p: *usize) PreprocessError!u8 {
    var i = p.* + 1;
    var meta = false;
    var ctrl = false;
    const code: u32 = while (true) {
        if (i == pattern.len) return error.TooShort;
        const ch = pattern[i];
        i += 1;
        switch (ch) {
            '\\' => break '\\',
            'n' => break '\n',
            't' => break '\t',
            'r' => break '\r',
            'f' => break 0x0c,
            'v' => break 0x0b,
            'a' => break 0x07,
            'e' => break 0x1b,
            '0'...'7' => {
                const start = i - 1;
                while (i < pattern.len and i - start < 3 and pattern[i] >= '0' and pattern[i] <= '7') i += 1;
                break std.fmt.parseInt(u32, pattern[start..i], 8) catch unreachable;
            },
            'x' => {
                const start = i;
                while (i < pattern.len and i - start < 2 and std.ascii.isHex(pattern[i])) i += 1;
                if (i == start) return error.InvalidHex;
                break std.fmt.parseInt(u32, pattern[start..i], 16) catch unreachable;
            },
            'M' => {
                if (meta) return error.DuplicateMeta;
                meta = true;
                if (i + 1 >= pattern.len or pattern[i] != '-' or pattern[i + 1] >= 0x80) return error.TooShortMeta;
                i += 1;
                if (pattern[i] == '\\') {
                    i += 1;
                    continue;
                }
                i += 1;
                break pattern[i - 1];
            },
            'C', 'c' => {
                if (ch == 'C') {
                    if (i == pattern.len or pattern[i] != '-') return error.TooShortControl;
                    i += 1;
                }
                if (ctrl) return error.DuplicateControl;
                ctrl = true;
                if (i == pattern.len or pattern[i] >= 0x80) return error.TooShortControl;
                if (pattern[i] == '\\') {
                    i += 1;
                    continue;
                }
                i += 1;
                break pattern[i - 1];
            },
            else => return error.UnexpectedEscape,
        }
    };
    if (code > 0xff) return error.InvalidCode;
    var byte: u8 = @intCast(code);
    if (ctrl) byte &= 0x1f;
    if (meta) byte |= 0x80;
    p.* = i;
    return byte;
}

fn appendCodepoint(mem: std.mem.Allocator, out: *std.ArrayList(u8), cp: u32) PreprocessError!void {
    if (cp < 0x80) {
        var buf: [4]u8 = undefined;
        try out.appendSlice(mem, std.fmt.bufPrint(&buf, "\\x{X:0>2}", .{cp}) catch unreachable);
        return;
    }
    if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return error.InvalidRange;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(@intCast(cp), &buf) catch unreachable;
    try out.appendSlice(mem, buf[0..n]);
}

var grapheme_utf8_reg: c.OnigRegex = null;

fn graphemeUtf8Regex() c.OnigRegex {
    if (@atomicLoad(c.OnigRegex, &grapheme_utf8_reg, .acquire)) |reg| return reg;
    var reg: c.OnigRegex = null;
    var err: [c.ONIG_MAX_ERROR_MESSAGE_LEN]u8 = undefined;
    const msg = compile("\\X", utf8_enc, .{}, &reg, &err) catch @panic("grapheme cluster regexp compile failed");
    if (msg.len != 0) @panic("grapheme cluster regexp compile failed");
    if (@cmpxchgStrong(c.OnigRegex, &grapheme_utf8_reg, null, reg, .acq_rel, .acquire)) |existing| {
        c.onig_free(reg);
        return existing;
    }
    return reg;
}

/// Byte length of the UTF-8 grapheme cluster starting at `bytes[0]`.
pub fn graphemeClusterLen(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    // In UAX #29, CRLF is the only ASCII pair that does not break.
    if (bytes[0] < 0x80 and bytes[0] != '\r' and (bytes.len == 1 or bytes[1] < 0x80)) return 1;
    const len = c.onig_match(
        graphemeUtf8Regex(),
        bytes.ptr,
        bytes.ptr + bytes.len,
        bytes.ptr,
        null,
        c.ONIG_OPTION_NONE,
    );
    return if (len > 0) @intCast(len) else 1;
}

pub const RRegexp = struct {
    header: ObjectHeader,
    fields: Value = Value.qundef,
    /// The pattern source: a frozen `String`, carrying the encoding.
    src: Value,
    /// `onig_new`'s result for `encIndex()`. libc memory, freed by `finalize`.
    ptr: c.OnigRegex,
    /// Lazily compiled pattern for the other encoding (UTF-8 vs binary), published
    /// atomically so `ptr` and `encIndex()` never mutate in place.
    alt_ptr: c.OnigRegex = null,
    /// `Regexp.new`'s `timeout:` in nanoseconds; 0 defers to `Regexp.timeout`.
    timeout_ns: u64 = 0,

    /// Compile `src` and wrap it. Raises `RegexpError` if Onigmo rejects the
    /// pattern.
    pub fn init(rt: *Runtime, src: Value, opts: Options) Error!Value {
        return initIn(rt, src, opts, rt.cRegexp);
    }

    /// Frozen, unless `cls` is a subclass of Regexp.
    pub fn initIn(rt: *Runtime, src_in: Value, opts: Options, cls: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const held_cls = scope.holdRef(cls);
        const src = if (src_in.isFrozen()) src_in else try rt.dupFrozenString(src_in);
        const idx = src.encodingIndex();
        const enc = encodingFor(idx);
        var effective_opts = opts;
        if (!effective_opts.encoding_none and (src.coderange() != .seven_bit or pinsEncoding(src.cast(RString).slice()))) {
            effective_opts.fixed_encoding = true;
        }

        // Compiled before the cell is allocated: `compile` holds a pointer into
        // `src`'s inline bytes, and `allocCell` can move it.
        var buf: [c.ONIG_MAX_ERROR_MESSAGE_LEN]u8 = undefined;
        var reg: c.OnigRegex = null;
        const msg = compile(src.cast(RString).slice(), enc, effective_opts, &reg, &buf) catch |err| return err;
        if (msg.len != 0) return raiseBadPattern(rt, msg, src, effective_opts);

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
                    .payload = .{ .regexp = .{ .options = @bitCast(effective_opts), .enc = idx } },
                },
                .class = held_cls.get(),
            },
            .src = held.get(),
            .ptr = reg,
        };
        const re = scope.holdRef(Value.fromHeapPtr(obj));
        rt.heap.registerFinalizer(re.get());
        if (held_cls.get() == rt.cRegexp) try object.freeze(rt, re.get());
        return re.get();
    }

    /// A separately compiled Regexp with `orig`'s pattern, options and timeout.
    pub fn initFrom(rt: *Runtime, orig: Value, cls: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(orig);
        const copy = try initIn(rt, orig.cast(RRegexp).src, orig.cast(RRegexp).options(), cls);
        copy.cast(RRegexp).timeout_ns = held.get().cast(RRegexp).timeout_ns;
        return copy;
    }

    pub fn options(self: *const RRegexp) Options {
        return @bitCast(self.header.bits.payload.regexp.options);
    }

    /// The encoding the compiled pattern currently reads its subject in. Starts
    /// as `src`'s and follows `prepare` from there.
    pub fn encIndex(self: *const RRegexp) encoding.Enc {
        return self.header.bits.payload.regexp.enc;
    }

    /// Return a compiled pattern for `subject`'s encoding, lazily compiling
    /// `alt_ptr` once for the other encoding instead of mutating `ptr` in place.
    ///
    /// Allocates nothing on the Zig heap, so a subject slice taken before the
    /// call is still good after it.
    pub fn prepare(self: *RRegexp, rt: *Runtime, subject: Value) Error!c.OnigRegex {
        const want = try self.matchEncoding(rt, subject);
        if (want == self.encIndex()) return self.ptr;

        if (@atomicLoad(c.OnigRegex, &self.alt_ptr, .acquire)) |cached| return cached;

        const enc = encodingFor(want);
        var buf: [c.ONIG_MAX_ERROR_MESSAGE_LEN]u8 = undefined;
        var reg: c.OnigRegex = null;
        const msg = try compile(self.src.cast(RString).slice(), enc, self.options(), &reg, &buf);
        if (msg.len != 0) return raiseBadPattern(rt, msg, self.src, self.options());

        if (@cmpxchgStrong(c.OnigRegex, &self.alt_ptr, null, reg, .release, .acquire)) |winner| {
            c.onig_free(reg);
            return winner;
        }
        return reg;
    }

    /// Which encoding to read `subject` in.
    fn matchEncoding(self: *const RRegexp, rt: *Runtime, subject: Value) Error!encoding.Enc {
        const cr = subject.coderange();
        const sub = subject.encodingIndex();
        if (cr == .broken) {
            return rt.raisef(rt.eArgumentError, "invalid byte sequence in {s}", .{sub.name()});
        }

        const mine = self.encIndex();
        // A seven-bit subject reads the same either way.
        if (sub == mine or cr == .seven_bit) return mine;
        if (self.options().fixed_encoding) return self.encError(rt, subject);
        return sub;
    }

    /// A `/.../n` pattern read as a non-binary string's own encoding.
    fn historicalBinary(self: *const RRegexp, subject: Value) bool {
        const o = self.options();
        if (!o.encoding_none or o.fixed_encoding) return false;
        const cr = subject.coderange();
        return cr != .seven_bit and cr != .broken and subject.encodingIndex() != .ascii_8bit;
    }

    fn encError(self: *const RRegexp, rt: *Runtime, subject: Value) Error {
        return rt.raisef(rt.eCompatibilityError, "incompatible encoding regexp match ({s} regexp with {s} string)", .{
            self.encIndex().name(),
            subject.encodingIndex().name(),
        });
    }

    /// When a match that starts now has to give up: `timeout_ns` from now, or
    /// `Regexp.timeout` from now, or never (0).
    fn deadline(self: *const RRegexp, rt: *const Runtime) u64 {
        const limit = if (self.timeout_ns != 0) self.timeout_ns else rt.shared.regexp_timeout_ns.load(.monotonic);
        if (limit == 0) return 0;
        return Scheduler.monotonicNs() +| limit;
    }

    /// Search `subject` from byte `at` with `re` and `subject` re-read from their
    /// handles each try: an interrupted match runs the interrupt, which can move
    /// both, and goes again. Raises `Regexp::TimeoutError` past `due`.
    fn searchHeld(rt: *Runtime, re: handle.Ref, subject: handle.Ref, due: u64, at: usize, how: How, region: ?*c.OnigRegion) Error!c.OnigPosition {
        return searchHeldFrom(rt, re, subject, due, 0, at, how, region);
    }

    fn warnHistoricalBinary(rt: *Runtime, re: handle.Ref, subject: handle.Ref) Error!void {
        if (re.get().cast(RRegexp).historicalBinary(subject.get())) {
            const msg = try std.fmt.allocPrint(rt.mem, "historical binary regexp match /.../n against {s} string", .{subject.get().encodingIndex().name()});
            defer rt.mem.free(msg);
            try rt.warnAtCaller(msg);
        }
    }

    fn searchHeldFrom(rt: *Runtime, re: handle.Ref, subject: handle.Ref, due: u64, start: usize, at: usize, how: How, region: ?*c.OnigRegion) Error!c.OnigPosition {
        try warnHistoricalBinary(rt, re, subject);
        return searchHeldFromRaw(rt, re, subject, due, start, at, how, region);
    }

    fn searchHeldFromRaw(rt: *Runtime, re: handle.Ref, subject: handle.Ref, due: u64, start: usize, at: usize, how: How, region: ?*c.OnigRegion) Error!c.OnigPosition {
        while (true) {
            const r = re.get().cast(RRegexp);
            const reg = try r.prepare(rt, subject.get());
            const bytes = subject.get().cast(RString).slice();
            if (start > at or at > bytes.len) return c.ONIG_MISMATCH;
            if (try r.exec(rt, reg, due, bytes[start..], at - start, how, region)) |pos| return pos;
            try rt.checkInterrupts();
        }
    }

    /// One Onigmo call over `bytes` from `at`. Null when an interrupt stopped it.
    fn exec(self: *const RRegexp, rt: *Runtime, reg: c.OnigRegex, due: u64, bytes: []const u8, at: usize, how: How, region: ?*c.OnigRegion) Error!?c.OnigPosition {
        var guard: MatchGuard = .{ .rt = rt, .deadline = due };
        const prev = match_guard;
        match_guard = &guard;
        defer match_guard = prev;
        const prof = rt.profiler;
        const start = if (prof != null) Scheduler.monotonicNs() else 0;
        const str = bytes.ptr;
        const end = str + bytes.len;
        const pos = switch (how) {
            .search => c.onig_search(reg, str, end, str + at, end, region, c.ONIG_OPTION_NONE),
            .anchored => c.onig_match(reg, str, end, str + at, region, c.ONIG_OPTION_NONE),
            .gpos => |g| c.onig_search_gpos(reg, str, end, str + @min(g, bytes.len), str + at, end, region, c.ONIG_OPTION_NONE),
        };
        if (prof) |p| p.regexpMatch(rt.scheduler.current.serial, start, self.src.cast(RString).slice(), bytes.len);
        if (pos != c.ONIGERR_TIMEOUT) return pos;
        if (guard.stop == .timeout) return rt.raiseWith(rt.eRegexpTimeoutError, "regexp match timeout");
        return null;
    }

    pub fn finalize(v: Value) void {
        const re = v.cast(RRegexp);
        if (re.alt_ptr) |alt| {
            c.onig_free(alt);
            re.alt_ptr = null;
        }
        if (re.ptr) |p| {
            c.onig_free(p);
            re.ptr = null;
        }
    }

    /// Search `subject` and build the `MatchData`, or nil. Also what sets `$~`,
    /// so every entry point that Ruby says updates the backref goes through here.
    /// `anchored` matches only at `from` (`onig_match`), where a search scans on.
    pub fn matchAgainst(rt: *Runtime, re_val: Value, subject: Value, from: usize, anchored: bool) Error!Value {
        const re = try castRegexp(rt, re_val);
        const scope = rt.newScope();
        defer scope.release();
        const re_h = scope.holdRef(re_val);
        const sub_h = scope.holdRef(subject);

        var region: c.OnigRegion = undefined;
        c.onig_region_init(&region);
        defer c.onig_region_free(&region, 0);

        const pos = try searchHeld(rt, re_h, sub_h, re.deadline(rt), from, if (anchored) .anchored else .search, &region);
        if (pos < 0) return rt.setBackref(Value.qnil);
        return rt.setBackref(try RMatchData.init(rt, re_h.get(), sub_h.get(), &region));
    }

    /// `matchAgainst` for a caller that only needs where the match starts, in bytes.
    /// The `MatchData` is built only when something can read `$~`.
    pub fn matchStart(rt: *Runtime, re_val: Value, subject: Value, from: usize, anchored: bool) Error!?usize {
        if (rt.wantsBackref()) {
            const m = try matchAgainst(rt, re_val, subject, from, anchored);
            if (m.isNil()) return null;
            const beg, _ = m.cast(RMatchData).range(0).?;
            return beg;
        }
        const re = try castRegexp(rt, re_val);
        const scope = rt.newScope();
        defer scope.release();
        // A search answers where the match starts; an anchored match, its length.
        const pos = try searchHeld(rt, scope.holdRef(re_val), scope.holdRef(subject), re.deadline(rt), from, if (anchored) .anchored else .search, null);
        if (pos < 0) return null;
        return if (anchored) from else @intCast(pos);
    }

    /// Whether `re` matches anywhere in `subject` from `from`, leaving `$~` alone.
    fn matches(rt: *Runtime, re_val: Value, subject: Value, from: usize) Error!bool {
        const re = try castRegexp(rt, re_val);
        const scope = rt.newScope();
        defer scope.release();
        return try searchHeld(rt, scope.holdRef(re_val), scope.holdRef(subject), re.deadline(rt), from, .search, null) >= 0;
    }

    /// `Primitive.rb_reg_start_with_p(re, str)`: whether `re` matches at the very
    /// front of `str`, setting `$~` either way. CRuby's `rb_reg_start_with_p`.
    pub fn builtinRegStartWithP(rt: *Runtime, re: Value, str: Value) Error!Value {
        return Value.fromBool(try matchStart(rt, re, str, 0, true) != null);
    }

    pub fn builtinRegMatchAt(
        rt: *Runtime,
        re_val: Value,
        subject: Value,
        pos_val: Value,
        start_val: Value,
        anchored_val: Value,
        match_data_val: Value,
    ) Error!Value {
        const re = try castRegexp(rt, re_val);
        const at: usize = @intCast(pos_val.toInt());
        const start: usize = @intCast(start_val.toInt());
        const anchored = anchored_val.isTruthy();
        const want_md = match_data_val.isTruthy();
        const how: How = if (anchored) .anchored else .search;

        const scope = rt.newScope();
        defer scope.release();
        const re_h = scope.holdRef(re_val);
        const sub_h = scope.holdRef(subject);

        if (!want_md and anchored) {
            const len = try searchHeldFrom(rt, re_h, sub_h, re.deadline(rt), start, at, .anchored, null);
            if (len < 0) return .qnil;
            return Value.fromInt(@intCast(at + @as(usize, @intCast(len))));
        }

        var region: c.OnigRegion = undefined;
        c.onig_region_init(&region);
        defer c.onig_region_free(&region, 0);

        const pos = try searchHeldFrom(rt, re_h, sub_h, re.deadline(rt), start, at, how, &region);
        if (pos < 0) {
            if (want_md) return rt.setBackref(.qnil);
            return .qnil;
        }
        if (!want_md) {
            return Value.fromInt(@intCast(start + @as(usize, @intCast(region.end[0]))));
        }
        return rt.setBackref(try RMatchData.initWithOffset(rt, re_h.get(), sub_h.get(), &region, start));
    }

    pub fn builtinRegByteindex(rt: *Runtime, re_val: Value, subject: Value, pos_byte_val: Value) Error!Value {
        const pos_i = pos_byte_val.toInt();
        const bytes = subject.cast(RString).slice();
        if (pos_i < 0 or pos_i > bytes.len) {
            _ = rt.setBackref(Value.qnil);
            return Value.qnil;
        }
        const re = try castRegexp(rt, re_val);
        const scope = rt.newScope();
        defer scope.release();
        const re_h = scope.holdRef(re_val);
        const sub_h = scope.holdRef(subject);

        var region: c.OnigRegion = undefined;
        c.onig_region_init(&region);
        defer c.onig_region_free(&region, 0);

        const pos = try searchHeld(rt, re_h, sub_h, re.deadline(rt), @intCast(pos_i), .search, &region);
        if (pos >= 0) {
            if (rt.wantsBackref()) _ = rt.setBackref(try RMatchData.init(rt, re_h.get(), sub_h.get(), &region));
            return Value.fromInt(region.beg[0]);
        }
        _ = rt.setBackref(Value.qnil);
        return Value.qnil;
    }

    pub fn builtinRegRindex(rt: *Runtime, re_val: Value, subject: Value, pos_char: Value) Error!Value {
        const pos_i = pos_char.toInt();
        if (pos_i < 0) {
            _ = rt.setBackref(Value.qnil);
            return Value.qnil;
        }
        const bytes = subject.cast(RString).slice();
        const w = encoding.chars.Walker.init(subject.encodingIndex(), subject.coderange());
        const from = w.offsetOf(bytes, @intCast(pos_i));
        return regRindexAtByte(rt, re_val, subject, from, .chars);
    }

    /// `Primitive.rb_reg_rindex_match(re, str, pos)`: `rindex`, answering the
    /// `MatchData` rather than where it starts.
    pub fn builtinRegRindexMatch(rt: *Runtime, re_val: Value, subject: Value, pos_char: Value) Error!Value {
        const pos_i = pos_char.toInt();
        if (pos_i < 0) {
            _ = rt.setBackref(Value.qnil);
            return Value.qnil;
        }
        const bytes = subject.cast(RString).slice();
        const w = encoding.chars.Walker.init(subject.encodingIndex(), subject.coderange());
        return regRindexAtByte(rt, re_val, subject, w.offsetOf(bytes, @intCast(pos_i)), .match);
    }

    pub fn builtinRegByterindex(rt: *Runtime, re_val: Value, subject: Value, pos_byte: Value) Error!Value {
        const pos_i = pos_byte.toInt();
        if (pos_i < 0) {
            _ = rt.setBackref(Value.qnil);
            return Value.qnil;
        }
        return regRindexAtByte(rt, re_val, subject, @intCast(pos_i), .bytes);
    }

    fn regRindexAtByte(rt: *Runtime, re_val: Value, subject: Value, from: usize, want: enum { chars, bytes, match }) Error!Value {
        const re = try castRegexp(rt, re_val);
        const scope = rt.newScope();
        defer scope.release();
        const re_h = scope.holdRef(re_val);
        const sub_h = scope.holdRef(subject);
        const due = re.deadline(rt);

        var region: c.OnigRegion = undefined;
        c.onig_region_init(&region);
        defer c.onig_region_free(&region, 0);

        try warnHistoricalBinary(rt, re_h, sub_h);
        const gpos = @min(from, sub_h.get().cast(RString).slice().len);
        var off = gpos;
        while (true) {
            const pos = try searchHeldFromRaw(rt, re_h, sub_h, due, 0, off, .{ .gpos = gpos }, &region);
            // Re-read: the search can run an interrupt that moves the string.
            const bytes = sub_h.get().cast(RString).slice();
            const w = encoding.chars.Walker.init(sub_h.get().encodingIndex(), sub_h.get().coderange());
            if (pos == @as(c.OnigPosition, @intCast(off))) {
                if (want == .match) return rt.setBackref(try RMatchData.init(rt, re_h.get(), sub_h.get(), &region));
                if (rt.wantsBackref()) _ = rt.setBackref(try RMatchData.init(rt, re_h.get(), sub_h.get(), &region));
                const out = if (want == .bytes or w.single) off else w.count(bytes[0..off]);
                return Value.fromInt(@intCast(out));
            }
            if (off == 0 or off > bytes.len) break;
            if (w.single) {
                off -= 1;
            } else {
                const prev = c.onigenc_get_prev_char_head(w.enc, bytes.ptr, bytes.ptr + off, bytes.ptr + bytes.len);
                if (prev == null) break;
                off = @intFromPtr(prev) - @intFromPtr(bytes.ptr);
            }
        }
        _ = rt.setBackref(Value.qnil);
        return Value.qnil;
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.cRegexp = try rt.defineClass("Regexp", rt.cObject);
        // No `Regexp.allocate`: an uncompiled Regexp has no valid state, which
        // is why CRuby undefines it too.
        try rt.undefAllocFunc(rt.cRegexp);
        try rt.defineFrozenMethod(rt.cRegexp, "source", reSource);
        try rt.defineFrozenMethod(rt.cRegexp, "to_s", reToS);
        try rt.defineFrozenMethod(rt.cRegexp, "inspect", reInspect);
        try rt.defineFrozenMethod(rt.cRegexp, "options", reOptions);
        try rt.defineFrozenMethod(rt.cRegexp, "named_captures", reNamedCaptures);
        try rt.defineFrozenMethod(rt.cRegexp, "match?", reMatchP);
        try rt.defineFrozenMethod(rt.cRegexp, "match", reMatch);
        try rt.defineFrozenMethod(rt.cRegexp, "===", reCaseEq);
        try rt.defineFrozenMethod(rt.cRegexp, "=~", reMatchOp);

        try rt.defineSingletonFrozenMethod(rt.cRegexp, "quote", reQuote);
        try rt.defineSingletonFrozenMethod(rt.cRegexp, "escape", reQuote);

        rt.eRegexpTimeoutError = try rt.defineClassUnder(rt.cRegexp, "TimeoutError", rt.eRegexpError);
        try rt.constSet(rt.cRegexp, try rt.intern("IGNORECASE"), Value.fromInt(1));
        try rt.constSet(rt.cRegexp, try rt.intern("EXTENDED"), Value.fromInt(2));
        try rt.constSet(rt.cRegexp, try rt.intern("MULTILINE"), Value.fromInt(4));
        try rt.constSet(rt.cRegexp, try rt.intern("FIXEDENCODING"), Value.fromInt(16));
        try rt.constSet(rt.cRegexp, try rt.intern("NOENCODING"), Value.fromInt(32));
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
    fields: Value = Value.qundef,
    /// The subject, copied and frozen: `pre_match` and `post_match` read it
    /// long after the caller may have changed the string it came from.
    str: Value = Value.absent,
    regexp: Value = Value.absent,
    num_regs: usize,

    pub fn init(rt: *Runtime, re: Value, subject: Value, region: *const c.OnigRegion) Error!Value {
        return initWithOffset(rt, re, subject, region, 0);
    }

    pub fn initWithOffset(rt: *Runtime, re: Value, subject: Value, region: *const c.OnigRegion, base: usize) Error!Value {
        const n: usize = @intCast(region.num_regs);

        const scope = rt.newScope();
        defer scope.release();
        const held_re = scope.holdRef(re);
        // Frozen up front, so the cell below is the only one that has to be held
        // across an allocation. An already-frozen subject can't change, so it is
        // kept as is (CRuby's `rb_str_new_frozen` returns it too); copying it for
        // every match made `gsub`/`scan` with a block quadratic.
        const held_str = scope.holdRef(if (subject.isFrozen()) subject else try rt.dupFrozenString(subject));

        const cell = try rt.heap.allocCell(cellSize(n));
        const obj: *RMatchData = @ptrCast(cell.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .match_data }, .class = rt.cMatchData },
            .num_regs = n,
        };
        const off: Offset = @intCast(base);
        for (0..n) |i| {
            obj.offsets()[2 * i] = if (region.beg[i] >= 0) region.beg[i] + off else region.beg[i];
            obj.offsets()[2 * i + 1] = if (region.end[i] >= 0) region.end[i] + off else region.end[i];
        }
        const v = Value.fromHeapPtr(obj);
        rt.heap.writeRef(v, &obj.str, held_str.get());
        rt.heap.writeRef(v, &obj.regexp, held_re.get());
        return v;
    }

    /// A MatchData with `orig`'s subject, regexp and offsets.
    pub fn initFrom(rt: *Runtime, orig: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(orig);
        const n = orig.cast(RMatchData).num_regs;

        const cell = try rt.heap.allocCell(cellSize(n));
        const obj: *RMatchData = @ptrCast(cell.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .match_data }, .class = rt.cMatchData },
            .num_regs = n,
        };
        const from = held.get().cast(RMatchData);
        @memcpy(obj.offsets()[0 .. 2 * n], from.offsets()[0 .. 2 * n]);
        const v = Value.fromHeapPtr(obj);
        rt.heap.writeRef(v, &obj.str, from.str);
        rt.heap.writeRef(v, &obj.regexp, from.regexp);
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
        try rt.defineFrozenMethod(rt.cMatchData, "size", mdSize);
        try rt.defineFrozenMethod(rt.cMatchData, "length", mdSize);
        try rt.defineFrozenMethod(rt.cMatchData, "to_a", mdToA);
        try rt.defineFrozenMethod(rt.cMatchData, "captures", mdCaptures);
        try rt.defineFrozenMethod(rt.cMatchData, "to_s", mdToS);
        try rt.defineFrozenMethod(rt.cMatchData, "pre_match", mdPreMatch);
        try rt.defineFrozenMethod(rt.cMatchData, "post_match", mdPostMatch);
        try rt.defineFrozenMethod(rt.cMatchData, "begin", mdBegin);
        try rt.defineFrozenMethod(rt.cMatchData, "end", mdEnd);
        try rt.defineFrozenMethod(rt.cMatchData, "offset", mdOffset);
        try rt.defineFrozenMethod(rt.cMatchData, "byteoffset", mdByteoffset);
        try rt.defineFrozenMethod(rt.cMatchData, "match", mdMatch);
        try rt.defineFrozenMethod(rt.cMatchData, "match_length", mdMatchLength);
        try rt.defineFrozenMethod(rt.cMatchData, "string", mdString);
        try rt.defineFrozenMethod(rt.cMatchData, "regexp", mdRegexp);
        try rt.defineFrozenMethod(rt.cMatchData, "bytebegin", mdBytebegin);
        try rt.defineFrozenMethod(rt.cMatchData, "byteend", mdByteend);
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

/// Byte offset of character index `pos` in `subject`, or null when `pos` is out
/// of bounds. Raises `ArgumentError` if `subject` has invalid bytes.
pub fn charPosToByte(rt: *Runtime, subject: Value, pos: i64) Error!?usize {
    const cr = subject.coderange();
    if (cr == .broken) {
        return rt.raisef(rt.eArgumentError, "invalid byte sequence in {s}", .{subject.encodingIndex().name()});
    }
    if (pos == 0) return 0;
    const bytes = subject.cast(RString).slice();
    const w = encoding.chars.Walker.init(subject.encodingIndex(), cr);
    const total: i64 = @intCast(w.count(bytes));
    const idx = if (pos < 0) pos + total else pos;
    if (idx < 0 or idx > total) return null;
    return w.offsetOf(bytes, @intCast(idx));
}

/// The `String`-side spelling: the pattern is the argument. A String pattern is
/// compiled on the spot, which is what makes `"ab".match("a")` work.
pub fn toRegexp(rt: *Runtime, pattern: Value, subject: Value) Error!Value {
    if (isRegexp(pattern)) return pattern;
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(subject);
    const pat = if (pattern.isString()) pattern else try encoding.REncoding.coerceToStr(rt, pattern);
    const src = try rt.dupFrozenString(pat);
    return RRegexp.init(rt, src, .{ .fixed_encoding = !held.get().asciiOnly() });
}

pub fn reverseMatch(rt: *Runtime, pattern: Value, subject: Value, pos: i64, want: MatchWant) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(subject);
    const re_h = scope.holdRef(try toRegexp(rt, pattern, held.get()));
    const from = try charPosToByte(rt, held.get(), pos) orelse {
        if (want == .boolean) return Value.qfalse;
        return rt.setBackref(Value.qnil);
    };

    // `match?` is the one that does not touch `$~`, so it takes the short path.
    if (want == .boolean) return Value.fromBool(try RRegexp.matches(rt, re_h.get(), held.get(), from));

    if (want == .match_data) return RRegexp.matchAgainst(rt, re_h.get(), held.get(), from, false);
    const beg = try RRegexp.matchStart(rt, re_h.get(), held.get(), from, false) orelse return Value.qnil;
    const bytes = held.get().cast(RString).slice();
    const w = encoding.chars.Walker.init(held.get().encodingIndex(), held.get().coderange());
    return Value.fromInt(@intCast(w.count(bytes[0..beg])));
}

/// Which piece of `$~` a backref global names. `$1`..`$9` and `$&` are groups;
/// the rest are the text around the match and the last group that matched.
pub const Backref = bitpack struct(u16) {
    pub const Kind = enum(u8) { group, pre, post, last };

    kind: Kind,
    /// The group number, for `.group`. Zero is `$&`.
    n: u8 = 0,
};

/// `$~`.
pub fn backrefGet(rt: *Runtime) Error!Value {
    return rt.backref();
}

/// `$~ = m`.
pub fn backrefSet(rt: *Runtime, m: Value) Error!Value {
    return rt.setBackref(try backrefCheck(rt, m));
}

/// `Primitive.rb_backref_check(m)`: what `$~ = m` stores. Only a `MatchData` or nil.
pub fn backrefCheck(rt: *Runtime, m: Value) Error!Value {
    if (!m.isNil() and !m.isLayout(.match_data)) {
        return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected MatchData)", .{rt.nameOfClassOf(m)});
    }
    return m;
}

/// `Primitive.rb_backref_part(m, which)`: `$1`, `$&` and the rest, out of `m`,
/// which is `$~`. `which` is a `Backref`.
pub fn backrefPart(rt: *Runtime, m: Value, which: Value) Error!Value {
    return backrefPartOf(rt, m, @bitCast(@as(u16, @intCast(which.toInt()))));
}

/// Read a backref global. `nil` whenever there is no match, or the group did not
/// participate — these never raise.
pub fn readBackref(rt: *Runtime, which: Backref) Error!Value {
    return backrefPartOf(rt, rt.backref(), which);
}

fn backrefPartOf(rt: *Runtime, m: Value, which: Backref) Error!Value {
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
///
/// The loops hold raw slices, so an interrupted search can't run the interrupt
/// in place: `next` returns null with `interrupted` set, and the caller starts
/// over once it has run.
const Matcher = union(enum) {
    re: struct { re: *RRegexp, reg: c.OnigRegex, due: u64, interrupted: bool = false },
    lit: []const u8,

    /// Byte range of the match at or after `from`, plus the group offsets when
    /// there are any. `region` is reused across calls.
    fn next(self: *Matcher, rt: *Runtime, hay: []const u8, from: usize, region: *c.OnigRegion) Error!?struct { usize, usize } {
        switch (self.*) {
            .re => |*r| {
                const pos = try r.re.exec(rt, r.reg, r.due, hay, from, .search, region) orelse {
                    r.interrupted = true;
                    return null;
                };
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

    fn interrupted(self: Matcher) bool {
        return switch (self) {
            .re => |r| r.interrupted,
            .lit => false,
        };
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
        const reg = try r.prepare(rt, subject);
        return .{ .re = .{ .re = r, .reg = reg, .due = r.deadline(rt) } };
    }
    if (pattern.isString()) {
        _ = try encoding.check(rt, subject, pattern);
        return .{ .lit = pattern.cast(RString).slice() };
    }
    return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Regexp)", .{rt.nameOfClassOf(pattern)});
}

/// How far to step after an empty match, so the loop makes progress without
/// splitting a character in half.
fn stepOver(hay: []const u8, at: usize, idx: encoding.Enc, cr: encoding.CodeRange) usize {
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
    const scope = rt.newScope();
    defer scope.release();
    const args = [_]handle.Ref{ scope.holdRef(recv), scope.holdRef(pattern), scope.holdRef(repl) };
    if (isRegexp(args[1].get())) try RRegexp.warnHistoricalBinary(rt, args[1], args[0]);
    while (true) {
        if (try substOnce(rt, args[0].get(), args[1].get(), args[2].get(), global)) |v| return v;
        try rt.checkInterrupts();
    }
}

/// `subst`, or null when an interrupt stopped a search.
fn substOnce(rt: *Runtime, recv: Value, pattern: Value, repl: Value, global: bool) Error!?Value {
    var m = try matcherFor(rt, pattern, recv);

    var region: c.OnigRegion = undefined;
    c.onig_region_init(&region);
    defer c.onig_region_free(&region, 0);
    var last_region: c.OnigRegion = undefined;
    c.onig_region_init(&last_region);
    defer c.onig_region_free(&last_region, 0);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);

    const hay = recv.cast(RString).slice();
    const idx = recv.encodingIndex();
    const cr = recv.coderange();
    var pos: usize = 0;
    var last: ?[2]usize = null;

    while (pos <= hay.len) {
        const beg, const end = try m.next(rt, hay, pos, &region) orelse break;
        try out.appendSlice(rt.mem, hay[pos..beg]);
        try expand(rt, &out, repl.cast(RString).slice(), hay, m, &region, .{ beg, end });
        last = .{ beg, end };
        if (m == .re) c.onig_region_copy(&last_region, &region);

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
    if (m.interrupted()) return null;
    if (pos < hay.len) try out.appendSlice(rt.mem, hay[pos..]);

    try setLastMatch(rt, recv, pattern, last, &last_region);
    if (last == null) return Value.qnil;
    return try rt.newStringIn(out.items, idx);
}

fn setLastMatch(rt: *Runtime, recv: Value, pattern: Value, last: ?[2]usize, region: *c.OnigRegion) Error!void {
    if (!rt.wantsBackref()) return;
    const r = last orelse {
        _ = rt.setBackref(Value.qnil);
        return;
    };
    const scope = rt.newScope();
    defer scope.release();
    const recv_h = scope.holdRef(recv);
    const re = if (isRegexp(pattern)) pattern else blk: {
        if (c.onig_region_resize(region, 1) != c.ONIG_NORMAL) return error.OutOfMemory;
        region.beg[0] = @intCast(r[0]);
        region.end[0] = @intCast(r[1]);
        const src = try rt.dupFrozenString(try builtinRegQuote(rt, pattern));
        break :blk try RRegexp.init(rt, src, .{ .fixed_encoding = !recv_h.get().asciiOnly() });
    };
    _ = rt.setBackref(try RMatchData.init(rt, re, recv_h.get(), region));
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
                    .re => |r| if (c.onig_noname_group_capture_is_active(r.reg) == 0) continue,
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
                        // With the region, a duplicate name picks its last group that matched.
                        const n = c.onig_name_to_backref_number(r.reg, name.ptr, name.ptr + name.len, region);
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
    const scope = rt.newScope();
    defer scope.release();
    const recv_h = scope.holdRef(recv);
    const pattern_h = scope.holdRef(pattern);
    if (isRegexp(pattern_h.get())) try RRegexp.warnHistoricalBinary(rt, pattern_h, recv_h);
    while (true) {
        if (try scanOnce(rt, recv_h.get(), pattern_h.get())) |v| return v;
        try rt.checkInterrupts();
    }
}

/// `scan`, or null when an interrupt stopped a search.
fn scanOnce(rt: *Runtime, recv: Value, pattern: Value) Error!?Value {
    var m = try matcherFor(rt, pattern, recv);

    var region: c.OnigRegion = undefined;
    c.onig_region_init(&region);
    defer c.onig_region_free(&region, 0);
    var last_region: c.OnigRegion = undefined;
    c.onig_region_init(&last_region);
    defer c.onig_region_free(&last_region, 0);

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
        const beg, const end = try m.next(rt, hay, pos, &region) orelse break;
        if (m == .re) c.onig_region_copy(&last_region, &region);
        ngroups = m.groupCount(&region);
        try found.append(rt.mem, .{ beg, end });
        for (1..ngroups) |g| {
            // An unset group is a null range, which becomes nil below.
            const r = m.group(&region, g, .{ beg, end }) orelse [2]usize{ 1, 0 };
            try groups.append(rt.mem, r);
        }
        pos = if (end == beg) end + stepOver(hay, end, idx, cr) else end;
    }
    if (m.interrupted()) return null;

    const scope = rt.newScope();
    defer scope.release();
    const subject = scope.holdRef(recv);
    const pat_h = scope.holdRef(pattern);
    const arr = scope.holdRef(try rt.newArray(found.items.len));

    for (found.items, 0..) |range, i| {
        const item = if (ngroups == 1)
            try RString.substr(rt, subject.get(), range[0], range[1] - range[0])
        else blk: {
            // Its own scope: a handle per match would overflow the handle stack.
            const match_scope = rt.newScope();
            defer match_scope.release();
            const inner = match_scope.holdRef(try rt.newArray(ngroups - 1));
            for (groups.items[i * (ngroups - 1) ..][0 .. ngroups - 1]) |g| {
                const v = if (g[0] > g[1]) Value.qnil else try RString.substr(rt, subject.get(), g[0], g[1] - g[0]);
                try inner.get().cast(RArray).push(rt, v);
            }
            break :blk inner.get();
        };
        try arr.get().cast(RArray).push(rt, item);
    }
    const last: ?[2]usize = if (found.items.len > 0) found.items[found.items.len - 1] else null;
    try setLastMatch(rt, subject.get(), pat_h.get(), last, &last_region);
    return arr.get();
}

/// `String#split`. `limit` is Ruby's: positive caps the field count and keeps
/// the remainder whole, zero or absent drops trailing empty fields, negative
/// keeps them.
pub fn split(rt: *Runtime, recv_in: Value, pattern_in: Value, limit: i64) Error!Value {
    var found: std.ArrayList([2]usize) = .empty;
    defer found.deinit(rt.mem);

    const held = rt.newScope();
    defer held.release();
    const recv_h = held.holdRef(recv_in);
    const pattern_h = held.holdRef(pattern_in);
    if (isAwkPattern(pattern_in)) {
        try awkSplit(rt, &found, recv_in.cast(RString).slice(), limit);
    } else {
        if (isRegexp(pattern_h.get())) try RRegexp.warnHistoricalBinary(rt, pattern_h, recv_h);
        while (!try patternSplit(rt, &found, recv_h.get(), pattern_h.get(), limit)) {
            found.clearRetainingCapacity();
            try rt.checkInterrupts();
        }
    }

    // A limit of zero (or none) drops the empty fields at the end.
    if (limit == 0) {
        while (found.items.len > 0) {
            const last = found.items[found.items.len - 1];
            if (last[0] < last[1]) break;
            _ = found.pop();
        }
    }
    const arr = held.holdRef(try rt.newArray(found.items.len));
    for (found.items) |r| {
        const v = if (r[0] > r[1]) Value.qnil else try RString.substr(rt, recv_h.get(), r[0], r[1] - r[0]);
        try arr.get().cast(RArray).push(rt, v);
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
    var skip = true;
    var beg: usize = 0;
    var end: usize = 0;
    var fields: i64 = 1;
    var p: usize = 0;
    while (p < hay.len) {
        const ch = hay[p];
        p += 1;
        if (skip) {
            if (isSpace(ch)) {
                beg = p;
            } else {
                end = p;
                skip = false;
                if (limit > 0 and limit <= fields) break;
            }
        } else if (isSpace(ch)) {
            try out.append(rt.mem, .{ beg, end });
            skip = true;
            beg = p;
            if (limit > 0) fields += 1;
        } else {
            end = p;
        }
    }
    try appendRest(rt, out, hay.len, beg, limit);
}

/// The text after the last separator, as a field of its own: kept when a limit
/// was given, even empty, and otherwise only when there is some.
fn appendRest(rt: *Runtime, out: *std.ArrayList([2]usize), len: usize, beg: usize, limit: i64) !void {
    if (len > 0 and (limit != 0 or len > beg)) try out.append(rt.mem, .{ beg, len });
}

/// The Regexp and literal-String cases, which share `rb_str_split_m`'s handling
/// of an empty match: it advances one character rather than looping forever, and
/// an empty pattern therefore splits into characters. False when an interrupt
/// stopped a search.
fn patternSplit(rt: *Runtime, out: *std.ArrayList([2]usize), recv: Value, pattern: Value, limit: i64) Error!bool {
    var m = try matcherFor(rt, pattern, recv);
    var region: c.OnigRegion = undefined;
    c.onig_region_init(&region);
    defer c.onig_region_free(&region, 0);

    const hay = recv.cast(RString).slice();
    const idx = recv.encodingIndex();
    const cr = recv.coderange();

    var beg: usize = 0;
    var start: usize = 0;
    var last_null = false;
    var fields: i64 = 1;

    while (start <= hay.len) {
        const mb, const me = try m.next(rt, hay, start, &region) orelse break;

        if (start == me and mb == me) {
            if (hay.len == 0) {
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
        // The limit counts fields, not the captures between them.
        if (limit > 0) {
            fields += 1;
            if (limit <= fields) break;
        }
    }
    if (m.interrupted()) return false;
    try appendRest(rt, out, hay.len, beg, limit);
    return true;
}

const How = union(enum) { search, anchored, gpos: usize };

/// The match running on this thread, for Onigmo's periodic check.
const MatchGuard = struct {
    rt: *Runtime,
    deadline: u64,
    stop: enum { none, timeout, interrupt } = .none,
};

threadlocal var match_guard: ?*MatchGuard = null;

/// Onigmo calls this every 128 steps of a match; true stops it with
/// `ONIGERR_TIMEOUT`. Interrupts stop it too, since they can't run inside one.
export fn rb_reg_timeout_p(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) bool {
    const g = match_guard orelse return false;
    if (g.deadline != 0 and Scheduler.monotonicNs() >= g.deadline) {
        g.stop = .timeout;
        return true;
    }
    if (g.rt.interruptActionable()) {
        g.stop = .interrupt;
        return true;
    }
    return false;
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

fn setOption(opts: *Options, ch: u8, val: bool) bool {
    switch (ch) {
        'm' => opts.multiline = val,
        'i' => opts.ignorecase = val,
        'x' => opts.extended = val,
        else => return false,
    }
    return true;
}

/// Peel leading `(?mix-mix)` switches and an outer `(?mix-mix:...)` group when
/// the inner pattern is valid on its own, so `Regexp.new(r.to_s).to_s == r.to_s`.
fn unwrapOptions(orig_src: []const u8, orig_opts: Options, enc: *const c.OnigEncodingType) struct { []const u8, Options } {
    var src = orig_src;
    var opts = orig_opts;
    while (src.len >= 4 and src[0] == '(' and src[1] == '?') {
        var rest = src[2..];
        var next_opts = opts;
        while (rest.len > 0 and setOption(&next_opts, rest[0], true)) {
            rest = rest[1..];
        }
        if (rest.len > 1 and rest[0] == '-') {
            rest = rest[1..];
            while (rest.len > 0 and setOption(&next_opts, rest[0], false)) {
                rest = rest[1..];
            }
        }
        if (rest.len > 0 and rest[0] == ')') {
            src = rest[1..];
            opts = next_opts;
            continue;
        }
        if (rest.len >= 2 and rest[0] == ':' and rest[rest.len - 1] == ')') {
            const inner = rest[1 .. rest.len - 1];
            init();
            var reg: c.OnigRegex = undefined;
            var einfo: c.OnigErrorInfo = undefined;
            const r = c.onig_new(
                &reg,
                inner.ptr,
                inner.ptr + inner.len,
                next_opts.toOnig(),
                @constCast(enc),
                &c.OnigSyntaxRuby,
                &einfo,
            );
            if (r == c.ONIG_NORMAL) {
                c.onig_free(reg);
                return .{ inner, next_opts };
            }
        }
        return .{ orig_src, orig_opts };
    }
    return .{ src, opts };
}

fn appendEscapedPattern(
    mem: std.mem.Allocator,
    out: *std.ArrayList(u8),
    src: []const u8,
    enc_idx: encoding.Enc,
    cr: encoding.CodeRange,
) !void {
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '\\' and i + 1 < src.len) {
            const step = 1 + stepOver(src, i + 1, enc_idx, cr);
            const end = @min(src.len, i + step);
            try out.appendSlice(mem, src[i..end]);
            i = end;
            continue;
        }
        if (src[i] == '/') {
            try out.appendSlice(mem, "\\/");
            i += 1;
            continue;
        }
        if (src[i] < 0x80) {
            if ((src[i] >= 0x20 and src[i] <= 0x7e) or isSpace(src[i])) {
                try out.append(mem, src[i]);
            } else {
                var hex: [4]u8 = undefined;
                _ = std.fmt.bufPrint(&hex, "\\x{X:0>2}", .{src[i]}) catch unreachable;
                try out.appendSlice(mem, &hex);
            }
            i += 1;
            continue;
        }
        const step = stepOver(src, i, enc_idx, cr);
        const end = @min(src.len, i + step);
        try out.appendSlice(mem, src[i..end]);
        i = end;
    }
}

fn reToS(rt: *Runtime, recv: Value) Error!Value {
    const re = try castRegexp(rt, recv);
    const enc_idx = re.src.encodingIndex();
    const cr = re.src.coderange();
    const enc = encodingFor(enc_idx);
    const src, const opts = unwrapOptions(re.src.cast(RString).slice(), re.options(), enc);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);

    try out.appendSlice(rt.mem, "(?");
    if (opts.multiline) try out.append(rt.mem, 'm');
    if (opts.ignorecase) try out.append(rt.mem, 'i');
    if (opts.extended) try out.append(rt.mem, 'x');
    if (!opts.multiline or !opts.ignorecase or !opts.extended) {
        try out.append(rt.mem, '-');
        if (!opts.multiline) try out.append(rt.mem, 'm');
        if (!opts.ignorecase) try out.append(rt.mem, 'i');
        if (!opts.extended) try out.append(rt.mem, 'x');
    }
    try out.append(rt.mem, ':');
    try appendEscapedPattern(rt.mem, &out, src, enc_idx, cr);
    try out.append(rt.mem, ')');

    return rt.newStringIn(out.items, enc_idx);
}

fn reInspect(rt: *Runtime, recv: Value) Error!Value {
    const re = try castRegexp(rt, recv);
    const enc_idx = re.src.encodingIndex();
    const opts = re.options();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);

    try out.append(rt.mem, '/');
    try appendEscapedPattern(rt.mem, &out, re.src.cast(RString).slice(), enc_idx, re.src.coderange());
    try out.append(rt.mem, '/');
    if (opts.multiline) try out.append(rt.mem, 'm');
    if (opts.ignorecase) try out.append(rt.mem, 'i');
    if (opts.extended) try out.append(rt.mem, 'x');
    if (opts.encoding_none) try out.append(rt.mem, 'n');

    return rt.newStringIn(out.items, enc_idx);
}

fn reOptions(rt: *Runtime, recv: Value) Error!Value {
    // The whole byte, not just `toOnig`'s three bits: `Regexp#options` reports
    // the encoding flags too.
    const o: u8 = @bitCast((try castRegexp(rt, recv)).options());
    return Value.fromInt(o);
}

/// `Primitive.rb_reg_linear_time_p(re)`: whether the match cache keeps `re` linear.
pub fn builtinRegLinearTimeP(rt: *Runtime, re: Value) Error!Value {
    return Value.fromBool(c.onig_check_linear_time((try castRegexp(rt, re)).ptr) != 0);
}

/// `Primitive.rb_reg_timeout(re)`: `re`'s timeout in seconds, or
/// `Regexp.timeout`'s when `re` is nil. Nil when there is none.
pub fn builtinRegTimeout(rt: *Runtime, re: Value) Error!Value {
    const ns = if (re.isNil()) rt.shared.regexp_timeout_ns.load(.monotonic) else (try castRegexp(rt, re)).timeout_ns;
    if (ns == 0) return Value.qnil;
    return @import("numeric.zig").RNumeric.newFloat(rt, @as(f64, @floatFromInt(ns)) / std.time.ns_per_s);
}

/// `Primitive.rb_reg_set_timeout(re, seconds)`: the other half, `seconds` a
/// positive Float or nil.
pub fn builtinRegSetTimeout(rt: *Runtime, re: Value, seconds: Value) Error!Value {
    const ns: u64 = if (seconds.isNil()) 0 else std.math.lossyCast(u64, seconds.floatValue() * std.time.ns_per_s);
    if (re.isNil()) {
        rt.shared.regexp_timeout_ns.store(ns, .monotonic);
    } else {
        (try castRegexp(rt, re)).timeout_ns = ns;
    }
    return Value.qnil;
}

fn reQuote(rt: *Runtime, _: Value, str: Value) Error!Value {
    const s = if (str.isSymbol()) try rt.symbolString(str.toSymbolId()) else try encoding.REncoding.coerceToStr(rt, str);
    return builtinRegQuote(rt, s);
}

pub fn builtinRegNew(rt: *Runtime, pattern: Value, options: Value, kcode: Value, cls_in: Value) Error!Value {
    _ = kcode;
    const scope = rt.newScope();
    defer scope.release();
    const pat = scope.holdRef(pattern);
    const cls = scope.holdRef(cls_in);

    var opts: Options = .{};
    if (options.isFixnum()) {
        const int_opts = options.toInt();
        if ((int_opts & 1) != 0) opts.ignorecase = true;
        if ((int_opts & 2) != 0) opts.extended = true;
        if ((int_opts & 4) != 0) opts.multiline = true;
        if ((int_opts & 16) != 0) opts.fixed_encoding = true;
        if ((int_opts & 32) != 0) opts.encoding_none = true;
    } else if (options.isTruthy()) {
        opts.ignorecase = true;
    }

    if (isRegexp(pat.get())) {
        const re = pat.get().cast(RRegexp);
        const o = if (options.isNil()) re.options() else opts;
        return try RRegexp.initIn(rt, re.src, o, cls.get());
    }

    if (!pat.get().isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(pat.get())});
    }

    return try RRegexp.initIn(rt, pat.get(), opts, cls.get());
}

pub fn builtinRegQuote(rt: *Runtime, str: Value) Error!Value {
    if (!str.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(str)});
    }
    const src = str.cast(RString).slice();
    var extra: usize = 0;
    for (src) |ch| {
        switch (ch) {
            '[', ']', '{', '}', '(', ')', '|', '-', '*', '.', '\\', '?', '+', '^', '$', ' ', '#', '\t', '\x0c', '\x0b', '\n', '\r' => extra += 1,
            else => {},
        }
    }
    if (extra == 0) return str;

    const out_len = src.len + extra;
    const out = try rt.mem.alloc(u8, out_len);
    defer rt.mem.free(out);
    var i: usize = 0;
    for (src) |ch| {
        switch (ch) {
            '[', ']', '{', '}', '(', ')', '|', '-', '*', '.', '\\', '?', '+', '^', '$', ' ', '#', '\t', '\x0c', '\x0b', '\n', '\r' => {
                out[i] = '\\';
                i += 1;
                out[i] = ch;
                i += 1;
            },
            else => {
                out[i] = ch;
                i += 1;
            },
        }
    }
    return try rt.newStringIn(out[0..i], str.encodingIndex());
}

fn castMatchData(rt: *Runtime, v: Value) Error!*RMatchData {
    if (!v.isHeapObject() or v.header().bits.layout != .match_data) {
        return rt.raisef(rt.eTypeError, "not a MatchData: {s}", .{rt.nameOfClassOf(v)});
    }
    return v.cast(RMatchData);
}

/// The subject a `Regexp` method was handed. `nil` is not an error — it just
/// never matches — a `Symbol` converts to its name, and anything else raises.
fn matchSubject(rt: *Runtime, arg: Value) Error!?Value {
    if (arg.isNil()) return null;
    if (arg.isSymbol()) return try rt.newString(rt.shared.symbols.nameOf(arg.toSymbolId()));
    if (!arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(arg)});
    }
    return arg;
}

fn reNamedCaptures(rt: *Runtime, recv: Value) Error!Value {
    const RHash = @import("hash.zig").RHash;
    const re = try castRegexp(rt, recv);
    const ptr = re.ptr;
    const n: usize = @intCast(c.onig_number_of_names(ptr));
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.holdRef(try RHash.init(rt, n, rt.cHash));
    if (n == 0) return h.get();

    // Onigmo walks its name table in hash order, so collect the entries (they point
    // into the regexp) and sort them by first group to get source order, as CRuby does.
    const Entry = struct { name: []const u8, groups: []const c_int };
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(rt.mem);
    try entries.ensureTotalCapacity(rt.mem, n);
    const Ctx = struct { entries: *std.ArrayList(Entry) };
    const iter = struct {
        fn f(
            name: [*c]const c.OnigUChar,
            name_end: [*c]const c.OnigUChar,
            ngroups: c_int,
            group_nums: [*c]c_int,
            _: c.OnigRegex,
            arg: ?*anyopaque,
        ) callconv(.c) c_int {
            const ctx: *Ctx = @ptrCast(@alignCast(arg));
            const len = @intFromPtr(name_end) - @intFromPtr(name);
            // Capacity is reserved above, so this cannot fail.
            ctx.entries.appendAssumeCapacity(.{ .name = name[0..len], .groups = group_nums[0..@intCast(ngroups)] });
            return 0;
        }
    }.f;
    var ctx: Ctx = .{ .entries = &entries };
    _ = c.onig_foreach_name(ptr, iter, &ctx);
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.mem.min(c_int, a.groups) < std.mem.min(c_int, b.groups);
        }
    }.lessThan);

    for (entries.items) |e| {
        const inner = rt.newScope();
        defer inner.release();
        const key = inner.holdRef(try rt.newString(e.name));
        const ary = inner.holdRef(try RArray.init(rt, e.groups.len, rt.cArray));
        for (e.groups) |g| try ary.get().cast(RArray).push(rt, Value.fromInt(g));
        try h.get().cast(RHash).put(rt, key.get(), ary.get());
    }
    return h.get();
}

fn reMatch(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
    if (args.len == 0 or args.len > 2) {
        return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
    }
    const scope = rt.newScope();
    defer scope.release();
    const recv_h = scope.holdRef(recv);
    const arg1_h = scope.holdRef(if (args.len == 2) args[1] else Value.qnil);
    const subject = try matchSubject(rt, args[0]) orelse return rt.setBackref(Value.qnil);
    const sub_h = scope.holdRef(subject);
    const pos = if (args.len == 2) try @import("numeric.zig").RNumeric.toLong(rt, arg1_h.get()) else 0;
    const from = try charPosToByte(rt, sub_h.get(), pos) orelse return rt.setBackref(Value.qnil);
    const m = try RRegexp.matchAgainst(rt, recv_h.get(), sub_h.get(), from, false);
    const blk = rt.vm.ec.passed_block;
    if (!m.isNil() and !blk.isNil()) {
        return rt.vm.callBlock(blk, &.{m});
    }
    return m;
}

/// `=~` answers the character offset rather than the `MatchData`, but sets `$~`
/// the same way.
fn reMatchOp(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const recv_h = scope.holdRef(recv);
    const subject = try matchSubject(rt, arg) orelse return rt.setBackref(Value.qnil);
    const sub_h = scope.holdRef(subject);
    const beg = try RRegexp.matchStart(rt, recv_h.get(), sub_h.get(), 0, false) orelse return Value.qnil;
    const bytes = sub_h.get().cast(RString).slice();
    const w = encoding.chars.Walker.init(sub_h.get().encodingIndex(), sub_h.get().coderange());
    return Value.fromInt(@intCast(w.count(bytes[0..beg])));
}

pub fn mdAref(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const md = try castMatchData(rt, recv);
    if (arg.isFixnum()) return mdGroupAt(rt, md, arg.toInt());
    const name = try nameArg(rt, arg);
    return md.group(rt, try groupNumber(rt, md, name));
}

pub fn mdSlice(rt: *Runtime, recv: Value, first_v: Value, count_v: Value) Error!Value {
    const md = try castMatchData(rt, recv);
    if (!first_v.isFixnum() or !count_v.isFixnum()) return Value.qnil;
    const n: i64 = @intCast(md.num_regs);
    var first_i = first_v.toInt();
    const count_i = count_v.toInt();
    if (first_i < 0) first_i += n;
    if (first_i < 0 or first_i > n or count_i < 0) return Value.qnil;
    const first: usize = @intCast(first_i);
    const count: usize = @min(@as(usize, @intCast(count_i)), md.num_regs - first);
    return groupSlice(rt, Value.fromHeapPtr(md), first, count);
}

fn mdGroupAt(rt: *Runtime, md: *RMatchData, i: i64) Error!Value {
    const n: i64 = @intCast(md.num_regs);
    // A negative index counts back from the last group, and -n is out of range (cannot index group 0 negatively).
    const idx = if (i < 0) i + n else i;
    if (idx < 0 or idx >= n or (i < 0 and idx == 0)) return Value.qnil;
    return md.group(rt, @intCast(idx));
}

/// A `String` or `Symbol` group name, as `MatchData#[]` accepts both.
fn nameArg(rt: *Runtime, arg: Value) Error![]const u8 {
    if (arg.isString()) return arg.cast(RString).slice();
    if (arg.isSymbol()) return rt.shared.symbols.nameOf(arg.toSymbolId());
    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(arg)});
}

/// For a name used by more than one group, the last of them that took part in the
/// match (or the last one if none did), as CRuby does.
fn groupNumber(rt: *Runtime, md: *RMatchData, name: []const u8) Error!usize {
    const re = md.regexp.cast(RRegexp);
    var nums: [*c]c_int = undefined;
    const count = c.onig_name_to_group_numbers(re.ptr, name.ptr, name.ptr + name.len, &nums);
    if (count <= 0) return rt.raisef(rt.eIndexError, "undefined group name reference: {s}", .{name});
    const groups = nums[0..@intCast(count)];
    var i = groups.len;
    while (i > 0) {
        i -= 1;
        const g: usize = @intCast(groups[i]);
        if (g < md.num_regs and md.range(g) != null) return g;
    }
    return @intCast(groups[groups.len - 1]);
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
    return groupSlice(rt, Value.fromHeapPtr(md), first, n - @min(n, first));
}

/// `count` groups starting at `first` as an Array. Held across each `substr`, which allocates.
fn groupSlice(rt: *Runtime, md: Value, first: usize, count: usize) Error!Value {
    if (count == 0) return rt.newArray(0);
    const scope = rt.newScope();
    defer scope.release();
    const held_md = scope.holdRef(md);
    const out = scope.holdRef(try rt.newArray(count));

    for (0..count) |offset| {
        const s = try held_md.get().cast(RMatchData).group(rt, first + offset);
        out.get().cast(RArray).pushPresized(rt.heap, s);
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
    return RString.substr(rt, md.str, end, md.str.cast(RString).byteLen() - end);
}

fn mdBegin(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    return edge(rt, recv, arg, true);
}

fn mdEnd(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    return edge(rt, recv, arg, false);
}

fn mdGroupIndex(rt: *Runtime, md_h: handle.Ref, arg: Value) Error!usize {
    _ = try castMatchData(rt, md_h.get());
    const i = if (arg.isString() or arg.isSymbol())
        @as(i64, @intCast(try groupNumber(rt, md_h.get().cast(RMatchData), try nameArg(rt, arg))))
    else
        try @import("numeric.zig").RNumeric.toLong(rt, arg);
    const md = md_h.get().cast(RMatchData);
    if (i < 0 or i >= @as(i64, @intCast(md.num_regs))) {
        return rt.raisef(rt.eIndexError, "index {d} out of matches", .{i});
    }
    return @intCast(i);
}

/// `MatchData#match(n)` -> group `n` (a number or a name), nil if it took no part.
fn mdMatch(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const md_h = scope.holdRef(recv);
    const i = try mdGroupIndex(rt, md_h, arg);
    return md_h.get().cast(RMatchData).group(rt, i);
}

/// `MatchData#match_length(n)` -> length of group `n` in characters, nil if it took no part.
fn mdMatchLength(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const md_h = scope.holdRef(recv);
    const i = try mdGroupIndex(rt, md_h, arg);
    const md = md_h.get().cast(RMatchData);
    const r = md.range(i) orelse return Value.qnil;
    const walker = encoding.chars.Walker.init(md.str.encodingIndex(), md.str.coderange());
    return Value.fromInt(@intCast(walker.count(md.str.cast(RString).slice()[r[0]..r[1]])));
}

/// `MatchData#offset(n)` -> `[beg, end]` in characters, `[nil, nil]` for a group
/// that took no part in the match.
fn mdOffset(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const md_h = scope.holdRef(recv);
    const i = try mdGroupIndex(rt, md_h, arg);
    const md = md_h.get().cast(RMatchData);
    const beg_v: Value, const end_v: Value = if (md.range(i)) |r| blk: {
        const bytes = md.str.cast(RString).slice();
        const walker = encoding.chars.Walker.init(md.str.encodingIndex(), md.str.coderange());
        const beg = walker.count(bytes[0..r[0]]);
        const end = beg + walker.count(bytes[r[0]..r[1]]);
        break :blk .{ Value.fromInt(@intCast(beg)), Value.fromInt(@intCast(end)) };
    } else .{ Value.qnil, Value.qnil };
    const arr = try RArray.init(rt, 2, rt.cArray);
    arr.cast(RArray).pushPresized(rt.heap, beg_v);
    arr.cast(RArray).pushPresized(rt.heap, end_v);
    return arr;
}

/// `MatchData#byteoffset(n)` -> `[beg, end]` in bytes, `[nil, nil]` for a group
/// that took no part in the match.
fn mdByteoffset(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const md_h = scope.holdRef(recv);
    const i = try mdGroupIndex(rt, md_h, arg);
    const md = md_h.get().cast(RMatchData);
    const beg: Value, const end: Value = if (md.range(i)) |r|
        .{ Value.fromInt(@intCast(r[0])), Value.fromInt(@intCast(r[1])) }
    else
        .{ Value.qnil, Value.qnil };
    const arr = try RArray.init(rt, 2, rt.cArray);
    arr.cast(RArray).pushPresized(rt.heap, beg);
    arr.cast(RArray).pushPresized(rt.heap, end);
    return arr;
}

/// `MatchData#bytebegin(n)` -> byte offset where group `n` starts, nil if it took no part.
fn mdBytebegin(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    return byteEdge(rt, recv, arg, true);
}

/// `MatchData#byteend(n)` -> byte offset where group `n` ends, nil if it took no part.
fn mdByteend(rt: *Runtime, recv: Value, arg: Value) Error!Value {
    return byteEdge(rt, recv, arg, false);
}

fn byteEdge(rt: *Runtime, recv: Value, arg: Value, begin: bool) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const md_h = scope.holdRef(recv);
    const i = try mdGroupIndex(rt, md_h, arg);
    const r = md_h.get().cast(RMatchData).range(i) orelse return Value.qnil;
    return Value.fromInt(@intCast(if (begin) r[0] else r[1]));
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
    const scope = rt.newScope();
    defer scope.release();
    const recv_h = scope.holdRef(recv);
    const subject = if (arg.isString())
        arg
    else if (arg.isSymbol())
        try rt.newString(rt.shared.symbols.nameOf(arg.toSymbolId()))
    else blk: {
        const s = try rt.callRuby(rt.cString, "try_convert", &.{arg});
        if (!s.isString()) {
            _ = rt.setBackref(Value.qnil);
            return Value.qfalse;
        }
        break :blk s;
    };
    return Value.fromBool(try RRegexp.matchStart(rt, recv_h.get(), subject, 0, false) != null);
}

fn reMatchP(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
    if (args.len == 0 or args.len > 2) {
        return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
    }
    const scope = rt.newScope();
    defer scope.release();
    const recv_h = scope.holdRef(recv);
    const arg1_h = scope.holdRef(if (args.len == 2) args[1] else Value.qnil);
    const subject = try matchSubject(rt, args[0]) orelse return Value.qfalse;
    const sub_h = scope.holdRef(subject);
    const pos = if (args.len == 2) try @import("numeric.zig").RNumeric.toLong(rt, arg1_h.get()) else 0;
    const from = try charPosToByte(rt, sub_h.get(), pos) orelse return Value.qfalse;
    return Value.fromBool(try RRegexp.matches(rt, recv_h.get(), sub_h.get(), from));
}

/// Test helper: compile `pattern` as UTF-8 outside any `Runtime`.
fn compileUtf8(pattern: []const u8) !c.OnigRegex {
    var buf: [c.ONIG_MAX_ERROR_MESSAGE_LEN]u8 = undefined;
    var reg: c.OnigRegex = null;
    const msg = try compile(pattern, utf8_enc, .{}, &reg, &buf);
    if (msg.len != 0) return error.CompileFailed;
    return reg;
}

fn search(reg: c.OnigRegex, s: []const u8, region: *c.OnigRegion) i64 {
    return c.onig_search(reg, s.ptr, s.ptr + s.len, s.ptr, s.ptr + s.len, region, c.ONIG_OPTION_NONE);
}

const testing = std.testing;
const Process = @import("process.zig").Process;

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

test "a Regexp holds its source and can match?" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem, "FOO = /a(b)c/");

    const str = try vm.evalString(mem, "FOO.source");
    try testing.expectEqualStrings("a(b)c", str.cast(RString).slice());
    try testing.expect(str.isFrozen());

    const subj1 = try vm.evalString(mem, "FOO.match?('xabcx')");
    try testing.expectEqual(Value.qtrue, subj1);

    const subj2 = try vm.evalString(mem, "FOO.match?('xacx')");
    try testing.expectEqual(Value.qfalse, subj2);

    const subj3 = try vm.evalString(mem, "FOO.match?(nil)");
    try testing.expectEqual(Value.qfalse, subj3);
}

test "the options round-trip through the header payload" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A plain pattern carries no options and is case-sensitive.
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "/k/.options"));
    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "\"K\" =~ /k/"));

    // `i` is ignorecase, and the fold is the whole equivalence class, not just
    // ASCII — so the Kelvin sign matches a lowercase `k` too.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem, "/k/i.options"));
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "\"K\" =~ /k/i"));
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "\"\u{212a}\" =~ /k/i"));

    // `x` is extended; combined, the two show up as a single bitmask.
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "/a b/ix.options"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "\"AB\".match?(/a b/ix)"));
}

test "a bad pattern raises RegexpError rather than building a half-object" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Interpolated, so the pattern is only built at run time: a bad literal is a
    // `SyntaxError` from the parser.
    _ = try vm.expectRaises(mem, vm.eRegexpError(), "x = 'unclosed'; /(#{x}/");
}

test "matching a subject in an incompatible encoding raises" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The non-ASCII byte in the pattern pins it to UTF-8, so an ASCII-8BIT
    // subject with a high byte shares no encoding with it: a CompatibilityError.
    _ = try vm.evalString(mem, "RE = /é/");
    _ = try vm.expectRaises(mem, vm.eCompatibilityError(),
        \\RE.match?("\xe9".b)
    );

    // A seven-bit subject is compatible with anything, so this one goes through.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\RE.match?("abc".b)
    ));
}

test "an unpinned pattern re-reads itself in the subject's encoding" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `/[[:alpha:]]+/` is US-ASCII, but an unpinned pattern re-reads itself in
    // whatever encoding the subject brings — the same object across all four.
    _ = try vm.evalString(mem, "RE = /[[:alpha:]]+/");

    // A seven-bit subject reads the same either way.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "RE.match?(\"abc\")"));

    // Read as UTF-8, the accented letter is alpha and matches.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\RE.match?("123é")
    ));

    // Read as ASCII-8BIT, that same byte is not alpha — so it re-read itself
    // rather than staying on the UTF-8 it just saw.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\RE.match?("123\xe9".b)
    ));

    // And back to UTF-8 again, to show it re-reads every time, not once.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\RE.match?("é")
    ));
}

test "a broken subject is an ArgumentError, not a wrong answer" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The 0xff byte makes the UTF-8 subject invalid; matching refuses rather
    // than guessing — an ArgumentError, not a wrong answer.
    _ = try vm.expectRaises(mem, vm.eArgumentError(),
        \\/a/.match?("a\xffb")
    );
}

test "MatchData reports its groups, its edges, and the text around the match" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A group that did not participate is nil; the match also lands in `$~`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\m = "tel 555-1234 x".match(/(\d+)-(\d+)/)
        \\m.equal?($~) &&
        \\  m[0] == "555-1234" && m[1] == "555" && m[2] == "1234" && m[3].nil? &&
        \\  m.pre_match == "tel " && m.post_match == " x" &&
        \\  m.begin(0) == 4 && m.end(0) == 12
    ));
}

test "begin and end count characters, not bytes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two two-byte 'é's put the 'b' at character index 2, not byte index 4.
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem,
        \\"ééb".match(/b/).begin(0)
    ));
}

test "gsub expands backreferences and makes progress on an empty match" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"a1b22c".gsub(/([a-z])(\d+)/, '<\2\1>') == "<1a><22b>c"
    ));
    // An empty pattern matches between every pair of characters and must not spin.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"abc".gsub(//, "-") == "-a-b-c-"
    ));
    // `sub` stops after one, and a String pattern is a literal, not a pattern.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"a.c.d".sub(".", "!") == "a!c.d"
    ));
    // No match leaves the string alone and clears the backref.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"xyz".gsub(/q/, "!") == "xyz"
    ));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"xyz".gsub(/q/, "!"); $~.nil?
    ));
}

test "an empty match in gsub steps a whole character, not a byte" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Stepping one byte here would cut the two-byte 'é' in half and leave a
    // broken string behind.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"éx".gsub(//, "-") == "-é-x-"
    ));
}

test "scan gives strings without groups and arrays with them" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // No groups: a flat list of the matched strings.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\f = "a1b2c3".scan(/\d/)
        \\f.length == 3 && f[1] == "2"
    ));
    // Groups: one array of captures per match.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\n = "a1b22c".scan(/([a-z])(\d+)/)
        \\n.length == 2 && n[1][0] == "b" && n[1][1] == "22"
    ));
    // A group that did not participate is nil, unlike in `split`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"a".scan(/(a)|(z)/)[0][1].nil?
    ));
}

test "split drops trailing empties unless a limit says otherwise" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Trailing empties are dropped at limit 0, kept at -1.
    try testing.expectEqual(Value.fromInt(4), try vm.evalString(mem, "\",a,,b,\".split(\",\").length"));
    try testing.expectEqual(Value.fromInt(5), try vm.evalString(mem, "\",a,,b,\".split(\",\", -1).length"));

    // A positive limit caps the pieces and keeps the rest whole.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\c = "a,b,c".split(",", 2)
        \\c.length == 2 && c[1] == "b,c"
    ));
    // An empty pattern splits into characters.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\c = "héi".split(//)
        \\c.length == 3 && c[1] == "é"
    ));
    // Groups in the pattern come through in the result; nil is left out.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\g = "a1b".split(/(\d)|(x)/)
        \\g.length == 3 && g[1] == "1"
    ));
}

test "split on nil or a single space is awk mode" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Runs of whitespace, with the leading run ignored — not the same as `/ /`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\w = "  a \t b  c ".split(nil)
        \\w.length == 3 && w[0] == "a" && w[2] == "c"
    ));
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "\" a b c \".split(\" \").length"));

    // A limit stops splitting and leaves the tail, whitespace and all.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\t = "a b c".split(nil, 2)
        \\t.length == 2 && t[1] == "b c"
    ));
}

test "a replacement understands the whole backslash vocabulary" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Named backrefs, `\k<name>`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"a-b".sub(/(?<x>\w)-(?<y>\w)/, '\k<y>-\k<x>') == "b-a"
    ));
    // Naming any group turns numbered backrefs off, so `\1` expands to nothing.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"a-b".sub(/(?<x>\w)-(\w)/, '[\1]') == "[]"
    ));
    // `` \` `` is the pre-match, `\'` the post-match.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"hello".sub(/l/, "[\\`]") == "he[he]lo"
    ));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"hello".sub(/l/, "[\\']") == "he[lo]lo"
    ));
    // `\+` is the last group that took part; `\q` is not an escape at all.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"ab".sub(/(a)(b)/, "\\+") == "b"
    ));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"abc".sub(/b/, "\\q") == "a\\qc"
    ));
}

test "=== sets the backref, and is false rather than a TypeError off a non-String" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\(/e(l+)/ === "hello") && $~[0] == "ell"
    ));
    // A non-String is simply no match, not a TypeError.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\/e(l+)/ === 7
    ));
}

test "a backref global is nil when nothing matched" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `$1` a group, `` $` `` the pre-match, `$'` the post-match, `$+` the last
    // group that took part — so it skips the optional group that did not.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"xay" =~ /(a)(z)?/
        \\$1 == "a" && $` == "x" && $' == "y" && $+ == "a" && $2.nil?
    ));
    // A failed match clears them all.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\"qqq" =~ /(a)(z)?/
        \\$~.nil? && $1.nil? && $`.nil?
    ));
}

test "Regexp#to_s returns an embeddable group and unwraps redundant outer options" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\/ab+c/.to_s == "(?-mix:ab+c)" &&
        \\  /ab+c/ix.to_s == "(?ix-m:ab+c)" &&
        \\  /ab+c/mix.to_s == "(?mix:ab+c)" &&
        \\  /(?ix-m:ab+c)/.to_s == "(?ix-m:ab+c)" &&
        \\  /(?i:a)|(?-i:b)/.to_s == "(?-mix:(?i:a)|(?-i:b))" &&
        \\  /(?i)ab+c/.to_s == "(?i-mx:ab+c)" &&
        \\  /(?i)(?<foo>bar)/.to_s == "(?-mix:(?i)(?<foo>bar))" &&
        \\  %r{a/b}.to_s == "(?-mix:a\\/b)" &&
        \\  %r{#{/true/x}}x.match?("true")
    ));
}

test "Regexp.union combines strings and regexps into a single pattern" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\re = /foo/i
        \\r_empty = Regexp.union
        \\r_ary_empty = Regexp.union([])
        \\r_single_re = Regexp.union(re)
        \\r_single_str = Regexp.union("a+b*c")
        \\r_two = Regexp.union("skiing", "sledding")
        \\r_ary = Regexp.union(["skiing", "sledding"])
        \\r_mixed = Regexp.union("a", /b/i, "c")
        \\r_multi = Regexp.union(/foo/i, /bar/m, /baz/x)
        \\r_empty.source == "(?!)" &&
        \\  r_ary_empty.source == "(?!)" &&
        \\  r_single_re.equal?(re) &&
        \\  Regexp.union([re]).equal?(re) &&
        \\  r_single_str.source == "a\\+b\\*c" &&
        \\  r_two.source == "skiing|sledding" &&
        \\  r_ary.source == "skiing|sledding" &&
        \\  r_mixed.source == "a|(?i-mx:b)|c" &&
        \\  r_multi.source == "(?i-mx:foo)|(?m-ix:bar)|(?x-mi:baz)" &&
        \\  r_two.match?("skiing") &&
        \\  r_two.match?("sledding") &&
        \\  !r_two.match?("snowboard")
    ));
}

test "a match past Regexp.timeout or the regexp's own timeout raises Regexp::TimeoutError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    try testing.expectEqualStrings(
        \\[nil, 0.5, 1.0, nil, nil, "regexp match timeout", "regexp match timeout", "regexp match timeout", "regexp match timeout", "regexp match timeout", [ArgumentError, "invalid timeout: 0"], [Ractor::IsolationError, "can not access Regexp.timeout from non-main Ractors"], "regexp match timeout"]
    , (try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue Regexp::TimeoutError => e
        \\  e.message
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\out = [Regexp.timeout]
        \\Regexp.timeout = 0.5
        \\out << Regexp.timeout << Regexp.new("a", timeout: 1).timeout << /a/.timeout
        \\Regexp.timeout = nil
        \\out << Regexp.timeout
        \\slow = Regexp.new('^(a*)*\1$', timeout: 0.05)
        \\str = "a" * 30 + "b"
        \\out << t { slow =~ str } << t { slow.match?(str) } << t { str.gsub(slow, "") } << t { str.split(slow) }
        \\Regexp.timeout = 0.05
        \\out << t { /^(a*)*\1$/ =~ str }
        \\Regexp.timeout = nil
        \\out << t { Regexp.new("a", timeout: 0) }
        \\out << Ractor.new { begin; Regexp.timeout = 1; rescue => e; [e.class, e.message]; end }.value
        \\out << Ractor.new { begin; Regexp.new('^(a*)*\1$', timeout: 0.05) =~ "a" * 30 + "b"; rescue Regexp::TimeoutError => e; e.message; end }.value
        \\out.inspect
    )).cast(RString).slice());
}

test "Regexp#=== matches Symbols and to_str objects and updates backref" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\o = Object.new
        \\def o.to_str = "bar="
        \\res = [:foo=, :baz, o, 123].grep(/\A(\w+)=\z/) { |m| [m == o ? :obj : m, $1] }
        \\non_match = (/\A(\w+)=\z/ === 123)
        \\[res, non_match, $~].inspect
    );
    try testing.expectEqualStrings("[[[:foo=, \"foo\"], [:obj, \"bar\"]], false, nil]", v.cast(RString).slice());
}

test "Regexp#match_at matches at a byte offset with configurable string start and anchoring" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s = "xxab"
        \\m1 = /\A(a)(b)/.match_at(s, 2)
        \\r1 = [m1.to_a, m1.byteoffset(0), m1.byteoffset(1), m1.pre_match, m1.post_match, $~[0]]
        \\m2 = /(?<=x)ab/.match_at(s, 2)
        \\r2 = [m2, $~]
        \\m3 = /(?<=x)ab/.match_at(s, 2, start: 0)
        \\r3 = [m3.to_a, m3.byteoffset(0), /\Aab/.match_at(s, 2, start: 0)]
        \\m4 = /ab/.match_at(s, 1, anchored: false)
        \\r4 = [m4.to_a, m4.byteoffset(0), m4.pre_match, /ab/.match_at(s, 1)]
        \\m5 = /^b/.match_at("ab", 1)
        \\m6 = /^b/.match_at("ab", 1, start: 0)
        \\blk = /a(b)/.match_at(s, 2) { |m| m[1] }
        \\oob = /a/.match_at(s, 10)
        \\nil_sub = /a/.match_at(nil, 0)
        \\utf = "あいう"
        \\m7 = /\Aい/.match_at(utf, 3)
        \\r7 = [m7[0], m7.byteoffset(0), m7.pre_match, m7.post_match]
        \\errs = []
        \\errs << begin; /./.match_at(utf, 1); rescue IndexError; :index; end
        \\errs << begin; /./.match_at(utf, 3, start: 1); rescue IndexError; :index; end
        \\errs << begin; /a/.match_at(s, 1, start: 2); rescue ArgumentError; :arg; end
        \\errs << begin; /a/.match_at(s, 1, start: -1); rescue ArgumentError; :arg; end
        \\[r1, r2, r3, r4, m5[0], m6, blk, oob, nil_sub, r7, errs].inspect
    );
    try testing.expectEqualStrings(
        \\[[["ab", "a", "b"], [2, 4], [2, 3], "xx", "", "ab"], [nil, nil], [["ab"], [2, 4], nil], [["ab"], [2, 4], "xx", nil], "b", nil, "b", nil, nil, ["い", [3, 6], "あ", "う"], [:index, :index, :arg, :arg]]
    , v.cast(RString).slice());
}

test "Regexp#match_at? returns end byte offset without touching backref" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s = "xxab"
        \\"keep" =~ /(keep)/
        \\r = [
        \\  /\Aab/.match_at?(s, 2),
        \\  /(?<=x)ab/.match_at?(s, 2),
        \\  /(?<=x)ab/.match_at?(s, 2, start: 0),
        \\  /\Aab/.match_at?(s, 2, start: 0),
        \\  /ab/.match_at?(s, 1),
        \\  /ab/.match_at?(s, 1, anchored: false),
        \\  //.match_at?(s, 0),
        \\  /a/.match_at?(s, 10),
        \\  /a/.match_at?(nil, 0),
        \\  $~[0],
        \\]
        \\r.inspect
    );
    try testing.expectEqualStrings("[4, nil, 4, nil, nil, 4, 0, nil, nil, \"keep\"]", v.cast(RString).slice());
}

test "\\u escapes in a pattern match the code point, not a literal u" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[
        \\  "nyan\u0085".gsub(/[\u0080-\u009f]/, "."),
        \\  "u0085" =~ /\u0085/,
        \\  "*" =~ /\u002a/, "a" =~ /\u002a/,
        \\  "ab" =~ /\u{61 62}/,
        \\  "\\u" =~ /\\u/,
        \\  Regexp.new("\\u0085").options, Regexp.new("\\u0041").options,
        \\  (Regexp.new("\\u{110000}") rescue $!.message),
        \\].inspect
    );
    try testing.expectEqualStrings("[\"nyan.\", nil, 0, nil, 0, 0, 16, 0, \"invalid Unicode range: /\\\\u{110000}/\"]", v.cast(RString).slice());
}

test "comments are not checked for \\u escapes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[
        \\  Regexp.new("a # \\u{110000}\n b", Regexp::EXTENDED) =~ "ab",
        \\  Regexp.new("(?x: a # \\u{110000}\n)b") =~ "ab",
        \\  Regexp.new("a(?# \\u{110000} \\) )b") =~ "ab",
        \\  (Regexp.new("(?x: a ) # \\u{110000}\n") rescue $!.class),
        \\  (Regexp.new("[#\\u{110000}]", Regexp::EXTENDED) rescue $!.class),
        \\].inspect
    );
    try testing.expectEqualStrings("[0, 0, 0, RegexpError, RegexpError]", v.cast(RString).slice());
}

test "\\M- and \\C- escapes name a byte" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[
        \\  /\M-a/n =~ "\xE1".b, /\C-\M-a/n =~ "\x81".b, /\c\M-a/n =~ "\x81".b, /\C-a/ =~ "\x01",
        \\  (Regexp.new("\\M-a") rescue $!.class),
        \\  (Regexp.new("\\M-\\M-a") rescue $!.message),
        \\].inspect
    );
    try testing.expectEqualStrings("[0, 0, 0, 0, RegexpError, \"duplicate meta escape: /\\\\M-\\\\M-a/\"]", v.cast(RString).slice());
}
