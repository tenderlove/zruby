//! C ABI shims for compiling vendored Onigmo with `-DRUBY`.
//! Implements CRuby's `st_table` subset via `std.HashMapUnmanaged` and
//! provides the few runtime hooks Onigmo references under `#ifdef RUBY`.

const std = @import("std");

const StHashType = extern struct {
    compare: *const fn (usize, usize) callconv(.c) c_int,
    hash: *const fn (usize) callconv(.c) usize,
};

const StContext = struct {
    hash_type: *const StHashType,

    pub fn hash(ctx: StContext, key: usize) u64 {
        return @intCast(ctx.hash_type.hash(key));
    }

    pub fn eql(ctx: StContext, a: usize, b: usize) bool {
        return ctx.hash_type.compare(a, b) == 0;
    }
};

const Map = std.HashMapUnmanaged(usize, usize, StContext, std.hash_map.default_max_load_percentage);

const StTableImpl = struct {
    map: Map = .empty,
    ctx: StContext,
};

const StTable = extern struct {
    num_entries: usize,
    impl: *StTableImpl,
};

const st_continue: c_int = 0;
const st_stop: c_int = 1;
const st_delete: c_int = 2;

const alloc = std.heap.c_allocator;

export fn st_init_table_with_size(hash_type: *const StHashType, size: usize) callconv(.c) ?*StTable {
    const impl = alloc.create(StTableImpl) catch return null;
    impl.* = .{ .ctx = .{ .hash_type = hash_type } };
    if (size > 0) {
        impl.map.ensureTotalCapacityContext(alloc, @intCast(size), impl.ctx) catch {
            alloc.destroy(impl);
            return null;
        };
    }
    const table = alloc.create(StTable) catch {
        impl.map.deinit(alloc);
        alloc.destroy(impl);
        return null;
    };
    table.* = .{ .num_entries = 0, .impl = impl };
    return table;
}

export fn st_lookup(table: *StTable, key: usize, value: ?*usize) callconv(.c) c_int {
    const impl = table.impl;
    if (impl.map.getContext(key, impl.ctx)) |v| {
        if (value) |out| out.* = v;
        return 1;
    }
    return 0;
}

export fn st_insert(table: *StTable, key: usize, value: usize) callconv(.c) c_int {
    const impl = table.impl;
    const gop = impl.map.getOrPutContext(alloc, key, impl.ctx) catch return 0;
    gop.value_ptr.* = value;
    table.num_entries = impl.map.count();
    return if (gop.found_existing) 1 else 0;
}

export fn st_foreach(
    table: *StTable,
    func: *const fn (usize, usize, usize) callconv(.c) c_int,
    arg: usize,
) callconv(.c) c_int {
    const impl = table.impl;
    var it = impl.map.iterator();
    while (it.next()) |entry| {
        const ret = func(entry.key_ptr.*, entry.value_ptr.*, arg);
        if (ret == st_stop) return 1;
        if (ret == st_delete) {
            impl.map.removeByPtr(entry.key_ptr);
            table.num_entries = impl.map.count();
        } else if (ret != st_continue) {
            return 1;
        }
    }
    return 0;
}

export fn st_free_table(table: *StTable) callconv(.c) void {
    table.impl.map.deinit(alloc);
    alloc.destroy(table.impl);
    alloc.destroy(table);
}

export fn rb_reg_timeout_p(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) bool {
    return false;
}

export fn rb_thread_check_ints() callconv(.c) void {}

export fn rb_compile_warn(_: ?[*:0]const u8, _: c_int, _: [*:0]const u8, ...) callconv(.c) void {}
