const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const object = @import("object.zig");
const RObject = object.RObject;
const ObjectHeader = object.ObjectHeader;
const Value = @import("value.zig").Value;
const Heap = @import("heap.zig").Heap;
const RString = @import("string.zig").RString;

fn envGet(rt: *Runtime, _: Value, key: Value) Error!Value {
    if (!key.isString()) {
        return rt.raisef(rt.eTypeError, "{s} is not a string", .{rt.nameOfClassOf(key)});
    }
    const value = rt.environ_map.get(key.cast(RString).slice()) orelse return Value.qnil;
    return rt.newString(value);
}

pub fn initialize(rt: *Runtime) !void {

    const env = try RObject.init(&rt.heap, rt.cObject);
    const scope = rt.heap.scope();
    defer scope.release();

    const handle = scope.holdRef(env);

    try rt.defineSingletonMethod(env, "[]", envGet);
    _ = try rt.defineConst("ENV", handle.get());
}

const testing = std.testing;

test "ENV#[] returns the value for a present key" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    try rt.environ_map.put("ZRUBY_ENV_TEST", "hello");

    const scope = rt.heap.scope();
    defer scope.release();

    // Root `env` too: the `newString` below can compact and move the ENV object,
    // and a bare local copy would be left dangling before `callRuby` reads it.
    const env = scope.holdRef(rt.constGet(try rt.intern("ENV")).?);
    const key = scope.holdRef(try rt.newString("ZRUBY_ENV_TEST"));
    const result = try rt.callRuby(env.get(), "[]", &.{key.get()});
    try testing.expect(result.isString());
    try testing.expectEqualStrings("hello", result.cast(RString).slice());
}

test "ENV#[] returns nil for a missing key" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const env = scope.holdRef(rt.constGet(try rt.intern("ENV")).?);
    const key = scope.holdRef(try rt.newString("ZRUBY_ENV_DEFINITELY_UNSET_KEY"));
    try testing.expectEqual(Value.qnil, try rt.callRuby(env.get(), "[]", &.{key.get()}));
}

test "ENV#[] raises TypeError for a non-string key" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    const env = rt.constGet(try rt.intern("ENV")).?;
    try runtime.expectRaised(rt, &rt.eTypeError, "Integer is not a string", rt.callRuby(env, "[]", &.{Value.fromInt(1)}));
}
