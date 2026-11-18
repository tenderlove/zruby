const std = @import("std");
const errno = @import("errno.zig");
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
    const scope = rt.newScope();
    defer scope.release();
    const key_h = scope.holdRef(key);
    rt.lockEnv();
    defer rt.unlockEnv();
    // Copied while locked: an `ENV[]=` on another Ractor frees the old value.
    const value = rt.shared.environ_map.get(key_h.get().cast(RString).slice()) orelse return Value.qnil;
    const str = try rt.newString(value);
    str.freeze();
    return str;
}

fn envSet(rt: *Runtime, _: Value, key: Value, val: Value) Error!Value {
    // Locked before taking any slices: waiting for the lock lets a collection move
    // the Strings.
    const scope = rt.newScope();
    defer scope.release();
    const key_h = scope.holdRef(key);
    const val_h = scope.holdRef(val);
    rt.lockEnv();
    defer rt.unlockEnv();
    const k = try envString(rt, key_h.get(), "name");
    if (val_h.get().isNil()) {
        _ = rt.shared.environ_map.swapRemove(k);
        return Value.qnil;
    }
    const v = try envString(rt, val_h.get(), "value");
    if (k.len == 0 or std.mem.indexOfScalar(u8, k, '=') != null)
        return errno.raisef(rt, .INVAL, null, "setenv({s})", .{k});
    try rt.shared.environ_map.put(k, v);
    return val_h.get();
}

/// `ENV.key?`, `has_key?`, `include?` and `member?`
fn envHasKey(rt: *Runtime, _: Value, key: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const key_h = scope.holdRef(key);
    rt.lockEnv();
    defer rt.unlockEnv();
    return Value.fromBool(rt.shared.environ_map.contains(try envString(rt, key_h.get(), "name")));
}

fn envString(rt: *Runtime, v: Value, what: []const u8) Error![]const u8 {
    if (!v.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(v)});
    const bytes = v.cast(RString).slice();
    if (std.mem.indexOfScalar(u8, bytes, 0) != null)
        return rt.raisef(rt.eArgumentError, "bad environment variable {s}: contains null byte", .{what});
    return bytes;
}

pub fn initialize(rt: *Runtime) !void {
    const env = try RObject.init(rt, rt.cObject);
    const scope = rt.newScope();
    defer scope.release();

    const handle = scope.holdRef(env);

    try rt.defineSingletonFrozenMethod(env, "[]", envGet);
    try rt.defineSingletonFrozenMethod(handle.get(), "[]=", envSet);
    for ([_][]const u8{ "key?", "has_key?", "include?", "member?" }) |name| {
        try rt.defineSingletonFrozenMethod(handle.get(), name, envHasKey);
    }
    // Every Ractor shares the one `ENV`, behind `Shared.env_lock`.
    object.markShareable(handle.get());
    _ = try rt.defineConst("ENV", handle.get());
}

const testing = std.testing;
const Process = @import("process.zig").Process;

test "ENV#[] returns the value for a present key" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try vm.setEnv("ZRUBY_ENV_TEST", "hello");

    const result = try vm.evalString(mem, "ENV['ZRUBY_ENV_TEST']");

    try testing.expect(result.isString());
    try testing.expectEqualStrings("hello", result.cast(RString).slice());
}

test "ENV#[] returns nil for a missing key" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "ENV['ZRUBY_ENV_DEFINITELY_UNSET_KEY']");
    try testing.expectEqual(Value.qnil, result);
}

test "ENV#[]= sets, deletes with nil, and rejects names the environment cannot hold" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\[(ENV["ZRUBY_ENV_SET"] = "1"), ENV["ZRUBY_ENV_SET"], `echo $ZRUBY_ENV_SET`, (ENV["ZRUBY_ENV_SET"] = nil), ENV["ZRUBY_ENV_SET"],
        \\ t { ENV[1] = "x" }, t { ENV["a"] = 1 }, t { ENV["a=b"] = "x" }, t { ENV[""] = "x" }, t { ENV["a\0b"] = "x" }, t { ENV["a"] = "x\0y" }].inspect
    );
    try testing.expectEqualStrings(
        \\["1", "1", "1\n", nil, nil, [TypeError, "no implicit conversion of Integer into String"], [TypeError, "no implicit conversion of Integer into String"], [Errno::EINVAL, "Invalid argument - setenv(a=b)"], [Errno::EINVAL, "Invalid argument - setenv()"], [ArgumentError, "bad environment variable name: contains null byte"], [ArgumentError, "bad environment variable value: contains null byte"]]
    , v.cast(RString).slice());
}

test "ENV#[] raises TypeError for a non-string key" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eTypeError(), "ENV[1]");
    try testing.expectEqualStrings("Integer is not a string", ex.getMessage().?.slice());
}

test "ENV.key? and its aliases report whether a name is set" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try vm.setEnv("ZRUBY_ENV_KEY", "1");
    const v = try vm.evalString(mem,
        \\bad = begin
        \\  ENV.key?(1)
        \\rescue TypeError => e
        \\  e.message
        \\end
        \\[ENV.key?("ZRUBY_ENV_KEY"), ENV.has_key?("ZRUBY_ENV_KEY"), ENV.include?("ZRUBY_ENV_KEY"),
        \\ ENV.member?("ZRUBY_ENV_KEY"), ENV.key?("ZRUBY_ENV_DEFINITELY_UNSET_KEY"), bad].inspect
    );
    try testing.expectEqualStrings("[true, true, true, true, false, \"no implicit conversion of Integer into String\"]", v.cast(RString).slice());
}

test "ENV.merge! and update set, resolve with a block, delete on nil, and convert to Hash" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\h = Object.new
        \\def h.to_hash = {"ZRUBY_ENV_MERGE" => "4"}
        \\[ENV.merge!("ZRUBY_ENV_MERGE" => "1") { raise }.equal?(ENV),
        \\ ENV.update({"ZRUBY_ENV_MERGE" => "2"}, {"ZRUBY_ENV_MERGE" => "3"}) { |k, old, new| old + new }["ZRUBY_ENV_MERGE"],
        \\ ENV.merge!(h)["ZRUBY_ENV_MERGE"], ENV.merge!("ZRUBY_ENV_MERGE" => nil)["ZRUBY_ENV_MERGE"],
        \\ ENV.update(ENV).equal?(ENV), t { ENV.merge!(1) }, t { ENV.merge!("a" => 1) }].inspect
    );
    try testing.expectEqualStrings(
        \\[true, "123", "4", nil, true, [TypeError, "no implicit conversion of Integer into Hash"], [TypeError, "no implicit conversion of Integer into String"]]
    , v.cast(RString).slice());
}

test "ENV.fetch returns the value, the block's or the default, or raises KeyError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try vm.setEnv("ZRUBY_ENV_FETCH", "1");
    const v = try vm.evalString(mem,
        \\missing = begin
        \\  ENV.fetch("ZRUBY_ENV_FETCH_UNSET")
        \\rescue KeyError => e
        \\  [e.message, e.receiver.equal?(ENV), e.key]
        \\end
        \\[ENV.fetch("ZRUBY_ENV_FETCH"), ENV.fetch("ZRUBY_ENV_FETCH").frozen?, ENV.fetch("ZRUBY_ENV_FETCH_UNSET", 5),
        \\ ENV.fetch("ZRUBY_ENV_FETCH_UNSET") { |k| k.size }, missing].inspect
    );
    try testing.expectEqualStrings(
        \\["1", true, 5, 21, ["key not found: \"ZRUBY_ENV_FETCH_UNSET\"", true, "ZRUBY_ENV_FETCH_UNSET"]]
    , v.cast(RString).slice());
}
