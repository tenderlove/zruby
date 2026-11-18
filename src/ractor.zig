const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const RArray = @import("array.zig").RArray;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const hash = @import("hash.zig");
const RStruct = @import("struct.zig").RStruct;
const RRange = @import("range.zig").RRange;
const RException = @import("exception.zig").RException;
const RMatchData = @import("regexp.zig").RMatchData;
const RMethod = @import("method.zig").RMethod;

pub fn initialize(rt: *Runtime) !void {
    rt.cRactor = try rt.defineClass("Ractor", rt.cObject);
    try rt.undefAllocFunc(rt.cRactor);
    rt.eRactorError = try rt.defineClassUnder(rt.cRactor, "Error", rt.eRuntimeError);
    rt.eRactorIsolationError = try rt.defineClassUnder(rt.cRactor, "IsolationError", rt.eRactorError);
}

/// Can `v` be reached from more than one Ractor? Deep-frozen graphs are, and are
/// marked on the way out so the next ask is one bit test.
pub fn isShareable(rt: *Runtime, v: Value) bool {
    if (!v.isHeapObject() or object.isMarkedShareable(v)) return true;
    return switch (walk(rt, v, .check) catch return false) {
        .done => true,
        .unshareable, .needs_freeze => false,
    };
}

const Mode = enum { check, make };

const Outcome = union(enum) {
    done,
    unshareable: Value,
    /// Not frozen, and only Ruby can freeze it: its class has a `freeze` of its own,
    /// or freezing has to allocate room for `object_id`.
    needs_freeze: Value,
};

/// Never allocates on the heap, so no collection can move what it holds.
fn walk(rt: *Runtime, root: Value, mode: Mode) !Outcome {
    var stack: std.ArrayList(Value) = .empty;
    defer stack.deinit(rt.mem);
    var seen: std.AutoHashMapUnmanaged(Value, void) = .empty;
    defer seen.deinit(rt.mem);

    try stack.append(rt.mem, root);
    while (stack.pop()) |v| {
        if (!v.isHeapObject() or object.isMarkedShareable(v)) continue;
        switch (kind(v)) {
            .always => continue,
            .never => return .{ .unshareable = v },
            .frozen => {},
        }
        if ((try seen.getOrPut(rt.mem, v)).found_existing) continue;
        if (!v.isFrozen()) switch (mode) {
            .check => return .{ .unshareable = v },
            .make => {
                if (!hasPlainFreeze(rt, v) or !object.hasObjectIdRoom(rt, v)) return .{ .needs_freeze = v };
                v.freeze();
            },
        };
        try pushChildren(rt, v, &stack);
    }

    var it = seen.keyIterator();
    while (it.next()) |v| object.markShareable(v.*);
    return .done;
}

const Kind = enum { always, never, frozen };

fn kind(v: Value) Kind {
    return switch (v.header().bits.layout) {
        .class, .module, .iclass => .always,
        // Procs need isolating first.
        .io, .data, .thread, .fiber, .bound_method, .block => .never,
        // Never a Ruby-visible object, so never reached from one by `pushChildren`.
        .array_buffer, .id_table, .st_hash, .fields, .weak_list, .method, .method_def, .iseq, .call_info, .cref, .ivar_type, .method_type => .never,
        .string, .array, .hash, .set, .object, .exception, .range, .regexp, .match_data, .bignum, .float, .struct_ => .frozen,
    };
}

/// Freezing it natively is what its `freeze` would do.
fn hasPlainFreeze(rt: *Runtime, v: Value) bool {
    const m = rt.findMethod(v, rt.id_freeze) orelse return false;
    return m.cast(RMethod).owner == rt.mKernel;
}

fn pushChildren(rt: *Runtime, v: Value, stack: *std.ArrayList(Value)) !void {
    const h = v.header();
    switch (h.shape().layout) {
        .none, .side_table => {},
        .embedded, .spilled => {
            const n = rt.shared.shapes.at(h.shape().id).field_count;
            try stack.appendSlice(rt.mem, h.fieldsBase()[0..n]);
        },
    }
    switch (h.bits.layout) {
        .array => try stack.appendSlice(rt.mem, v.cast(RArray).slice()),
        .hash => {
            const t = v.cast(hash.RHash);
            try stack.append(rt.mem, t.ifnone);
            var it = t.iterator();
            while (it.next() catch unreachable) |pair| try stack.appendSlice(rt.mem, &.{ pair.key, pair.value });
        },
        .set => {
            var it = v.cast(hash.RSet).iterator();
            while (it.next() catch unreachable) |pair| try stack.append(rt.mem, pair.key);
        },
        .struct_ => try stack.appendSlice(rt.mem, v.cast(RStruct).values()),
        .range => try stack.appendSlice(rt.mem, &.{ v.cast(RRange).begin, v.cast(RRange).end }),
        .exception => {
            const e = v.cast(RException);
            try stack.appendSlice(rt.mem, &.{ e.message, e.path });
            if (e.backtrace.isHeapObject()) try stack.appendSlice(rt.mem, e.backtrace.cast(ArrayBuffer).slice());
        },
        .match_data => try stack.appendSlice(rt.mem, &.{ v.cast(RMatchData).str, v.cast(RMatchData).regexp }),
        else => {},
    }
}

/// `Primitive.rb_ractor_shareable_p(obj)`
pub fn primitiveShareableP(rt: *Runtime, v: Value) Error!Value {
    return Value.fromBool(isShareable(rt, v));
}

/// `Primitive.rb_ractor_make_shareable(obj)`: freeze and mark everything `obj`
/// reaches. Returns nil when done, or `[:freeze, o]` for an object whose own
/// `freeze` the caller must run before asking again, or `[:unshareable, o]`.
pub fn primitiveMakeShareable(rt: *Runtime, v: Value) Error!Value {
    const out = walk(rt, v, .make) catch return error.OutOfMemory;
    const tag, const o = switch (out) {
        .done => return Value.qnil,
        .needs_freeze => |o| .{ "freeze", o },
        .unshareable => |o| .{ "unshareable", o },
    };
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(o);
    const sym = Value.fromSymbolId(try rt.intern(tag));
    const pair = try RArray.init(rt, 2, rt.cArray);
    pair.cast(RArray).pushPresized(rt.heap, sym);
    pair.cast(RArray).pushPresized(rt.heap, held.get());
    return pair;
}

const testing = std.testing;

test "make_shareable deep-freezes what an object reaches, and shareable? follows it" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\h = {a: ["x", {b: "y"}]}
        \\o = Object.new
        \\o.instance_variable_set(:@s, "s")
        \\S = Struct.new(:a)
        \\st = S.new("q")
        \\before = [Ractor.shareable?(h), Ractor.shareable?(["a".freeze].freeze), Ractor.shareable?(["a"].freeze)]
        \\made = [Ractor.make_shareable(h).equal?(h), Ractor.make_shareable(o), Ractor.make_shareable(st)]
        \\[before, h[:a][1][:b].frozen?, o.instance_variable_get(:@s).frozen?, st.a.frozen?,
        \\ Ractor.shareable?(h), Ractor.shareable?(o), Ractor.shareable?(1), Ractor.shareable?(String),
        \\ (Ractor.make_shareable(Thread.current) rescue $!.class), (Ractor.make_shareable([proc { }]) rescue $!.class)].inspect
    );
    try testing.expectEqualStrings(
        "[[false, true, false], true, true, true, true, true, true, true, Ractor::Error, Ractor::Error]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "make_shareable runs an object's own freeze, and refuses one that does not freeze" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\class Counted
        \\  attr_reader :calls
        \\  def initialize = @calls = []
        \\  def freeze
        \\    @calls << :freeze
        \\    super
        \\  end
        \\end
        \\class Stubborn
        \\  def freeze = self
        \\end
        \\c = Counted.new
        \\Ractor.make_shareable([c])
        \\[c.calls, c.frozen?, Ractor.shareable?(c), (Ractor.make_shareable(Stubborn.new) rescue [$!.class, $!.message])].inspect
    );
    try testing.expectEqualStrings(
        "[[:freeze], true, true, [Ractor::Error, \"#freeze does not freeze object correctly\"]]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "make_shareable leaves room for object_id in what it freezes" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\h = {}
        \\h.instance_variable_set(:@a, 1)
        \\a = [1]
        \\a.instance_variable_set(:@a, 2)
        \\Ractor.make_shareable([h, a])
        \\[h.frozen?, a.frozen?, h.object_id == h.object_id, a.object_id == a.object_id,
        \\ h.instance_variable_get(:@a), a.instance_variable_get(:@a)].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, true, true, 1, 2]",
        out.cast(@import("string.zig").RString).slice(),
    );
}
