//! The counters behind `Coverage`. Code compiled while it is set up carries the address of
//! a counter for each line and branch, so a file compiled at any other time pays nothing.
//!
//! Code can't know which method it is the body of, since `define_method`, `alias` and `dup`
//! can make several from it, so for methods it carries where it is. Each entry in a method
//! table then has a counter of its own.

const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RHash = @import("hash.zig").RHash;
const RISeq = @import("iseq.zig").RISeq;
const SymbolId = @import("symbol.zig").SymbolId;
const RMethod = @import("method.zig").RMethod;
const branch_coverage = @import("frontend/branch_coverage.zig");
const Location = branch_coverage.Location;

pub const Counter = std.atomic.Value(i64);

/// A line that isn't code.
const not_code: i64 = -1;

/// Something that branches, with a counter for each arm.
const Branch = struct {
    site: branch_coverage.Site,
    counters: []Counter,

    /// The same code evaluated again at the same line counts the same branches, but
    /// anything else evaluated in the file adds its own.
    const Key = struct { source: u64, node_id: u32, line: i32 };
};

/// Where a `def` or a block is. There is only one for each place, so they compare by address.
pub const MethodSite = struct { path: SymbolId, location: Location };

/// A method, and how often it was called.
pub const Method = struct {
    site: *const MethodSite,
    /// The class or module, which this keeps alive.
    owner: Value,
    /// What it was first defined as, which an alias keeps.
    name: SymbolId,
    /// The `Coverage.run` this belongs to.
    run: u32,
    calls: Counter = .init(0),
};

pub const Modes = struct { lines: bool = false, branches: bool = false, methods: bool = false };

pub const File = struct {
    path: []const u8,
    modes: Modes,
    counters: []Counter,
    /// Guarded by the lock on `Coverage`, but a `Branch` never changes or moves.
    branches: std.array_hash_map.Auto(Branch.Key, *const Branch) = .empty,
    branch_arena: std.heap.ArenaAllocator,

    fn create(mem: std.mem.Allocator, path: []const u8, modes: Modes, line_count: usize) !*File {
        const file = try mem.create(File);
        errdefer mem.destroy(file);
        const owned = try mem.dupe(u8, path);
        errdefer mem.free(owned);
        const counters = try mem.alloc(Counter, line_count);
        for (counters) |*counter| counter.* = .init(not_code);
        file.* = .{ .path = owned, .modes = modes, .counters = counters, .branch_arena = .init(mem) };
        return file;
    }

    fn destroy(self: *File, mem: std.mem.Allocator) void {
        mem.free(self.path);
        mem.free(self.counters);
        self.branch_arena.deinit();
        mem.destroy(self);
    }

    /// Marks `line`, counted from 1, as code that hasn't run. Null if it is outside the
    /// file, as an `eval` given a negative line can be.
    pub fn track(self: *File, line: i32) ?*Counter {
        if (line < 1 or line > self.counters.len) return null;
        const counter = &self.counters[@intCast(line - 1)];
        counter.store(0, .monotonic);
        return counter;
    }

    fn clear(self: *File) void {
        for (self.counters) |*counter| {
            if (counter.load(.monotonic) != not_code) counter.store(0, .monotonic);
        }
        for (self.branches.values()) |branch| {
            for (branch.counters) |*counter| counter.store(0, .monotonic);
        }
    }
};

pub const Coverage = struct {
    /// Read by every counted line, so outside the lock.
    counting: std.atomic.Value(bool) = .init(false),
    /// Whether to look at anything below when compiling.
    enabled: std.atomic.Value(bool) = .init(false),
    lock: std.Io.Mutex = .init,
    modes: Modes = .{},
    evals: bool = false,
    files: std.array_hash_map.String(*File) = .empty,
    /// Files no longer reported on. Compiled code still points at their counters.
    retired: std.ArrayList(*File) = .empty,

    /// Whether to count calls, and whether to list the methods being defined. Like
    /// `counting`, read outside the lock.
    counting_methods: std.atomic.Value(bool) = .init(false),
    listing_methods: std.atomic.Value(bool) = .init(false),
    /// Goes up with each `setup`, which leaves methods pointing at counters from the last.
    run: std.atomic.Value(u32) = .init(0),
    method_sites: std.AutoHashMapUnmanaged(MethodSite, *const MethodSite) = .empty,
    /// The methods defined since `setup`, then those that were only called.
    defined_methods: std.ArrayList(*Method) = .empty,
    called_methods: std.ArrayList(*Method) = .empty,
    /// Has every `MethodSite` and `Method`, which code and methods point at from then on.
    method_arena: std.heap.ArenaAllocator.State = .{},

    pub fn deinit(self: *Coverage, mem: std.mem.Allocator) void {
        for (self.files.values()) |file| file.destroy(mem);
        self.files.deinit(mem);
        for (self.retired.items) |file| file.destroy(mem);
        self.retired.deinit(mem);
        self.method_sites.deinit(mem);
        self.defined_methods.deinit(mem);
        self.called_methods.deinit(mem);
        self.method_arena.promote(mem).deinit();
    }

    pub fn forEachRoot(self: *Coverage, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.defined_methods.items) |method| visit(ctx, &method.owner);
        for (self.called_methods.items) |method| visit(ctx, &method.owner);
    }

    /// The counters for a file about to be compiled, or null if it isn't to be counted.
    /// Loading a path again starts it over, but an `eval` adds to what is there.
    pub fn fileFor(self: *Coverage, rt: *Runtime, path: []const u8, line_count: i64, kind: enum { file, eval }) !?*File {
        if (!self.enabled.load(.acquire)) return null;
        if (std.mem.startsWith(u8, path, "<internal:")) return null;
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        if (!self.enabled.load(.acquire)) return null;

        if (kind == .eval) {
            if (!self.evals) return null;
            if (self.files.get(path)) |file| return file;
            if (line_count < 0) return null;
        }

        try self.retired.ensureUnusedCapacity(rt.mem, 1);
        try self.files.ensureUnusedCapacity(rt.mem, 1);
        const file = try File.create(rt.mem, path, self.modes, @intCast(line_count));
        const entry = self.files.getOrPutAssumeCapacity(file.path);
        if (entry.found_existing) {
            self.retired.appendAssumeCapacity(entry.value_ptr.*);
            // The old key is the retired file's.
            entry.key_ptr.* = file.path;
        }
        entry.value_ptr.* = file;
        return file;
    }

    /// The counters for the arms of `site`, or null if it starts before the file does, as
    /// in an `eval` given a negative line. `source` identifies the code it is in.
    pub fn trackBranch(self: *Coverage, rt: *Runtime, file: *File, source: u64, site: branch_coverage.Site) !?[]Counter {
        const line = site.location.first_line;
        if (line < 1) return null;
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        const arena = file.branch_arena.allocator();
        const entry = try file.branches.getOrPut(arena, .{ .source = source, .node_id = site.node_id, .line = line });
        if (entry.found_existing) return entry.value_ptr.*.counters;
        errdefer _ = file.branches.pop();
        const branch = try arena.create(Branch);
        const counters = try arena.alloc(Counter, site.arms.len);
        for (counters) |*counter| counter.* = .init(0);
        branch.* = .{ .site = site, .counters = counters };
        branch.site.arms = try arena.dupe(branch_coverage.Arm, site.arms);
        entry.value_ptr.* = branch;
        return counters;
    }

    /// The site for code at `location`, or null if it starts before the file does.
    pub fn methodSite(self: *Coverage, rt: *Runtime, path: SymbolId, location: Location) !?*const MethodSite {
        if (location.first_line < 1) return null;
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        const site: MethodSite = .{ .path = path, .location = location };
        const entry = try self.method_sites.getOrPut(rt.mem, site);
        if (!entry.found_existing) {
            errdefer self.method_sites.removeByPtr(entry.key_ptr);
            entry.value_ptr.* = try self.keep(rt, site);
        }
        return entry.value_ptr.*;
    }

    /// Lists a new entry, so that it is reported even if it is never called.
    pub fn methodDefined(self: *Coverage, rt: *Runtime, method: *RMethod) error{OutOfMemory}!void {
        const site = siteOf(method) orelse return;
        if (method.module_alias or !self.listing_methods.load(.acquire)) return;
        _ = try self.recordOf(rt, method, site, &self.defined_methods);
    }

    fn siteOf(method: *const RMethod) ?*const MethodSite {
        if (!method.iseq.isHeapObject()) return null;
        return method.iseq.cast(RISeq).method_site;
    }

    /// The counter for `method`, added to `list` if it has none since `setup`.
    fn recordOf(self: *Coverage, rt: *Runtime, method: *RMethod, site: *const MethodSite, list: *std.ArrayList(*Method)) error{OutOfMemory}!*Method {
        if (self.currentRecord(method)) |record| return record;
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        // Another Ractor may have been first.
        if (self.currentRecord(method)) |record| return record;
        try list.ensureUnusedCapacity(rt.mem, 1);
        const record = try self.keep(rt, Method{
            .site = site,
            .owner = if (method.module_alias) method.body().original_owner else method.owner,
            .name = method.body().original_id,
            .run = self.run.load(.monotonic),
        });
        list.appendAssumeCapacity(record);
        @atomicStore(?*Method, &method.calls, record, .release);
        return record;
    }

    fn currentRecord(self: *const Coverage, method: *const RMethod) ?*Method {
        const record = @atomicLoad(?*Method, &method.calls, .acquire) orelse return null;
        return if (record.run == self.run.load(.monotonic)) record else null;
    }

    /// A copy of `value` that lasts as long as this does. The lock must be held.
    fn keep(self: *Coverage, rt: *Runtime, value: anytype) error{OutOfMemory}!*@TypeOf(value) {
        var arena = self.method_arena.promote(rt.mem);
        defer self.method_arena = arena.state;
        const copy = try arena.allocator().create(@TypeOf(value));
        copy.* = value;
        return copy;
    }
};

/// `Primitive.rb_coverage_setup(lines, branches, methods, evals)`
pub fn builtinSetup(rt: *Runtime, lines: Value, branches: Value, methods: Value, evals: Value) Error!Value {
    const cov = &rt.shared.coverage;
    cov.lock.lockUncancelable(rt.io);
    defer cov.lock.unlock(rt.io);
    cov.modes = .{ .lines = lines.isTruthy(), .branches = branches.isTruthy(), .methods = methods.isTruthy() };
    _ = cov.run.fetchAdd(1, .monotonic);
    cov.listing_methods.store(cov.modes.methods, .release);
    cov.evals = evals.isTruthy();
    cov.enabled.store(true, .release);
    return .qnil;
}

/// `Primitive.rb_coverage_count(on)`: start or stop counting.
pub fn builtinCount(rt: *Runtime, on: Value) Error!Value {
    const cov = &rt.shared.coverage;
    cov.counting.store(on.isTruthy(), .monotonic);
    cov.counting_methods.store(on.isTruthy() and cov.modes.methods, .monotonic);
    return .qnil;
}

/// `Primitive.rb_coverage_clear`: zero every counter.
pub fn builtinClear(rt: *Runtime) Error!Value {
    const cov = &rt.shared.coverage;
    cov.lock.lockUncancelable(rt.io);
    defer cov.lock.unlock(rt.io);
    for (cov.files.values()) |file| file.clear();
    for (cov.defined_methods.items) |method| method.calls.store(0, .monotonic);
    for (cov.called_methods.items) |method| method.calls.store(0, .monotonic);
    return .qnil;
}

/// `Primitive.rb_coverage_teardown`: forget every file and method.
pub fn builtinTeardown(rt: *Runtime) Error!Value {
    const cov = &rt.shared.coverage;
    cov.lock.lockUncancelable(rt.io);
    defer cov.lock.unlock(rt.io);
    try cov.retired.ensureUnusedCapacity(rt.mem, cov.files.count());
    cov.counting.store(false, .monotonic);
    cov.counting_methods.store(false, .monotonic);
    cov.listing_methods.store(false, .release);
    cov.enabled.store(false, .release);
    cov.retired.appendSliceAssumeCapacity(cov.files.values());
    cov.files.clearRetainingCapacity();
    cov.defined_methods.clearRetainingCapacity();
    cov.called_methods.clearRetainingCapacity();
    return .qnil;
}

/// `Primitive.rb_coverage_lines`: a frozen Array of counts for each path.
pub fn builtinLines(rt: *Runtime) Error!Value {
    const cov = &rt.shared.coverage;
    // Allocating can wait for another Ractor to reach a safepoint, which one blocked on
    // the lock never would. A `File` outlives it, so only the list is copied under it.
    const files = blk: {
        cov.lock.lockUncancelable(rt.io);
        defer cov.lock.unlock(rt.io);
        break :blk try rt.mem.dupe(*File, cov.files.values());
    };
    defer rt.mem.free(files);

    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try RHash.init(rt, @intCast(@max(4, files.len)), rt.cHash));
    for (files) |file| {
        const inner = rt.newScope();
        defer inner.release();
        const path = inner.holdRef(try rt.newFrozenString(file.path));
        const counts = inner.holdRef(try rt.newArray(file.counters.len));
        for (file.counters) |*counter| {
            const n = counter.load(.monotonic);
            counts.get().cast(RArray).pushPresized(rt.heap, if (n == not_code) .qnil else Value.fromInt(n));
        }
        counts.get().freeze(rt);
        _ = try RHash.hashAset(rt, out.get(), path.get(), counts.get());
    }
    return out.get();
}

/// `Primitive.rb_coverage_branches`: a Hash of what branches in each path, to the counts of
/// its arms.
pub fn builtinBranches(rt: *Runtime) Error!Value {
    const cov = &rt.shared.coverage;
    var arena = std.heap.ArenaAllocator.init(rt.mem);
    defer arena.deinit();
    const FileBranches = struct { path: []const u8, branches: []const *const Branch };
    // Copied under the lock, as in `builtinLines`.
    const files = blk: {
        cov.lock.lockUncancelable(rt.io);
        defer cov.lock.unlock(rt.io);
        const files = try arena.allocator().alloc(FileBranches, cov.files.count());
        for (cov.files.values(), files) |file, *copy|
            copy.* = .{ .path = file.path, .branches = try arena.allocator().dupe(*const Branch, file.branches.values()) };
        break :blk files;
    };

    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try RHash.init(rt, @intCast(@max(4, files.len)), rt.cHash));
    for (files) |file| {
        const inner = rt.newScope();
        defer inner.release();
        const path = inner.holdRef(try rt.newFrozenString(file.path));
        const branches = inner.holdRef(try RHash.init(rt, @intCast(@max(4, file.branches.len)), rt.cHash));
        _ = try RHash.hashAset(rt, out.get(), path.get(), branches.get());
        // Numbered in one sequence for the whole file.
        var id: i64 = 0;
        for (file.branches) |branch| {
            const each = rt.newScope();
            defer each.release();
            const key = each.holdRef(try branchKey(rt, branch.site.name, &id, branch.site.location));
            const arms = each.holdRef(try RHash.init(rt, @intCast(@max(4, branch.counters.len)), rt.cHash));
            _ = try RHash.hashAset(rt, branches.get(), key.get(), arms.get());
            for (branch.site.arms, branch.counters) |arm, *counter| {
                const arm_key = try branchKey(rt, arm.name, &id, arm.location);
                _ = try RHash.hashAset(rt, arms.get(), arm_key, Value.fromInt(counter.load(.monotonic)));
            }
        }
    }
    return out.get();
}

/// `Primitive.rb_coverage_methods`: a path, a key such as `[Foo, :bar, 1, 0, 3, 3]` and a count
/// for each method in a counted file. A key is repeated if a method was defined there again.
pub fn builtinMethods(rt: *Runtime) Error!Value {
    const cov = &rt.shared.coverage;
    const scope = rt.newScope();
    defer scope.release();
    const owners = scope.holdRef(.qnil);
    var methods: std.ArrayList(*const Method) = .empty;
    defer methods.deinit(rt.mem);
    // Copied under the lock, as in `builtinLines`, into an Array allocated before it.
    var room: usize = 0;
    while (true) {
        owners.set(try rt.newArray(room));
        cov.lock.lockUncancelable(rt.io);
        defer cov.lock.unlock(rt.io);
        const total = cov.defined_methods.items.len + cov.called_methods.items.len;
        if (total > room) {
            room = total;
            continue;
        }
        try methods.ensureTotalCapacity(rt.mem, total);
        for ([_][]const *Method{ cov.defined_methods.items, cov.called_methods.items }) |list| for (list) |method| {
            if (!cov.files.contains(rt.shared.symbols.nameOf(method.site.path))) continue;
            methods.appendAssumeCapacity(method);
            owners.get().cast(RArray).pushPresized(rt.heap, method.owner);
        };
        break;
    }

    const out = scope.holdRef(try rt.newArray(methods.items.len * 3));
    for (methods.items, 0..) |method, i| {
        const path = try rt.newFrozenString(rt.shared.symbols.nameOf(method.site.path));
        out.get().cast(RArray).pushPresized(rt.heap, path);
        const key = try rt.newArray(6);
        const ary = key.cast(RArray);
        ary.pushPresized(rt.heap, owners.get().cast(RArray).slice()[i]);
        ary.pushPresized(rt.heap, Value.fromSymbolId(method.name));
        pushLocation(rt, ary, method.site.location);
        key.freeze(rt);
        out.get().cast(RArray).pushPresized(rt.heap, key);
        out.get().cast(RArray).pushPresized(rt.heap, Value.fromInt(method.calls.load(.monotonic)));
    }
    return out.get();
}

/// `[:if, 0, 1, 0, 3, 3]`: a name, an id, and where it starts and ends.
fn branchKey(rt: *Runtime, name: []const u8, id: *i64, at: Location) Error!Value {
    const symbol = try rt.intern(name);
    const key = try rt.newArray(6);
    const ary = key.cast(RArray);
    ary.pushPresized(rt.heap, Value.fromSymbolId(symbol));
    ary.pushPresized(rt.heap, Value.fromInt(id.*));
    pushLocation(rt, ary, at);
    key.freeze(rt);
    id.* += 1;
    return key;
}

fn pushLocation(rt: *Runtime, ary: *RArray, at: Location) void {
    for ([_]i64{ at.first_line, at.first_column, at.last_line, at.last_column }) |n| ary.pushPresized(rt.heap, Value.fromInt(n));
}

/// `Primitive.rb_coverage_stub(source, path)`: the lines `Coverage` would count.
pub fn builtinStub(rt: *Runtime, code: Value, path: Value) Error!Value {
    const Compiler = @import("frontend/compiler.zig").Compiler;
    var arena = std.heap.ArenaAllocator.init(rt.mem);
    defer arena.deinit();
    const mem = arena.allocator();
    const src = try mem.dupe(u8, code.cast(RString).slice());
    const name = try mem.dupe(u8, path.cast(RString).slice());
    var message: ?[]const u8 = null;
    const lines = Compiler.coverageLines(mem, src, name, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return rt.raiseWith(rt.eSyntaxError, message orelse "syntax error"),
    };
    const out = try rt.newArray(lines.len);
    for (lines) |line| out.cast(RArray).pushPresized(rt.heap, Value.fromInt(line));
    return out;
}

/// `Primitive.rb_coverage_hit(counter)`: what the compiler puts before a counted line and
/// at the start of a counted arm.
pub fn builtinHit(rt: *Runtime, counter: Value) Error!Value {
    if (rt.shared.coverage.counting.load(.monotonic)) {
        const ptr: *Counter = @ptrFromInt(@as(usize, @intCast(counter.toInt())));
        _ = ptr.fetchAdd(1, .monotonic);
    }
    return .qnil;
}

/// `Primitive.rb_coverage_call(site)`: what the compiler puts at the start of a `def` or block,
/// once its parameters are set. Only counts a block when it is running as a method.
pub fn builtinCall(rt: *Runtime, site: Value) Error!Value {
    const cov = &rt.shared.coverage;
    if (!cov.counting_methods.load(.monotonic)) return .qnil;
    const code = rt.vm.runningCode();
    if (!code.isLayout(.method)) return .qnil;
    const method = code.cast(RMethod);
    // A block can be inlined into the method that calls it.
    const running = Coverage.siteOf(method) orelse return .qnil;
    if (@intFromPtr(running) != @as(usize, @intCast(site.toInt()))) return .qnil;
    const record = try cov.recordOf(rt, method, running, &cov.called_methods);
    _ = record.calls.fetchAdd(1, .monotonic);
    return .qnil;
}
