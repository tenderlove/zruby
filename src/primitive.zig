const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;

pub const PrimitiveFn = *const fn (*Runtime, []const Value) Error!Value;

pub const Builtin = struct {
    name: []const u8,
    func: PrimitiveFn,
    arity: u8,
};

pub const table = [_]Builtin{
    .{ .name = "address_of", .func = &addressOf, .arity = 1 },
    .{ .name = "rb_builtin_ary_at_end", .func = &RArray.builtinAryAtEnd, .arity = 2 },
    .{ .name = "rb_builtin_ary_at", .func = &RArray.builtinAryAt, .arity = 2 },
};

/// Resolve a `Primitive.<name>` call to its table index, or null if unknown.
pub fn indexOf(tbl: []const Builtin, name: []const u8) ?u16 {
    for (tbl, 0..) |b, i| {
        if (std.mem.eql(u8, b.name, name)) return @intCast(i);
    }
    return null;
}

/// `Primitive.address_of(obj)` — `obj`'s current heap address as an Integer, for
/// `Object#inspect`'s `#<Class:0xADDR>`. Under a moving collector this changes
/// across collections, exactly like CRuby's inspect address.
fn addressOf(_: *Runtime, args: []const Value) Error!Value {
    const addr: i64 = @bitCast(args[0].raw());
    return Value.fromIntChecked(addr) orelse Value.fromInt(0);
}
