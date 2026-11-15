const std = @import("std");
const Value = @import("value.zig").Value;
const symbol = @import("symbol.zig");
const ShapeTree = @import("shape.zig").ShapeTree;
const HandlePool = @import("capi/handle_pool.zig").HandlePool;
const signal = @import("signal.zig");
const Profiler = @import("profiler.zig").Profiler;

pub const Shared = struct {
    symbols: symbol.SymbolTable = .{ .preset = &symbol.builtin_preset },
    shapes: ShapeTree,

    profiler: ?*Profiler = null,

    /// A copy of the environment captured at boot and exposed through `ENV`.
    environ_map: std.process.Environ.Map = undefined,
    environ_initialized: bool = false,

    /// Encoders the transcoders rebuilt on first use.
    transcoders: @import("transcode.zig").Context = .{},

    default_external_encoding: Value = Value.absent,
    default_internal_encoding: Value = Value.qnil,

    end_procs: Value = Value.qnil,
    trap_handlers: Value = Value.qnil,
    signals: signal.State = .{},

    global_variables: Value = Value.absent,

    next_object_id: std.atomic.Value(u64) = .init(1),

    c_handles: HandlePool,

    pub fn init(mem: std.mem.Allocator) !*Shared {
        const self = try mem.create(Shared);
        errdefer mem.destroy(self);
        self.* = .{
            .shapes = try ShapeTree.init(),
            .c_handles = HandlePool.init(mem),
        };
        return self;
    }

    /// Visits every `Value` field as a slot.
    pub fn forEachValueField(self: *Shared, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        const info = @typeInfo(Shared).@"struct";
        inline for (info.field_names, info.field_types) |name, FieldType| {
            if (FieldType == Value) {
                const slot = &@field(self, name);
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        }
    }

    pub fn deinit(self: *Shared, mem: std.mem.Allocator) void {
        if (self.environ_initialized) self.environ_map.deinit();
        self.transcoders.deinit(mem);
        self.symbols.deinit(mem);
        self.shapes.deinit(mem);
        mem.destroy(self);
    }
};
