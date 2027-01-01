const std = @import("std");
const testing = std.testing;
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const ObjectHeader = @import("object.zig").ObjectHeader;
const RArray = @import("array.zig").RArray;
const RClass = @import("class.zig").RClass;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

pub const RStruct = struct {
    header: ObjectHeader,
    fields: Value = .qundef,
    len: usize,

    pub fn cellSize(len: usize) usize {
        return @sizeOf(RStruct) + len * @sizeOf(Value);
    }

    pub fn values(self: *RStruct) []Value {
        const base: [*]Value = @ptrCast(@alignCast(@as([*]u8, @ptrCast(self)) + @sizeOf(RStruct)));
        return base[0..self.len];
    }

    /// The allocator of every class `Struct.new` makes: a nil per member.
    pub fn alloc(rt: *Runtime, class: Value) Error!Value {
        const members = membersOf(rt, class) orelse return rt.raiseWith(rt.eTypeError, "uninitialized struct");
        const len = members.cast(RArray).len();

        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try rt.heap.allocCell(cellSize(len));
        const s: *RStruct = @ptrCast(words.ptr);
        s.* = .{ .header = .{ .bits = .embedded(.struct_, cls.get()), .class = cls.get() }, .len = len };
        @memset(s.values(), Value.qnil);
        return Value.fromHeapPtr(s);
    }
};

const Root = struct { class: Value, members: Value };

/// The nearest class above `class`, itself included, that `Struct.new` made.
fn rootOf(rt: *Runtime, class: Value) ?Root {
    var k = class;
    while (k.isHeapObject()) : (k = k.cast(RClass).getSuper()) {
        if (k.isIClass()) continue;
        const m = k.readIvarInternal(rt, .__members__);
        if (m.isArray()) return .{ .class = k, .members = m };
    }
    return null;
}

/// The members of the nearest class above `class` that `Struct.new` made.
pub fn membersOf(rt: *Runtime, class: Value) ?Value {
    return if (rootOf(rt, class)) |root| root.members else null;
}

/// What a `.struct_aref` method returns.
pub fn aref(rt: *Runtime, recv: Value, index: usize) Error!Value {
    if (!recv.isLayout(.struct_)) return rt.raisef(rt.eTypeError, "{s} is not a struct", .{rt.nameOfClassOf(recv)});
    return recv.cast(RStruct).values()[index];
}

/// What a `.struct_aset` method does. It pushes no frame, so a frozen struct
/// raises from the call site, as an `attr_writer` does.
pub fn aset(rt: *Runtime, recv: Value, index: usize, value: Value) Error!Value {
    if (!recv.isLayout(.struct_)) return rt.raisef(rt.eTypeError, "{s} is not a struct", .{rt.nameOfClassOf(recv)});
    if (recv.isFrozen()) return rt.raiseFrozen(recv);
    rt.heap.writeRef(recv, &recv.cast(RStruct).values()[index], value);
    return value;
}

/// `Primitive.rb_struct_define(klass, members, writers)`: install the allocator
/// and member accessors (readers, plus writers when `writers` is truthy), or
/// undefine the allocator when `members` is `nil`.
pub fn primDefine(rt: *Runtime, klass: Value, members: Value, writers: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const cls = scope.holdRef(klass);
    if (members.isNil()) {
        try rt.undefAllocFunc(cls.get());
        return Value.qnil;
    }
    const mems = scope.holdRef(members);

    try rt.defineAllocFunc(cls.get(), RStruct.alloc);

    const add_writers = writers.isTruthy();
    var i: usize = 0;
    while (i < mems.get().cast(RArray).len()) : (i += 1) {
        const id = try rt.symToId(try mems.get().cast(RArray).get(@intCast(i)));
        try rt.defineEntry(cls.get(), id, .{ .struct_access = .{ .kind = .struct_aref, .index = @intCast(i) } }, .public);

        if (add_writers) {
            // Copied out first: `id2name` points into the symbol table, which the
            // intern can move.
            const setter_name = try std.mem.concat(rt.mem, u8, &.{ rt.id2name(id), "=" });
            defer rt.mem.free(setter_name);
            const setter = try rt.intern(setter_name);
            try rt.defineEntry(cls.get(), setter, .{ .struct_access = .{ .kind = .struct_aset, .index = @intCast(i) } }, .public);
        }
    }
    return Value.qnil;
}

/// `Primitive.rb_struct_aref(s, i)`, for an `i` the caller has bounds-checked.
pub fn primAref(rt: *Runtime, recv: Value, i: Value) Error!Value {
    return aref(rt, recv, @intCast(i.toInt()));
}

/// `Primitive.rb_struct_aset(s, i, v)`, for an `i` the caller has bounds-checked.
pub fn primAset(rt: *Runtime, recv: Value, i: Value, value: Value) Error!Value {
    return aset(rt, recv, @intCast(i.toInt()), value);
}

/// `Primitive.rb_struct_fill(s, values)`: set every member, the ones past the end of
/// `values` to nil. This can't raise, so the caller has checked that `s` is a struct that
/// isn't frozen, and that there aren't too many values.
pub fn primFill(rt: *Runtime, recv: Value, values: Value) Error!Value {
    std.debug.assert(recv.isLayout(.struct_));
    const given = values.cast(RArray).slice();
    for (recv.cast(RStruct).values(), 0..) |*slot, i| {
        rt.heap.writeRef(recv, slot, if (i < given.len) given[i] else Value.qnil);
    }
    return Value.qnil;
}

/// `Primitive.rb_struct_root(klass)`: the nearest class in `klass`'s ancestry that
/// `Struct.new` made, or nil.
pub fn primRoot(rt: *Runtime, klass: Value) Error!Value {
    return if (rootOf(rt, klass)) |root| root.class else Value.qnil;
}

/// `Primitive.rb_struct_size(s)`
pub fn primSize(rt: *Runtime, recv: Value) Error!Value {
    if (!recv.isLayout(.struct_)) return rt.raisef(rt.eTypeError, "{s} is not a struct", .{rt.nameOfClassOf(recv)});
    return Value.fromInt(@intCast(recv.cast(RStruct).len));
}

fn expectInspect(src: []const u8, want: []const u8) !void {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const v = try vm.evalString(mem, src);
    try testing.expectEqualStrings(want, v.cast(RString).slice());
}

test "Struct.new makes a class with readers, writers, and positional or keyword construction" {
    try expectInspect(
        \\Point = Struct.new(:x, :y)
        \\pt = Point.new(1, 2)
        \\pt.x = 5
        \\pt[:y] = 7
        \\[pt, pt.x, pt[1], pt["x"], pt[-1], pt.to_a, pt.to_h, Point.members, Point.new(1),
        \\ Point.new(x: 1, y: 2), Point.new({x: 1}), Point[3, 4]].inspect
    ,
        \\[#<struct Point x=5, y=7>, 5, 7, 5, 7, [5, 7], {x: 5, y: 7}, [:x, :y], #<struct Point x=1, y=nil>, #<struct Point x=1, y=2>, #<struct Point x={x: 1}, y=nil>, #<struct Point x=3, y=4>]
    );
}

test "Struct equality and hash compare class and values" {
    try expectInspect(
        \\Point = Struct.new(:x, :y)
        \\Other = Struct.new(:x, :y)
        \\a = Point.new(1, 2)
        \\[a == Point.new(1, 2), a.eql?(Point.new(1, 2)), a.hash == Point.new(1, 2).hash,
        \\ a == Point.new(1, 3), a == Other.new(1, 2), a.eql?(Point.new(1.0, 2))].inspect
    , "[true, true, true, false, false, false]");
}

test "Struct errors are CRuby's" {
    try expectInspect(
        \\def raised
        \\  yield
        \\rescue => e
        \\  "#{e.class}: #{e.message}"
        \\end
        \\Point = Struct.new(:x, :y)
        \\K = Struct.new(:a, keyword_init: true)
        \\pt = Point.new(1, 2).freeze
        \\[raised { Point.new(1, 2, 3) }, raised { pt[2] }, raised { pt[-3] }, raised { pt[:z] },
        \\ raised { pt.x = 1 }, raised { K.new(1) }, raised { K.new(b: 1) },
        \\ raised { Struct.new(:a, :a) }, raised { Struct.new(:a=) }, raised { Struct.new("foo") }].inspect
    ,
        \\["ArgumentError: struct size differs", "IndexError: offset 2 too large for struct(size:2)", "IndexError: offset -3 too small for struct(size:2)", "NameError: no member 'z' in struct", "FrozenError: can't modify frozen Point: #<struct Point x=1, y=2>", "ArgumentError: wrong number of arguments (given 1, expected 0)", "ArgumentError: unknown keywords: b", "ArgumentError: duplicate member: a", "ArgumentError: invalid struct member: a=", "NameError: identifier foo needs to be constant"]
    );
}

test "Struct classes take a block, subclass, and nest under Struct by name" {
    try expectInspect(
        \\P = Struct.new(:a) do
        \\  def double = a * 2
        \\end
        \\class Sub < P
        \\  def initialize a
        \\    super(a * 10)
        \\  end
        \\end
        \\Struct.new("Named", :b)
        \\[P.new(4).double, Sub.new(1), Sub.members, Struct::Named.new(1), Struct.new(:c).new(2), Struct.new.new].inspect
    ,
        \\[8, #<struct Sub a=10>, [:a], #<struct Struct::Named b=1>, #<struct c=2>, #<struct>]
    );
}

test "Struct enumerates, digs, and deconstructs" {
    try expectInspect(
        \\Point = Struct.new(:x, :y)
        \\pt = Point.new(5, 7)
        \\pairs = []
        \\pt.each_pair { |k, v| pairs << [k, v] }
        \\[pt.each.to_a, pairs, pt.values_at(0, 1), pt.values_at(0..1), pt.select { |v| v > 5 },
        \\ Point.new(Point.new(1, 2)).dig(:x, :y), pt.deconstruct, pt.deconstruct_keys([:x]),
        \\ pt.deconstruct_keys([:z, :x]), pt.to_h { |k, v| [k.to_s, v] }].inspect
    ,
        \\[[5, 7], [[:x, 5], [:y, 7]], [5, 7], [5, 7], [7], 2, [5, 7], {x: 5}, {}, {"x" => 5, "y" => 7}]
    );
}

test "Struct#== and eql? take a member identical to its counterpart as equal, even NaN" {
    // CRuby's rb_equal and rb_eql check identity first, and NaN is not == to itself.
    try expectInspect(
        \\S = Struct.new(:a)
        \\x = Float::NAN
        \\[S.new(x) == S.new(x), S.new(x).eql?(S.new(x)), S.new(x) == S.new(0.0 / 0.0)].inspect
    ,
        \\[true, true, false]
    );
}

test "Struct values stay apart from instance variables, and a cycle inspects as ..." {
    try expectInspect(
        \\Point = Struct.new(:x, :y)
        \\pt = Point.new(1, nil)
        \\pt.instance_variable_set(:@x, 99)
        \\pt.y = pt
        \\[pt.x, pt.inspect, Struct.new(:a, keyword_init: true).keyword_init?, Point.keyword_init?].inspect
    ,
        \\[1, "#<struct Point x=1, y=#<struct Point:...>>", true, nil]
    );
}

test "Struct accessors are reached through super, send, method, and alias, and keep ivars apart" {
    try expectInspect(
        \\P = Struct.new(:x, :y)
        \\class Sub < P
        \\  def x = super * 2
        \\end
        \\class P
        \\  alias_method :xx, :x
        \\end
        \\o = P.new(1, 2)
        \\o.instance_variable_set(:@a, :a)
        \\o.instance_variable_set(:@b, :b)
        \\big = Struct.new(*(1..40).map { |i| :"m#{i}" }).new(*(1..40).to_a)
        \\[Sub.new(3, 4).x, o.send(:y), o.method(:x).call, o.xx, o.public_send(:y=, 9), o.y,
        \\ o.instance_variable_get(:@b), big.m40, P.allocate].inspect
    ,
        \\[6, 2, 1, 1, 9, 9, :b, 40, #<struct P x=nil, y=nil>]
    );
}
