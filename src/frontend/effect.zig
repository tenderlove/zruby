const std = @import("std");

pub const Bits = u16;

pub const bits = struct {
    pub const Empty: Bits = 0;

    // Leaves
    pub const Allocator: Bits = 1 << 0; // fresh allocation (GC/OOM), otherwise pure
    pub const Branch: Bits = 1 << 1; // structured control transfer (terminators, jmp, brif, ret)
    pub const Raise: Bits = 1 << 2; // may unwind the frame (exceptions, traps)
    pub const Errinfo: Bits = 1 << 3; // pending-exception register ($! / errinfo)
    pub const Locals: Bits = 1 << 4; // env frame slots (getlocal/setlocal)
    pub const Constant: Bits = 1 << 5; // constant table (get/set_constant, cbase)
    pub const Heap: Bits = 1 << 6; // object heap: ivars, array/hash elements
    pub const Reenter: Bits = 1 << 7;
    pub const Self: Bits = 1 << 8;

    // Interior
    pub const Control: Bits = Branch | Raise | Errinfo | Reenter;
    pub const Memory: Bits = Locals | Constant | Heap;
    pub const Any: Bits = Allocator | Control | Memory;

    /// Writes to these heaps are observable, so an instruction that writes any
    /// of them survives DCE. `Allocator` is excluded on purpose
    pub const Observable: Bits = Any & ~Allocator;
};

pub const AbstractHeap = struct {
    b: Bits,

    pub const Empty: AbstractHeap = .{ .b = bits.Empty };
    pub const Allocator: AbstractHeap = .{ .b = bits.Allocator };
    pub const Branch: AbstractHeap = .{ .b = bits.Branch };
    pub const Raise: AbstractHeap = .{ .b = bits.Raise };
    pub const Errinfo: AbstractHeap = .{ .b = bits.Errinfo };
    pub const Reenter: AbstractHeap = .{ .b = bits.Reenter };
    pub const Control: AbstractHeap = .{ .b = bits.Control };
    pub const Locals: AbstractHeap = .{ .b = bits.Locals };
    pub const Constant: AbstractHeap = .{ .b = bits.Constant };
    pub const Heap: AbstractHeap = .{ .b = bits.Heap };
    pub const Self: AbstractHeap = .{ .b = bits.Self };
    pub const Memory: AbstractHeap = .{ .b = bits.Memory };
    pub const Any: AbstractHeap = .{ .b = bits.Any };

    pub fn unionWith(self: AbstractHeap, other: AbstractHeap) AbstractHeap {
        return .{ .b = self.b | other.b };
    }

    pub fn intersect(self: AbstractHeap, other: AbstractHeap) AbstractHeap {
        return .{ .b = self.b & other.b };
    }

    pub fn exclude(self: AbstractHeap, other: AbstractHeap) AbstractHeap {
        return .{ .b = self.b & ~other.b };
    }

    pub fn isEmpty(self: AbstractHeap) bool {
        return self.b == bits.Empty;
    }

    pub fn includes(self: AbstractHeap, other: AbstractHeap) bool {
        return self.intersect(other).b == other.b;
    }

    pub fn overlaps(self: AbstractHeap, other: AbstractHeap) bool {
        return !self.intersect(other).isEmpty();
    }
};

pub const TrackedHeap = enum {
    locals,
    constant,
    heap,
    self,

    pub const count = @typeInfo(TrackedHeap).@"enum".field_names.len;

    pub fn asHeap(self: TrackedHeap) AbstractHeap {
        return switch (self) {
            .locals => .Locals,
            .constant => .Constant,
            .heap => .Heap,
            .self => .Self,
        };
    }
};

pub const Effect = struct {
    read: AbstractHeap,
    write: AbstractHeap,

    pub const Empty: Effect = .{ .read = .Empty, .write = .Empty };
    pub const Any: Effect = .{ .read = .Any, .write = .Any };

    pub fn readWrite(r: AbstractHeap, w: AbstractHeap) Effect {
        return .{ .read = r, .write = w };
    }

    /// Reads and writes the same heap.
    pub fn promote(h: AbstractHeap) Effect {
        return .{ .read = h, .write = h };
    }

    pub fn writeOnly(w: AbstractHeap) Effect {
        return .{ .read = .Empty, .write = w };
    }

    pub fn readOnly(r: AbstractHeap) Effect {
        return .{ .read = r, .write = .Empty };
    }

    pub fn unionWith(self: Effect, other: Effect) Effect {
        return .{
            .read = self.read.unionWith(other.read),
            .write = self.write.unionWith(other.write),
        };
    }

    /// The instruction makes a write that is observable (we need to keep it).
    pub fn writesObservable(self: Effect) bool {
        return self.write.overlaps(.{ .b = bits.Observable });
    }

    /// Whether the two effects interfere and so cannot be freely reordered:
    /// read-after-write, write-after-read, or write-after-write on overlapping
    /// heaps.
    pub fn interferes(self: Effect, other: Effect) bool {
        return self.write.overlaps(other.write) or
            self.write.overlaps(other.read) or
            self.read.overlaps(other.write);
    }
};

const expect = std.testing.expect;

test "observable excludes Allocator: a fresh allocation is not critical" {
    try expect(!Effect.writeOnly(.Allocator).writesObservable());
    try expect(Effect.writeOnly(.Heap).writesObservable());
    try expect(Effect.writeOnly(.Control).writesObservable());
    try expect(!Effect.Empty.writesObservable());
}

test "Control splits into disjoint Branch/Raise/Errinfo leaves, all observable" {
    // The three former-Control halves are distinct leaves that do not alias...
    try expect(!AbstractHeap.Branch.overlaps(.Raise));
    try expect(!AbstractHeap.Branch.overlaps(.Errinfo));
    try expect(!AbstractHeap.Raise.overlaps(.Errinfo));

    // ...but all roll up under the Control interior node...
    try expect(AbstractHeap.Control.includes(.Branch));
    try expect(AbstractHeap.Control.includes(.Raise));
    try expect(AbstractHeap.Control.includes(.Errinfo));

    // ...and each is observable, so DCE keeps writers of any of them (unchanged
    // from when Control was a single leaf).
    try expect(Effect.writeOnly(.Branch).writesObservable());
    try expect(Effect.writeOnly(.Raise).writesObservable());
    try expect(Effect.writeOnly(.Errinfo).writesObservable());

    // A must-execute pass keys on Raise alone: a plain Branch is not an unwind.
    try expect(!AbstractHeap.Branch.overlaps(.Raise));
}

test "interior heap includes and interferes with its leaves" {
    try expect(AbstractHeap.Memory.includes(.Heap));
    try expect(AbstractHeap.Memory.overlaps(.Heap));
    try expect(!AbstractHeap.Locals.overlaps(.Constant));
    try expect(AbstractHeap.Any.includes(.Allocator));
}

test "interferes: RAW, WAR, WAW; independent heaps do not" {
    const store_local = Effect.writeOnly(.Locals);
    const load_local = Effect.readOnly(.Locals);
    const store_const = Effect.writeOnly(.Constant);

    try expect(store_local.interferes(load_local)); // WAR / RAW
    try expect(load_local.interferes(store_local));
    try expect(store_local.interferes(store_local)); // WAW
    try expect(!store_local.interferes(store_const)); // disjoint heaps
}
