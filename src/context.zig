const std = @import("std");
const g = @import("globals.zig");
const vm_interp = @import("backends/vm/interpreter.zig");
const VM = vm_interp.VM;
const builtins = @import("builtins.zig");
const Value = @import("value.zig").Value;
const prism = @import("frontend/prism.zig");
const Compiler = @import("frontend/compiler.zig").Compiler;

pub const Context = struct {
    allocator: std.mem.Allocator,
    globals: *g.Globals,
    vm: *VM,

    pub fn init(gpa: std.mem.Allocator) !*Context {
        const self = try gpa.create(Context);
        const globals = try g.Globals.init(gpa);
        const vm = try vm_interp.VM.init(gpa);
        try builtins.load(gpa, vm);

        self.* = .{
            .allocator = gpa,
            .globals = globals,
            .vm = vm
        };
        return self;
    }

    pub fn deinit(self: *Context) void {
        self.vm.deinit(self.allocator);
        self.globals.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn evalIseq(self: *Context, iseq: Value) !Value {
        return try self.vm.eval(iseq);
    }

    pub fn compileFile(self: *Context, io: std.Io, path: []const u8) !Value {
        // Read the file source
        const src = try std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .unlimited);
        defer self.allocator.free(src);
        return try self.compileString(src);
    }

    pub fn compileString(self: *Context, code: []const u8) !Value {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();

        const alloc = arena.allocator();

        // Parse the file
        const parser = try prism.Prism.newParserCtx(alloc);
        parser.init(code, code.len, null);
        defer parser.deinit();

        const root_node = parser.parse();
        defer parser.nodeDestroy(root_node);

        var scope_node = try prism.pmNewScopeNode(root_node);

        // Compile the parse tree
        const cc = try Compiler.init(alloc, self.globals, parser);
        defer cc.deinit(alloc);

        const cfg = try cc.compile(&scope_node);
        defer cfg.deinit();

        return try vm_interp.encode(self.allocator, self.vm.rt, cfg);
    }

    pub fn evalString(self: *Context, code: []const u8) !Value {
        return try self.evalIseq(try self.compileString(code));
    }
};
