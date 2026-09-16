const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;
const RObject = @import("object.zig").RObject;
const RString = @import("string.zig").RString;
const method = @import("method.zig");
const io = @import("io.zig");
const load = @import("load.zig");
const encoding = @import("encoding.zig");
const coderange = @import("encoding/coderange.zig");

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
    .{ .name = "rb_builtin_ary_push", .func = &RArray.builtinAryPush, .arity = 2 },
    .{ .name = "rb_builtin_io_write", .func = &io.builtinIoWrite, .arity = 2 },
    .{ .name = "rb_builtin_io_read", .func = &io.builtinIoRead, .arity = 1 },
    .{ .name = "rb_builtin_io_close", .func = &io.builtinIoClose, .arity = 1 },
    .{ .name = "rb_builtin_io_closed", .func = &io.builtinIoClosed, .arity = 1 },
    .{ .name = "rb_builtin_file_open", .func = &io.builtinFileOpen, .arity = 2 },
    .{ .name = "rb_builtin_str_ends_with_nl", .func = &io.builtinStrEndsWithNl, .arity = 1 },
    .{ .name = "rb_builtin_str_char_at_byte", .func = &RString.builtinStrCharAtByte, .arity = 2 },
    .{ .name = "rb_builtin_sym_to_s", .func = &symToS, .arity = 1 },
    .{ .name = "rb_builtin_kwsplat_merge", .func = &hash.primKwsplatMerge, .arity = 2 },
    .{ .name = "rb_getiv", .func = &ivarGet, .arity = 2 },
    .{ .name = "rb_method_klass", .func = &methodKlass, .arity = 1 },
    .{ .name = "rb_method_body_owner", .func = &methodBodyOwner, .arity = 1 },
    .{ .name = "rb_class_superclass", .func = &classSuperclass, .arity = 1 },
    .{ .name = "rb_new_load_error", .func = &@import("exception.zig").RException.newLoadErrorPrimitive, .arity = 2 },
    .{ .name = "rb_load_file", .func = &load.builtinLoadFile, .arity = 1 },
    .{ .name = "rb_find_feature", .func = &load.builtinFindFeature, .arity = 1 },
    .{ .name = "rb_expand_relative", .func = &load.builtinExpandRelative, .arity = 1 },
    .{ .name = "rb_caller_iseq", .func = &getCallerISeq, .arity = 0 },
    .{ .name = "rb_file_dirname", .func = &load.builtinFileDirname, .arity = 1 },
    .{ .name = "rb_file_expand_path", .func = &load.builtinFileExpandPath, .arity = 2 },
    .{ .name = "rb_respond_to", .func = &respondTo, .arity = 2 },
    .{ .name = "rb_is_nil", .func = &isNil, .arity = 1 },
    .{ .name = "rb_thread_spawn", .func = &@import("thread.zig").RThread.spawnPrimitive, .arity = 2 },
    .{ .name = "rb_thread_join", .func = &@import("thread.zig").RThread.joinPrimitive, .arity = 1 },
    .{ .name = "rb_thread_pass", .func = &@import("thread.zig").RThread.passPrimitive, .arity = 0 },
} ++ test_table;

pub const test_builtins = builtin.is_test or builtin.mode == .debug;

const hash = @import("hash.zig");
const shape = @import("shape.zig");

const test_table = if (test_builtins) [_]Builtin{
    .{ .name = "rb_test_colliding_keys", .func = &hash.primCollidingKeys, .arity = 1 },
    .{ .name = "rb_test_home_bin", .func = &hash.primHomeBin, .arity = 2 },
    .{ .name = "rb_test_bin_counts", .func = &hash.primBinCounts, .arity = 1 },
    .{ .name = "rb_test_hash_shortcut", .func = &hash.primHashShortcut, .arity = 1 },
    .{ .name = "rb_shape_word_of", .func = &shape.primShapeWordOf, .arity = 1 },
    .{ .name = "rb_shape_node", .func = &shape.primShapeNode, .arity = 1 },
    .{ .name = "rb_shape_tree_info", .func = &shape.primShapeTreeInfo, .arity = 0 },
    .{ .name = "rb_reachable_objects_from", .func = &@import("object.zig").primReachableObjectsFrom, .arity = 1 },
} else [_]Builtin{};

pub const Inlined = enum {
    /// `Primitive.rb_builtin_fixnum_inc(i)` -> `i + 1`, no dispatch.
    rb_builtin_fixnum_inc,

    /// `Primitive.rb_builtin_is_string(x)` -> whether `x` is a String. The type test
    /// CRuby's `puts` and `rb_obj_as_string` use, which `is_a?(String)` cannot stand in
    /// for because `is_a?` is redefinable and CRuby's check is not.
    rb_builtin_is_string,

    /// `Primitive.rb_builtin_is_array(x)` -> whether `x` is an Array.
    rb_builtin_is_array,

    pub fn lookup(name: []const u8) ?Inlined {
        return std.meta.stringToEnum(Inlined, name);
    }

    /// Argument count, counting an explicit `self` if the primitive takes one.
    pub fn arity(self: Inlined) u8 {
        return switch (self) {
            .rb_builtin_fixnum_inc, .rb_builtin_is_string, .rb_builtin_is_array => 1,
        };
    }
};

fn isNil(_: *Runtime, args: []const Value) Error!Value {
    return Value.fromBool(Value.qnil == args[0]);
}

fn respondTo(rt: *Runtime, args: []const Value) Error!Value {
    return try RObject.objRespondTo(rt, args[0], args[1]);
}

fn getCallerISeq(rt: *Runtime, _: []const Value) Error!Value {
    if (rt.vm.callerIseq()) |iseq| {
        return Value.fromHeapPtr(iseq);
    } else {
        return Value.qnil;
    }
}

fn symToS(rt: *Runtime, args: []const Value) Error!Value {
    const bytes = rt.symbols.nameOf(args[0].toSymbolId());
    const enc: encoding.Index = if (coderange.searchNonAscii(bytes) == null) .us_ascii else .utf_8;
    return rt.newStringIn(bytes, enc);
}

fn ivarGet(rt: *Runtime, args: []const Value) Error!Value {
    return rt.ivarGet(args[0], try rt.nameArgToId(args[1]));
}

fn methodKlass(_: *Runtime, args: []const Value) Error!Value {
    return args[0].cast(method.RMethodObj).klass;
}

fn methodBodyOwner(_: *Runtime, args: []const Value) Error!Value {
    return args[0].cast(method.RMethodObj).entry.cast(method.RMethod).owner;
}

/// `Primitive.rb_class_superclass(cls)` — the next *real* class up, skipping the
/// iclasses spliced in by `include`. `BasicObject`'s super is nil.
fn classSuperclass(_: *Runtime, args: []const Value) Error!Value {
    return args[0].superclassOf();
}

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
