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
const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;

test "ENV#[] returns the value for a present key" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try vm.rt.environ_map.put("ZRUBY_ENV_TEST", "hello");

    const result = try vm.evalString(mem, "ENV['ZRUBY_ENV_TEST']");

    try testing.expect(result.isString());
    try testing.expectEqualStrings("hello", result.cast(RString).slice());
}

test "ENV#[] returns nil for a missing key" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "ENV['ZRUBY_ENV_DEFINITELY_UNSET_KEY']");
    try testing.expectEqual(Value.qnil, result);
}

test "ENV#[] raises TypeError for a non-string key" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = vm.evalString(mem, "ENV[1]");
    try runtime.expectRaised(vm.rt, &vm.rt.eTypeError, "Integer is not a string", result);
}
