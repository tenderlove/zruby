// This file came from here: https://github.com/bboissin/thesis_bboissin/blob/main/src/algorithm13.rs
// (ported to Zig from ruby/zjit/src/backend/parcopy.rs)
//
// Copyright (c) 2025 bboissin
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
//
// It's also Apache-2.0 licensed
const std = @import("std");

pub const Register = struct {
    id: u32,
};

pub fn RegisterCopy(comptime T: type) type {
    return struct {
        source: T,
        destination: T,
    };
}

/// Lexicographic ordering over `T`, mirroring Rust's `#[derive(Ord)]`: ints and
/// enums compare numerically, structs compare field by field in declaration
/// order. Used to keep cycle breaking deterministic (see `pending` below).
fn order(comptime T: type, a: T, b: T) std.math.Order {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "order")) return T.order(a, b),
        else => {},
    }
    return switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float => std.math.order(a, b),
        .@"enum" => std.math.order(@intFromEnum(a), @intFromEnum(b)),
        .@"struct" => |info| blk: {
            inline for (info.field_names, info.field_types) |name, Field| {
                switch (order(Field, @field(a, name), @field(b, name))) {
                    .eq => {},
                    else => |o| break :blk o,
                }
            }
            break :blk .eq;
        },
        else => @compileError("no ordering defined for " ++ @typeName(T)),
    };
}

fn eql(comptime T: type, a: T, b: T) bool {
    return order(T, a, b) == .eq;
}

/// Smallest key in `pending`, or null when it is empty.
///
/// The Rust version keeps `pending` in a BTreeMap purely so that "the first
/// pending entry" is deterministic; Zig has no ordered map, so we scan for the
/// minimum key instead. That makes cycle breaking O(pending) per cycle rather
/// than O(log pending), which is irrelevant at register-allocator sizes.
fn minPendingKey(comptime T: type, pending: *const std.AutoHashMapUnmanaged(T, RegisterCopy(T))) ?T {
    var best: ?T = null;
    var it = pending.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (best == null or order(T, key, best.?) == .lt) {
            best = key;
        }
    }
    return best;
}

// Algorithm 13 in Boissin's thesis: parallel copy sequentialization
//
// Takes a list of parallel copies, return a list of sequential copy operations
// such that each output register contains the same value as if the copies were
// parallel.
// The `spare` register may be used to break cycles and should not be contained
// in `parallel_copies`. The value of `spare` is undefined after the function
// returns.
//
// Varies slightly from the original algorithm as it splits the copies between
// pending and available to reduce state tracking.
//
// The returned slice is owned by the caller.
pub fn sequentializeRegister(
    comptime T: type,
    alloc: std.mem.Allocator,
    parallel_copies: []const RegisterCopy(T),
    spare: T,
) std.mem.Allocator.Error![]RegisterCopy(T) {
    const CopyT = RegisterCopy(T);

    var sequentialized: std.ArrayList(CopyT) = .empty;
    errdefer sequentialized.deinit(alloc);
    // `resource` in the original code, this point to the current register
    // holding a particular initial value.
    // If a given Register is no longer needed, the value might be inaccurate.
    var current_holder: std.AutoHashMapUnmanaged(T, T) = .empty;
    defer current_holder.deinit(alloc);
    // Copies that are pending, indexed by destination register.
    // Iterated in key order to stay deterministic.
    var pending: std.AutoHashMapUnmanaged(T, CopyT) = .empty;
    defer pending.deinit(alloc);
    // If a copy can be materialized (nothing depends on the destination), we
    // move it from pending into available.
    var available: std.ArrayList(CopyT) = .empty;
    defer available.deinit(alloc);

    for (parallel_copies) |copy| {
        if (eql(T, copy.source, spare) or eql(T, copy.destination, spare)) {
            @panic("Spare register cannot be a source or destination of a copy");
        }
        const gop = try pending.getOrPut(alloc, copy.destination);
        if (gop.found_existing) {
            std.debug.panic("Destination register {any} has multiple copies.", .{copy.destination});
        }
        gop.value_ptr.* = copy;
        try current_holder.put(alloc, copy.source, copy.source);
    }
    for (parallel_copies) |copy| {
        // If we didn't record it, this means nothing depends on that register.
        if (!current_holder.contains(copy.destination)) {
            _ = pending.remove(copy.destination);
            try available.append(alloc, copy);
        }
    }
    while (pending.count() > 0 or available.items.len > 0) {
        while (available.pop()) |copy| {
            if (current_holder.getPtr(copy.source)) |source| {
                // Materialize the copy.
                try sequentialized.append(alloc, .{
                    .source = source.*,
                    .destination = copy.destination,
                });
                if (pending.fetchRemove(source.*)) |available_copy| {
                    try available.append(alloc, available_copy.value);
                    // Point to the new destination.
                    source.* = copy.destination;
                } else if (eql(T, source.*, spare)) {
                    // Also point to new destination if we were copying from a
                    // spare, this lets us reuse spare for the next cycle.
                    source.* = copy.destination;
                }
            } else {
                std.debug.panic("No holder for source register {any}", .{copy.source});
            }
        }
        // If we have anything left, break the cycle by using the spare register
        // on the first pending entry.
        if (minPendingKey(T, &pending)) |destination| {
            const copy = pending.fetchRemove(destination).?.value;
            try sequentialized.append(alloc, .{
                .source = copy.destination,
                .destination = spare,
            });
            try current_holder.put(alloc, copy.destination, spare);
            try available.append(alloc, copy);
        } else {
            // nothing pending.
            break;
        }
    }
    return sequentialized.toOwnedSlice(alloc);
}

const testing = std.testing;

const Copy = RegisterCopy(Register);
const RegisterValues = std.AutoHashMapUnmanaged(Register, u32);

fn reg(id: u32) Register {
    return .{ .id = id };
}

// Assumes that each register initially contains the value matching its id.
fn executeSequential(alloc: std.mem.Allocator, copies: []const Copy) !RegisterValues {
    var register_values: RegisterValues = .empty;
    errdefer register_values.deinit(alloc);
    // Initialize registers with their own ids as values.
    for (copies) |copy| {
        try register_values.put(alloc, copy.source, copy.source.id);
    }
    for (copies) |copy| {
        const source_value = register_values.get(copy.source).?;
        try register_values.put(alloc, copy.destination, source_value);
    }
    return register_values;
}

fn executeParallel(alloc: std.mem.Allocator, copies: []const Copy) !RegisterValues {
    var register_values: RegisterValues = .empty;
    errdefer register_values.deinit(alloc);
    // Initialize registers with their own ids as values.
    for (copies) |copy| {
        try register_values.put(alloc, copy.source, copy.source.id);
    }
    // Execute copies.
    for (copies) |copy| {
        try register_values.put(alloc, copy.destination, copy.source.id);
    }
    return register_values;
}

// { register id, expected value } pairs, standing in for the Rust tests'
// `HashMap` literals.
const Expected = struct { u32, u32 };

fn expectValues(actual: *const RegisterValues, expected: []const Expected) !void {
    try testing.expectEqual(expected.len, actual.count());
    for (expected) |pair| {
        try testing.expectEqual(@as(?u32, pair[1]), actual.get(reg(pair[0])));
    }
}

fn expectValuesEqual(expected: *const RegisterValues, actual: *const RegisterValues) !void {
    try testing.expectEqual(expected.count(), actual.count());
    var it = expected.iterator();
    while (it.next()) |entry| {
        try testing.expectEqual(@as(?u32, entry.value_ptr.*), actual.get(entry.key_ptr.*));
    }
}

test "execute sequential" {
    const alloc = testing.allocator;
    const copies = [_]Copy{
        .{ .source = reg(1), .destination = reg(2) },
        .{ .source = reg(3), .destination = reg(2) },
        .{ .source = reg(2), .destination = reg(4) },
        .{ .source = reg(2), .destination = reg(1) },
        .{ .source = reg(5), .destination = reg(3) },
    };
    var result = try executeSequential(alloc, &copies);
    defer result.deinit(alloc);
    try expectValues(&result, &.{
        .{ 1, 3 },
        .{ 2, 3 },
        .{ 3, 5 },
        .{ 4, 3 },
        .{ 5, 5 },
    });
}

test "execute sequential 2" {
    const alloc = testing.allocator;
    const copies = [_]Copy{
        .{ .source = reg(1), .destination = reg(4) },
        .{ .source = reg(3), .destination = reg(1) },
        .{ .source = reg(2), .destination = reg(3) },
        .{ .source = reg(1), .destination = reg(2) },
    };
    var result = try executeSequential(alloc, &copies);
    defer result.deinit(alloc);
    try expectValues(&result, &.{
        .{ 1, 3 },
        .{ 2, 3 },
        .{ 3, 2 },
        .{ 4, 1 },
    });
}

test "sequentialize register simple" {
    const alloc = testing.allocator;
    const copies = [_]Copy{
        .{ .source = reg(1), .destination = reg(2) },
        .{ .source = reg(2), .destination = reg(3) },
        .{ .source = reg(3), .destination = reg(4) },
    };

    const spare = reg(5);
    const result = try sequentializeRegister(Register, alloc, &copies, spare);
    defer alloc.free(result);
    var sequential_result = try executeSequential(alloc, result);
    defer sequential_result.deinit(alloc);
    try expectValues(&sequential_result, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 2 },
        .{ 4, 3 },
    });
}

test "sequentialize cycle" {
    const alloc = testing.allocator;
    const copies = [_]Copy{
        .{ .source = reg(1), .destination = reg(2) },
        .{ .source = reg(2), .destination = reg(3) },
        .{ .source = reg(3), .destination = reg(1) },
    };
    const spare = reg(4);
    const result = try sequentializeRegister(Register, alloc, &copies, spare);
    defer alloc.free(result);
    var sequential_result = try executeSequential(alloc, result);
    defer sequential_result.deinit(alloc);
    // The spare must have been used to break the cycle.
    try testing.expect(sequential_result.fetchRemove(spare) != null);
    try expectValues(&sequential_result, &.{
        .{ 2, 1 },
        .{ 3, 2 },
        .{ 1, 3 },
    });
}

test "sequentialize no pending" {
    const alloc = testing.allocator;
    const copies = [_]Copy{
        .{ .source = reg(1), .destination = reg(2) },
        .{ .source = reg(3), .destination = reg(4) },
    };
    const spare = reg(5);
    const result = try sequentializeRegister(Register, alloc, &copies, spare);
    defer alloc.free(result);
    var sequential_result = try executeSequential(alloc, result);
    defer sequential_result.deinit(alloc);
    try expectValues(&sequential_result, &.{
        .{ 1, 1 },
        .{ 2, 1 },
        .{ 3, 3 },
        .{ 4, 3 },
    });
}

test "sequentialize with fanin" {
    const alloc = testing.allocator;
    const copies = [_]Copy{
        .{ .source = reg(1), .destination = reg(2) },
        .{ .source = reg(1), .destination = reg(3) },
        .{ .source = reg(2), .destination = reg(1) },
    };
    const spare = reg(4);
    const result = try sequentializeRegister(Register, alloc, &copies, spare);
    defer alloc.free(result);
    var sequential_result = try executeSequential(alloc, result);
    defer sequential_result.deinit(alloc);
    try expectValues(&sequential_result, &.{
        .{ 2, 1 },
        .{ 3, 1 },
        .{ 1, 2 },
    });
}

test "sequentialize rand" {
    const alloc = testing.allocator;
    // Fixed seed: the Rust test seeds from the OS, but a reproducible failure is
    // worth more than a fresh sample on every run.
    var prng = std.Random.DefaultPrng.init(0x5eed_1eaf_c0ffee);
    const rand = prng.random();

    for (0..1000) |_| {
        const num_copies = 100;
        var copies: std.ArrayList(Copy) = .empty;
        defer copies.deinit(alloc);
        for (0..num_copies) |i| {
            const dest = reg(@intCast(i));
            const src = reg(rand.uintLessThan(u32, num_copies));
            if (eql(Register, src, dest)) {
                continue; // Skip self-copies
            }
            try copies.append(alloc, .{ .source = src, .destination = dest });
        }
        // shuffle the copies.
        rand.shuffle(Copy, copies.items);
        const spare = reg(num_copies);
        const result = try sequentializeRegister(Register, alloc, copies.items, spare);
        defer alloc.free(result);
        var sequential_result = try executeSequential(alloc, result);
        defer sequential_result.deinit(alloc);
        // remove the spare register from the result.
        _ = sequential_result.remove(spare);
        var parallel_result = try executeParallel(alloc, copies.items);
        defer parallel_result.deinit(alloc);
        try expectValuesEqual(&parallel_result, &sequential_result);
    }
}
