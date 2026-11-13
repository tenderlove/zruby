const std = @import("std");

/// Intrusive binary min-heap with O(log N) removal by element.
/// `std.PriorityQueue` has no O(log N) remove-by-handle, so each element tracks
/// its current slot in `index_field` (`?usize`).
pub fn IndexedMinHeap(
    comptime T: type,
    comptime key_field: []const u8,
    comptime index_field: []const u8,
) type {
    return struct {
        const Self = @This();

        items: std.ArrayList(*T) = .empty,

        pub fn deinit(self: *Self, mem: std.mem.Allocator) void {
            self.items.deinit(mem);
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.items.clearRetainingCapacity();
        }

        pub fn peek(self: *const Self) ?*T {
            return if (self.items.items.len > 0) self.items.items[0] else null;
        }

        pub fn push(self: *Self, mem: std.mem.Allocator, item: *T) !void {
            std.debug.assert(@field(item, index_field) == null);
            try self.items.append(mem, item);
            const idx = self.items.items.len - 1;
            @field(item, index_field) = idx;
            self.siftUp(idx);
        }

        pub fn remove(self: *Self, item: *T) void {
            const idx = @field(item, index_field) orelse return;
            @field(item, index_field) = null;
            const last = self.items.pop().?;
            if (idx < self.items.items.len) {
                self.items.items[idx] = last;
                @field(last, index_field) = idx;
                if (idx > 0 and @field(last, key_field) < @field(self.items.items[(idx - 1) / 2], key_field)) {
                    self.siftUp(idx);
                } else {
                    self.siftDown(idx);
                }
            }
        }

        pub fn pop(self: *Self) ?*T {
            const top = self.peek() orelse return null;
            self.remove(top);
            return top;
        }

        fn siftUp(self: *Self, start: usize) void {
            var idx = start;
            const slice = self.items.items;
            const item = slice[idx];
            const item_key = @field(item, key_field);
            while (idx > 0) {
                const parent = (idx - 1) / 2;
                if (@field(slice[parent], key_field) <= item_key) break;
                slice[idx] = slice[parent];
                @field(slice[idx], index_field) = idx;
                idx = parent;
            }
            slice[idx] = item;
            @field(item, index_field) = idx;
        }

        fn siftDown(self: *Self, start: usize) void {
            var idx = start;
            const slice = self.items.items;
            const item = slice[idx];
            const item_key = @field(item, key_field);
            while (true) {
                const left = idx * 2 + 1;
                if (left >= slice.len) break;
                const right = left + 1;
                const smallest = if (right < slice.len and @field(slice[right], key_field) < @field(slice[left], key_field)) right else left;
                if (item_key <= @field(slice[smallest], key_field)) break;
                slice[idx] = slice[smallest];
                @field(slice[idx], index_field) = idx;
                idx = smallest;
            }
            slice[idx] = item;
            @field(item, index_field) = idx;
        }
    };
}

test "IndexedMinHeap orders by key and supports O(log N) arbitrary removal" {
    const Node = struct {
        key: u64,
        idx: ?usize = null,
    };
    const testing = std.testing;
    const mem = testing.allocator;

    var heap: IndexedMinHeap(Node, "key", "idx") = .{};
    defer heap.deinit(mem);

    var n1 = Node{ .key = 30 };
    var n2 = Node{ .key = 10 };
    var n3 = Node{ .key = 20 };
    var n4 = Node{ .key = 5 };

    try heap.push(mem, &n1);
    try heap.push(mem, &n2);
    try heap.push(mem, &n3);
    try heap.push(mem, &n4);

    try testing.expectEqual(&n4, heap.peek().?);
    heap.remove(&n2);
    try testing.expect(n2.idx == null);

    try testing.expectEqual(&n4, heap.pop().?);
    try testing.expectEqual(&n3, heap.pop().?);
    try testing.expectEqual(&n1, heap.pop().?);
    try testing.expect(heap.pop() == null);
}
