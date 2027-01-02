const std = @import("std");
const StackBounds = @import("stack_bounds.zig").StackBounds;
const builtin = @import("builtin");
const build_options = @import("build_options");
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RClass = @import("class.zig").RClass;
const shape = @import("shape.zig");
const RIvarType = @import("class.zig").RIvarType;
const RArray = @import("array.zig").RArray;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RRange = @import("range.zig").RRange;
const RMethod = @import("method.zig").RMethod;
const RMethodDef = @import("method.zig").RMethodDef;
const method_mod = @import("method.zig");
const signature = @import("signature");
const RMethodObj = @import("method.zig").RMethodObj;
const RCRef = @import("method.zig").RCRef;
const RBlock = @import("method.zig").RBlock;
const primitiveDefineMethod = @import("method.zig").primitiveDefineMethod;
const RISeq = @import("iseq.zig").RISeq;
const WeakList = @import("weak_list.zig").WeakList;
const Arity = @import("frontend/function.zig").Arity;
const type_lattice = @import("frontend/type_lattice.zig");
const Lock = @import("frontend/function.zig").Lock;
const object = @import("object.zig");
const primitive = @import("primitive.zig");
const env = @import("env.zig");
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const symbol = @import("symbol.zig");
const ShapeTree = @import("shape.zig").ShapeTree;
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;
const IdTable = @import("id_table.zig").IdTable;
const hash = @import("hash.zig");
const RHash = hash.RHash;
const RSet = hash.RSet;
const RNumeric = @import("numeric.zig").RNumeric;
const Sprintf = @import("sprintf.zig");
const IO = @import("io.zig");
const RIO = IO.RIO;
const thread = @import("thread.zig");
const RThread = thread.RThread;
const RProcess = thread.RProcess;
const ThreadState = thread.ThreadState;
const REncoding = @import("encoding.zig").REncoding;
const encoding = @import("encoding.zig");
const coderange = @import("encoding/coderange.zig");
const regexp = @import("regexp.zig");
const RRegexp = regexp.RRegexp;
const RMatchData = regexp.RMatchData;
const version = @import("version.zig");
const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;
const ExecutionContext = interp.ExecutionContext;
const RObject = object.RObject;
const handle = @import("handle.zig");
const RException = @import("exception.zig").RException;
const ObjectHeader = object.ObjectHeader;
const Scheduler = @import("scheduler.zig").Scheduler;
const Preemption = @import("scheduler.zig").Preemption;
const HandlePool = @import("capi/handle_pool.zig").HandlePool;
const Shared = @import("shared.zig").Shared;
const barrier_mod = @import("barrier.zig");
const bridge = @import("capi/bridge.zig");
const signal = @import("signal.zig");

/// Errors a method call can surface. Kept here (not on the interpreter) so native
/// methods and `dispatch` share one set; `VM.Error` is a superset of it.
///
/// Short because everything a Ruby program can be blamed for is a `RubyException` now:
/// what is left is the two ways the process itself gives up, and the features that do
/// not exist yet.
pub const Error = error{
    NotImplemented,
    OutOfMemory,
    RubyException,
};

pub const NativeFn = *const fn (*Runtime, Value, []const Value) Error!Value;
pub const EnsureFn = *const fn (*Runtime, Value) Error!Value;
pub const RescueFn = *const fn (*Runtime, Value, Value) Error!Value;

/// Compile-time bridge from a natural-signature method to the uniform `NativeFn`.
/// Returns the wrapped function pointer and the arity inferred from the signature
/// (`-1` when the method takes the raw `[]const Value`, otherwise one per `Value`
/// parameter after the receiver). The interpreter arity-checks before dispatch, so
/// the fixed-arity wrapper can index `args` without bounds worries.
fn nativeWrap(comptime f: anytype) struct { func: NativeFn, arity: i32 } {
    const Fn = @TypeOf(f);
    const params = @typeInfo(Fn).@"fn".param_types;

    if (params.len == 3 and params[2].? == []const Value) {
        const W = struct {
            fn call(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
                return f(rt, recv, args);
            }
        };
        return .{ .func = &W.call, .arity = -1 };
    }

    const n = params.len - 2;
    const W = struct {
        fn call(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
            var tuple: std.meta.ArgsTuple(Fn) = undefined;
            tuple[0] = rt;
            tuple[1] = recv;
            inline for (0..n) |i| tuple[i + 2] = args[i];
            return @call(.auto, f, tuple);
        }
    };
    return .{ .func = &W.call, .arity = @intCast(n) };
}

/// CRuby's `main_to_s`: `main`, and not `#<Object:0x...>`, is what the top-level
/// `self` prints as. Backs both `to_s` and `inspect` on its singleton.
fn mainToS(rt: *Runtime, _: Value) Error!Value {
    return rt.newString("main");
}

fn mainInclude(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    return RClass.modInclude(rt, rt.topTarget(), args);
}

fn mainPublic(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    return RClass.modPublic(rt, rt.topTarget(), args);
}

fn mainPrivate(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    return RClass.modPrivate(rt, rt.topTarget(), args);
}

fn mainRuby2Keywords(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    return rt.funcall(rt.topTarget(), .ruby2_keywords, args);
}

fn mainDefineMethod(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    if (args.len < 1 or args.len > 2) {
        return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
    }
    const scope = rt.newScope();
    defer scope.release();
    const name = scope.holdRef(args[0]);
    const body = if (args.len == 2)
        args[1]
    else blk: {
        const b = rt.vm.block();
        if (!b.isLayout(.block)) return rt.raiseWith(rt.eArgumentError, "tried to create Proc object without a block");
        break :blk try rt.vm.reifyBlock(b);
    };
    return primitiveDefineMethod(rt, rt.topTarget(), name.get(), body, .qnil);
}

pub fn methodMissingDefault(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
    if (args.len == 0 or !args[0].isSymbol()) return rt.raiseWith(rt.eArgumentError, "no method name given");
    const scope = rt.newScope();
    defer scope.release();
    const r = scope.holdRef(recv);
    const id = try rt.symToId(args[0]);
    const rest = scope.holdRef(try rt.newArray(args.len - 1));
    for (args[1..]) |a| try rest.get().cast(RArray).push(rt, a);
    return rt.raiseMissing(r.get(), id, rest.get());
}

pub const AllocFn = *const fn (*Runtime, Value) Error!Value;
pub const CextAllocFn = *const fn (usize) callconv(.c) usize;

/// Built-in global aliases populated into `shared.global_aliases` at boot.
const builtin_global_aliases = [_]struct { []const u8, []const u8 }{
    .{ "$:", "$LOAD_PATH" },
    .{ "$-I", "$LOAD_PATH" },
    .{ "$\"", "$LOADED_FEATURES" },
    .{ "$PROGRAM_NAME", "$0" },
    .{ "$>", "$stdout" },
    .{ "$-0", "$/" },
    .{ "$-F", "$;" },
    .{ "$-d", "$DEBUG" },
    .{ "$-v", "$VERBOSE" },
    .{ "$-w", "$VERBOSE" },
};

/// What `Primitive.rb_gvar_check` does before a global, by its canonical name, is
/// stored.
pub const GlobalSetter = enum { read_only, record_separator, nil_string, nil_string_or_regexp, nil_only, writer, program_name, inplace, verbose, integer };

pub fn globalSetter(id: SymbolId) ?GlobalSetter {
    return switch (id) {
        .@"$$",
        .@"$?",
        .@"$!",
        .@"$LOAD_PATH",
        .@"$LOADED_FEATURES",
        .@"$-a",
        .@"$-l",
        .@"$-p",
        .@"$-W",
        .@"$FILENAME",
        .@"$*",
        .@"$<",
        => .read_only,
        .@"$/" => .record_separator,
        .@"$,", .@"$\\" => .nil_string,
        .@"$;" => .nil_string_or_regexp,
        .@"$=" => .nil_only,
        .@"$stdout", .@"$stderr" => .writer,
        .@"$0" => .program_name,
        .@"$-i" => .inplace,
        .@"$VERBOSE" => .verbose,
        .@"$." => .integer,
        else => null,
    };
}

pub fn globalSetterNamed(name: []const u8) ?GlobalSetter {
    const id = symbol.builtin_preset.ids.get(name) orelse return null;
    return globalSetter(id);
}

/// True for globals whose value lives in VM/frame/thread state rather than
/// `shared.global_variables` (CRuby's `rb_define_virtual_variable`).
pub fn isVirtualGlobal(id: SymbolId) bool {
    return switch (id) {
        .@"$!", .@"$@", .@"$~", .@"$&", .@"$`", .@"$'", .@"$+", .@"$?", .@"$." => true,
        else => false,
    };
}

/// Map `$&`, `` $` ``, `$'`, `$+` to the backref slice they read, or null.
pub fn globalBackref(id: SymbolId) ?regexp.Backref {
    return switch (id) {
        .@"$&" => .{ .kind = .group, .n = 0 },
        .@"$`" => .{ .kind = .pre },
        .@"$'" => .{ .kind = .post },
        .@"$+" => .{ .kind = .last },
        else => null,
    };
}

pub fn globalBackrefNamed(name: []const u8) ?regexp.Backref {
    const id = symbol.builtin_preset.ids.get(name) orelse return null;
    return globalBackref(id);
}

/// The strings `rt.string_lut` holds: `0.to_s` through `(len - 1).to_s`, interned. A
/// literal like `nil.to_s`'s is already one interned string in its method's bytecode,
/// but an Integer's has no literal to live in.
pub const StringLut = struct {
    pub const len = 20;

    fn initialize(rt: *Runtime) !void {
        const scope = rt.newScope();
        defer scope.release();
        const lut = scope.holdRef(try rt.newArray(len));
        // Published first, so a collection during the allocations below finds it.
        rt.string_lut = lut.get();
        for (0..len) |i| {
            var buf: [8]u8 = undefined;
            const bytes = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
            const str = try @import("fstring.zig").internBytes(rt, bytes, encoding.Enc.utf_8);
            // `str` is pushed before anything else allocates, and `lut` is re-read
            // after the allocation that may have moved it.
            try lut.get().cast(RArray).push(rt, str);
        }
        rt.string_lut = lut.get();
    }

    /// `n.to_s` in base 10, or null when `n` is not in the table.
    pub fn int(rt: *Runtime, n: i64) ?Value {
        if (n < 0 or n >= len) return null;
        return rt.string_lut.cast(RArray).slice()[@intCast(n)];
    }
};

pub const Runtime = struct {
    /// One entry of the constant table. Flat rather than a `SymbolId`-keyed map: the
    /// values are roots, so the walk wants a contiguous array, and there is no lookup
    /// from Ruby source yet to make `constGet`'s scan matter. It becomes a map when
    /// there is a caller that notices.
    pub const Constant = struct { name: SymbolId, value: Value };

    /// Per-Ractor direct-mapped positive + negative cache for `findInstanceMethod`.
    /// Entries are validated by `RClass.methodSerial()` and cleared on GC in
    /// `forEachRoot` so dead classes are never pinned and moved pointers never go stale.
    pub const MethodLookupCache = struct {
        pub const size = 512;
        pub const mask = size - 1;

        pub const Entry = struct {
            class: Value = Value.absent,
            method: Value = Value.absent,
            serial: u64 = 0,
            id: SymbolId = @fromBackingInt(@intCast(0)),
        };

        entries: ?*[size]Entry = null,

        inline fn slot(class: Value, id: SymbolId) usize {
            const h = ((@as(u64, class.raw()) >> 3) *% 0x9e3779b97f4a7c15) ^ @as(u64, @backingInt(id));
            return @intCast((h ^ (h >> 16)) & mask);
        }

        pub inline fn get(self: *const MethodLookupCache, class: Value, id: SymbolId) ?Value {
            const table = self.entries orelse return null;
            const e = &table[slot(class, id)];
            if (e.class == class and e.id == id and e.serial == class.cast(RClass).methodSerial()) {
                return e.method;
            }
            return null;
        }

        pub fn put(self: *MethodLookupCache, mem: std.mem.Allocator, class: Value, id: SymbolId, serial: u64, method: ?Value) void {
            const table = self.entries orelse blk: {
                const t = mem.create([size]Entry) catch return;
                @memset(t, .{});
                self.entries = t;
                break :blk t;
            };
            table[slot(class, id)] = .{
                .class = class,
                .method = method orelse Value.absent,
                .serial = serial,
                .id = id,
            };
        }

        pub fn clear(self: *MethodLookupCache) void {
            if (self.entries) |t| @memset(t, .{});
        }

        pub fn deinit(self: *MethodLookupCache, mem: std.mem.Allocator) void {
            if (self.entries) |t| {
                mem.destroy(t);
                self.entries = null;
            }
        }
    };

    mem: std.mem.Allocator,
    heap: *Heap,
    method_lookup_cache: MethodLookupCache = .{},
    booting: bool = true,
    /// Builtin methods defined while booting with no signature, as `Class#method`.
    unsigned_builtins: std.ArrayList([]const u8) = .empty,
    /// Builtins defined on a class with no name yet, as `[class, id, def]` triples
    /// for `checkBuiltinSignatures`.
    pending_signatures: Value = Value.absent,
    /// `ZRUBY_RELAXED`, read once at boot. Off, builtin locks, `@frozen`/`@final`,
    /// and RBS type checks are enforced.
    relaxed: bool = false,
    /// `--enable-frozen-string-literal` or `--disable-frozen-string-literal`
    frozen_string_literal: ?bool = null,
    shared: *Shared,

    current_thread: Value = Value.absent,
    main_thread: Value = Value.absent,

    scheduler: Scheduler = .{},
    /// Those of every IO that has one.
    write_buffers: ?*@import("write_buffer.zig").WriteBuffer = null,
    /// This Ractor's default generator, the one `Random` itself names. Seeded on
    /// first use.
    random_mt: @import("random.zig").MT = .{},
    /// The Integer `random_mt` was seeded from.
    random_seed: Value = Value.fromInt(0),

    /// The host's `std.Io`
    io: std.Io,

    cArray: Value = Value.absent,
    cBasicObject: Value = Value.absent,
    cClass: Value = Value.absent,
    cCRef: Value = Value.absent,
    cDir: Value = Value.absent,
    cEncoding: Value = Value.absent,
    cFalseClass: Value = Value.absent,
    cFile: Value = Value.absent,
    cFloat: Value = Value.absent,
    cRational: Value = Value.absent,
    cComplex: Value = Value.absent,
    cFrozenCore: Value = Value.absent,
    cHash: Value = Value.absent,
    cInteger: Value = Value.absent,
    cIO: Value = Value.absent,
    cISeq: Value = Value.absent,
    cMatchData: Value = Value.absent,
    cMethod: Value = Value.absent,
    cEncodingConverter: Value = Value.absent,
    cUnboundMethod: Value = Value.absent,
    cModule: Value = Value.absent,
    cNilClass: Value = Value.absent,
    cNumeric: Value = Value.absent,
    cObject: Value = Value.absent,
    cProc: Value = Value.absent,
    cBinding: Value = Value.absent,
    cSourceRange: Value = Value.absent,
    /// `RubyVM::FeatureLoader`'s tables of the same names.
    loading: Value = .qnil,
    autoloading: Value = .qnil,
    load_path: Value = .qnil,
    loaded_features: Value = .qnil,

    cTracePoint: Value = Value.absent,
    cRange: Value = Value.absent,
    cRefinement: Value = Value.absent,
    cRegexp: Value = Value.absent,
    cSet: Value = Value.absent,
    cRandom: Value = Value.absent,
    cString: Value = Value.absent,
    cSymbol: Value = Value.absent,
    cThread: Value = Value.absent,
    cFiber: Value = Value.absent,
    eFiberError: Value = Value.absent,
    cTrueClass: Value = Value.absent,
    mKernel: Value = Value.absent,
    mWarning: Value = Value.absent,
    mRubyVM: Value = Value.absent,
    frozen_core: Value = Value.absent,

    /// The 103 immortal `Encoding` objects, indexed by `encoding.Index`. A
    /// `Value` field, so `forEachRoot` keeps them alive by reflection.
    encodings: Value = Value.absent,
    locale_charmap_str: Value = Value.absent,
    // Lut for small integers#to_s
    string_lut: Value = Value.absent,

    cException: Value = Value.absent,
    eStandardError: Value = Value.absent,
    eSystemExit: Value = Value.absent,
    eSignalException: Value = Value.absent,
    eInterrupt: Value = Value.absent,
    eRuntimeError: Value = Value.absent,
    eFrozenError: Value = Value.absent,
    cRactor: Value = Value.absent,
    eRactorError: Value = Value.absent,
    eRactorIsolationError: Value = Value.absent,
    cRactorPort: Value = Value.absent,
    eNoMethodError: Value = Value.absent,
    eArgumentError: Value = Value.absent,
    eUncaughtThrowError: Value = Value.absent,
    eNameError: Value = Value.absent,
    eTypeError: Value = Value.absent,
    eLocalJumpError: Value = Value.absent,
    cThrowData: Value = Value.absent,
    cClassBreak: Value = Value.absent,
    cClassNext: Value = Value.absent,
    cClassReturn: Value = Value.absent,
    /// What a fatal error unwinds as, CRuby's `TAG_FATAL`: not an Exception, so no
    /// `rescue` takes it and every `ensure` runs. `message` is the exception it carries.
    cFatal: Value = Value.absent,
    cThreadKill: Value = Value.absent,
    eFatal: Value = Value.absent,
    /// A fatal another thread died of, for the main thread to raise.
    pending_fatal: Value = Value.qnil,
    eSystemStackError: Value = Value.absent,
    eSystemCallError: Value = Value.absent,
    mErrno: Value = Value.absent,
    eIOError: Value = Value.absent,
    eScriptError: Value = Value.absent,
    eSyntaxError: Value = Value.absent,
    eLoadError: Value = Value.absent,
    eNotImplementedError: Value = Value.absent,
    eEncodingError: Value = Value.absent,
    eRegexpError: Value = Value.absent,
    eRegexpTimeoutError: Value = Value.absent,
    eIndexError: Value = Value.absent,
    eRangeError: Value = Value.absent,
    eFloatDomainError: Value = Value.absent,
    eZeroDivisionError: Value = Value.absent,
    /// `Encoding::CompatibilityError` — nested, so it is defined in `encoding.zig`
    /// alongside the class it lives under.
    eCompatibilityError: Value = Value.absent,
    eConverterNotFoundError: Value = Value.absent,
    eInvalidByteSequenceError: Value = Value.absent,
    eUndefinedConversionError: Value = Value.absent,

    finalizer_targets: Value = Value.qnil,
    finalizer_entries: Value = Value.qnil,

    interrupt: std.atomic.Value(u32) = .init(0),
    /// 0 for the main Ractor.
    ractor_id: u32 = 0,
    /// Guarded by `shared.barrier.mutex`.
    parked: barrier_mod.Parked = .scheduler,
    in_trap: bool = false,
    in_finalizer: bool = false,

    sym_proc_cache: Value = Value.qnil,
    /// This Ractor's `Ractor` object.
    ractor_obj: Value = Value.absent,
    /// The group this Ractor's threads start in.
    thread_group: Value = Value.absent,
    /// `[Hash, Thread::Mutex]` for `Ractor.[]` and `Ractor.store_if_absent`.
    ractor_locals: Value = Value.absent,
    /// A non-main Ractor's own values for `ractor_local_globals`, as an `IdTable`.
    /// Main keeps them in `shared.global_variables` with the rest.
    ractor_globals: Value = Value.absent,

    /// The lexical scope a top-level program runs in: `Object`, with nothing outside
    /// it. `VM.eval` hands this to the outermost frame as its `%cref` argument, which
    /// is what makes `Foo = 1` at the top of a file bind into `Object`.
    ///
    /// Built once and reused rather than made per `eval` for the ordinary reason a
    /// singleton is: two top-level evaluations are the same lexical scope, and if they
    /// were not — `load(path, wrap: true)` wraps the program in an anonymous module —
    /// the caller would be passing its own cref in anyway. A `Value` field, so the
    /// field walk in `forEachRoot` roots it with no list to update.
    top_cref: Value = Value.absent,

    /// The object a top-level program runs as: Ruby's `main`. CRuby's `Init_top_self`
    /// builds it as a plain `Object` instance whose singleton prints as "main", and
    /// this is the same object — `VM.eval` hands it to the outermost frame as `self`.
    ///
    /// A `Value` field, so the walk in `forEachRoot` roots it.
    top_self: Value = Value.absent,

    /// Active profiler targeting this Ractor's OS thread, if any. Only this Ractor
    /// reads or mutates it (until `Shared.deinit` after `joinRactors`).
    profiler: ?*Profiler = null,
    /// Every event an enabled `TracePoint` is for, as `trace.Event` bits, and those
    /// TracePoints. Zero when nothing is traced.
    trace_events: u32 = 0,
    trace_points: Value = .qnil,
    trace_epoch: u32 = 0,
    trace_lines: @import("trace.zig").Lines = .{},
    /// Whether there is a `profiler` or any `trace_events`, for the interpreter to check at
    /// back edges. `updateWatched` sets it.
    watched: bool = false,
    vm: *VM,

    /// The main Ractor's runtime, with its VM and main thread. Nothing is defined yet;
    /// `bootstrap` does that.
    pub fn init(mem: std.mem.Allocator, shared: *Shared, io: std.Io, preemption: Preemption) !*Runtime {
        const rt = try mem.create(Runtime);
        errdefer mem.destroy(rt);
        rt.* = .{
            .mem = mem,
            .heap = undefined,
            .io = io,
            .scheduler = .{ .preemption = preemption },
            .shared = shared,
            .vm = undefined,
        };
        object.seedHashSalt();
        try rt.attach(null);
        return rt;
    }

    /// Another Ractor's runtime, sharing `parent`'s classes and `Shared`. Returns it
    /// parked. Allocates, like any call that can collect.
    pub fn initRactor(parent: *Runtime) !*Runtime {
        // The setup runs as the new Ractor on this OS thread, so `parent` parks for it
        // rather than hold up a collection the setup starts.
        const barrier = &parent.shared.barrier;
        barrier.park(parent, .{ .fiber = @frameAddress() });
        defer barrier.unpark(parent);

        const mem = parent.mem;
        const rt = try mem.create(Runtime);
        errdefer mem.destroy(rt);
        // Enough to join with; `inherit` fills in the rest.
        rt.mem = mem;
        rt.io = parent.io;
        rt.shared = parent.shared;
        try rt.attach(parent);
        errdefer rt.detach();
        rt.main_thread.cast(ObjectHeader).setClass(rt.heap, rt.cThread);
        try rt.initTopSelf();
        try rt.initRactorGlobals(parent);
        barrier.park(rt, .scheduler);
        return rt;
    }

    /// The class fields and config never change after boot, so they are copied from
    /// `parent`; the rest is this Ractor's own. Called by `Shared.addRactor` under the
    /// barrier with nothing stopped: no collection moves `parent`'s fields during the
    /// copy, and joining right after roots it.
    pub fn inherit(self: *Runtime, parent: *Runtime) void {
        const heap = self.heap;
        self.* = parent.*;
        self.heap = heap;
        self.method_lookup_cache = .{};
        self.vm = undefined;
        self.ractor_id = parent.shared.next_ractor_id.fetchAdd(1, .monotonic);
        self.scheduler = .{ .preemption = parent.scheduler.preemption };
        self.write_buffers = null;
        self.random_mt = .{};
        self.random_seed = Value.fromInt(0);
        self.current_thread = .absent;
        self.main_thread = .absent;
        self.pending_fatal = .qnil;
        self.interrupt = .init(0);
        self.in_trap = false;
        self.in_finalizer = false;
        // Each Ractor drains its own finalizer table on its own main thread, so a
        // new Ractor starts with none rather than sharing the parent's arrays.
        self.finalizer_targets = .qnil;
        self.finalizer_entries = .qnil;
        self.sym_proc_cache = .qnil;
        self.ractor_obj = .absent;
        self.thread_group = .absent;
        self.ractor_locals = .absent;
        self.top_self = .absent;
        self.profiler = null;
        // Files are loaded on the main Ractor.
        self.loading = .qnil;
        self.autoloading = .qnil;

        self.trace_events = 0;
        self.trace_points = .qnil;
        self.trace_lines = .{};
        self.updateWatched();
    }

    /// Its own standard IO on the same fds, and the parent's settings. `parent` is
    /// parked, so its table holds still.
    fn initRactorGlobals(self: *Runtime, parent: *Runtime) !void {
        self.ractor_globals = .absent;
        inline for (.{ .{ "$stdin", 0 }, .{ "$stdout", 1 }, .{ "$stderr", 2 } }) |std_io| {
            try self.globalSet(try self.intern(std_io[0]), try IO.RIO.init(self, self.cIO, std_io[1], false));
        }
        inline for (.{ "$VERBOSE", "$DEBUG", "$/", "$$" }) |name| {
            const id = try self.intern(name);
            try self.globalSet(id, parent.globalGetRaw(id));
        }
    }

    /// Allocates the heap, joins `shared`'s Ractor list (binding the mutator under
    /// the barrier), then creates the VM and main thread. Joining comes before the
    /// VM so the class fields copied from `parent` are rooted before any collection.
    fn attach(self: *Runtime, parent: ?*Runtime) !void {
        self.heap = try Heap.init(self.mem, self.shared.gc, self);
        errdefer self.heap.deinit(self.mem);
        try self.shared.addRactor(self, parent);
        errdefer self.shared.removeRactor(self);
        self.vm = try VM.initWithEnviron(self.mem, self);
    }

    fn detach(self: *Runtime) void {
        self.shared.removeRactor(self);
        self.scheduler.deinit(self.mem);
        self.mem.destroy(self.vm);
        self.heap.deinit(self.mem);
    }

    /// A class's method table has one writer: the Ractor that made the class.
    pub fn checkClassOwner(self: *Runtime, class: Value) Error!void {
        const cls = class.resolveIClass().cast(RClass);
        if (cls.owner == self.ractor_id) return;
        var buf: [128]u8 = undefined;
        return self.raisef(self.eRactorIsolationError, "can not modify {s} because it is created by another Ractor", .{cls.ownerName(&buf)});
    }

    pub fn checkConstOwner(self: *Runtime, class: Value) Error!void {
        if (class.resolveIClass().cast(RClass).owner == self.ractor_id) return;
        return self.raiseWith(self.eRactorIsolationError, "can not set constants of classes/modules created by another Ractor");
    }

    pub fn checkIvarOwner(self: *Runtime, class: Value, name: SymbolId) Error!void {
        const cls = class.cast(RClass);
        if (cls.owner == self.ractor_id) return;
        var buf: [128]u8 = undefined;
        return self.raisef(self.eRactorIsolationError, "can not set instance variables of classes/modules created by another Ractor ({s} from {s})", .{ self.shared.symbols.nameOf(name), cls.class2name(&buf) });
    }

    /// `class` is where the variable lives, which may be above the receiver.
    pub fn checkCvarOwner(self: *Runtime, class: Value, name: SymbolId) Error!void {
        const cls = class.cast(RClass);
        if (cls.owner == self.ractor_id) return;
        var buf: [128]u8 = undefined;
        return self.raisef(self.eRactorIsolationError, "can not set class variable {s} of {s}, which was created by another Ractor", .{ self.shared.symbols.nameOf(name), cls.class2name(&buf) });
    }

    /// Whether `val`, just read from `recv`'s ivars, needs `checkIvarRead`: only
    /// another Ractor's class or module can hold what this one may not see.
    pub inline fn ivarReadNeedsCheck(self: *const Runtime, recv: Value, val: Value) bool {
        if (!recv.isHeapObject()) return false;
        const layout = recv.header().bits.layout;
        if (layout != .class and layout != .module) return false;
        return recv.cast(RClass).owner != self.ractor_id and val.isHeapObject() and !object.isMarkedShareable(val);
    }

    /// Another Ractor's class and module ivars are visible only when their values are
    /// shareable. Hidden ivars, without the `@`, are ZRuby's own.
    pub fn checkIvarRead(self: *Runtime, recv: Value, name: SymbolId, val: Value) Error!Value {
        const n = self.shared.symbols.nameOf(name);
        if (n.len == 0 or n[0] != '@' or @import("ractor.zig").isShareable(self, val)) return val;
        var buf: [128]u8 = undefined;
        return self.raisef(self.eRactorIsolationError, "can not get unshareable values from instance variables of classes/modules created by another Ractor ({s} from {s})", .{ n, recv.cast(RClass).class2name(&buf) });
    }

    /// Another Ractor's constants are visible only when their values are shareable.
    pub fn checkConstRead(self: *Runtime, class: Value, id: SymbolId, val: Value) Error!Value {
        const cls = class.resolveIClass().cast(RClass);
        if (cls.owner == self.ractor_id or @import("ractor.zig").isShareable(self, val)) return val;
        var buf: [128]u8 = undefined;
        return self.raisef(self.eRactorIsolationError, "can not access non-shareable objects in constant {s}::{s} of a class/module created by another Ractor.", .{ cls.class2name(&buf), self.shared.symbols.nameOf(id) });
    }

    /// From a collecting Ractor: park at the next safepoint.
    pub fn requestSafepoint(self: *Runtime) void {
        _ = self.interrupt.fetchOr(Interrupt.safepoint, .release);
    }

    pub fn clearSafepoint(self: *Runtime) void {
        _ = self.interrupt.fetchAnd(~Interrupt.safepoint, .release);
    }

    /// Define enough of the class graph to start using the main API.
    pub fn bootstrap(self: *Runtime, environ: std.process.Environ) !void {
        std.debug.assert(self.main_thread != Value.absent);
        std.debug.assert(self.current_thread != Value.absent);

        self.shared.environ_map = try environ.createMap(self.mem);
        self.shared.environ_initialized = true;
        if (self.shared.environ_map.get("ZRUBY_RELAXED")) |v| self.relaxed = v.len > 0 and !std.mem.eql(u8, v, "0");
        errdefer {
            self.shared.environ_map.deinit();
            self.shared.environ_initialized = false;
        }

        // Onigmo's encoding registry is process-wide, so this is a no-op after
        // the first `Runtime`. See `regexp.init`.
        regexp.init();

        // Define enough stuff that we can start using the main API
        self.cBasicObject = try self.bootClass(null, "BasicObject", Value.qnil);
        self.cObject = try self.bootClass(null, "Object", self.cBasicObject);
        self.cModule = try self.bootClass(self.cObject, "Object", self.cObject);
        self.cClass = try self.bootClass(self.cObject, "Object", self.cModule);
        self.cString = try self.bootClass(self.cObject, "String", self.cObject);

        self.cBasicObject.cast(ObjectHeader).setClass(self.heap, self.cClass);
        self.cObject.cast(ObjectHeader).setClass(self.heap, self.cClass);
        self.cModule.cast(ObjectHeader).setClass(self.heap, self.cClass);
        self.cClass.cast(ObjectHeader).setClass(self.heap, self.cClass);
        self.cString.cast(ObjectHeader).setClass(self.heap, self.cClass);

        try self.nameClass(&self.cBasicObject, "BasicObject");
        try self.nameClass(&self.cObject, "Object");
        try self.nameClass(&self.cModule, "Module");
        try self.nameClass(&self.cClass, "Class");
        try self.nameClass(&self.cString, "String");

        const id_basic_object = try self.intern("BasicObject");
        try self.constSet(self.cObject, id_basic_object, self.cBasicObject);
        try self.constSet(self.cBasicObject, id_basic_object, self.cBasicObject);
        try self.constSet(self.cObject, try self.intern("Object"), self.cObject);
        try self.constSet(self.cObject, try self.intern("Module"), self.cModule);
        try self.constSet(self.cObject, try self.intern("Class"), self.cClass);
        try self.constSet(self.cObject, try self.intern("String"), self.cString);

        // Use normal public API for setting up classes. Each lands in a `Value` field,
        // which is all it takes to be a root — see `forEachRoot`.
        self.cRefinement = try self.defineClass("Refinement", self.cModule);
        self.cArray = try self.defineClass("Array", self.cObject);
        self.cRange = try self.defineClass("Range", self.cObject);
        self.cHash = try self.defineClass("Hash", self.cObject);
        self.cSet = try self.defineClass("Set", self.cObject);
        self.cRandom = try self.defineClass("Random", self.cObject);
        try @import("random.zig").initialize_class(self);
        self.cNumeric = try self.defineClass("Numeric", self.cObject);
        self.cInteger = try self.defineClass("Integer", self.cNumeric);
        self.cFloat = try self.defineClass("Float", self.cNumeric);
        self.cRational = try self.defineClass("Rational", self.cNumeric);
        self.cComplex = try self.defineClass("Complex", self.cNumeric);
        self.cNilClass = try self.defineClass("NilClass", self.cObject);
        self.cTrueClass = try self.defineClassUnder(self.cObject, "TrueClass", self.cObject);
        self.cFalseClass = try self.defineClassUnder(self.cObject, "FalseClass", self.cObject);
        self.cSymbol = try self.defineClass("Symbol", self.cObject);
        self.cIO = try self.defineClass("IO", self.cObject);
        self.cThread = try self.defineClass("Thread", self.cObject);
        self.main_thread.cast(ObjectHeader).setClass(self.heap, self.cThread);

        // File is IO with a class of its own — same `.io` layout, but its instances
        // own their descriptor (`autoclose`). The Ruby side (builtin/file.rb) reopens
        // this to hang `File.open`/`File.read` on it.
        self.cFile = try self.defineClass("File", self.cIO);
        self.cDir = try self.defineClass("Dir", self.cObject);
        try @import("dir.zig").initialize_class(self);

        self.cException = try self.defineClass("Exception", self.cObject);
        self.eStandardError = try self.defineClass("StandardError", self.cException);
        self.eSystemExit = try self.defineClass("SystemExit", self.cException);
        self.eSignalException = try self.defineClass("SignalException", self.cException);
        self.eInterrupt = try self.defineClass("Interrupt", self.eSignalException);
        self.eRuntimeError = try self.defineClass("RuntimeError", self.eStandardError);
        self.eFrozenError = try self.defineClass("FrozenError", self.eRuntimeError);
        try @import("ractor.zig").initialize(self);
        self.eArgumentError = try self.defineClass("ArgumentError", self.eStandardError);
        self.eUncaughtThrowError = try self.defineClass("UncaughtThrowError", self.eArgumentError);
        self.eTypeError = try self.defineClass("TypeError", self.eStandardError);
        self.eNameError = try self.defineClass("NameError", self.eStandardError);
        self.eNoMethodError = try self.defineClass("NoMethodError", self.eNameError);
        self.eLocalJumpError = try self.defineClass("LocalJumpError", self.eStandardError);
        self.cThrowData = try self.classBoot(Value.qnil, self.cObject);
        self.cClassBreak = try self.classBoot(Value.qnil, self.cObject);
        self.cClassNext = try self.classBoot(Value.qnil, self.cObject);
        self.cClassReturn = try self.classBoot(Value.qnil, self.cObject);
        self.cFatal = try self.classBoot(Value.qnil, self.cObject);
        self.cThreadKill = try self.classBoot(Value.qnil, self.cObject);
        self.eFatal = try self.classBoot(try self.newFrozenString("fatal"), self.cException);
        self.eSystemStackError = try self.defineClass("SystemStackError", self.cException);
        self.eSystemCallError = try self.defineClass("SystemCallError", self.eStandardError);
        self.eIOError = try self.defineClass("IOError", self.eStandardError);
        self.eScriptError = try self.defineClass("ScriptError", self.cException);
        self.eLoadError = try self.defineClass("LoadError", self.eScriptError);
        self.eSyntaxError = try self.defineClass("SyntaxError", self.eScriptError);
        self.eNotImplementedError = try self.defineClass("NotImplementedError", self.eScriptError);
        self.eIndexError = try self.defineClass("IndexError", self.eStandardError);
        self.eRangeError = try self.defineClass("RangeError", self.eStandardError);
        self.eFloatDomainError = try self.defineClass("FloatDomainError", self.eRangeError);
        self.eZeroDivisionError = try self.defineClass("ZeroDivisionError", self.eStandardError);
        self.eRegexpError = try self.defineClass("RegexpError", self.eStandardError);

        self.mRubyVM = try self.defineModule("RubyVM");
        self.cCRef = try self.defineClassUnder(self.mRubyVM, "CRef", self.cObject);

        // The outermost lexical scope, now that there is an `Object` for it to name.
        self.top_cref = try RCRef.init(self, self.cObject, Value.qnil, .private);

        // Before `RObject.initialize`, which defines methods on it. `Object` includes
        // it, so everything inherits from `Object` finds them.
        self.mKernel = try self.defineModule("Kernel");
        try self.includeModule(self.cObject, self.mKernel);
        self.mWarning = try self.defineModule("Warning");

        try RObject.initialize(self);
        try RException.initialize(self);
        try @import("errno.zig").initialize(self);
        try RNumeric.initialize(self);
        try RString.initialize(self);
        try StringLut.initialize(self);
        try Sprintf.initialize(self);
        try RArray.initialize(self);
        try RRange.initialize(self);
        try RHash.initialize(self);
        try RSet.initialize(self);
        try RClass.initialize(self);
        try RISeq.initialize(self);
        try RMethod.initialize(self);
        try RCRef.initialize(self);
        try RBlock.initialize(self);
        try REncoding.initialize(self);
        try RRegexp.initialize(self);
        try RMatchData.initialize(self);
        try RThread.initialize(self);
        try @import("fiber.zig").RFiber.initialize(self);
        try RProcess.initialize(self);
        try RIO.initialize(self);
        try env.initialize(self);

        self.mRubyVM = try self.defineModule("RubyVM");
        self.cFrozenCore = try self.defineClassUnder(self.mRubyVM, "FrozenCore", self.cObject);
        self.frozen_core = try RObject.init(self, self.cFrozenCore);
        self.frozen_core.freeze(self);
        try self.undefAllocFunc(self.cFrozenCore);
        try self.defineFrozenMethod(self.cFrozenCore, "raise", RException.kernelRaise);
        try self.defineFrozenMethod(self.cFrozenCore, "ary_concat", RArray.fcoreAryConcat);
        try self.defineFrozenMethod(self.cFrozenCore, "ary_push", RArray.fcoreAryPush);
        try self.defineFrozenMethod(self.cFrozenCore, "ary_rest", RArray.fcoreAryRest);
        try self.defineFrozenMethod(self.cFrozenCore, "ary_post", RArray.fcoreAryPost);
        try self.defineFrozenMethod(self.cFrozenCore, "undefine_method", fcoreUndefineMethod);

        try self.undefAllocFunc(self.cInteger);
        try self.undefAllocFunc(self.cFloat);
        try self.undefAllocFunc(self.cRational);
        try self.undefAllocFunc(self.cComplex);
        try self.defineAllocFunc(self.cIO, IO.RIO.ioAlloc);
        try self.initFileConstants();

        inline for (.{ .{ "STDIN", SymbolId.@"$stdin", 0 }, .{ "STDOUT", SymbolId.@"$stdout", 1 }, .{ "STDERR", SymbolId.@"$stderr", 2 } }) |std_io| {
            const io_obj = try self.defineConst(std_io[0], try IO.RIO.init(self, self.cIO, std_io[2], false));
            const rio = io_obj.cast(IO.RIO);
            rio.readable = std_io[2] == 0;
            rio.writable = std_io[2] != 0;
            try self.globalSet(std_io[1], io_obj);
        }
        try self.globalSet(.@"$VERBOSE", Value.qfalse);
        try thread.RProcess.setPidGlobal(self);
        try self.undefAllocFunc(self.cNilClass);
        try self.undefAllocFunc(self.cTrueClass);
        try self.undefAllocFunc(self.cFalseClass);
        try self.undefAllocFunc(self.cSymbol);
        try self.defineAllocFunc(self.cModule, RClass.anonymousModuleAlloc);
        try self.defineAllocFunc(self.cClass, RClass.uninitializedClassAlloc);

        // `ARGV`: empty here, because the command line is the caller's to know. An
        // embedder that has one fills it in with `pushArgv`, the way `ruby -e ''`
        // still leaves the program an empty Array to read.
        {
            const scope = self.newScope();
            defer scope.release();
            const argv = scope.holdRef(try self.defineConst("ARGV", try RArray.init(self, 0, self.cArray)));
            try self.globalSet(.@"$*", argv.get());
            const filename = scope.holdRef(try self.newString("-"));
            try self.globalSet(.@"$FILENAME", filename.get());
            inline for (builtin_global_aliases) |pair| {
                try self.setGlobalAlias(try self.intern(pair[0]), try self.intern(pair[1]));
            }
        }

        try self.defineVersionConsts();

        // Last, like CRuby's `Init_top_self`: it needs `Object` to have an allocator
        // and a `Kernel` to inherit, so everything above has to be standing first.
        try self.initTopSelf();
        try @import("eval.zig").initialize(self);
        try @import("refinement.zig").initialize(self);
    }

    pub fn makeMainThread(self: *Runtime, mem: std.mem.Allocator, vm: *VM) !*ThreadState {
        self.main_thread = try RThread.init(self, Value.absent);
        self.current_thread = self.main_thread;

        // The main thread runs on the process stack.
        const ts = try self.scheduler.makeThread(mem, self, vm, self.main_thread, .{ .cstack_bytes = 0 });
        ts.ec().cstack_limit = mainStackLimit();
        const th = self.main_thread.cast(RThread);
        th.state = ts;

        self.scheduler.setMain(ts);

        return ts;
    }

    /// For a Ractor about to run on the calling OS thread: its main thread uses
    /// this thread's stack.
    pub fn adoptThread(self: *Runtime) void {
        self.scheduler.main.ec().cstack_limit = mainStackLimit();
        bridge.setActiveRuntime(self);
    }

    fn mainStackLimit() usize {
        const bounds = StackBounds.ofCurrentThread() orelse return 0;
        return if (bounds.contains(@frameAddress())) bounds.low else 0;
    }

    fn initTopSelf(self: *Runtime) !void {
        const scope = self.newScope();
        defer scope.release();

        const alloc = self.allocFuncFor(self.cObject) orelse return error.NotImplemented;
        // Assigned before anything else allocates, so the root walk keeps it alive
        // across the metaclass and the two method cells below.
        self.top_self = try alloc(self, self.cObject);

        // Held because `defineMethod` allocates twice and can move it; `self.top_self`
        // is a root and would be updated, but the metaclass is only this local.
        const meta = scope.holdRef(try self.singletonClassOf(self.top_self));
        try self.defineFrozenMethod(meta.get(), "to_s", mainToS);
        // CRuby aliases `inspect` to `to_s` here. With no alias mechanism yet, both
        // names on one function is the same thing observably.
        try self.defineFrozenMethod(meta.get(), "inspect", mainToS);
        try self.definePrivateFrozenMethod(meta.get(), "include", mainInclude);
        try self.definePrivateFrozenMethod(meta.get(), "public", mainPublic);
        try self.definePrivateFrozenMethod(meta.get(), "private", mainPrivate);
        try self.definePrivateFrozenMethod(meta.get(), "ruby2_keywords", mainRuby2Keywords);
        try self.definePrivateFrozenMethod(meta.get(), "define_method", mainDefineMethod);
    }

    /// Active wrapper `Module` for the current thread's wrapped `Kernel#load`, or `nil`.
    pub fn topWrapper(self: *const Runtime) Value {
        return self.scheduler.current.top_wrapper;
    }

    /// Module that top-level `main` methods (`include`, `public`, `private`,
    /// `define_method`, `ruby2_keywords`) act on: the active load wrapper or `Object`.
    pub fn topTarget(self: *const Runtime) Value {
        const w = self.scheduler.current.top_wrapper;
        return if (w.isHeapObject()) w else self.cObject;
    }

    /// Top-level `self` for the current thread: the wrapped-load clone of `main`, or `main`.
    pub fn currentTopSelf(self: *const Runtime) Value {
        const s = self.scheduler.current.top_self;
        return if (s.isHeapObject()) s else self.top_self;
    }

    fn initFileConstants(self: *Runtime) !void {
        const scope = self.newScope();
        defer scope.release();
        const f = scope.holdRef(self.cFile);
        const consts = scope.holdRef(try self.defineModuleUnder(f.get(), "Constants"));

        const sep = scope.holdRef(try self.newFrozenString("/"));
        try self.constSet(f.get(), try self.intern("SEPARATOR"), sep.get());
        try self.constSet(f.get(), try self.intern("Separator"), sep.get());

        if (builtin.os.tag == .windows) {
            const alt = scope.holdRef(try self.newFrozenString("\\"));
            const path_sep = scope.holdRef(try self.newFrozenString(";"));
            const null_file = scope.holdRef(try self.newFrozenString("NUL"));
            try self.constSet(f.get(), try self.intern("ALT_SEPARATOR"), alt.get());
            try self.constSet(f.get(), try self.intern("PATH_SEPARATOR"), path_sep.get());
            try self.constSet(consts.get(), try self.intern("NULL"), null_file.get());
            try self.constSet(consts.get(), try self.intern("FNM_SYSCASE"), Value.fromInt(8));
        } else {
            const path_sep = scope.holdRef(try self.newFrozenString(":"));
            const null_file = scope.holdRef(try self.newFrozenString("/dev/null"));
            try self.constSet(f.get(), try self.intern("ALT_SEPARATOR"), .qnil);
            try self.constSet(f.get(), try self.intern("PATH_SEPARATOR"), path_sep.get());
            try self.constSet(consts.get(), try self.intern("NULL"), null_file.get());
            try self.constSet(consts.get(), try self.intern("FNM_SYSCASE"), Value.fromInt(0));
        }
    }

    /// Each `Ruby::X` is the same object as the top-level `RUBY_X`.
    fn defineVersionConsts(self: *Runtime) !void {
        const scope = self.newScope();
        defer scope.release();
        const mRuby = scope.holdRef(try self.defineModule("Ruby"));
        self.cSourceRange = try self.defineClassUnder(mRuby.get(), "SourceRange", self.cObject);
        try self.undefAllocFunc(self.cSourceRange);
        try self.defineVersionConst(mRuby, "PATCHLEVEL", Value.fromInt(version.ruby_patchlevel));
        const strings = .{
            .{ "VERSION", version.ruby_version },
            .{ "RELEASE_DATE", version.release_date },
            .{ "PLATFORM", version.platform },
            .{ "DESCRIPTION", version.description },
            .{ "COPYRIGHT", version.copyright },
            .{ "ENGINE", version.engine },
            .{ "ENGINE_VERSION", version.version },
            .{ "REVISION", version.revision },
        };
        inline for (strings) |c| {
            const str = try self.newString(c[1]);
            str.freeze(self);
            try self.defineVersionConst(mRuby, c[0], str);
        }
    }

    fn defineVersionConst(self: *Runtime, mRuby: handle.Ref, comptime name: []const u8, value: Value) !void {
        const scope = self.newScope();
        defer scope.release();
        const held = scope.holdRef(value);
        const id = try self.intern(name);
        const top_id = try self.intern("RUBY_" ++ name);
        try self.constSet(mRuby.get(), id, held.get());
        try self.constSet(self.cObject, top_id, held.get());
    }

    /// Give the class held in `slot` its `classpath` string.
    ///
    /// `slot` is the *address* of the root holding the class, not a copy, and the
    /// order below is the whole point: allocate the name first, then re-read the
    /// receiver. Written the obvious way —
    /// `self.cObject.cast(RClass).setClasspath(&heap, try self.newString("Object"))`
    /// — Zig evaluates the receiver into a bare `*RClass` *before* `newString` runs,
    /// so a collection there relocates the class and the store lands in a freed cell.
    fn nameClass(self: *Runtime, slot: *Value, name: []const u8) !void {
        const path = try self.newFrozenString(name);
        slot.*.cast(RClass).setClasspath(self.heap, path);
    }

    pub fn classBoot(self: *Runtime, name: Value, super: Value) !Value {
        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(try RClass.init(self, name, super, self.cClass));
        // A class with no `initialize` of its own still allocates for the inherited
        // one, and `methodTableSet` will never run for it.
        self.recomputeIvarEstimate(cls.get());
        if (cls.get().cast(RClass).getSuper().isClass()) {
            self.lockHierarchy();
            defer self.unlockHierarchy();
            try self.appendWeak(cls.get().cast(RClass).getSuper(), "subclasses", cls.get());
            const c = cls.get().cast(RClass);
            if (!c.own_alloc_func) {
                const s = c.getSuper().cast(RClass);
                c.setAllocFuncs(s.allocFunc(), s.cextAllocFunc());
            }
        }
        return cls.get();
    }

    fn moduleBoot(self: *Runtime) !Value {
        return try RClass.initModule(self, Value.qnil, self.cModule);
    }

    pub fn intern(self: *Runtime, string: []const u8) !SymbolId {
        return self.internWithEncoding(string, .utf_8);
    }

    /// `enc` matters only for a name with non-ASCII bytes; an ASCII name's symbol is
    /// UTF-8. Allocates; `string` may point into the heap.
    /// If a live dynamic symbol already exists for `string`, pins and returns its
    /// `SymbolId` so Ruby identity (`equal?`) is preserved.
    pub fn internWithEncoding(self: *Runtime, string: []const u8, enc: encoding.Enc) !SymbolId {
        const syms = &self.shared.symbols;
        if (syms.lookup(string)) |id| return id;
        const h = symbol.DynamicSymbolTable.hashOf(string);
        if (symbol.DynamicSymbolTable.current(self)) |t| {
            if (t.find(string, h)) |rsym| return self.pinDynamicSymbol(rsym);
        }

        // Copy before taking the lock or allocating: either can trigger GC and move `string`.
        const owned = try self.mem.dupe(u8, string);
        const str = if (coderange.searchNonAscii(owned) == null)
            Value.absent
        else
            self.newFrozenStringIn(owned, enc) catch |err| {
                self.mem.free(owned);
                return err;
            };

        const scope = self.newScope();
        defer scope.release();
        const held_str = scope.holdRef(str);

        const lock = &self.shared.dynamic_symbol_lock;
        self.shared.barrier.lock(self, lock);
        defer lock.unlock(self.io);

        if (syms.lookup(owned)) |id| {
            self.mem.free(owned);
            return id;
        }
        if (symbol.DynamicSymbolTable.current(self)) |t| {
            if (t.find(owned, h)) |rsym| {
                return syms.insertPinnedDynamic(self.mem, owned, rsym);
            }
        }
        return syms.insert(self.mem, owned, held_str.get());
    }

    /// Returns a Ruby `Symbol` Value (static immediate if already static, pinned
    /// `RSymbol` if already pinned, or a GC-able heap `RSymbol`). Does not pin.
    pub fn internDynamicValue(self: *Runtime, string: []const u8) !Value {
        return self.internDynamicValueWithEncoding(string, .utf_8);
    }

    pub fn internDynamicValueWithEncoding(self: *Runtime, string: []const u8, enc: encoding.Enc) !Value {
        const syms = &self.shared.symbols;
        if (syms.lookup(string)) |id| return syms.symOf(id);
        const h = symbol.DynamicSymbolTable.hashOf(string);
        if (symbol.DynamicSymbolTable.current(self)) |t| {
            if (t.find(string, h)) |rsym| return rsym;
        }

        // Copy bytes before allocating: `newFrozenStringIn` / `RSymbol.init` can move `string`.
        const owned = try self.mem.dupe(u8, string);
        defer self.mem.free(owned);
        const str_enc: encoding.Enc = if (coderange.searchNonAscii(owned) == null) .utf_8 else enc;

        const scope = self.newScope();
        defer scope.release();
        const str = scope.holdRef(try self.newFrozenStringIn(owned, str_enc));
        const rsym = scope.holdRef(try symbol.RSymbol.init(self, str.get(), h));

        const lock = &self.shared.dynamic_symbol_lock;
        self.shared.barrier.lock(self, lock);
        defer lock.unlock(self.io);

        if (syms.lookup(owned)) |id| return syms.symOf(id);
        if (symbol.DynamicSymbolTable.current(self)) |t| {
            if (t.find(owned, h)) |found| return found;
        }
        try symbol.DynamicSymbolTable.ensureRoom(self);
        symbol.DynamicSymbolTable.putHeld(self, rsym.get(), h);
        return rsym.get();
    }

    /// Pins a heap `RSymbol` to a permanent `SymbolId` (with `dynamic_bit` set) and
    /// roots it in `SymbolTable.dynamic_chunks`.
    pub fn pinDynamicSymbol(self: *Runtime, sym_val: Value) !SymbolId {
        std.debug.assert(sym_val.isDynamicSymbol());
        if (sym_val.cast(symbol.RSymbol).pinnedId()) |id| return id;

        const scope = self.newScope();
        defer scope.release();
        const held = scope.holdRef(sym_val);

        const lock = &self.shared.dynamic_symbol_lock;
        self.shared.barrier.lock(self, lock);
        defer lock.unlock(self.io);

        const rsym = held.get().cast(symbol.RSymbol);
        if (rsym.pinnedId()) |id| return id;
        const owned = try self.mem.dupe(u8, rsym.nameSlice());
        return self.shared.symbols.insertPinnedDynamic(self.mem, owned, held.get());
    }

    /// Converts any Symbol `Value` to a `SymbolId`, pinning if it is an unpinned dynamic symbol.
    pub fn symToId(self: *Runtime, sym_val: Value) !SymbolId {
        std.debug.assert(sym_val.isSymbol());
        if (sym_val.trySymbolId()) |id| return id;
        return self.pinDynamicSymbol(sym_val);
    }

    /// Converts any `SymbolId` (static or pinned dynamic) back to its Ruby `Symbol` Value.
    pub inline fn id2sym(self: *const Runtime, id: SymbolId) Value {
        return self.shared.symbols.symOf(id);
    }

    /// The symbol's bytes, without pinning. Note: for a dynamic symbol this slices
    /// into its heap `RString`, so do not hold across allocations.
    pub inline fn symName(self: *const Runtime, sym_val: Value) []const u8 {
        std.debug.assert(sym_val.isSymbol());
        if (sym_val.isDynamicSymbol()) return sym_val.cast(symbol.RSymbol).nameSlice();
        return self.shared.symbols.nameOf(sym_val.staticSymbolId());
    }

    /// The symbol's frozen String (`Symbol#name`), without pinning.
    pub fn symString(self: *Runtime, sym_val: Value) !Value {
        std.debug.assert(sym_val.isSymbol());
        if (sym_val.isDynamicSymbol()) return sym_val.cast(symbol.RSymbol).str;
        return self.symbolString(sym_val.staticSymbolId());
    }

    pub inline fn symEncoding(self: *const Runtime, sym_val: Value) encoding.Enc {
        std.debug.assert(sym_val.isSymbol());
        if (sym_val.isDynamicSymbol()) return sym_val.cast(symbol.RSymbol).str.encodingIndex();
        return self.symbolEncoding(sym_val.staticSymbolId());
    }

    /// The symbol's frozen String, what `Symbol#name` returns: the same object every
    /// time.
    pub fn symbolString(self: *Runtime, id: SymbolId) !Value {
        const syms = &self.shared.symbols;
        if (syms.stringOf(id)) |s| return s;
        // Only ASCII names get here; the rest have one from the start.
        const str = try self.newFrozenStringIn(syms.nameOf(id), .utf_8);
        return syms.publishString(self.mem, id, str);
    }

    pub fn symbolEncoding(self: *const Runtime, id: SymbolId) encoding.Enc {
        const s = self.shared.symbols.stringOf(id) orelse return .utf_8;
        return s.encodingIndex();
    }

    pub fn isInterned(self: *Runtime, string: []const u8) ?SymbolId {
        return self.shared.symbols.lookup(string);
    }

    // Boots a class under another class. The caller stores the result in a `Value`
    // field, which is what roots it.
    fn bootClass(self: *Runtime, outer: ?Value, name: []const u8, super: Value) !Value {
        _ = outer;
        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(try self.classBoot(Value.qnil, super));

        _ = try self.intern(name);
        return cls.get();
    }

    pub fn classOf(self: *const Runtime, v: Value) Value {
        if (v.isHeapObject()) return v.classOf();
        if (v.isFixnum()) return self.cInteger;
        if (v.isFlonum()) return self.cFloat;
        if (v.isSymbol()) return self.cSymbol;

        return switch (v) {
            .qnil => self.cNilClass,
            .qtrue => self.cTrueClass,
            .qfalse => self.cFalseClass,
            .qundef => unreachable,
            _ => unreachable,
        };
    }

    fn refusesSingleton(obj: Value) bool {
        return obj.isBignum() or obj.isFloat() or obj.isDynamicSymbol() or (obj.isString() and object.isFstring(obj));
    }

    /// Immediates other than `nil`/`true`/`false`, boxed numerics (Bignum, heap
    /// Float), and interned fstrings cannot have a singleton class in Ruby.
    pub fn cannotHaveSingleton(v: Value) bool {
        if (!v.isHeapObject()) return !v.isNil() and v != Value.qtrue and v != Value.qfalse;
        return refusesSingleton(v);
    }

    /// Get or lazily create `obj`'s singleton class (metaclass). When `obj` is a
    /// Class, also ensures the returned singleton class has its own metaclass so
    /// class methods on `obj`'s metaclass hierarchy resolve on the exposed class.
    pub fn singletonClassOf(self: *Runtime, obj_in: Value) !Value {
        return self.singletonClassInternal(obj_in, true);
    }

    fn singletonClassInternal(self: *Runtime, obj_in: Value, ensure_eigenclass: bool) !Value {
        if (cannotHaveSingleton(obj_in)) return self.raiseWith(self.eTypeError, "can't define singleton");
        if (!obj_in.isHeapObject()) {
            return switch (obj_in) {
                .qnil => self.cNilClass,
                .qtrue => self.cTrueClass,
                .qfalse => self.cFalseClass,
                else => unreachable,
            };
        }

        const scope = self.newScope();
        defer scope.release();
        const obj = scope.holdRef(obj_in);

        // Already has one? Its class is a singleton whose `attached` is itself.
        const cur = self.classOf(obj.get());
        if (cur.isHeapObject() and cur.cast(RClass).attached == obj.get()) {
            const held = scope.holdRef(cur);
            if (obj.get().isFrozen()) held.get().freeze(self);
            if (ensure_eigenclass and obj.get().isClass()) {
                _ = try self.singletonClassInternal(held.get(), false);
            }
            return held.get();
        }

        self.lockHierarchy();
        defer self.unlockHierarchy();

        const rechecked = self.classOf(obj.get());
        if (rechecked.isHeapObject() and rechecked.cast(RClass).attached == obj.get()) {
            const held = scope.holdRef(rechecked);
            if (obj.get().isFrozen()) held.get().freeze(self);
            if (ensure_eigenclass and obj.get().isClass()) {
                _ = try self.singletonClassInternal(held.get(), false);
            }
            return held.get();
        }

        if (obj.get().isClass()) {
            // Class metaclass: its class is the metaclass of `obj`'s current class
            // (or itself for `Class` and its meta^n-classes), and its super is the
            // metaclass of `obj`'s real superclass (bottoming out at `Class`).
            const orig_class = scope.holdRef(rechecked);
            const is_class_meta = orig_class.get() == obj.get();
            const meta = scope.holdRef(try RClass.initSingleton(self, Value.qnil, self.cClass, obj.get()));
            if (obj.get().isFrozen()) meta.get().freeze(self);
            obj.get().cast(ObjectHeader).setClass(self.heap, meta.get());

            if (is_class_meta) {
                meta.get().cast(ObjectHeader).setClass(self.heap, meta.get());
            } else {
                const meta_class = try self.singletonClassInternal(orig_class.get(), false);
                meta.get().cast(ObjectHeader).setClass(self.heap, meta_class);
            }

            const s = RClass.realSuper(obj.get().cast(RClass).getSuper());
            const super_meta = if (s.isClass())
                try self.singletonClassInternal(s, false)
            else
                self.cClass;
            const sm = scope.holdRef(super_meta);
            meta.get().cast(RClass).setSuper(self.heap, sm.get());
            if (sm.get().isClass()) {
                meta.get().cast(RClass).start = sm.get().cast(RClass).start;
                try self.appendWeak(sm.get(), "subclasses", meta.get());
            }

            if (ensure_eigenclass) {
                _ = try self.singletonClassInternal(meta.get(), false);
            }
            return meta.get();
        }

        // Non-Class object (including Modules): super is `obj`'s current class,
        // and the singleton's class is the metaclass of `obj`'s real class so the
        // singleton inherits class methods of `obj`'s class.
        const orig_class = scope.holdRef(rechecked);
        const real_orig = self.realClassOf(obj.get());
        const meta_class = scope.holdRef(if (real_orig.isClass()) try self.singletonClassInternal(real_orig, false) else self.cClass);
        const meta = scope.holdRef(try RClass.initSingleton(self, orig_class.get(), meta_class.get(), obj.get()));
        if (obj.get().isFrozen()) meta.get().freeze(self);
        obj.get().cast(ObjectHeader).setClass(self.heap, meta.get());
        if (orig_class.get().isClass()) {
            try self.appendWeak(orig_class.get(), "subclasses", meta.get());
        }
        return meta.get();
    }

    /// Give a new class its metaclass. Method lookup on a class starts at its
    /// metaclass; without one it starts at `Class`, skipping the superclass's
    /// metaclass, so `def Exception.tag` would not be found on `TypeError`. The root
    /// classes come from `bootClass`, so `Class` exists for every caller.
    pub fn ensureMetaclass(self: *Runtime, class: Value) !void {
        std.debug.assert(self.cClass.isHeapObject());
        _ = try self.singletonClassInternal(class, false);
    }

    pub fn defineClassUnder(self: *Runtime, outer: Value, name: []const u8, super: Value) !Value {
        const scope = self.newScope();
        defer scope.release();
        const sup = scope.holdRef(super);
        const under = scope.holdRef(outer);
        const n = try self.intern(name);

        if (try self.ownConst(under.get(), n)) |constant| {
            if (constant.isClass()) {
                if (constant.superclassOf() == sup.get()) {
                    return constant;
                } else {
                    return self.raisef(self.eTypeError, "superclass mismatch for class {s}", .{name});
                }
            } else {
                return self.raisef(self.eTypeError, "{s} is not a class", .{name});
            }
        } else {
            const cls = scope.holdRef(try self.classBoot(Value.qnil, sup.get()));
            try self.constSet(under.get(), n, cls.get());
            try self.ensureMetaclass(cls.get());
            try self.constAdded(under.get(), n, .call);
            return cls.get();
        }
    }

    pub fn defineClass(self: *Runtime, name: []const u8, super: Value) !Value {
        return try self.defineClassUnder(self.cObject, name, super);
    }

    pub fn classPathUnder(self: *Runtime, outer: Value, name: []const u8) !Value {
        if (outer == self.cObject) return self.newFrozenString(name);
        var name_buf: [128]u8 = undefined;
        const outer_name = outer.cast(RClass).class2name(&name_buf);
        const path = try std.fmt.allocPrint(self.mem, "{s}::{s}", .{ outer_name, name });
        defer self.mem.free(path);
        return self.newFrozenString(path);
    }

    pub fn defineModuleUnder(self: *Runtime, outer: Value, name: []const u8) !Value {
        const scope = self.newScope();
        defer scope.release();
        const under = scope.holdRef(outer);
        const n = try self.intern(name);

        if (try self.ownConst(under.get(), n)) |constant| {
            if (!constant.isModule()) {
                return self.raisef(self.eTypeError, "{s} is not a module", .{name});
            }
            return constant;
        }

        const mod = scope.holdRef(try self.moduleBoot());
        try self.constSet(under.get(), n, mod.get());
        try self.constAdded(under.get(), n, .call);
        return mod.get();
    }

    /// Define (or reopen) a top-level module
    pub fn defineModule(self: *Runtime, name: []const u8) !Value {
        return self.defineModuleUnder(self.cObject, name);
    }

    /// The node in `klass`'s ancestry that stands for `owner` — `owner` itself for a
    /// class or module, or the iclass proxying it. `includeModule`'s duplicate check
    /// keeps that node unique per chain, so the first hit is the only one.
    fn chainNodeFor(klass: Value, owner: Value) ?Value {
        var c = klass;
        while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
            if (c.resolveIClass() == owner) return c;
        }
        return null;
    }

    /// Is `owner` already somewhere in `klass`'s ancestry? Compared through
    /// `resolveIClass`, so a module reached through an iclass counts as present.
    pub fn chainHas(klass: Value, owner: Value) bool {
        return chainNodeFor(klass, owner) != null;
    }

    pub fn includeModule(self: *Runtime, klass: Value, mod: Value) !void {
        if (!mod.isModule()) {
            return self.raisef(
                self.eTypeError,
                "wrong argument type {s} (expected Module)",
                .{self.nameOfClassOf(mod)},
            );
        }

        if (klass.isFrozen()) return self.raiseFrozen(klass);
        if (chainHas(mod, klass)) return self.raiseWith(self.eArgumentError, "cyclic include detected");
        try self.checkClassOwner(klass);
        const below = klass.cast(RClass).getOrigin();
        try self.checkIncludable(klass, mod, (if (below.isHeapObject()) below else klass).cast(RClass).getSuper());

        const scope = self.newScope();
        defer scope.release();
        // Allocating an iclass can move any of these, so the walk reads them all back
        // through handles rather than from the by-value copies it was handed. Held
        // before locking too, since waiting for the lock lets a collection run.
        const cls = scope.holdRef(klass);
        const held_mod = scope.holdRef(mod);
        const cursor = scope.holdRef(held_mod.get());
        self.lockHierarchy();
        defer self.unlockHierarchy();
        var mutated = false;
        errdefer if (mutated) self.invalidateIncluded(cls.get(), held_mod.get());
        // Insert below origin so prepended modules stay ahead of included ones.
        const origin = cls.get().cast(RClass).getOrigin();
        const insert = scope.holdRef(if (origin.isHeapObject()) origin else cls.get());

        while (cursor.get().isHeapObject()) : (cursor.set(cursor.get().cast(RClass).getSuper())) {
            // Skip the prepended module head; its own methods are visited at its origin iclass.
            if (RClass.isPrependedHead(cursor.get())) continue;
            const owner = cursor.get().resolveIClass();
            var seen = insert.get() == cls.get();
            var superclass_seen = false;
            var p = cls.get().cast(RClass).getSuper();
            const found: ?Value = while (p.isHeapObject()) : (p = p.cast(RClass).getSuper()) {
                if (p == insert.get()) seen = true;
                if (p.resolveIClass() == owner) break p;
                if (p.isClass()) superclass_seen = true;
            } else null;
            if (found) |at| {
                if (!superclass_seen and seen) insert.set(at);
                continue;
            }

            // `initIClass` holds both arguments, so reading them here is safe; `insert`
            // is re-read after it returns.
            const ic = try RClass.initIClass(self, owner, insert.get().cast(RClass).getSuper());
            insert.get().cast(RClass).setSuper(self.heap, ic);
            mutated = true;
            insert.set(ic);
            self.heap.writeRef(ic, &ic.cast(RClass).attached, cls.get());
            try self.appendWeak(cursor.get().resolveIClass(), "includers", insert.get());
        }

        if (cls.get().isModule() and cls.get().cast(RClass).weakList("includers").isHeapObject()) {
            var i: usize = 0;
            while (i < cls.get().cast(RClass).weakList("includers").cast(WeakList).slots().len) : (i += 1) {
                const ic = cls.get().cast(RClass).weakList("includers").cast(WeakList).slots()[i];
                if (ic.isHeapObject()) try self.spliceAfter(ic, held_mod.get());
            }
        }

        // The chain just grew, so a module's `initialize` may now be on it.
        self.invalidateIncluded(cls.get(), held_mod.get());
        self.recomputeIvarEstimate(cls.get());
        try RClass.rebuildStarts(cls.get(), self);
    }

    fn spliceAfter(self: *Runtime, ic_in: Value, mod: Value) !void {
        const scope = self.newScope();
        defer scope.release();
        const insert = scope.holdRef(ic_in);
        const host = scope.holdRef(ic_in.cast(RClass).attached);
        const cursor = scope.holdRef(mod);
        while (cursor.get().isHeapObject()) : (cursor.set(cursor.get().cast(RClass).getSuper())) {
            if (RClass.isPrependedHead(cursor.get())) continue;
            const owner = cursor.get().resolveIClass();
            var seen = insert.get() == host.get();
            var superclass_seen = false;
            var p = host.get().cast(RClass).getSuper();
            const found: ?Value = while (p.isHeapObject()) : (p = p.cast(RClass).getSuper()) {
                if (p == insert.get()) seen = true;
                if (p.resolveIClass() == owner) break p;
                if (p.isClass()) superclass_seen = true;
            } else null;
            if (found) |at| {
                if (!superclass_seen and seen) insert.set(at);
                continue;
            }
            const fresh = try RClass.initIClass(self, owner, insert.get().cast(RClass).getSuper());
            insert.get().cast(RClass).setSuper(self.heap, fresh);
            insert.set(fresh);
            self.heap.writeRef(fresh, &fresh.cast(RClass).attached, host.get());
            try self.appendWeak(cursor.get().resolveIClass(), "includers", insert.get());
        }
        self.recomputeIvarEstimate(host.get());
    }

    pub fn prependModule(self: *Runtime, klass: Value, mod: Value) !void {
        if (!mod.isModule()) {
            return self.raisef(self.eTypeError, "wrong argument type {s} (expected Module)", .{self.nameOfClassOf(mod)});
        }
        if (chainHas(mod, klass)) return self.raiseWith(self.eArgumentError, "cyclic prepend detected");
        if (klass.isFrozen()) return self.raiseFrozen(klass);
        try self.checkClassOwner(klass);
        try self.checkIncludable(klass, mod, klass);

        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(klass);
        const held_mod = scope.holdRef(mod);
        const cursor = scope.holdRef(held_mod.get());
        self.lockHierarchy();
        defer self.unlockHierarchy();
        var mutated = false;
        errdefer if (mutated) self.invalidateIncluded(cls.get(), held_mod.get());

        if (!cls.get().cast(RClass).getOrigin().isHeapObject()) {
            const origin = try RClass.initIClass(self, cls.get(), cls.get().cast(RClass).getSuper());
            self.heap.writeRef(origin, &origin.cast(RClass).attached, cls.get());
            cls.get().cast(RClass).setSuper(self.heap, origin);
            mutated = true;
            self.heap.publishRef(cls.get(), &cls.get().cast(RClass).origin, origin);
        }

        const insert = scope.holdRef(cls.get());
        while (cursor.get().isHeapObject()) : (cursor.set(cursor.get().cast(RClass).getSuper())) {
            if (RClass.isPrependedHead(cursor.get())) continue;
            const owner = cursor.get().resolveIClass();
            // Keep existing prepend position; advance insert if it's already below insert.
            var seen = insert.get() == cls.get();
            var p = cls.get().cast(RClass).getSuper();
            const found: ?Value = while (p != cls.get().cast(RClass).getOrigin()) : (p = p.cast(RClass).getSuper()) {
                if (p == insert.get()) seen = true;
                if (p.resolveIClass() == owner) break p;
            } else null;
            if (found) |at| {
                if (seen) insert.set(at);
                continue;
            }
            const ic = try RClass.initIClass(self, owner, insert.get().cast(RClass).getSuper());
            insert.get().cast(RClass).setSuper(self.heap, ic);
            mutated = true;
            insert.set(ic);
            self.heap.writeRef(ic, &ic.cast(RClass).attached, cls.get());
            try self.appendWeak(cursor.get().resolveIClass(), "includers", insert.get());
        }

        if (cls.get().isModule() and cls.get().cast(RClass).weakList("includers").isHeapObject()) {
            var i: usize = 0;
            while (i < cls.get().cast(RClass).weakList("includers").cast(WeakList).slots().len) : (i += 1) {
                const ic = cls.get().cast(RClass).weakList("includers").cast(WeakList).slots()[i];
                if (ic.isHeapObject()) try self.spliceBefore(ic, held_mod.get());
            }
        }
        self.invalidateIncluded(cls.get(), held_mod.get());
        self.recomputeIvarEstimate(cls.get());
        try RClass.rebuildStarts(cls.get(), self);
    }

    fn spliceBefore(self: *Runtime, ic_in: Value, mod: Value) !void {
        const scope = self.newScope();
        defer scope.release();
        const ic = scope.holdRef(ic_in);
        const host = scope.holdRef(ic_in.cast(RClass).attached);
        const cursor = scope.holdRef(mod);
        var p = host.get();
        while (p.isHeapObject() and p.cast(RClass).getSuper() != ic.get()) p = p.cast(RClass).getSuper();
        if (!p.isHeapObject()) return;
        const prev = scope.holdRef(p);
        while (cursor.get().isHeapObject()) : (cursor.set(cursor.get().cast(RClass).getSuper())) {
            if (RClass.isPrependedHead(cursor.get())) continue;
            const owner = cursor.get().resolveIClass();
            if (chainHas(host.get(), owner)) continue;
            const fresh = try RClass.initIClass(self, owner, prev.get().cast(RClass).getSuper());
            prev.get().cast(RClass).setSuper(self.heap, fresh);
            prev.set(fresh);
            self.heap.writeRef(fresh, &fresh.cast(RClass).attached, host.get());
            try self.appendWeak(cursor.get().resolveIClass(), "includers", prev.get());
        }
        self.recomputeIvarEstimate(host.get());
    }

    /// See `Shared.env_lock`.
    pub fn lockEnv(self: *Runtime) void {
        self.shared.barrier.lock(self, &self.shared.env_lock);
    }

    pub fn unlockEnv(self: *Runtime) void {
        self.shared.env_lock.unlock(self.io);
    }

    pub fn lockTraps(self: *Runtime) void {
        self.shared.barrier.lock(self, &self.shared.trap_lock);
    }

    pub fn unlockTraps(self: *Runtime) void {
        self.shared.trap_lock.unlock(self.io);
    }

    /// See `Shared.hierarchy`.
    pub fn lockHierarchy(self: *Runtime) void {
        self.shared.hierarchy.lock(self);
    }

    pub fn unlockHierarchy(self: *Runtime) void {
        self.shared.hierarchy.unlock(self);
    }

    /// Add `item` to `owner`'s `WeakList` named `field`, making the list if need be.
    /// Under `lockHierarchy`.
    pub fn appendWeak(self: *Runtime, owner_in: Value, comptime field: []const u8, item_in: Value) !void {
        std.debug.assert(self.shared.hierarchy.heldBy(self));
        const scope = self.newScope();
        defer scope.release();
        const owner = scope.holdRef(owner_in);
        const item = scope.holdRef(item_in);
        if (!@field(owner.get().cast(RClass), field).isHeapObject()) {
            const list = try WeakList.initDefault(self);
            self.heap.publishRef(owner.get(), &@field(owner.get().cast(RClass), field), list);
        }
        const list = try WeakList.append(self, @field(owner.get().cast(RClass), field), item.get());
        self.heap.publishRef(owner.get(), &@field(owner.get().cast(RClass), field), list);
    }

    pub fn constSet(self: *Runtime, class: Value, id: SymbolId, val: Value) !void {
        if (class.cast(RClass).isAutoload(id) and val != Value.absent) if (self.autoloadedHere(class, id)) |list| {
            return RClass.holdConst(self, list, class, id, val);
        };
        try class.cast(RClass).constSet(self, id, val);
    }

    pub fn defineConst(self: *Runtime, name: []const u8, value: Value) !Value {
        const scope = self.newScope();
        defer scope.release();
        const held = scope.holdRef(value);
        const id = try self.intern(name);
        try self.constSet(self.cObject, id, held.get());
        return held.get();
    }

    pub fn constGet(self: *const Runtime, id: SymbolId) ?Value {
        // Top-level constants are `Object`'s constants, so a bare `constGet` resolves
        // against `Object`'s table — the counterpart to `defineConst`/`constSet` binding
        // there. `null` when no constant by that name is bound.
        return self.cObject.cast(RClass).constGet(id);
    }

    /// Set the calling frame's `$~` and hand the match back, so a match method can
    /// `return rt.setBackref(...)`.
    pub fn setBackref(self: *Runtime, m: Value) Value {
        self.vm.setBackref(m);
        return m;
    }

    /// Whether a match should build a `MatchData` for `$~`. One that is only for
    /// `$~` can skip it when this is false.
    pub fn wantsBackref(self: *const Runtime) bool {
        return self.vm.wantsBackref();
    }

    pub fn backref(self: *const Runtime) Value {
        return self.vm.backref();
    }

    fn isRactorLocalGlobal(id: SymbolId) bool {
        return @import("ractor.zig").isLocalGlobal(id);
    }

    /// For Ruby code and C extensions. Zig callers read globals without it.
    pub fn checkGlobalAccess(self: *Runtime, id: SymbolId) Error!void {
        if (self.ractor_id == 0 or isRactorLocalGlobal(id)) return;
        return self.raiseGlobalAccess(id);
    }

    pub fn raiseGlobalAccess(self: *Runtime, id: SymbolId) Error {
        return self.raisef(self.eRactorIsolationError, "can not access global variable {s} from non-main Ractor", .{self.shared.symbols.nameOf(id)});
    }

    /// Filter an exception value the way Ruby's `$!` sees it (internal control-flow
    /// markers hidden, fatal errors unwrapped).
    pub fn visibleErrinfo(self: *Runtime, exc: Value) Value {
        if (exc.isHeapObject()) {
            const cls = exc.classOf();
            if (cls == self.cThrowData) return self.visibleErrinfo(exc.cast(RException).backtrace);
            if (cls == self.cThreadKill or cls == self.cClassBreak or cls == self.cClassNext or cls == self.cClassReturn) return .qnil;
        }
        return self.unwrapFatal(exc);
    }

    pub fn errinfoVisible(self: *Runtime) Value {
        return self.visibleErrinfo(self.ec().errinfo);
    }

    /// Runtime alias target for `id`, or null if `id` is not in `shared.global_aliases`.
    pub fn globalAliasTarget(self: *const Runtime, id: SymbolId) ?SymbolId {
        const table = @atomicLoad(Value, &self.shared.global_aliases, .acquire);
        if (!table.isHeapObject()) return null;
        const target = table.cast(IdTable).get(id) orelse return null;
        return target.toSymbolId();
    }

    pub fn resolveGlobalAlias(self: *const Runtime, id: SymbolId) SymbolId {
        return self.globalAliasTarget(id) orelse id;
    }

    fn setGlobalAlias(self: *Runtime, new_id: SymbolId, target_id: SymbolId) !void {
        const slot = &self.shared.global_aliases;
        if (!slot.*.isHeapObject()) @atomicStore(Value, slot, try IdTable.initDefault(self), .release);
        slot.*.cast(IdTable).put(self.heap, new_id, self.id2sym(target_id)) catch |err| switch (err) {
            error.FullTable => {
                @atomicStore(Value, slot, try slot.*.cast(IdTable).grow(self), .release);
                slot.*.cast(IdTable).put(self.heap, new_id, self.id2sym(target_id)) catch unreachable;
            },
        };
    }

    /// `Primitive.rb_gvar_alias(new_name, old_name)`: `alias $new $old`.
    pub fn primitiveGvarAlias(self: *Runtime, new_sym: Value, old_sym: Value) Error!Value {
        if (self.ractor_id != 0) {
            return self.raiseWith(self.eRactorIsolationError, "can not access global variables from non-main Ractors");
        }
        const scope = self.newScope();
        defer scope.release();
        const held_new = scope.holdRef(new_sym);
        const target = self.resolveGlobalAlias(try self.symToId(old_sym));
        try self.setGlobalAlias(try self.symToId(held_new.get()), target);
        return Value.qnil;
    }

    /// Read the global `id`, which resolved through `shared.global_aliases` to `target`.
    /// May allocate (backref substrings) or dispatch Ruby (`$@` -> `backtrace`).
    pub fn rubyGlobalGetAliased(self: *Runtime, id: SymbolId, target: SymbolId) Error!Value {
        try self.checkGlobalAccess(target);
        if (globalBackref(target)) |which| return regexp.readBackref(self, which);
        return switch (target) {
            .@"$!" => self.errinfoVisible(),
            .@"$@" => self.primitiveErratGet(self.errinfoVisible()),
            .@"$~" => self.backref(),
            else => {
                const val = self.globalGetRaw(target);
                if (val.isNil()) try self.warnUnsetGlobal(id);
                return val;
            },
        };
    }

    pub fn rubyGlobalSet(self: *Runtime, id: SymbolId, val: Value) Error!void {
        const scope = self.newScope();
        defer scope.release();
        const held = scope.holdRef(val);
        try self.checkGlobalAccess(id);
        const target = self.resolveGlobalAlias(id);
        if (target != id) {
            try self.checkGlobalAccess(target);
            if (globalBackref(target) != null) {
                return self.raisef(self.eNameError, "{s} is a read-only variable", .{self.shared.symbols.nameOf(id)});
            }
            switch (target) {
                .@"$~" => {
                    _ = try regexp.backrefSet(self, held.get());
                    return;
                },
                .@"$@" => {
                    _ = try self.primitiveErratSet(self.errinfoVisible(), held.get());
                    return;
                },
                else => {},
            }
            // If `id` itself has a setter, the compiler already emitted
            // `Primitive.rb_gvar_check` for this store; do not run the setter twice.
            if (globalSetter(id) == null) {
                if (globalSetter(target)) |setter| {
                    const checked = try self.applyGlobalSetter(self.shared.symbols.nameOf(id), setter, held.get());
                    try self.globalSet(target, checked);
                    return;
                }
            }
        }
        try self.globalSet(target, held.get());
    }

    /// The table `id` lives in for this Ractor. Only main writes the shared one, so
    /// any Ractor can read it without a lock.
    fn globalTable(self: *Runtime, id: SymbolId) *Value {
        if (self.ractor_id != 0 and isRactorLocalGlobal(id)) return &self.ractor_globals;
        return &self.shared.global_variables;
    }

    pub fn globalGetRaw(self: *Runtime, id: SymbolId) Value {
        if (id == .@"$?") return self.scheduler.current.last_status;
        if (id == .@"$.") return Value.fromInt(self.scheduler.current.last_lineno);
        const table = @atomicLoad(Value, self.globalTable(id), .acquire);
        if (!table.isHeapObject()) return Value.qnil;
        return table.cast(IdTable).get(id) orelse Value.qnil;
    }

    pub fn globalGet(self: *Runtime, id: SymbolId) Value {
        return self.globalGetRaw(self.resolveGlobalAlias(id));
    }

    pub fn globalDefined(self: *Runtime, id: SymbolId) bool {
        const target = self.resolveGlobalAlias(id);
        if (isVirtualGlobal(target) or globalSetter(target) != null or target == .@"$DEBUG") return true;
        const table = @atomicLoad(Value, self.globalTable(target), .acquire);
        if (!table.isHeapObject()) return false;
        return table.cast(IdTable).get(target) != null;
    }

    pub fn globalSet(self: *Runtime, id: SymbolId, val: Value) !void {
        if (id == .@"$?") {
            self.scheduler.current.last_status = val;
            return;
        }
        if (id == .@"$.") {
            self.scheduler.current.last_lineno = if (val.isFixnum()) val.toInt() else 0;
            return;
        }
        const slot = self.globalTable(id);
        std.debug.assert(self.ractor_id == 0 or slot == &self.ractor_globals);
        // Allocating the table can fire a GC that moves `val`; hold it across the init.
        const scope = self.newScope();
        defer scope.release();
        const held = scope.holdRef(val);
        // A root, not a heap slot, so the table is published without a barrier.
        if (!slot.*.isHeapObject()) @atomicStore(Value, slot, try IdTable.initDefault(self), .release);
        slot.*.cast(IdTable).put(self.heap, id, held.get()) catch |err| switch (err) {
            error.FullTable => {
                @atomicStore(Value, slot, try slot.*.cast(IdTable).grow(self), .release);
                slot.*.cast(IdTable).put(self.heap, id, held.get()) catch unreachable;
            },
        };
        bridge.onGlobalSet(self, id, held.get());
    }

    pub fn primitiveGlobalVariables(self: *Runtime) Error!Value {
        var ids: std.ArrayList(SymbolId) = .empty;
        defer ids.deinit(self.mem);

        const Collector = struct {
            mem: std.mem.Allocator,
            list: *std.ArrayList(SymbolId),
            err: ?error{OutOfMemory} = null,

            fn add(ctx: *@This(), id: SymbolId) void {
                if (ctx.err != null) return;
                for (ctx.list.items) |existing| {
                    if (existing == id) return;
                }
                ctx.list.append(ctx.mem, id) catch |e| {
                    ctx.err = e;
                };
            }

            fn addAlias(ctx: *@This(), id: SymbolId, entry: IdTable.Entry) error{OutOfMemory}!void {
                ctx.add(id);
                ctx.add(entry.value.toSymbolId());
                if (ctx.err) |e| return e;
            }
        };

        var collector: Collector = .{ .mem = self.mem, .list = &ids };
        const shared_tbl = @atomicLoad(Value, &self.shared.global_variables, .acquire);
        if (shared_tbl.isHeapObject()) shared_tbl.cast(IdTable).forEachKey(&collector, Collector.add);
        const alias_tbl = @atomicLoad(Value, &self.shared.global_aliases, .acquire);
        if (alias_tbl.isHeapObject()) try alias_tbl.cast(IdTable).forEachEntry(&collector, Collector.addAlias);
        if (self.ractor_id != 0 and self.ractor_globals.isHeapObject()) {
            self.ractor_globals.cast(IdTable).forEachKey(&collector, Collector.add);
        }
        if (collector.err) |e| return e;

        collector.add(.@"$?");
        collector.add(.@"$!");
        collector.add(.@"$~");
        collector.add(.@"$.");
        if (collector.err) |e| return e;

        const ary = try RArray.init(self, ids.items.len, self.cArray);
        const a = ary.cast(RArray);
        for (ids.items) |id| a.pushPresized(self.heap, self.id2sym(id));
        return ary;
    }

    fn applyGlobalSetter(self: *Runtime, display_name: []const u8, setter: GlobalSetter, val: Value) Error!Value {
        const scope = self.newScope();
        defer scope.release();
        const held = scope.holdRef(val);
        const v = held.get();
        switch (setter) {
            .read_only => return self.raisef(self.eNameError, "{s} is a read-only variable", .{display_name}),
            // Non-nil separators are deprecated in CRuby; ZRuby doesn't support them.
            .record_separator => if (!v.isNil()) {
                if (!v.isString()) return self.raisef(self.eTypeError, "value of {s} must be String", .{display_name});
                if (!std.mem.eql(u8, v.cast(RString).slice(), "\n")) {
                    return self.raisef(self.eNotImplementedError, "{s} can only be nil or \"\\n\"", .{display_name});
                }
                return self.newFrozenStringIn("\n", .utf_8);
            },
            .nil_string => if (!v.isNil()) {
                if (!v.isString()) return self.raisef(self.eTypeError, "value of {s} must be String", .{display_name});
                return self.raisef(self.eNotImplementedError, "{s} can only be nil", .{display_name});
            },
            .nil_string_or_regexp => if (!v.isNil()) {
                if (!v.isString() and !(v.isHeapObject() and v.header().bits.layout == .regexp)) {
                    return self.raisef(self.eTypeError, "value of {s} must be String or Regexp", .{display_name});
                }
                return self.raisef(self.eNotImplementedError, "{s} can only be nil", .{display_name});
            },
            .nil_only => if (!v.isNil()) return self.raisef(self.eNotImplementedError, "{s} can only be nil", .{display_name}),
            .writer => {
                if (!try RObject.respondTo(self, held.get(), Value.fromSymbolId(.write), false)) {
                    return self.raisef(self.eTypeError, "{s} must have write method, {s} given", .{ display_name, self.nameOfClassOf(held.get()) });
                }
            },
            .program_name => {
                const copy = try RString.initFrom(self, try encoding.REncoding.coerceToStr(self, v), self.cString);
                copy.freeze(self);
                return copy;
            },
            .inplace => if (!v.isNil()) return encoding.REncoding.coerceToStr(self, v),
            .verbose => if (!v.isNil()) return Value.fromBool(v.isTruthy()),
            .integer => {
                const n = try RNumeric.toLong(self, v);
                const i = std.math.cast(c_int, n) orelse
                    return self.raisef(self.eRangeError, "integer {d} too {s} to convert to 'int'", .{ n, if (n < 0) "small" else "big" });
                return Value.fromInt(i);
            },
        }
        return held.get();
    }

    /// `Primitive.rb_argf_set_filename(name)`: update read-only `$FILENAME` from `ARGF`.
    pub fn primitiveArgfSetFilename(self: *Runtime, name: Value) Error!Value {
        try self.globalSet(.@"$FILENAME", name);
        return Value.qnil;
    }

    /// `Primitive.rb_gvar_check(name, val)`: what assigning `val` to the special
    /// global `name` stores. Raises the way Ruby's setter for it does.
    pub fn primitiveGvarCheck(self: *Runtime, name: Value, val: Value) Error!Value {
        const id = try self.symToId(name);
        try self.checkGlobalAccess(id);
        const target = self.resolveGlobalAlias(id);
        try self.checkGlobalAccess(target);
        const setter = globalSetter(target) orelse return val;
        return self.applyGlobalSetter(self.shared.symbols.nameOf(id), setter, val);
    }

    /// `Primitive.rb_errat_get(exc)`: `$@`, the backtrace of `$!`.
    pub fn primitiveErratGet(self: *Runtime, exc: Value) Error!Value {
        if (exc.isNil()) return Value.qnil;
        return self.dispatch(try self.intern("backtrace"), exc, &.{});
    }

    /// `Primitive.rb_errat_set(exc, bt)`: `$@ = bt` sets the backtrace of `$!`.
    pub fn primitiveErratSet(self: *Runtime, exc: Value, bt: Value) Error!Value {
        if (exc.isNil()) return self.raiseWith(self.eArgumentError, "$! not set");
        const scope = self.newScope();
        defer scope.release();
        const e = scope.holdRef(exc);
        const b = scope.holdRef(bt);
        const set_backtrace = try self.intern("set_backtrace");
        return self.dispatch(set_backtrace, e.get(), &.{b.get()});
    }

    /// Append one command-line argument to `ARGV`, as a String the program is free
    /// to mutate — `ARGV.shift` is how most scripts read it.
    pub fn pushArgv(self: *Runtime, arg: []const u8) !void {
        const scope = self.newScope();
        defer scope.release();
        const argv = scope.holdRef(self.constGet(try self.intern("ARGV")) orelse return);
        if (!argv.get().isArray()) return;
        // `newString` allocates and can move `ARGV`, so the String is materialized
        // and rooted before the array pointer for the push is taken.
        const str = scope.holdRef(try self.newString(arg));
        try argv.get().cast(RArray).push(self, str.get());
    }

    /// Apply a `-I` path spec: split it on `:`, expand each entry, and push the
    /// result onto `$LOAD_PATH`. A `./`-prefixed entry is kept verbatim; anything
    /// else resolves against the cwd (with a leading `~` against `$HOME`).
    pub fn pushIncludePath(self: *Runtime, spec: []const u8) !void {
        var it = std.mem.splitScalar(u8, spec, ':');
        while (it.next()) |entry| {
            if (entry.len == 0) continue;

            // Doubled, like `builtinFileExpandPath`'s: `resolve` needs room for cwd plus
            // the entry before it collapses the result.
            var buf: [std.fs.max_path_bytes * 2]u8 = undefined;
            const dir = expandIncludePath(&buf, entry) orelse continue;
            try self.pushLoadPath(dir);
        }
    }

    /// The installed library directory, `<prefix>/lib/zruby/<RUBY_VERSION>`, found
    /// from the running binary at `<prefix>/bin`. It goes after any `-I`, where
    /// CRuby puts its own `rubylibdir`, marked with `@gem_prelude_index` so
    /// `Gem.load_path_insert_index` inserts activated gems ahead of stdlib.
    pub fn pushLibraryPath(self: *Runtime, io: std.Io) !void {
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.process.executablePath(io, &exe_buf) catch return;
        const bin = std.fs.path.dirname(exe_buf[0..n]) orelse return;
        const prefix = std.mem.trimEnd(u8, std.fs.path.dirname(bin) orelse "/", "/");

        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const raw_dir = std.fmt.bufPrint(&buf, "{s}/lib/zruby/{s}", .{ prefix, version.ruby_version }) catch return;
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir: []const u8 = if (std.Io.Dir.cwd().realPathFile(io, raw_dir, &real_buf)) |len|
            real_buf[0..len]
        else |_|
            raw_dir;

        if (std.fs.path.dirname(dir)) |lib_prefix| {
            const new_prefix = try self.mem.dupe(u8, lib_prefix);
            if (self.shared.lib_prefix) |old| self.mem.free(old);
            self.shared.lib_prefix = new_prefix;
        }

        const scope = self.newScope();
        defer scope.release();
        const load_path = scope.holdRef(self.globalGet(.@"$LOAD_PATH"));
        if (!load_path.get().isArray()) return;
        const str = scope.holdRef(try self.newString(dir));
        const mark_id = try self.intern("@gem_prelude_index");
        try str.get().writeIvarInternal(self, mark_id, str.get());
        try load_path.get().cast(RArray).push(self, str.get());
    }

    fn pushLoadPath(self: *Runtime, dir: []const u8) !void {
        const scope = self.newScope();
        defer scope.release();
        const load_path = scope.holdRef(self.globalGet(.@"$LOAD_PATH"));
        if (!load_path.get().isArray()) return;
        // newString allocates and can move $LOAD_PATH, so materialize the string
        // (rooted via the scope) before taking the array pointer for push.
        const str = scope.holdRef(try self.newString(dir));
        try load_path.get().cast(RArray).push(self, str.get());
    }

    fn expandIncludePath(out: []u8, entry: []const u8) ?[]const u8 {
        if (std.mem.startsWith(u8, entry, "./")) {
            if (entry.len > out.len) return null;
            @memcpy(out[0..entry.len], entry);
            return out[0..entry.len];
        }

        var homebuf: [std.fs.max_path_bytes]u8 = undefined;
        var path: []const u8 = entry;
        if (entry[0] == '~' and (entry.len == 1 or entry[1] == '/')) {
            const home = std.mem.span(std.c.getenv("HOME") orelse return null);
            const rest = entry[1..];
            if (home.len + rest.len > homebuf.len) return null;
            @memcpy(homebuf[0..home.len], home);
            @memcpy(homebuf[home.len..][0..rest.len], rest);
            path = homebuf[0 .. home.len + rest.len];
        }

        var cwdbuf: [std.fs.max_path_bytes]u8 = undefined;
        _ = std.c.getcwd(&cwdbuf, cwdbuf.len) orelse return null;

        var fba = std.heap.FixedBufferAllocator.init(out);
        return std.fs.path.resolve(fba.allocator(), &.{ std.mem.sliceTo(&cwdbuf, 0), path }) catch null;
    }

    /// Where a lookup landed. `value` is `Value.absent` for a pending autoload, which
    /// `owner` registered.
    pub const ConstHit = struct { owner: Value, value: Value, private: bool = false, deprecated: bool = false };

    pub fn constHitIn(self: *const Runtime, owner: Value, id: SymbolId) ?ConstHit {
        const entry = owner.cast(RClass).constLookupEntry(id) orelse return null;
        var value = entry.value;
        if (value == Value.absent) switch (self.autoloadState(owner, id)) {
            .pending => {},
            .over => return null,
            .loading => |list| value = list.cast(RArray).at(RClass.heldConst(self, list, owner, id) orelse return null),
        };
        return .{ .owner = owner, .value = value, .private = entry.private, .deprecated = entry.deprecated };
    }

    pub fn crefConstGet(self: *const Runtime, cref: Value, id: SymbolId) ?ConstHit {
        const innermost = cref.cast(RCRef).lexical();

        // The top-level scope is searched through the ancestors below, not
        // lexically, unless the code reopened `Object` itself.
        var scope: ?*RCRef = innermost;
        while (scope) |s| : (scope = s.outer()) {
            if (s.outer() == null and s.crefClass() == self.cObject) break;
            if (self.constHitIn(s.crefClass(), id)) |hit| return hit;
        }

        const klass = innermost.crefClass();
        if (self.ancestorConstGet(klass, id)) |hit| return hit;
        if (klass.isModule()) return self.ancestorConstGet(self.cObject, id);
        return null;
    }

    pub fn crefConstDefined(self: *const Runtime, cref: Value, id: SymbolId) bool {
        return self.crefConstGet(cref, id) != null;
    }

    /// `owner::Name`, which reaches ancestors but not a top-level constant through
    /// `Object` unless `owner` is `Object`.
    pub fn scopedConstGet(self: *const Runtime, owner: Value, id: SymbolId) ?ConstHit {
        const hit = self.ancestorConstGet(owner, id) orelse return null;
        if (hit.owner == self.cObject and owner != self.cObject) return null;
        return hit;
    }

    /// `id` in `owner` or any of its ancestors, `Object` included.
    pub fn ancestorConstGet(self: *const Runtime, owner: Value, id: SymbolId) ?ConstHit {
        if (self.constHitIn(owner.resolveIClass(), id)) |hit| return hit;

        // `.super`, not `superclassOf`: that one skips iclasses, which would walk
        // straight past every module `owner` includes.
        var klass = owner.cast(RClass).getSuper();
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).getSuper()) {
            if (self.constHitIn(klass.resolveIClass(), id)) |hit| return hit;
        }

        return null;
    }

    pub fn scopedConstDefined(self: *const Runtime, owner: Value, id: SymbolId) bool {
        if (self.scopedConstGet(owner, id)) |hit| return !hit.private;
        return false;
    }

    /// `A::B::C` as written in source: the first name looked up from `from` (a cref
    /// or a class), the rest scoped. A leading `::` starts at `Object`. Interning can
    /// allocate, so `path` must not live in the object heap.
    pub fn constLookupPath(self: *Runtime, from: Value, path: []const u8) Error!Value {
        const scope = self.newScope();
        defer scope.release();
        const rooted = std.mem.startsWith(u8, path, "::");
        const owner = scope.holdRef(if (rooted) self.cObject else from);
        var names = std.mem.splitSequence(u8, if (rooted) path[2..] else path, "::");
        while (names.next()) |name| {
            const id = try self.intern(name);
            owner.set(try self.constLookup(owner.get(), id, null));
        }
        return owner.get();
    }

    pub fn constLookup(self: *Runtime, owner_in: Value, id: SymbolId, caller_pc: ?usize) Error!Value {
        return self.constLookupInner(owner_in, id, caller_pc, null);
    }

    pub fn constLookupCached(self: *Runtime, owner_in: Value, id: SymbolId, caller_pc: ?usize, cacheable: *bool) Error!Value {
        return self.constLookupInner(owner_in, id, caller_pc, cacheable);
    }

    fn constLookupInner(self: *Runtime, owner_in: Value, id: SymbolId, caller_pc: ?usize, cacheable: ?*bool) Error!Value {
        const scope = self.newScope();
        defer scope.release();
        const owner = scope.holdRef(owner_in);

        while (true) {
            const is_scoped = !owner.get().isCref();
            const found = if (!is_scoped)
                self.crefConstGet(owner.get(), id)
            else if (owner.get().isClass() or owner.get().isModule())
                self.scopedConstGet(owner.get(), id)
            else
                // Only a `::` path can land here; a bare constant's operand is always
                // the cref. Naming the receiver's class rather than inspecting it, which
                // would mean a dispatch from inside the interpreter's arm.
                return self.raisef(self.eTypeError, "resolving ::{s}: expected a class/module, got {s}", .{
                    self.shared.symbols.nameOf(id),
                    self.nameOfClassOf(owner.get()),
                });

            const hit = found orelse {
                if (cacheable) |c| c.* = false;
                return self.constMissing(owner.get(), id, Value.qnil);
            };
            if (is_scoped and hit.private) {
                if (cacheable) |c| c.* = false;
                return self.constMissing(owner.get(), id, hit.owner);
            }
            if (hit.value != Value.absent) {
                const hit_owner = scope.holdRef(hit.owner);
                const val = scope.holdRef(try self.checkConstRead(hit.owner, id, hit.value));
                if (hit.deprecated) {
                    if (cacheable) |c| c.* = false;
                    try self.warnDeprecatedConst(hit_owner.get(), id, caller_pc);
                } else if (cacheable) |c| {
                    c.* = true;
                }
                return val.get();
            }
            // A settled load bound the constant or dropped the entry, so the next pass
            // makes progress.
            if (caller_pc) |pc| self.ec().pc = pc;
            if (!try self.autoloadConst(hit.owner, id)) {
                if (cacheable) |c| c.* = false;
                return self.constMissing(owner.get(), id, Value.qnil);
            }
        }
    }

    /// A lookup of `id` through `owner` found nothing: ask `const_missing`, on the
    /// innermost lexical class for a bare name, or the module a `::` path names.
    fn constMissing(self: *Runtime, owner: Value, id: SymbolId, private_ref: Value) Error!Value {
        const scope = self.newScope();
        defer scope.release();
        // Held across the intern, which can allocate.
        const target = scope.holdRef(if (owner.isCref()) owner.cast(RCRef).lexical().crefClass() else owner);
        const ref = scope.holdRef(private_ref);
        const name = try self.intern("const_missing");
        // On the thread's own context: a `const_missing` that parks before its
        // `super` must not see another thread's miss.
        self.vm.ec.private_const_ref = ref.get();
        defer self.vm.ec.private_const_ref = .qnil;
        return self.funcall(target.get(), name, &.{self.id2sym(id)});
    }

    const AutoloadState = union(enum) {
        /// Using the constant loads the file, or waits for the thread that is.
        pending,
        /// This thread is loading the file, or it was loaded and never defined the
        /// constant. Either way there's no such constant.
        over,
        /// The same, but by an autoload, and these are the constants it has assigned.
        loading: Value,
    };

    /// What the autoload in `owner`'s slot for `id` means to this thread.
    fn autoloadState(self: *const Runtime, owner: Value, id: SymbolId) AutoloadState {
        if (!self.loading.isHeapObject()) return .pending;
        const feature = RClass.autoloadFeature(self, owner, id) orelse return .pending;
        const load = @import("load.zig");
        var name_buf: [std.fs.max_path_bytes * 2]u8 = undefined;
        const name = if (feature.isString()) load.shortestForm(feature.cast(RString).slice(), &name_buf) else "";
        var it = self.loading.cast(RHash).iterator();
        while (it.next() catch null) |file| {
            if (file.value != self.current_thread) continue;
            if (feature.isFixnum() or file.key.isFixnum()) {
                if (feature == file.key) return .over;
                continue;
            }
            const list = self.autoloadList(file.key);
            // `$LOAD_PATH` or the working directory may have changed since the autoload
            // started, so its own feature is matched by name.
            const same = if (list) |l| std.mem.eql(u8, l.cast(RArray).at(0).cast(RString).slice(), feature.cast(RString).slice()) else false;
            if (!same and !load.isFeature(self, name, file.key.cast(RString).slice())) continue;
            return if (list) |l| .{ .loading = l } else .over;
        }
        if (feature.isString() and load.isLoaded(self, name)) return .over;
        return .pending;
    }

    fn autoloadList(self: *const Runtime, path: Value) ?Value {
        var it = self.autoloading.cast(RHash).iterator();
        while (it.next() catch null) |file| {
            if (std.mem.eql(u8, file.key.cast(RString).slice(), path.cast(RString).slice())) return file.value;
        }
        return null;
    }

    /// Where a constant goes that this thread assigns while an autoload of it runs.
    pub fn autoloadedHere(self: *const Runtime, owner: Value, id: SymbolId) ?Value {
        return switch (self.autoloadState(owner, id)) {
            .loading => |list| list,
            else => null,
        };
    }

    /// `Primitive.rb_loading_tables(loading, autoloading)`
    pub fn primitiveLoadingTables(self: *Runtime, loading: Value, autoloading: Value) Error!Value {
        self.loading = loading;
        self.autoloading = autoloading;
        self.load_path = self.globalGet(.@"$LOAD_PATH");
        self.loaded_features = self.globalGet(.@"$LOADED_FEATURES");
        return .qnil;
    }

    /// The constant `id` in `base` itself, loaded first if it has to be, or null.
    pub fn ownConst(self: *Runtime, base: Value, id: SymbolId) Error!?Value {
        const scope = self.newScope();
        defer scope.release();
        const held = scope.holdRef(base);
        while (true) {
            const hit = self.constHitIn(held.get(), id) orelse return null;
            if (hit.value != Value.absent) return hit.value;
            if (!try self.autoloadConst(held.get(), id)) return null;
        }
    }

    /// Run the pending autoload for `id` on `owner`. true when that settled it: the
    /// constant is bound, or the finished file didn't define it and the entry is gone.
    /// false while this thread is partway through loading the file itself; the entry
    /// stays so other threads wait on the load instead of missing the constant.
    pub fn autoloadConst(self: *Runtime, owner_in: Value, id: SymbolId) Error!bool {
        const scope = self.newScope();
        defer scope.release();
        const owner = scope.holdRef(owner_in);
        const pc = self.ec().pc;
        defer self.ec().pc = pc;
        if (self.ractor_id != 0) {
            const on_main = try self.intern("__on_main");
            const kind = try self.intern("autoload");
            const settled = try self.funcall(self.cRactor, on_main, &.{ self.id2sym(kind), owner.get(), self.id2sym(id) });
            return settled.isTruthy();
        }

        const table = owner.get().readIvarInternal(self, .__autoload__);
        if (table.isHeapObject()) {
            const entry = scope.holdRef(try RHash.aref(self, table, self.id2sym(id)));
            if (entry.get().isString()) {
                const run_id = try self.intern("run_autoload");
                const loader = self.lookupConstant("RubyVM::FeatureLoader").?;
                const settled = try self.funcall(loader, run_id, &.{entry.get()});
                if (!settled.isTruthy()) return false;
            } else if (entry.get().isFixnum()) {
                const run_id = try self.intern("run_lazy_builtin");
                const loader = self.lookupConstant("RubyVM::FeatureLoader").?;
                const settled = try self.funcall(loader, run_id, &.{entry.get()});
                if (!settled.isTruthy()) return false;
            }
        }

        if (owner.get().cast(RClass).isAutoload(id)) {
            self.ec().pc = pc;
            if (table.isHeapObject()) try self.warnAutoloadMissed(owner.get(), id);
            owner.get().cast(RClass).removeAutoloadPlaceholder(self.heap, id);
        }
        self.invalidateConst(id);
        return true;
    }

    fn warnAutoloadMissed(self: *Runtime, owner: Value, id: SymbolId) Error!void {
        if (!self.globalGet(try self.intern("$VERBOSE")).isTruthy()) return;
        const scope = self.newScope();
        defer scope.release();
        const mod = scope.holdRef(owner);
        const feature = RClass.autoloadFeature(self, mod.get(), id) orelse return;
        if (!feature.isString()) return;
        var buf: [128]u8 = undefined;
        const at_top = mod.get() == self.cObject;
        const message = try std.fmt.allocPrint(self.mem, "Expected {s} to define {s}{s}{s} but it didn't", .{
            feature.cast(RString).slice(),
            if (at_top) "" else mod.get().cast(RClass).class2name(&buf),
            if (at_top) "" else "::",
            self.id2name(id),
        });
        defer self.mem.free(message);
        try self.warnAtCaller(message);
    }

    /// `Primitive.rb_autoload_load(mod, name)`: `autoloadConst` on the main Ractor for
    /// another one.
    pub fn primitiveAutoloadLoad(self: *Runtime, mod: Value, name: Value) Error!Value {
        const id = name.trySymbolId() orelse return Value.qfalse;
        return Value.fromBool(try self.autoloadConst(mod, id));
    }

    pub fn crefConstSet(self: *Runtime, cref: Value, id: SymbolId, val: Value) !void {
        const scope = self.newScope();
        defer scope.release();
        const cr = scope.holdRef(cref);
        const v = scope.holdRef(val);
        const target = try cr.get().cast(RCRef).lexical().definitionTarget(self);
        try self.constSet(target, id, v.get());
    }

    pub fn constAssign(self: *Runtime, owner: Value, id: SymbolId, val_in: Value, caller_pc: ?usize, setter: ConstSetter) Error!void {
        const scope = self.newScope();
        defer scope.release();
        const val = scope.holdRef(val_in);
        const target = scope.holdRef(if (owner.isCref())
            try owner.cast(RCRef).lexical().definitionTarget(self)
        else if (owner.isClass() or owner.isModule())
            owner
        else
            return self.raisef(self.eTypeError, "assigning ::{s}: expected a class/module, got {s}", .{
                self.shared.symbols.nameOf(id),
                self.nameOfClassOf(owner),
            }));
        if (target.get().isFrozen()) return self.raiseFrozen(target.get());
        try self.checkConstRebindable(target.get(), id);
        if (!self.booting) if (target.get().cast(RClass).constLookupEntry(id)) |entry| if (entry.value != Value.absent) {
            var buf: [128]u8 = undefined;
            const message = if (target.get() == self.cObject)
                try std.fmt.allocPrint(self.mem, "already initialized constant {s}", .{self.id2name(id)})
            else
                try std.fmt.allocPrint(self.mem, "already initialized constant {s}::{s}", .{ target.get().cast(RClass).class2name(&buf), self.id2name(id) });
            defer self.mem.free(message);
            const saved_pc = self.ec().pc;
            if (caller_pc) |pc| self.ec().pc = pc;
            defer self.ec().pc = saved_pc;
            const previous = target.get().cast(RClass).constLocation(id);
            try self.warnAtCaller(message);
            if (previous) |loc| {
                const was = try std.fmt.allocPrint(self.mem, "previous definition of {s} was here", .{self.id2name(id)});
                defer self.mem.free(was);
                try self.warn(self.id2name(loc.path), loc.line, was);
            }
        };
        try self.constSet(target.get(), id, val.get());

        const saved_pc = self.ec().pc;
        if (caller_pc) |pc| self.ec().pc = pc;
        defer self.ec().pc = saved_pc;
        try self.constAdded(target.get(), id, setter);
    }

    fn checkConstRebindable(self: *Runtime, target: Value, id: SymbolId) Error!void {
        if (self.booting or self.relaxed or target != self.cObject) return;
        const existing = self.cObject.cast(RClass).constGet(id) orelse return;
        if (!(existing.isClass() or existing.isModule()) or !existing.cast(RClass).builtin) return;
        return self.raisef(self.eRuntimeError, "can't reassign builtin constant {s} (set ZRUBY_RELAXED=1 to allow)", .{self.shared.symbols.nameOf(id)});
    }

    pub fn defineMethod(self: *Runtime, class: Value, name: []const u8, comptime f: anytype) !void {
        const w = comptime nativeWrap(f);
        return self.defineMethodRawWithVisi(class, name, w.func, w.arity, .public);
    }

    pub fn defineFrozenMethod(self: *Runtime, class: Value, name: []const u8, comptime f: anytype) !void {
        const w = comptime nativeWrap(f);
        return self.defineMethodRawWithVisiAndLock(class, name, w.func, w.arity, .public, .frozen);
    }

    pub fn definePrivateMethod(self: *Runtime, class: Value, name: []const u8, comptime f: anytype) !void {
        const w = comptime nativeWrap(f);
        return self.defineMethodRawWithVisi(class, name, w.func, w.arity, .private);
    }

    pub fn definePrivateFrozenMethod(self: *Runtime, class: Value, name: []const u8, comptime f: anytype) !void {
        const w = comptime nativeWrap(f);
        return self.defineMethodRawWithVisiAndLock(class, name, w.func, w.arity, .private, .frozen);
    }

    pub fn defineSingletonMethod(self: *Runtime, class: Value, name: []const u8, comptime f: anytype) !void {
        const meta = try self.singletonClassOf(class);
        return try self.defineMethod(meta, name, f);
    }

    pub fn defineSingletonFrozenMethod(self: *Runtime, class: Value, name: []const u8, comptime f: anytype) !void {
        const meta = try self.singletonClassOf(class);
        return try self.defineFrozenMethod(meta, name, f);
    }

    fn defineMethodRaw(self: *Runtime, class: Value, name: []const u8, func: NativeFn, arity: i32) !void {
        return self.defineMethodRawWithVisi(class, name, func, arity, .public);
    }

    fn defineMethodRawWithVisi(self: *Runtime, class: Value, name: []const u8, func: NativeFn, arity: i32, visibility: RMethod.Visibility) !void {
        return self.defineMethodRawWithVisiAndLock(class, name, func, arity, visibility, .none);
    }

    fn defineMethodRawWithVisiAndLock(self: *Runtime, class: Value, name: []const u8, func: NativeFn, arity: i32, visibility: RMethod.Visibility, lock: Lock) !void {
        const scope = self.newScope();
        defer scope.release();
        // Interning may allocate. Keep the receiver current before it does: callers
        // commonly obtain `class` from an allocation such as `singletonClassOf`.
        const cls = scope.holdRef(class);
        const id = try self.intern(name);
        try self.defineEntry(cls.get(), id, .{ .native = .{ .func = @intFromPtr(func), .arity = arity, .lock = lock } }, visibility);
    }

    /// CRuby's limit on a C method's arity: -1 and -2 take any number of
    /// arguments, and zruby_call_c_func has a case for each fixed count up to 15.
    pub fn checkCExtArity(self: *Runtime, arity: i32) !void {
        if (arity < -2 or arity > 15) {
            return self.raisef(self.eArgumentError, "arity out of range: {d} for -2..15", .{arity});
        }
    }

    pub fn defineCExtMethod(self: *Runtime, class: Value, name: []const u8, func: usize, arity: i32, visibility: RMethod.Visibility) !void {
        try self.checkCExtArity(arity);
        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const id = try self.intern(name);
        try self.defineEntry(cls.get(), id, .{ .cext = .{ .func = func, .arity = arity } }, visibility);
    }

    /// Register a frame-special method (`RMethodDef.initFrameSpecial`) on `class`.
    pub fn defineFrameSpecialMethod(self: *Runtime, class: Value, name: []const u8, kind: RMethodDef.Kind, arity: i32) !void {
        const id = try self.intern(name);
        try self.defineEntry(class, id, .{ .frame_special = .{ .kind = kind, .arity = arity } }, .private);
    }

    pub fn defineFrameSpecialFrozenMethod(self: *Runtime, class: Value, name: []const u8, kind: RMethodDef.Kind, arity: i32) !void {
        const id = try self.intern(name);
        try self.defineEntry(class, id, .{ .frame_special = .{ .kind = kind, .arity = arity, .lock = .frozen } }, .private);
    }

    /// Which body `defineEntry` should build. A tagged union rather than four
    /// near-identical define paths, so the hold discipline the split needs — two
    /// allocations where there used to be one — lives in exactly one place.
    pub const DefSpec = union(enum) {
        native: struct { func: usize, arity: i32, lock: Lock = .none },
        cext: struct { func: usize, arity: i32 },
        iseq: struct { iseq: Value, cref: Value },
        block: struct { iseq: Value, cref: Value, ep: Value, block: Value, ractor: u32 },
        frame_special: struct { kind: RMethodDef.Kind, arity: i32, lock: Lock = .none },
        ivar_access: struct { kind: RMethodDef.Kind, ivar: SymbolId },
        struct_access: struct { kind: RMethodDef.Kind, index: u32 },
        zsuper,
        existing: struct { def: Value, lock: Lock = .none, module_alias: bool = false },
    };

    /// Build a body and the entry that names it, and install the entry on `class`.
    /// Every reference the caller handed in is held: the def allocation can move the
    /// class, the entry allocation can move the def, and the table insert can move
    /// the entry.
    pub fn defineEntry(self: *Runtime, class: Value, id: SymbolId, spec: DefSpec, requested: RMethod.Visibility) !void {
        const visibility: RMethod.Visibility = if (spec == .zsuper or class.cast(RClass).attached != Value.absent)
            requested
        else switch (id) {
            .initialize, .initialize_copy, .initialize_clone, .initialize_dup, .@"respond_to_missing?" => .private,
            else => requested,
        };
        // A visibility change keeps the body, and natives are only defined from Zig.
        switch (spec) {
            .zsuper, .native, .cext, .frame_special => {},
            // A `def` gets its signature only after it is defined.
            else => try self.checkRedefinable(class, id, if (spec == .existing) spec.existing.def else null),
        }

        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const def = scope.holdRef(switch (spec) {
            .native => |n| try RMethodDef.initNative(self, n.func, n.arity, id),
            .cext => |c| try RMethodDef.initCExt(self, c.func, c.arity, id),
            .iseq => |i| try RMethodDef.initISeq(self, i.iseq, i.cref, id),
            .block => |i| try RMethodDef.initISeqBlock(self, i.iseq, i.cref, i.ep, i.block, i.ractor, id),
            .frame_special => |f| try RMethodDef.initFrameSpecial(self, f.kind, f.arity, id),
            .ivar_access => |a| try RMethodDef.initIvarAccess(self, a.kind, a.ivar, id),
            .struct_access => |a| try RMethodDef.initStructAccess(self, a.kind, a.index, id),
            .zsuper => try RMethodDef.initZSuper(self, id),
            .existing => |e| e.def,
        });
        if (spec != .existing) {
            self.heap.writeRef(def.get(), &def.get().cast(RMethodDef).original_owner, cls.get());
        }
        if (self.booting) switch (spec) {
            .existing, .zsuper => {},
            else => try self.attachBuiltinSignatures(cls.get(), id, def.get()),
        };
        const entry = scope.holdRef(try RMethod.init(self, def.get(), cls.get(), id, visibility, self.booting));
        entry.get().cast(RMethod).lock = switch (spec) {
            .iseq => def.get().cast(RMethodDef).iseq().cast(RISeq).lock,
            .native => |n| n.lock,
            .frame_special => |f| f.lock,
            .existing => |e| e.lock,
            else => .none,
        };
        // However it is made, a method of a final class is final. A visibility
        // change's entry only points at the method above.
        if (cls.get().cast(RClass).final and spec != .zsuper and !self.relaxed) entry.get().cast(RMethod).lock = .final;

        if (spec == .existing) entry.get().cast(RMethod).module_alias = spec.existing.module_alias;

        const warn_perf_redef = !self.booting and self.relaxed and switch (spec) {
            .zsuper, .native, .cext, .frame_special => false,
            else => if (self.findInstanceMethod(cls.get(), id)) |existing|
                self.redefinitionError(cls.get(), cls.get(), existing, if (spec == .existing) spec.existing.def else null) != null
            else
                false,
        };

        try self.methodTableSet(cls.get(), id, entry.get());
        try self.shared.coverage.methodDefined(self, entry.get().cast(RMethod));

        if (warn_perf_redef and self.mWarning != Value.absent and self.globalGet(.@"$VERBOSE") != Value.qnil) {
            const cat = Value.fromSymbolId(try self.intern("performance"));
            if ((try self.callRuby(self.mWarning, "[]", &.{cat})).isTruthy()) {
                var obuf: [128]u8 = undefined;
                const owner_name = cls.get().cast(RClass).class2name(&obuf);
                const method_name = self.id2name(id);
                const msg = try std.fmt.allocPrint(self.mem, "Redefining '{s}#{s}' disables interpreter and JIT optimizations", .{ owner_name, method_name });
                defer self.mem.free(msg);
                try self.emitCategoryWarning(cat, msg);
            }
        }

        // A final method can't land above something that already overrides it.
        const made = entry.get().cast(RMethod);
        if (made.lock == .final and !self.booting and !self.relaxed) {
            if (self.definerBelow(cls.get().cast(RClass).getSuper(), cls.get(), entry.get())) |definer| {
                made.lock = .none;
                return self.raiseRedefinitionError(.{ .kind = .final, .class = definer, .method = entry.get() });
            }
        }
        return self.methodHook(cls.get(), .added, id);
    }

    /// A builtin's overloads, from the table its annotations were compiled into. A
    /// builtin with none is recorded for `checkBuiltinSignatures`. A class with no
    /// name yet, like a `Struct.new` before its constant is set, is tried again then.
    fn attachBuiltinSignatures(self: *Runtime, class: Value, id: SymbolId, def: Value) !void {
        if (self.signatureKey(class, id)) |key| return self.attachSignatureRows(key, def);
        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const d = scope.holdRef(def);
        if (!self.pending_signatures.isHeapObject()) self.pending_signatures = try self.newArray(0);
        // Read back after each push, which can move them.
        try self.pending_signatures.cast(RArray).push(self, cls.get());
        try self.pending_signatures.cast(RArray).push(self, self.id2sym(id));
        try self.pending_signatures.cast(RArray).push(self, d.get());
    }

    fn attachSignatureRows(self: *Runtime, key: signature.Key, def: Value) !void {
        if (method_mod.builtinSignatures(key)) |rows| {
            def.cast(RMethodDef).method_type = rows;
            return;
        }
        try self.unsigned_builtins.append(self.mem, try std.fmt.allocPrint(self.mem, "{s}{s}{s}", .{ key.class, if (key.singleton) "." else "#", key.method }));
    }

    /// What `rbs_signatures` calls method `id` of `class`, or null while `class` has
    /// no name. A plain object's singleton is named for the constant holding it, like
    /// `ENV`, and the top-level object's is `main`.
    fn signatureKey(self: *Runtime, class: Value, id: SymbolId) ?signature.Key {
        const attached = class.cast(RClass).attached;
        const singleton = attached != Value.absent;
        const name = if (!singleton)
            classpath(class)
        else if (attached.isClass() or attached.isModule())
            classpath(attached)
        else if (attached == self.top_self)
            "main"
        else
            self.objectConstantName(attached);
        return .{ .class = name orelse return null, .method = self.shared.symbols.nameOf(id), .singleton = singleton };
    }

    /// A temporary name counts, since `ARGF.class` only ever has one.
    fn classpath(class: Value) ?[]const u8 {
        const path = class.cast(RClass).classpath;
        return if (path.isString()) path.cast(RString).slice() else null;
    }

    fn objectConstantName(self: *Runtime, v: Value) ?[]const u8 {
        const table = self.cObject.cast(RClass).constTable();
        if (!table.isHeapObject()) return null;
        var it = table.cast(IdTable).iterator();
        while (it.next()) |slot| if (slot.value.* == v) return self.shared.symbols.nameOf(slot.key);
        return null;
    }

    /// Every builtin method has a signature. Run when booting or loading a lazy
    /// builtin ends, and fails listing the ones that don't.
    pub fn checkBuiltinSignatures(self: *Runtime) !void {
        if (self.pending_signatures.isHeapObject()) {
            const pending = self.pending_signatures.cast(RArray).slice();
            var i: usize = 0;
            while (i < pending.len) : (i += 3) {
                const id = pending[i + 1].toSymbolId();
                const key = self.signatureKey(pending[i], id) orelse
                    signature.Key{ .class = "(anonymous)", .method = self.shared.symbols.nameOf(id), .singleton = pending[i].cast(RClass).attached != Value.absent };
                try self.attachSignatureRows(key, pending[i + 2]);
            }
            self.pending_signatures = Value.absent;
        }
        if (self.unsigned_builtins.items.len == 0) return;
        for (self.unsigned_builtins.items) |m| std.debug.print("no RBS signature: {s}\n", .{m});
        std.debug.panic("{d} builtin methods have no RBS signature", .{self.unsigned_builtins.items.len});
    }

    /// The compiler finds a builtin call's signature through the ancestors it was
    /// built with, `type_lattice.exact_ancestors`. Run when booting ends.
    pub fn checkExactAncestors(self: *Runtime) !void {
        const fields = .{ "cInteger", "cFloat", "cSymbol", "cNilClass", "cTrueClass", "cFalseClass", "cString", "cArray", "cHash", "cRegexp", "cRange", "cFrozenCore" };
        inline for (fields) |field| {
            const ancestors = try RClass.modAncestors(self, @field(self, field));
            const class = @field(self, field).cast(RClass).permanentName().?;
            const want = type_lattice.exact_ancestors.get(class) orelse std.debug.panic("type_lattice.exact_ancestors has no {s}", .{class});
            const got = ancestors.cast(RArray).slice();
            const same = got.len == want.len and for (got, want) |m, w| {
                if (!std.mem.eql(u8, m.cast(RClass).permanentName() orelse "", w)) break false;
            } else true;
            if (!same) {
                for (got) |m| std.debug.print("  {s}\n", .{m.cast(RClass).permanentName() orelse "(anonymous)"});
                std.debug.panic("{s}'s ancestors aren't the ones type_lattice.exact_ancestors lists", .{class});
            }
        }
    }

    const MethodHook = enum { added, removed, undefined };

    /// `method_added` and friends on `class`, or the `singleton_method_` one on
    /// the object a singleton class belongs to. The defaults do nothing, so they
    /// aren't called.
    fn methodHook(self: *Runtime, class: Value, hook: MethodHook, id: SymbolId) Error!void {
        if (self.booting) return;
        const attached = class.cast(RClass).attached;
        const singleton = attached != Value.absent;
        const recv = if (singleton) attached else class;
        const hook_id: SymbolId = switch (hook) {
            .added => if (singleton) .singleton_method_added else .method_added,
            .removed => if (singleton) .singleton_method_removed else .method_removed,
            .undefined => if (singleton) .singleton_method_undefined else .method_undefined,
        };
        if (self.findMethod(recv, hook_id)) |m| {
            const entry = m.cast(RMethod);
            if (entry.builtin and (entry.owner == self.cModule or entry.owner == self.cBasicObject)) return;
        }
        _ = try self.funcall(recv, hook_id, &.{self.id2sym(id)});
    }

    /// What set a constant: code running in the innermost frame, or a method it called,
    /// whose own internal frames are not the location. `at` is a statement whose line the
    /// compiler already worked out.
    pub const ConstSetter = union(enum) { statement, call, at: RClass.ConstLocation };

    /// Records where a constant that is already set was set, then calls `const_added` on
    /// `mod`. The default does nothing, so it isn't called.
    pub fn constAdded(self: *Runtime, mod_in: Value, id: SymbolId, setter: ConstSetter) Error!void {
        if (self.booting) return;
        const scope = self.newScope();
        defer scope.release();
        const held = scope.holdRef(mod_in);
        const at = try self.constLocationHere(setter);
        if (self.autoloadedHere(held.get(), id)) |list|
            try RClass.setHeldLocation(self, list, held.get(), id, at)
        else
            try held.get().cast(RClass).setConstLocation(self, id, at);
        const mod = held.get();
        if (self.findMethod(mod, .const_added)) |m| {
            const entry = m.cast(RMethod);
            if (entry.builtin and entry.owner == self.cModule) return;
        }
        _ = try self.funcall(mod, .const_added, &.{self.id2sym(id)});
    }

    fn constLocationHere(self: *Runtime, setter: ConstSetter) !?RClass.ConstLocation {
        const at: RClass.ConstLocation = switch (setter) {
            .at => |loc| loc,
            .statement, .call => blk: {
                const frame = try if (setter == .call)
                    interp.innermostFrame(self.mem, self.ec(), self, isUserPath)
                else
                    interp.innermostFrame(self.mem, self.ec(), self, anyFrame);
                const f = frame orelse return null;
                break :blk .{ .path = f.path orelse return null, .line = std.math.lossyCast(u29, f.line orelse 0) };
            },
        };
        if (self.shared.symbols.nameOf(at.path).len == 0 or !isUserPath(self, at.path)) return null;
        return at;
    }

    fn anyFrame(_: *Runtime, _: SymbolId) bool {
        return true;
    }

    fn isUserPath(self: *Runtime, path: SymbolId) bool {
        return !std.mem.startsWith(u8, self.id2name(path), "<internal:");
    }

    const RedefinitionError = struct {
        kind: enum { frozen, final, shadow, signature },
        class: Value,
        method: Value,
        /// The module whose method would do the shadowing, when it isn't `class`'s own.
        via: ?Value = null,
    };

    /// Why `class` may not shadow `existing`, which a lookup from `chain` found, with
    /// the method body `def`. Null is a body with no signature yet, or none at all.
    fn redefinitionError(self: *Runtime, class: Value, chain: Value, existing: Value, def: ?Value) ?RedefinitionError {
        if (self.overridableEntry(class, chain, existing.cast(RMethod).name)) |own| {
            const d = def orelse return .{ .kind = .frozen, .class = class, .method = own };
            return if (self.signatureFits(own, d)) null else .{ .kind = .signature, .class = class, .method = own };
        }
        const m = self.resolveZSuper(chain, existing) orelse existing;
        const entry = m.cast(RMethod);
        const kind: @FieldType(RedefinitionError, "kind") = if (entry.lock == .final)
            .final
        else if (entry.lock == .frozen and entry.owner == class)
            .frozen
        else if ((entry.lock == .frozen or entry.lock == .overridable) and entry.builtin and self.shadowsExact(class, existing))
            .shadow
        else
            return null;
        return .{ .kind = kind, .class = class, .method = m };
    }

    /// The builtin `class` itself defines `id` as, if it's tagged `# @overridable` and
    /// on the way up from `chain`. Looks past any override, so one on top of another
    /// is checked against the builtin too.
    fn overridableEntry(self: *Runtime, class: Value, chain: Value, id: SymbolId) ?Value {
        if (!class.cast(RClass).builtin) return null;
        const shadowed = @atomicLoad(Value, &self.shared.shadowed_builtin_methods, .acquire);
        var k = chain;
        while (k.isHeapObject()) : (k = k.cast(RClass).getSuper()) {
            const mt = RClass.chainMethodTable(k);
            if (!mt.isHeapObject()) continue;
            const m = mt.cast(IdTable).get(id) orelse continue;
            if (!m.isHeapObject() or m.cast(RMethod).owner != class) continue;
            const own = findShadowedBuiltin(shadowed, class, id) orelse m;
            return if (own.cast(RMethod).lock == .overridable) own else null;
        }
        return null;
    }

    fn signatureFits(self: *Runtime, own: Value, def: Value) bool {
        var arena: std.heap.ArenaAllocator = .init(self.mem);
        defer arena.deinit();
        const expected = own.cast(RMethod).body().signatures(arena.allocator()) catch return false;
        const sigs = def.cast(RMethodDef).signatures(arena.allocator()) catch return false;
        return sigs.len > 0 and type_lattice.overrideFits(expected, sigs);
    }

    /// Whether a method `class` defines or includes hides `existing` from a class the
    /// compiler can type a value as exactly. Calls on those are folded and typed by
    /// what boot left them, inherited methods included.
    fn shadowsExact(self: *Runtime, class: Value, existing: Value) bool {
        const id = existing.cast(RMethod).name;
        const exact = [_]Value{ self.cInteger, self.cFloat, self.cSymbol, self.cNilClass, self.cTrueClass, self.cFalseClass, self.cString, self.cArray, self.cHash, self.cRegexp, self.cRange, self.cFrozenCore };
        for (exact) |e| {
            if (self.hidesFrom(e, class, id, existing)) return true;
        }
        // `::String === x` folds to a type test, so these classes keep `Module#===`.
        if (existing.cast(RMethod).owner != self.cModule or !std.mem.eql(u8, self.id2name(id), "===")) return false;
        const tested = [_]Value{ self.cInteger, self.cFloat, self.cSymbol, self.cNilClass, self.cTrueClass, self.cFalseClass, self.cString, self.cArray, self.cHash };
        for (tested) |t| {
            if (self.hidesFrom(self.classOf(t), class, id, existing)) return true;
        }
        return false;
    }

    /// Whether defining `id` in `class` would hide `existing` from instances of `from`.
    fn hidesFrom(self: *Runtime, from: Value, class: Value, id: SymbolId, existing: Value) bool {
        if (self.findInstanceMethod(from, id) != existing) return false;
        var k = from;
        while (k.isHeapObject()) : (k = k.cast(RClass).getSuper()) {
            // Past what `class` would add to: its own method still wins.
            const mt = RClass.chainMethodTable(k);
            if (mt.isHeapObject() and mt.cast(IdTable).get(id) != null) break;
            if (k == class) return true;
        }
        return false;
    }

    pub fn checkRedefinable(self: *Runtime, class: Value, id: SymbolId, def: ?Value) Error!void {
        if (self.booting or self.relaxed) return;
        if (self.findInstanceMethod(class, id)) |existing| {
            if (self.redefinitionError(class, class, existing, def)) |r| return self.raiseRedefinitionError(r);
        }
        if (class.cast(RClass).is_refinement and class.cast(RClass).refined_class.isHeapObject()) {
            const target = class.cast(RClass).refined_class;
            if (self.findInstanceMethod(target, id)) |existing| {
                if (self.redefinitionError(target, target, existing, def)) |r| return self.raiseRedefinitionError(r);
            }
        }
        // A module's method also lands just above each iclass made for it.
        const includers = class.cast(RClass).weakList("includers");
        if (!includers.isHeapObject()) return;
        for (includers.cast(WeakList).slots()) |ic| {
            if (!ic.isHeapObject()) continue;
            const above = ic.cast(RClass).getSuper();
            const existing = self.findInstanceMethod(above, id) orelse continue;
            if (self.redefinitionError(ic.cast(RClass).attached, above, existing, def)) |err| {
                var e = err;
                e.via = class;
                return self.raiseRedefinitionError(e);
            }
        }
    }

    fn checkIncludable(self: *Runtime, class: Value, mod: Value, above: Value) Error!void {
        if (self.booting or self.relaxed) return;
        const Shadow = struct {
            rt: *Runtime,
            class: Value,
            above: Value,
            table: *IdTable,
            hit: ?RedefinitionError = null,

            fn visit(ctx: *@This(), id: SymbolId) void {
                if (ctx.hit != null) return;
                const entry = ctx.table.get(id).?;
                const def = if (entry.isHeapObject()) entry.cast(RMethod).def else null;
                if (ctx.rt.findInstanceMethod(ctx.above, id)) |existing| {
                    if (ctx.rt.redefinitionError(ctx.class, ctx.above, existing, def)) |err| {
                        ctx.hit = err;
                        return;
                    }
                }
                const includers = ctx.class.cast(RClass).weakList("includers");
                if (!includers.isHeapObject()) return;
                for (includers.cast(WeakList).slots()) |ic| {
                    if (!ic.isHeapObject()) continue;
                    const ic_above = if (ctx.above == ctx.class) ic else ic.cast(RClass).getSuper();
                    const existing = ctx.rt.findInstanceMethod(ic_above, id) orelse continue;
                    if (ctx.rt.redefinitionError(ic.cast(RClass).attached, ic_above, existing, def)) |err| {
                        ctx.hit = err;
                        return;
                    }
                }
            }
        };
        // A final method landing above `class` is overridden by whatever already
        // defines its name at or below it.
        const Final = struct {
            rt: *Runtime,
            class: Value,
            stop: Value,
            hit: ?RedefinitionError = null,

            fn visit(ctx: *@This(), slot: *Value) void {
                if (ctx.hit != null) return;
                const entry = slot.cast(RMethod);
                if (entry.lock != .final) return;
                const definer = ctx.rt.definerBelow(ctx.stop, ctx.class, slot.*) orelse return;
                ctx.hit = .{ .kind = .final, .class = definer, .method = slot.* };
            }
        };
        var cursor = mod;
        while (cursor.isHeapObject()) : (cursor = cursor.cast(RClass).getSuper()) {
            // Already there, so `includeModule` leaves it where it is.
            if (chainHas(class, cursor.resolveIClass())) continue;
            const mt = RClass.chainMethodTable(cursor);
            if (!mt.isHeapObject()) continue;
            var shadow: Shadow = .{ .rt = self, .class = class, .above = above, .table = mt.cast(IdTable) };
            mt.cast(IdTable).forEachKey(&shadow, Shadow.visit);
            if (shadow.hit) |err| {
                var e = err;
                e.via = cursor.resolveIClass();
                return self.raiseRedefinitionError(e);
            }
            var final: Final = .{ .rt = self, .class = class, .stop = above };
            mt.cast(IdTable).forEachRef(&final, Final.visit);
            if (final.hit) |err| return self.raiseRedefinitionError(err);
        }
    }

    /// The class, at or below `class`, whose own chain defines `entry`'s name before
    /// reaching `stop`: `class` itself, an iclass under it, or a subclass/includer's.
    /// `entry` itself doesn't count, where a subclass already includes its module.
    fn definerBelow(self: *Runtime, stop: Value, class: Value, entry: Value) ?Value {
        const id = entry.cast(RMethod).name;
        var at = class;
        while (at.isHeapObject() and at != stop) : (at = at.cast(RClass).getSuper()) {
            const mt = RClass.chainMethodTable(at);
            if (!mt.isHeapObject()) continue;
            const found = mt.cast(IdTable).get(id) orelse continue;
            if (found != entry) return class;
        }
        const subs = class.cast(RClass).weakList("subclasses");
        if (subs.isHeapObject()) {
            for (subs.cast(WeakList).slots()) |sub| {
                if (!sub.isHeapObject()) continue;
                if (self.definerBelow(stop, sub, entry)) |d| return d;
            }
        }
        const includers = class.cast(RClass).weakList("includers");
        if (includers.isHeapObject()) {
            for (includers.cast(WeakList).slots()) |ic| {
                if (!ic.isHeapObject()) continue;
                const ic_stop = if (stop == class) ic else ic.cast(RClass).getSuper();
                if (self.definerBelow(ic_stop, ic.cast(RClass).attached, entry)) |d| return d;
            }
        }
        return null;
    }

    fn raiseRedefinitionError(self: *Runtime, r: RedefinitionError) Error {
        var cbuf: [128]u8 = undefined;
        var obuf: [128]u8 = undefined;
        var vbuf: [128]u8 = undefined;
        var mbuf: [512]u8 = undefined;
        const entry = r.method.cast(RMethod);
        const class = r.class.cast(RClass).class2name(&cbuf);
        const owner = entry.owner.cast(RClass).class2name(&obuf);
        const name = self.id2name(entry.name);
        const through = if (r.via) |m| m.cast(RClass).class2name(&vbuf) else "";
        const sep = if (r.via != null) " through " else "";
        const msg = switch (r.kind) {
            .frozen => std.fmt.bufPrint(&mbuf, "can't redefine frozen method {s}#{s}{s}{s}", .{ owner, name, sep, through }),
            .signature => std.fmt.bufPrint(&mbuf, "can't redefine {s}#{s}{s}{s} without a matching RBS signature", .{ owner, name, sep, through }),
            .shadow => std.fmt.bufPrint(&mbuf, "can't shadow builtin method {s}#{s} in {s}{s}{s}", .{ owner, name, class, sep, through }),
            .final => if (entry.owner == r.class)
                std.fmt.bufPrint(&mbuf, "can't redefine final method {s}#{s}", .{ owner, name })
            else
                std.fmt.bufPrint(&mbuf, "can't override final method {s}#{s} in {s}{s}{s}", .{ owner, name, class, sep, through }),
        } catch "can't redefine method";
        return self.raiseWith(self.eRuntimeError, msg);
    }

    /// The entry a class body or a top-level program runs under. In no method table:
    /// the frame header needs an entry to reach `cref` through, and this code has no
    /// name and no slot of its own.
    pub fn newFrameEntry(self: *Runtime, iseq: Value, cref: Value) !Value {
        const scope = self.newScope();
        defer scope.release();
        const cr = scope.holdRef(cref);
        const def = scope.holdRef(try RMethodDef.initISeq(self, iseq, cr.get(), RMethod.no_name));
        return RMethod.init(self, def.get(), cr.get().cast(RCRef).crefClass(), RMethod.no_name, .public, self.booting);
    }

    fn fcoreUndefineMethod(rt: *Runtime, _: Value, cref: Value, sym: Value) Error!Value {
        std.debug.assert(sym.isSymbol());
        const target = try cref.cast(RCRef).definitionTarget(rt);
        try rt.undefMethod(target, try rt.symToId(sym));
        return Value.qnil;
    }

    pub fn undefMethod(self: *Runtime, class: Value, id: SymbolId) !void {
        if (class.isFrozen()) return self.raiseFrozen(class);

        const found = self.findInstanceMethod(class, id) orelse
            return self.raiseUndefinedMethod(class, id);
        // A module's visibility-only entry resolves through whatever includes it.
        if (!class.isModule() and self.resolveZSuper(class, found) == null)
            return self.raiseUndefinedMethod(class, id);

        try self.checkRedefinable(class, id, null);
        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        try self.methodTableSet(cls.get(), id, Value.qundef);
        return self.methodHook(cls.get(), .undefined, id);
    }

    /// `remove_method`: drop this class's own entry, so lookup goes on to the
    /// ancestors, unlike `undefMethod`, which blocks them.
    pub fn removeMethod(self: *Runtime, class: Value, id: SymbolId) !void {
        try self.checkClassOwner(class);
        if (class.isFrozen()) return self.raiseFrozen(class);
        const mt = class.cast(RClass).methodTable();
        const own = if (mt.isHeapObject()) mt.cast(IdTable).get(id) else null;
        if (own == null or own.? == .qundef) {
            var buf: [128]u8 = undefined;
            return self.raisef(self.eNameError, "method '{s}' not defined in {s}", .{ self.id2name(id), class.cast(RClass).class2name(&buf) });
        }
        try self.checkRedefinable(class, id, null);
        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        if (!self.booting and cls.get().cast(RClass).builtin and own.?.isHeapObject() and own.?.cast(RMethod).builtin) {
            try self.saveShadowedBuiltin(&self.shared.shadowed_builtin_methods, cls.get(), id, own.?);
        }
        _ = cls.get().cast(RClass).methodTable().cast(IdTable).remove(self.heap, id);
        self.invalidateMethods(cls.get());
        if (id == .initialize) self.recomputeIvarEstimate(cls.get());
        return self.methodHook(cls.get(), .removed, id);
    }

    pub fn aliasMethod(self: *Runtime, class: Value, alias_id: SymbolId, original_id: SymbolId) !void {
        return self.aliasMethodWithLock(class, alias_id, original_id, .none);
    }

    pub fn aliasMethodWithLock(self: *Runtime, class: Value, alias_id: SymbolId, original_id: SymbolId, lock: Lock) !void {
        if (class.isFrozen()) return self.raiseFrozen(class);

        var chain = class;
        const found = self.findInstanceMethod(class, original_id) orelse blk: {
            if (!class.isModule()) return self.raiseUndefinedMethod(class, original_id);
            chain = self.cObject;
            break :blk self.findInstanceMethod(self.cObject, original_id) orelse
                return self.raiseUndefinedMethod(class, original_id);
        };

        // The last delegating entry on the way up decides visibility, matching CRuby:
        // a `public :foo` below a `private :foo` does not carry into the alias.
        var visi: ?RMethod.Visibility = null;
        const orig = self.resolveZSuperVisi(chain, found, &visi) orelse
            return self.raiseUndefinedMethod(class, original_id);

        var inherited: Lock = if (self.booting) orig.cast(RMethod).lock else .none;
        // The compiler only knows a tagged `def` by its own name.
        if (inherited == .overridable) inherited = .frozen;
        const effective = lock.merge(inherited);

        return self.defineEntry(
            class,
            alias_id,
            .{ .existing = .{
                .def = orig.cast(RMethod).def,
                .lock = effective,
                .module_alias = orig.cast(RMethod).module_alias or orig.cast(RMethod).owner.isModule(),
            } },
            visi orelse orig.cast(RMethod).visibility,
        );
    }

    pub fn defineISeqMethod(self: *Runtime, cref: Value, id: SymbolId, is: Value) !void {
        const scope = self.newScope();
        defer scope.release();
        const cr = scope.holdRef(cref);
        const seq = scope.holdRef(is);
        const tgt = scope.holdRef(try cr.get().cast(RCRef).definitionTarget(self));

        if (tgt.get().isFrozen()) return self.raiseFrozen(tgt.get());

        const visibility = cr.get().cast(RCRef).visibility;
        const is_mod_func = cr.get().cast(RCRef).is_module_func;

        // Nested `def` inside a method always resets visibility to public and clears
        // `module_function`, independent of the enclosing scope's visibility.
        const body_cref = scope.holdRef(try RCRef.forMethod(self, cr.get()));

        if (seq.get().cast(RISeq).overload) {
            if (is_mod_func) return self.raisef(self.eRuntimeError, "@overload of {s} can't be a module_function", .{self.id2name(id)});
            return self.attachOverload(tgt.get(), id, seq.get(), body_cref.get());
        }

        try self.defineEntry(
            tgt.get(),
            id,
            .{ .iseq = .{ .iseq = seq.get(), .cref = body_cref.get() } },
            visibility,
        );
        if (is_mod_func) {
            const sclass = scope.holdRef(try self.singletonClassOf(tgt.get()));
            if (sclass.get().isFrozen()) return self.raiseFrozen(sclass.get());
            try self.defineEntry(
                sclass.get(),
                id,
                .{ .iseq = .{ .iseq = seq.get(), .cref = body_cref.get() } },
                .public,
            );
        }
    }

    /// Give the method `class` itself defines as `id` another body, for calls passing
    /// exactly the arguments `iseq` takes.
    fn attachOverload(self: *Runtime, class: Value, id: SymbolId, iseq: Value, cref: Value) !void {
        try self.checkClassOwner(class);
        const given = iseq.cast(RISeq).arity.required;
        const table = class.cast(RClass).methodTable();
        const found = (if (table.isHeapObject()) table.cast(IdTable).get(id) else null) orelse Value.qundef;
        if (!found.isMethod()) return self.raisef(self.eRuntimeError, "@overload of {s} has no method to overload", .{self.id2name(id)});

        const takes = found.cast(RMethod).body().arity();
        const max = takes.maxPositional();
        if (found.cast(RMethod).body().kind == .zsuper or takes.kw_required != 0 or
            given < takes.minPositional() or (max != null and given > max.?))
            return self.raisef(self.eRuntimeError, "{s} doesn't accept the {d} arguments its @overload takes", .{ self.id2name(id), given });
        if (method_mod.overloadFor(found, given) != found)
            return self.raisef(self.eRuntimeError, "{s} has two @overloads that take {d} arguments", .{ self.id2name(id), given });

        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const main = scope.holdRef(found);

        const def = scope.holdRef(try RMethodDef.initISeq(self, iseq, cref, id));
        self.heap.writeRef(def.get(), &def.get().cast(RMethodDef).original_owner, main.get().cast(RMethod).body().original_owner);
        const m = main.get().cast(RMethod);
        const entry = scope.holdRef(try RMethod.init(self, def.get(), m.owner, m.name, m.visibility, m.builtin));
        entry.get().cast(RMethod).lock = main.get().cast(RMethod).lock;

        const old = main.get().cast(RMethod).body().overloads;
        const count = if (old.isHeapObject()) old.cast(RArray).len() else 0;
        const list = scope.holdRef(try self.newArray(count + 1));
        for (0..count) |i| try list.get().cast(RArray).push(self, main.get().cast(RMethod).body().overloads.cast(RArray).slice()[i]);
        try list.get().cast(RArray).push(self, entry.get());
        const main_def = main.get().cast(RMethod).def;
        self.heap.publishRef(main_def, &main_def.cast(RMethodDef).overloads, list.get());
        self.invalidateMethods(cls.get());
    }

    pub fn defineSingletonISeqMethod(self: *Runtime, recv: Value, id: SymbolId, cref: Value, is: Value) !void {
        if (recv.isHeapObject() and recv.isFrozen() and !refusesSingleton(recv)) return self.raiseFrozen(recv);

        const scope = self.newScope();
        defer scope.release();
        const rec = scope.holdRef(recv);
        const cr = scope.holdRef(cref);
        const seq = scope.holdRef(is);
        const meta = scope.holdRef(try self.singletonClassOf(rec.get()));
        if (meta.get().isFrozen()) return self.raiseFrozen(meta.get());
        const body_cref = scope.holdRef(try RCRef.forMethod(self, cr.get()));
        // `def obj.name` is public whatever the scope's default visibility.
        return self.defineEntry(
            meta.get(),
            id,
            .{ .iseq = .{ .iseq = seq.get(), .cref = body_cref.get() } },
            .public,
        );
    }

    /// `class base::Name` or `module base::Name` where `base` is neither.
    fn raiseNotClassOrModule(self: *Runtime, base_in: Value) Error {
        const scope = self.newScope();
        defer scope.release();
        const base = scope.holdRef(base_in);
        const inspected = try self.callRuby(base.get(), "inspect", &.{});
        const desc = if (inspected.isString()) inspected.cast(RString).slice() else self.nameOfClassOf(base.get());
        const msg = try std.fmt.allocPrint(self.mem, "{s} is not a class/module", .{desc});
        defer self.mem.free(msg);
        return self.raiseWith(self.eTypeError, msg);
    }

    fn raiseRedefinition(self: *Runtime, comptime kind: []const u8, base: Value, id: SymbolId) Error {
        const name = self.id2name(id);
        const loc = base.cast(RClass).constLocation(id) orelse
            return self.raisef(self.eTypeError, "{s} is not a " ++ kind, .{name});
        return self.raisef(self.eTypeError, "{s} is not a " ++ kind ++ "\n{s}:{d}: previous definition of {s} was here", .{ name, self.id2name(loc.path), loc.line, name });
    }

    pub fn defineModuleISeq(self: *Runtime, cbase: Value, id: SymbolId, outer_cref: Value, iseq: Value) !Value {
        const scope = self.newScope();
        defer scope.release();
        // All by-value copies out of VM registers, invisible to the collector.
        const is_scoped = !cbase.isCref();
        const cbase_h = scope.holdRef(cbase);
        const outer = scope.holdRef(outer_cref);
        const seq = scope.holdRef(iseq);
        const base = scope.holdRef(if (is_scoped) cbase_h.get() else try cbase_h.get().cast(RCRef).lexical().definitionTarget(self));

        if (!base.get().isClass() and !base.get().isModule()) {
            return self.raiseNotClassOrModule(base.get());
        }

        if (is_scoped) {
            if (base.get().cast(RClass).constLookupEntry(id)) |entry| {
                if (entry.private) {
                    var buf: [128]u8 = undefined;
                    return self.raisef(self.eNameError, "private constant {s}::{s} referenced", .{
                        base.get().cast(RClass).class2name(&buf),
                        self.shared.symbols.nameOf(id),
                    });
                }
            }
        }
        // Running Ruby code clears the pc, which `constAdded` reads.
        const pc = self.ec().pc;
        const found = try self.ownConst(base.get(), id);
        self.ec().pc = pc;
        const cls = if (found) |existing| reopen: {
            if (!existing.isModule()) {
                return self.raiseRedefinition("module", base.get(), id);
            }
            break :reopen scope.holdRef(existing);
        } else create: {
            const created = scope.holdRef(try self.moduleBoot());
            // Set the class constant, which names it, before executing the class body.
            try self.constSet(base.get(), id, created.get());
            try self.constAdded(base.get(), id, .statement);
            break :create created;
        };

        const cref = scope.holdRef(try RCRef.init(self, cls.get(), outer.get(), .public));
        return try self.newFrameEntry(seq.get(), cref.get());
    }

    /// Returns a method entry that is used as the context for evaluating the
    /// class body.  The entry's def points at the cbase for the current class, so
    /// everything will look up the right class.
    pub fn defineClassISeq(self: *Runtime, cbase: Value, id: SymbolId, super: Value, outer_cref: Value, iseq: Value) !Value {
        const scope = self.newScope();
        defer scope.release();
        // All by-value copies out of VM registers, invisible to the collector.
        const is_scoped = !cbase.isCref();
        const cbase_h = scope.holdRef(cbase);
        const sup = scope.holdRef(super);
        const outer = scope.holdRef(outer_cref);
        const seq = scope.holdRef(iseq);
        const base = scope.holdRef(if (is_scoped) cbase_h.get() else try cbase_h.get().cast(RCRef).lexical().definitionTarget(self));

        if (!base.get().isClass() and !base.get().isModule()) {
            return self.raiseNotClassOrModule(base.get());
        }
        if (sup.get() != Value.qnil and !sup.get().isClass()) {
            return self.raisef(
                self.eTypeError,
                "superclass must be an instance of Class (given an instance of {s})",
                .{self.nameOfClassOf(sup.get())},
            );
        }

        if (is_scoped) {
            if (base.get().cast(RClass).constLookupEntry(id)) |entry| {
                if (entry.private) {
                    var buf: [128]u8 = undefined;
                    return self.raisef(self.eNameError, "private constant {s}::{s} referenced", .{
                        base.get().cast(RClass).class2name(&buf),
                        self.shared.symbols.nameOf(id),
                    });
                }
            }
        }
        // Running Ruby code clears the pc, which `constAdded` reads.
        const pc = self.ec().pc;
        const found = try self.ownConst(base.get(), id);
        self.ec().pc = pc;
        const cls = if (found) |existing| reopen: {
            if (!existing.isClass()) {
                return self.raiseRedefinition("class", base.get(), id);
            }
            if (sup.get() != Value.qnil and existing.superclassOf() != sup.get()) {
                return self.raisef(
                    self.eTypeError,
                    "superclass mismatch for class {s}",
                    .{self.shared.symbols.nameOf(id)},
                );
            }
            break :reopen scope.holdRef(existing);
        } else create: {
            if (sup.get() != Value.qnil) try RClass.checkSuperclass(self, sup.get());
            const created = scope.holdRef(try self.classBoot(
                Value.qnil,
                if (sup.get() == Value.qnil) self.cObject else sup.get(),
            ));
            // Set the class constant, which names it, before executing the class body.
            try self.constSet(base.get(), id, created.get());
            try self.ensureMetaclass(created.get());
            try self.constAdded(base.get(), id, .statement);
            if (!self.booting) {
                const inherited = try self.intern("inherited");
                _ = try self.funcall(created.get().superclassOf(), inherited, &.{created.get()});
            }
            break :create created;
        };

        try self.ensureMetaclass(cls.get());
        if (seq.get().cast(RISeq).lock == .final) try cls.get().cast(RClass).declareFinal(self);

        const cref = scope.holdRef(try RCRef.init(self, cls.get(), outer.get(), .public));
        return try self.newFrameEntry(seq.get(), cref.get());
    }

    pub fn defineSingletonClassISeq(self: *Runtime, recv: Value, outer_cref: Value, iseq: Value) !Value {
        const scope = self.newScope();
        defer scope.release();
        const r = scope.holdRef(recv);
        const outer = scope.holdRef(outer_cref);
        const seq = scope.holdRef(iseq);

        const sclass = scope.holdRef(try self.singletonClassOf(r.get()));

        const cref = scope.holdRef(try RCRef.init(self, sclass.get(), outer.get(), .public));
        return try self.newFrameEntry(seq.get(), cref.get());
    }

    fn methodTableSet(self: *Runtime, class: Value, id: SymbolId, m: Value) !void {
        try self.checkClassOwner(class);
        const scope = self.newScope();
        defer scope.release();
        // The class is held because the table allocation below can move it.
        const cls = scope.hold(RClass, class);
        const meth = scope.holdRef(m);

        // What `Method#name` reports and what a visibility change reads to decide
        // whether it may mutate in place rather than install a delegating entry.
        std.debug.assert(m == .qundef or m.cast(RMethod).owner == class);
        std.debug.assert(m == .qundef or m.cast(RMethod).name == id);

        std.debug.assert(self.shared.symbols.isInterned(id));
        if (!self.booting and cls.ptr().builtin) {
            const replacing = meth.get() == .qundef or !meth.get().cast(RMethod).builtin;
            if (replacing and cls.ptr().methodTable().isHeapObject()) {
                if (cls.ptr().methodTable().cast(IdTable).get(id)) |existing| {
                    if (existing.isHeapObject() and existing.cast(RMethod).builtin) {
                        try self.saveShadowedBuiltin(&self.shared.shadowed_builtin_methods, cls.get(), id, existing);
                    }
                }
            }
        }
        if (!cls.ptr().methodTable().isHeapObject()) {
            const mt = try IdTable.initDefault(self);
            self.heap.publishRef(cls.get(), &cls.ptr().method_table, mt);
        }
        cls.ptr().methodTable().cast(IdTable).put(self.heap, id, meth.get()) catch |err| switch (err) {
            error.FullTable => {
                // The table is a cell of its own size, so growing repoints the class.
                const grown = try cls.ptr().methodTable().cast(IdTable).grow(self);
                self.heap.publishRef(cls.get(), &cls.ptr().method_table, grown);
                cls.ptr().methodTable().cast(IdTable).put(self.heap, id, meth.get()) catch unreachable;
            },
        };

        self.invalidateMethods(cls.get());
        if (id == .initialize) self.recomputeIvarEstimate(cls.get());
    }

    pub fn invalidateMethods(self: *Runtime, class: Value) void {
        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        self.lockHierarchy();
        defer self.unlockHierarchy();
        invalidateMethodsWalk(cls.get());
    }

    /// `mod` just went into `class`'s ancestry. Under `lockHierarchy`.
    fn invalidateIncluded(self: *Runtime, class: Value, mod: Value) void {
        std.debug.assert(self.shared.hierarchy.heldBy(self));
        var m = mod;
        while (m.isHeapObject()) : (m = m.cast(RClass).getSuper()) {
            const consts = m.resolveIClass().cast(RClass).constTable();
            if (consts.isHeapObject()) consts.cast(IdTable).forEachKey(self, invalidateConst);
        }
        invalidateMethodsWalk(class);
    }

    /// Call after the change is visible, so a lookup that missed it saved an old serial.
    pub fn invalidateConst(self: *Runtime, name: SymbolId) void {
        self.shared.const_serials.bump(self.io, name);
    }

    /// An includer's own includers have an iclass for `class` too, so they are already
    /// on this list. Following theirs as well visits each class once per path to it.
    fn invalidateMethodsWalk(class: Value) void {
        const cls = class.cast(RClass);
        invalidateSubclassMethods(class);
        if (cls.is_refinement and cls.refined_class.isHeapObject()) {
            invalidateMethodsWalk(cls.refined_class);
        }
        const includers = cls.weakList("includers");
        if (!includers.isHeapObject()) return;
        for (includers.cast(WeakList).slots()) |ic| {
            if (!ic.isHeapObject()) continue;
            const attached = ic.cast(RClass).attached;
            if (attached.isHeapObject()) invalidateSubclassMethods(attached);
        }
    }

    fn invalidateSubclassMethods(class: Value) void {
        const cls = class.cast(RClass);
        cls.bumpMethodSerial();
        const subs = cls.weakList("subclasses");
        if (!subs.isHeapObject()) return;
        for (subs.cast(WeakList).slots()) |sub| {
            if (sub.isHeapObject()) invalidateSubclassMethods(sub);
        }
    }

    pub fn recomputeIvarEstimate(_: *Runtime, class: Value) void {
        var total: usize = 0;
        var klass = class;
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).getSuper()) {
            // Advance along `klass`, but read through the iclass: an included module's
            // `initialize` counts, and the iclass is a view onto the module's table.
            const mt = RClass.chainMethodTable(klass);
            if (!mt.isHeapObject()) continue;
            const m = mt.cast(IdTable).get(.initialize) orelse continue;
            if (m == .qundef) break;
            const def = m.cast(RMethod).body();
            if (def.kind != .iseq) continue;
            total += ivarsAssignedBy(def.iseq());
        }
        // Clamped here so the read side is a bare field access.
        class.cast(RClass).setSizeEstimate(@min(total, RObject.max_capacity));
    }

    /// How many distinct ivars `iseq` assigns.
    fn ivarsAssignedBy(iseq: Value) u8 {
        const seq = iseq.cast(RISeq);
        const syms = seq.symbolIds();

        var seen: [RObject.max_capacity]SymbolId = undefined;
        var n: usize = 0;
        insns: for (seq.insns()) |word| {
            const op: interp.Op = @fromBackingInt(@intCast(@as(u8, @truncate(word))));
            if (op != .strselfivar) continue;
            const name = syms[@as(interp.SetSelfIvar, @bitCast(word)).sym];
            // Linear, because `n` is bounded by the ivars one method assigns.
            for (seen[0..n]) |s| if (s == name) continue :insns;
            if (n == seen.len) break;
            seen[n] = name;
            n += 1;
        }
        return @intCast(n);
    }

    pub fn defineAllocFunc(self: *Runtime, class: Value, func: AllocFn) !void {
        self.lockHierarchy();
        defer self.unlockHierarchy();
        const cls = class.cast(RClass);
        cls.own_alloc_func = true;
        cls.setAllocFuncs(func, null);
        propagateAllocFunc(class, func, null);
    }

    pub fn undefAllocFunc(self: *Runtime, class: Value) !void {
        try self.defineAllocFunc(class, undefinedAlloc);
    }

    pub fn defineCextAllocFunc(self: *Runtime, class: Value, adapter: AllocFn, cext_func: ?CextAllocFn) void {
        self.lockHierarchy();
        defer self.unlockHierarchy();
        const cls = class.cast(RClass);
        if (cext_func != null) {
            cls.own_alloc_func = true;
            cls.setAllocFuncs(adapter, cext_func);
            propagateAllocFunc(class, adapter, cext_func);
        } else {
            cls.own_alloc_func = false;
            const sup = RClass.realSuper(cls.getSuper());
            const func = if (sup.isClass()) sup.cast(RClass).allocFunc() else undefinedAlloc;
            const cf = if (sup.isClass()) sup.cast(RClass).cextAllocFunc() else null;
            cls.setAllocFuncs(func, cf);
            propagateAllocFunc(class, func, cf);
        }
    }

    fn propagateAllocFunc(class: Value, func: AllocFn, cext_func: ?CextAllocFn) void {
        const subs = class.cast(RClass).weakList("subclasses");
        if (!subs.isHeapObject()) return;
        for (subs.cast(WeakList).slots()) |sub| {
            if (!sub.isHeapObject()) continue;
            const sc = sub.cast(RClass);
            if (sc.own_alloc_func) continue;
            sc.setAllocFuncs(func, cext_func);
            propagateAllocFunc(sub, func, cext_func);
        }
    }

    pub fn undefinedAlloc(rt: *Runtime, class: Value) Error!Value {
        if (RClass.isUninitialized(rt, class)) return rt.raiseWith(rt.eTypeError, "can't instantiate uninitialized class");
        var buf: [128]u8 = undefined;
        return rt.raisef(rt.eTypeError, "allocator undefined for {s}", .{class.cast(RClass).class2name(&buf)});
    }

    pub fn singletonAlloc(rt: *Runtime, _: Value) Error!Value {
        return rt.raiseWith(rt.eTypeError, "can't create instance of singleton class");
    }

    pub fn allocFuncFor(self: *const Runtime, class: Value) ?AllocFn {
        _ = self;
        if (!class.isClass()) return null;
        const f = class.cast(RClass).allocFunc();
        return if (f == undefinedAlloc) null else f;
    }

    /// Whether `entry` is still the public native `f` was defined as. A redefinition
    /// installs a fresh entry with another body, so this is what a fast path checks.
    pub fn isNativeEntry(entry: ?Value, comptime f: anytype) bool {
        const m = (entry orelse return false).cast(RMethod);
        const def = m.body();
        return m.visibility == .public and def.kind == .native and
            def.func() == @intFromPtr(comptime nativeWrap(f).func);
    }

    pub fn currentCref(self: *Runtime) Value {
        const fp = self.vm.ec.fp orelse return self.top_cref;
        const caller_fp = self.vm.rubyFrameAt(fp) orelse return self.top_cref;
        return @import("method.zig").codeCref(self.vm.ec.stack[caller_fp + 2]); // frame_method
    }

    pub fn findMethod(self: *Runtime, recv: Value, id: SymbolId) ?Value {
        return self.findInstanceMethod(self.classOf(recv), id);
    }

    pub fn findMethodWithCref(self: *Runtime, recv: Value, id: SymbolId, cref: Value) ?Value {
        return self.findInstanceMethodWithCref(self.classOf(recv), id, cref, null);
    }

    /// Look up an *instance* method by name, starting from `class` itself (not its
    /// metaclass) and walking `super`. This is the table `def` writes into and the one
    /// `private :foo` re-tags — distinct from `findMethod`, which starts at `classOf`.
    pub fn findInstanceMethod(self: *Runtime, class: Value, id: SymbolId) ?Value {
        const cacheable = !self.booting and class.isHeapObject() and !class.isIClass();
        if (cacheable) {
            if (self.method_lookup_cache.get(class, id)) |cached| {
                return if (cached == Value.absent) null else cached;
            }
        }
        const pre_serial = if (cacheable) class.cast(RClass).methodSerial() else 0;
        const mv = lookupInstanceMethod(class, id);
        const result = if (mv != null and mv.? != .qundef) mv.? else null;
        if (cacheable) {
            self.method_lookup_cache.put(self.mem, class, id, pre_serial, result);
        }
        return result;
    }

    pub fn findInstanceMethodWithCref(self: *Runtime, class: Value, id: SymbolId, cref: Value, skip_def: ?Value) ?Value {
        if (!cref.isCref() or !cref.cast(RCRef).has_refinements) {
            return self.findInstanceMethod(class, id);
        }
        const mv = lookupInstanceMethodWithCref(class, id, cref, skip_def) orelse return null;
        return if (mv == .qundef) null else mv;
    }

    fn lookupInstanceMethod(class: Value, id: SymbolId) ?Value {
        var klass = class;
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).getSuper()) {
            const mt = RClass.chainMethodTable(klass);
            if (mt.isHeapObject()) {
                if (mt.cast(IdTable).get(id)) |mv| return mv;
            }
        }
        return null;
    }

    fn lookupRefinementMethod(klass: Value, id: SymbolId, cref: Value, skip_def: ?Value) ?Value {
        const target = klass.resolveIClass();
        var c: ?*RCRef = cref.cast(RCRef);
        while (c) |cr| : (c = cr.outer()) {
            if (!cr.has_refinements) break;
            if (cr.refinements.isHeapObject()) {
                if (cr.refinements.cast(hash.IdentityHash).get(target)) |ref_ic| {
                    var ri = ref_ic;
                    while (ri.isHeapObject() and ri.isIClass() and ri.cast(RClass).is_refinement) : (ri = ri.cast(RClass).getSuper()) {
                        const rmt = ri.resolveIClass().cast(RClass).methodTable();
                        if (rmt.isHeapObject()) {
                            if (rmt.cast(IdTable).get(id)) |mv| {
                                if (skip_def != null and mv != .qundef and mv.cast(RMethod).def == skip_def.?) continue;
                                return mv;
                            }
                        }
                    }
                }
            }
        }
        return null;
    }

    fn lookupInstanceMethodWithCref(class: Value, id: SymbolId, cref: Value, skip_def: ?Value) ?Value {
        if (!cref.isCref() or !cref.cast(RCRef).has_refinements) {
            return lookupInstanceMethod(class, id);
        }
        var klass = class;
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).getSuper()) {
            // Skip origin iclasses for refinements: the head class already checked refinements for this class/module.
            if (!klass.isIClass() or klass.cast(RClass).attached != klass.resolveIClass()) {
                if (lookupRefinementMethod(klass, id, cref, skip_def)) |mv| return mv;
            }
            const mt = RClass.chainMethodTable(klass);
            if (mt.isHeapObject()) {
                if (mt.cast(IdTable).get(id)) |mv| return mv;
            }
        }
        return null;
    }

    /// A constant path like `File::Stat`, from `Object`.
    pub fn resolveConstant(self: *Runtime, path: []const u8) Value {
        var owner = self.cObject;
        var names = std.mem.splitSequence(u8, path, "::");
        while (names.next()) |name| {
            // The class can't exist if the name wasn't interned
            const sym = self.isInterned(name) orelse std.debug.panic("no constant {s}", .{path});
            owner = owner.cast(RClass).constGet(sym) orelse std.debug.panic("no constant {s}", .{path});
        }
        return owner;
    }

    pub fn saveShadowedBuiltin(self: *Runtime, list_slot: *Value, owner: Value, id: SymbolId, orig: Value) !void {
        const cur = @atomicLoad(Value, list_slot, .acquire);
        if (findShadowedBuiltin(cur, owner, id) != null) return;
        const scope = self.newScope();
        defer scope.release();
        const held_owner = scope.holdRef(owner);
        const held_orig = scope.holdRef(orig);

        const old_len = if (cur.isHeapObject()) cur.cast(ArrayBuffer).len else 0;
        const fresh = try ArrayBuffer.init(self, old_len + 3);
        const dst = fresh.cast(ArrayBuffer);
        const prev = @atomicLoad(Value, list_slot, .acquire);
        if (prev.isHeapObject()) {
            for (prev.cast(ArrayBuffer).slice()) |elem| dst.push(self.heap, elem);
        }
        dst.push(self.heap, held_owner.get());
        dst.push(self.heap, self.id2sym(id));
        dst.push(self.heap, held_orig.get());
        @atomicStore(Value, list_slot, fresh, .release);
    }

    fn findShadowedBuiltin(list: Value, owner: Value, id: SymbolId) ?Value {
        if (!list.isHeapObject()) return null;
        const elems = list.cast(ArrayBuffer).slice();
        var i: usize = 0;
        while (i + 2 < elems.len) : (i += 3) {
            if (elems[i] == owner and elems[i + 1].trySymbolId() == id) return elems[i + 2];
        }
        return null;
    }

    /// Like `findInstanceMethod`, but returns the original builtin method on
    /// `class`'s ancestor chain even if user code redefined, removed, undefined,
    /// or prepended/included over it before a lazy builtin was linked.
    pub fn findBuiltinInstanceMethod(self: *Runtime, class: Value, id: SymbolId) ?Value {
        const shadowed = @atomicLoad(Value, &self.shared.shadowed_builtin_methods, .acquire);
        var klass = class;
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).getSuper()) {
            if (RClass.isPrependedHead(klass)) continue;
            const owner = klass.resolveIClass();
            const is_origin = klass.isIClass() and klass.cast(RClass).attached == owner;
            if (klass.isIClass() and !is_origin and !klass.cast(RClass).builtin) continue;
            if (!owner.cast(RClass).builtin) continue;
            if (findShadowedBuiltin(shadowed, owner, id)) |orig| return orig;
            const mt = owner.cast(RClass).methodTable();
            if (mt.isHeapObject()) {
                if (mt.cast(IdTable).get(id)) |mv| {
                    if (mv != .qundef and mv.cast(RMethod).builtin) return mv;
                }
            }
        }
        return null;
    }

    pub fn resolveBuiltinZSuper(self: *Runtime, chain: Value, entry: Value) ?Value {
        var v = entry;
        while (v.cast(RMethod).body().kind == .zsuper) {
            const start = self.superStartInChain(chain, v) orelse return null;
            v = self.findBuiltinInstanceMethod(start, v.cast(RMethod).body().original_id) orelse
                return null;
        }
        return v;
    }

    /// Like `lookupConstant`, but returns the original builtin class/module even
    /// if user code reassigned or removed the constant before a lazy builtin linked.
    pub fn lookupBuiltinConstant(self: *Runtime, path: []const u8) ?Value {
        const shadowed = @atomicLoad(Value, &self.shared.shadowed_builtin_consts, .acquire);
        var owner = self.cObject;
        var names = std.mem.splitSequence(u8, path, "::");
        while (names.next()) |name| {
            const sym = self.isInterned(name) orelse return null;
            owner = findShadowedBuiltin(shadowed, owner, sym) orelse
                owner.cast(RClass).constGet(sym) orelse return null;
            if ((!owner.isClass() and !owner.isModule()) or !owner.cast(RClass).builtin) return null;
        }
        return owner;
    }

    /// `resolveConstant` for a path that may not be defined yet.
    pub fn lookupConstant(self: *Runtime, path: []const u8) ?Value {
        var owner = self.cObject;
        var names = std.mem.splitSequence(u8, path, "::");
        while (names.next()) |name| {
            const sym = self.isInterned(name) orelse return null;
            owner = owner.cast(RClass).constGet(sym) orelse return null;
            if (!owner.isClass() and !owner.isModule()) return null;
        }
        return owner;
    }

    /// Converts a method-name argument (Symbol or String / `to_str`) to a Symbol Value
    /// without pinning dynamic symbols.
    pub fn nameArgToSym(self: *Runtime, v: Value) !Value {
        if (v.isSymbol()) return v;
        if (v.isString()) return self.internDynamicValueWithEncoding(v.cast(RString).slice(), v.encodingIndex());
        const scope = self.newScope();
        defer scope.release();
        const obj = scope.holdRef(v);
        const id_to_str = try self.intern("to_str");
        if (try object.RObject.checkRespondTo(self, obj.get(), self.id2sym(id_to_str))) {
            const res = try self.dispatch(id_to_str, obj.get(), &.{});
            if (res.isString()) return self.internDynamicValueWithEncoding(res.cast(RString).slice(), res.encodingIndex());
            const obj_cls = self.nameOfClassOf(obj.get());
            const res_cls = self.nameOfClassOf(res);
            return self.raisef(self.eTypeError, "can't convert {s} into String ({s}#to_str gives {s})", .{ obj_cls, obj_cls, res_cls });
        }
        return self.raisef(self.eTypeError, "{s} is not a symbol nor a string", .{self.nameOfClassOf(obj.get())});
    }

    /// A method-name argument to `private`/`public`/`protected`: a Symbol or a String.
    pub fn nameArgToId(self: *Runtime, v: Value) !SymbolId {
        if (v.isSymbol()) return self.symToId(v);
        if (v.isString()) return self.internWithEncoding(v.cast(RString).slice(), v.encodingIndex());
        const scope = self.newScope();
        defer scope.release();
        const obj = scope.holdRef(v);
        const id_to_str = try self.intern("to_str");
        if (try object.RObject.checkRespondTo(self, obj.get(), self.id2sym(id_to_str))) {
            const res = try self.dispatch(id_to_str, obj.get(), &.{});
            if (res.isString()) return self.internWithEncoding(res.cast(RString).slice(), res.encodingIndex());
            const obj_cls = self.nameOfClassOf(obj.get());
            const res_cls = self.nameOfClassOf(res);
            return self.raisef(self.eTypeError, "can't convert {s} into String ({s}#to_str gives {s})", .{ obj_cls, obj_cls, res_cls });
        }
        return self.raisef(self.eTypeError, "{s} is not a symbol nor a string", .{self.nameOfClassOf(obj.get())});
    }

    /// Is `mod` in the receiver's ancestry?
    pub fn isKindOf(self: *const Runtime, recv: Value, mod: Value) bool {
        if (mod == self.cSymbol) return recv.isSymbol();
        if (mod == self.cString) return recv.isString();
        if (mod == self.cInteger) return recv.isInteger();
        if (mod == self.cHash) return recv.isLayout(.hash);
        if (mod == self.cArray) return recv.isLayout(.array);
        if (mod == self.cFloat) return recv.isFloat();
        if (mod == self.cNilClass) return recv.isNil();
        if (mod == self.cTrueClass) return recv == Value.qtrue;
        if (mod == self.cFalseClass) return recv == Value.qfalse;
        if (mod == self.cModule) return recv.isModule() or recv.isClass();
        if (mod == self.cClass) return recv.isClass();
        const cls = self.classOf(recv);
        if (cls == mod) return true;
        return chainNodeFor(cls, mod) != null;
    }

    /// A declared type's test: `val` has one of `atoms` or is a kind of `class`.
    pub fn fitsDeclared(self: *const Runtime, val: Value, atoms: object.TypeSet.Bits, class: ?Value) bool {
        return object.TypeSet.atomIn(val, atoms) or (class != null and self.isKindOf(val, class.?));
    }

    /// `isKindOf` for the class whose `type_id` a type argument names.
    pub fn isKindOfTypeId(self: *const Runtime, val: Value, type_id: u32) bool {
        var c = self.classOf(val);
        while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
            if (c.resolveIClass().cast(RClass).type_id == type_id) return true;
        }
        return false;
    }

    /// The `TypeError` for a value that doesn't fit its declared type. Callers make
    /// it fatal.
    pub fn raiseDeclaredMismatch(self: *Runtime, val: Value, atoms: object.TypeSet.Bits, class: ?Value) Error {
        var buf: [256]u8 = undefined;
        const expected = object.TypeSet.declaredName(&buf, atoms, class);
        return self.raisef(self.eTypeError, "expected {s}, got {s}", .{ expected, object.TypeSet.conversionName(self, val) });
    }

    /// `class <= mod`: `mod` is `class` or one of its ancestors.
    pub fn inheritsFrom(_: *const Runtime, class: Value, mod: Value) bool {
        return chainNodeFor(class, mod) != null;
    }

    /// Where a `super` from `entry` resumes: the chain node one past the one `entry`
    /// was found in. `chain` is the ancestry the finding lookup walked — `classOf(recv)`
    /// for `findMethod`, the class itself for `findInstanceMethod`. `null` means there is
    /// no enclosing method, which is `eval` and class and module bodies.
    pub fn superStartInChain(_: *const Runtime, chain: Value, entry: Value) ?Value {
        const e = entry.cast(RMethod);
        if (e.name == RMethod.no_name) return null;
        if (e.defined_class.isHeapObject()) return e.defined_class.cast(RClass).getSuper();
        const id = e.body().original_id;
        // `owner` names the position only when the entry sits where its definition
        // does: the entry is the definition's own, and no iclass proxies it.
        if (e.name == id and !e.owner.isModule()) {
            const origin = e.owner.cast(RClass).getOrigin();
            return (if (origin.isHeapObject()) origin else e.owner).cast(RClass).getSuper();
        }
        // Otherwise the position is wherever this chain maps `original_id` to this same
        // definition — the includer's iclass for a module method, and the original
        // owner's node for an alias, whose own `owner` is the aliasing class.
        var k = chain;
        while (k.isHeapObject()) : (k = k.cast(RClass).getSuper()) {
            const mt = RClass.chainMethodTable(k);
            if (!mt.isHeapObject()) continue;
            const found = mt.cast(IdTable).get(id) orelse continue;
            if (found != .qundef and found.cast(RMethod).def == e.def) return k.cast(RClass).getSuper();
        }
        // An alias whose original name has since been redefined everywhere in the
        // chain: the alias's own entry still marks where the aliasing class or module
        // sits. Only after the walk above, which must win when the definition is
        // still found under its original name further up.
        if (e.name != id) {
            k = chain;
            while (k.isHeapObject()) : (k = k.cast(RClass).getSuper()) {
                const mt = RClass.chainMethodTable(k);
                if (!mt.isHeapObject()) continue;
                const found = mt.cast(IdTable).get(e.name) orelse continue;
                if (found != .qundef and found.cast(RMethod).def == e.def) return k.cast(RClass).getSuper();
            }
        }
        // The definition left the chain since the lookup: the frame's method was
        // removed or redefined while it ran (Active Model's lazily defined attribute
        // methods remove themselves, then call super). A module's place is still its
        // iclass in this chain.
        if (e.owner.isModule()) {
            k = chain;
            while (k.isHeapObject()) : (k = k.cast(RClass).getSuper()) {
                if (k.isIClass() and k.resolveIClass() == e.owner) return k.cast(RClass).getSuper();
            }
        }
        // Degrade rather than crash.
        return e.owner.cast(RClass).getSuper();
    }

    /// The entry a `super` that searched from `start` should run. A frame running a
    /// module's method resumes its own `super` after the module's first place in
    /// `chain`. When the module sits in the chain more than once (included into a
    /// class and, later, into one of its ancestors) and this lookup found a later
    /// copy, the entry is proxied with the node it came from, or the next `super`
    /// would land back on that copy forever.
    pub fn superCallee(self: *Runtime, chain: Value, start: Value, entry_in: Value) Error!Value {
        const e = entry_in.cast(RMethod);
        if (!e.owner.isModule() or e.defined_class.isHeapObject()) return entry_in;
        const id = e.body().original_id;
        var k = start;
        const node = while (k.isHeapObject()) : (k = k.cast(RClass).getSuper()) {
            const mt = RClass.chainMethodTable(k);
            if (!mt.isHeapObject()) continue;
            const found = mt.cast(IdTable).get(id) orelse continue;
            if (found != .qundef and found.cast(RMethod).def == e.def) break k;
        } else return entry_in;
        const first = self.superStartInChain(chain, entry_in) orelse return entry_in;
        if (first == node.cast(RClass).getSuper()) return entry_in;

        const scope = self.newScope();
        defer scope.release();
        const entry = scope.holdRef(entry_in);
        const held_node = scope.holdRef(node);
        const src = entry.get().cast(RMethod);
        const proxy = try RMethod.init(self, src.def, src.owner, src.name, src.visibility, src.builtin);
        const p = proxy.cast(RMethod);
        const orig = entry.get().cast(RMethod);
        p.lock = orig.lock;
        p.module_alias = orig.module_alias;
        p.calls = orig.calls;
        self.heap.writeRef(proxy, &p.defined_class, held_node.get());
        return proxy;
    }

    /// `superStartInChain` for an entry reached through `findMethod`.
    pub fn superStart(self: *const Runtime, recv: Value, entry: Value) ?Value {
        return self.superStartInChain(self.classOf(recv), entry);
    }

    pub fn resolveZSuper(self: *Runtime, chain: Value, entry: Value) ?Value {
        var ignored: ?RMethod.Visibility = null;
        return self.resolveZSuperVisi(chain, entry, &ignored);
    }

    /// `resolveZSuper`, also reporting the last delegating entry's visibility.
    /// Terminates because every hop starts strictly further down `chain`.
    pub fn resolveZSuperVisi(self: *Runtime, chain: Value, entry: Value, visi: *?RMethod.Visibility) ?Value {
        var v = entry;
        while (v.cast(RMethod).body().kind == .zsuper) {
            visi.* = v.cast(RMethod).visibility;
            const start = self.superStartInChain(chain, v) orelse return null;
            v = self.findInstanceMethod(start, v.cast(RMethod).body().original_id) orelse
                return null;
        }
        return v;
    }

    pub fn equal(self: *Runtime, a: Value, b: Value) Error!bool {
        if (a.raw() == b.raw()) return true;
        if (!self.relaxed) {
            if (a.isSymbol() or a.isNil() or a == Value.qtrue or a == Value.qfalse) return false;
            if (a.isFixnum() and b.isFixnum()) return false;
            if (a.isString() and b.isString() and self.classOf(a) == self.cString) {
                return a.cast(RString).eql(b.cast(RString));
            }
        }
        return (try self.dispatch(.@"==", a, &.{b})).isTruthy();
    }

    pub fn funcall(self: *Runtime, recv: Value, id: SymbolId, args: []const Value) Error!Value {
        return self.dispatchWithBlock(id, recv, args, .qnil);
    }

    pub fn dispatch(self: *Runtime, id: SymbolId, recv: Value, args: []const Value) Error!Value {
        return self.funcall(recv, id, args);
    }

    pub fn dispatchWithBlock(self: *Runtime, id: SymbolId, recv: Value, args: []const Value, blk: Value) Error!Value {
        const mv = self.findMethod(recv, id) orelse {
            return self.callMissing(.{}, id, recv, args, blk);
        };
        return self.dispatchEntryWithBlock(mv, id, recv, args, blk);
    }

    /// Calls `recv.method_missing(id, *args, &blk)`.
    pub fn callMissing(self: *Runtime, miss: ExecutionContext.Miss, id: SymbolId, recv: Value, args: []const Value, blk: Value) Error!Value {
        self.ec().miss = miss;
        const mm = self.findMethodMissing(recv) orelse return self.raiseMissing(recv, id, .qnil);
        const sp = self.ec().sp;
        defer self.ec().sp = sp;
        const full = try self.stageArgs(args.len + 1);
        full[0] = self.id2sym(id);
        @memcpy(full[1..], args);
        return self.dispatchEntryWithBlock(mm, .method_missing, recv, full, blk);
    }

    /// Calls `recv.id(*ary, &blk)`.
    pub fn dispatchArray(self: *Runtime, id: SymbolId, recv: Value, ary: Value, blk: Value) Error!Value {
        const sp = self.ec().sp;
        defer self.ec().sp = sp;
        return self.dispatchWithBlock(id, recv, try self.stageArray(ary), blk);
    }

    /// Room for `n` arguments on the VM stack, where the collector finds them and updates
    /// them. The caller fills them before allocating, and restores `sp`.
    pub fn stageArgs(self: *Runtime, n: usize) Error![]Value {
        const context = self.ec();
        if (n > context.stack.len - context.sp) return self.raiseWith(self.eSystemStackError, "stack level too deep");
        defer context.sp += n;
        return context.stack[context.sp..][0..n];
    }

    pub fn stageArray(self: *Runtime, ary: Value) Error![]Value {
        const items = ary.cast(RArray).slice();
        const args = try self.stageArgs(items.len);
        @memcpy(args, items);
        return args;
    }

    pub fn dispatchEntry(self: *Runtime, entry: Value, id: SymbolId, recv: Value, args: []const Value) Error!Value {
        return self.dispatchEntryWithBlock(entry, id, recv, args, .qnil);
    }

    /// The running thread's (or fiber's) execution context.
    pub inline fn ec(self: *Runtime) *ExecutionContext {
        return self.vm.ec;
    }

    pub fn newScope(self: *Runtime) handle.Scope {
        return self.current_thread.cast(RThread).newScope();
    }

    pub fn dispatchEntryWithBlock(self: *Runtime, entry: Value, id: SymbolId, recv: Value, args: []const Value, blk: Value) Error!Value {
        const c_dirty = self.ec().c_dirty_strings.items.len != 0;
        if (c_dirty) self.shared.c_handles.syncDirty(self.ec().c_dirty_strings.items);
        defer if (c_dirty) self.shared.c_handles.refreshDirty(self.ec().c_dirty_strings.items);
        const mv = self.resolveZSuper(self.classOf(recv), entry) orelse return self.raiseNoMethod(recv, id);
        const def = mv.cast(RMethod).body();
        const ar = def.arity();
        if (!ar.acceptsPositional(args.len)) return self.raiseArityFor(ar, args.len);
        switch (def.kind) {
            .native => {
                const func: NativeFn = @ptrFromInt(def.func());
                const scope = self.newScope();
                defer scope.release();
                const saved_blk = scope.holdRef(self.ec().passed_block);
                self.ec().passed_block = blk;
                defer self.ec().passed_block = saved_blk.get();
                return func(self, recv, args);
            },
            .cext => {
                return self.vm.callCExtMethodWithBlock(mv, def, recv, args, blk);
            },
            .iseq, .bmethod => {
                const vm = self.vm;
                return vm.callISeqMethodWithBlock(mv, recv, args, blk);
            },
            .block_given => return error.NotImplemented,
            .binding => return self.raiseLocalsEscape("binding"),
            .ivar_get => return recv.readIvar(self, def.ivar()),
            .ivar_set => {
                try recv.writeIvar(self, def.ivar(), args[0]);
                return args[0];
            },
            .struct_aref => return struct_mod.aref(self, recv, def.structIndex()),
            .struct_aset => return struct_mod.aset(self, recv, def.structIndex(), args[0]),
            .block_call => {
                const vm = self.vm;
                return vm.callBlockWithBlock(recv, args, blk);
            },
            // `send`/`__send__` reached re-entrantly (native → funcall/dispatch). Args are
            // contiguous here, so delegation is a plain slice — no window/spill re-pack.
            .send, .public_send => {
                if (args.len == 0) return self.raiseArityAtLeast(0, 1);
                const target = try self.nameArgToId(args[0]);
                const found = self.findMethod(recv, target) orelse {
                    return self.callMissing(.{ .self_call = def.kind == .send }, target, recv, args[1..], blk);
                };
                const visibility = found.cast(RMethod).visibility;
                if (def.kind == .public_send and visibility != .public) {
                    return self.callMissing(.{ .kind = if (visibility == .private) .private else .protected }, target, recv, args[1..], blk);
                }
                return self.dispatchEntryWithBlock(found, target, recv, args[1..], blk);
            },
            .method_call => {
                const m = recv.cast(@import("method.zig").RMethodObj);
                return self.dispatchEntryWithBlock(m.entry, m.entry.cast(RMethod).name, m.recv, args, blk);
            },
            .bind_call => {
                if (args.len == 0) return self.raiseArityAtLeast(0, 1);
                try @import("method.zig").RMethodObj.checkBindable(self, recv, args[0]);
                const m = recv.cast(@import("method.zig").RMethodObj);
                return self.dispatchEntryWithBlock(m.entry, m.entry.cast(RMethod).name, args[0], args[1..], blk);
            },
            .missing => return self.callMissing(.{}, id, recv, args, blk),
            .zsuper => unreachable, // `resolveZSuper` returns no such entry
        }
    }

    pub fn raiseLocalsEscape(self: *Runtime, name: []const u8) Error {
        return self.raisef(self.eNotImplementedError, "{s} can only be called directly, not through an alias, `send`, or a Method", .{name});
    }

    pub fn raiseUndefinedMethod(self: *Runtime, class: Value, id: SymbolId) Error {
        var buf: [128]u8 = undefined;
        const kind = if (class.isModule()) "module" else "class";
        return self.raisef(
            self.eNameError,
            "undefined method '{s}' for {s} '{s}'",
            .{ self.shared.symbols.nameOf(id), kind, class.cast(RClass).class2name(&buf) },
        );
    }

    pub fn id2name(self: *Runtime, id: SymbolId) []const u8 {
        return self.shared.symbols.nameOf(id);
    }

    pub fn exportMethod(self: *Runtime, class: Value, id: SymbolId, visi: RMethod.Visibility) !void {
        try self.checkClassOwner(class);
        // Start at origin so visibility changes target this class's methods, not prepended ones.
        const origin = class.cast(RClass).getOrigin();
        var chain = if (origin.isHeapObject()) origin else class;
        var raw = lookupInstanceMethod(chain, id);
        if (raw == null and class.isModule()) {
            chain = self.cObject;
            raw = lookupInstanceMethod(self.cObject, id);
        }
        const entry = if (raw) |mv| (if (mv == .qundef) null else mv) else null;
        const found = entry orelse
            return self.raiseUndefinedMethod(class, id);
        if (self.resolveZSuper(chain, found) == null)
            return self.raiseUndefinedMethod(class, id);

        // What makes `private :foo` idempotent instead of stacking an entry per call.
        if (found.cast(RMethod).visibility == visi) return;

        if (found.cast(RMethod).owner == class) {
            // A copy rather than a change in place: other Ractors may be holding
            // the published entry.
            const scope = self.newScope();
            defer scope.release();
            const old = scope.hold(RMethod, found);
            const cls = scope.holdRef(class);
            const fresh = try RMethod.init(self, old.ptr().def, cls.get(), id, visi, old.ptr().builtin);
            fresh.cast(RMethod).lock = old.ptr().lock;
            fresh.cast(RMethod).module_alias = old.ptr().module_alias;
            try self.shared.coverage.methodDefined(self, fresh.cast(RMethod));
            return self.methodTableSet(cls.get(), id, fresh);
        }
        try self.defineEntry(class, id, .zsuper, visi);
    }

    /// Call a Ruby method by name from native code. Interns `name` (which may
    /// allocate), finds the method on `recv`'s class, and dispatches — native
    /// directly, iseq by re-entering the VM. The caller must hold `recv` and
    /// `args` across this call if they are heap references, since interning and
    /// the method body can both trigger a collection.
    ///
    /// Prefer `dispatch` with a cached `SymbolId` on a hot path: the intern here
    /// is a table lookup *and* the one allocation callers have to hold across.
    pub fn callRuby(self: *Runtime, recv: Value, name: []const u8, args: []const Value) Error!Value {
        if (self.shared.symbols.lookup(name)) |id| return self.dispatch(id, recv, args);
        const scope = self.newScope();
        defer scope.release();
        const held_recv = scope.holdRef(recv);
        const held_args = try self.mem.alloc(handle.Ref, args.len);
        defer self.mem.free(held_args);
        for (args, 0..) |a, i| held_args[i] = scope.holdRef(a);
        const id = try self.intern(name);
        const moved = try self.mem.alloc(Value, args.len);
        defer self.mem.free(moved);
        for (0..args.len) |i| moved[i] = held_args[i].get();
        return self.dispatch(id, held_recv.get(), moved);
    }

    pub const Interrupt = struct {
        const trap: u32 = 1;
        const fatal: u32 = 2;
        pub const deadlock: u32 = 4;
        const timeslice: u32 = 8;
        const safepoint: u32 = 16;
        const terminate: u32 = 32;
        const request: u32 = 64;
        /// A collection left dead finalizer entries to drain on the main thread.
        const finalizer: u32 = 128;
    };

    /// Put `errinfo` back in flight as a fatal error, CRuby's `rb_exc_fatal`.
    pub fn raiseFatal(self: *Runtime) Error {
        const carrier = RException.init(self, self.cFatal, self.ec().errinfo) catch |err| return err;
        // Non-nil, so nothing captures a backtrace for the carrier itself.
        carrier.cast(RException).backtrace = carrier.cast(RException).message;
        self.ec().errinfo = carrier;
        return error.RubyException;
    }

    /// Unwind the current thread for `Thread#kill`.
    pub fn raiseKill(self: *Runtime) Error {
        const carrier = RException.init(self, self.cThreadKill, Value.qnil) catch |err| return err;
        carrier.cast(RException).backtrace = Value.qfalse;
        self.ec().errinfo = carrier;
        return error.RubyException;
    }

    /// The exception a fatal error carries, or `exc` when it is not one.
    pub fn unwrapFatal(self: *const Runtime, exc: Value) Value {
        if (exc.isHeapObject() and exc.classOf() == self.cFatal) return exc.cast(RException).message;
        return exc;
    }

    /// A thread died of `carrier`: the main thread raises it at its next check, which
    /// stops the whole program the way the fatal would have on main.
    pub fn deliverFatal(self: *Runtime, carrier: Value) void {
        if (self.pending_fatal.isNil()) self.pending_fatal = carrier;
        _ = self.interrupt.fetchOr(Interrupt.fatal, .release);
        self.scheduler.reactor.poke();
    }

    /// Every thread is waiting on another: the main thread raises `fatal` once it runs.
    pub fn deliverDeadlock(self: *Runtime) void {
        _ = self.interrupt.fetchOr(Interrupt.deadlock, .release);
    }

    /// From the timeslice timer's thread: whichever thread is running gives way at its
    /// next back edge.
    pub fn requestTimeslice(self: *Runtime) void {
        _ = self.interrupt.fetchOr(Interrupt.timeslice, .release);
    }

    /// From another Ractor: this one's main thread is killed at its next check.
    pub fn requestTerminate(self: *Runtime) void {
        _ = self.interrupt.fetchOr(Interrupt.terminate, .release);
        self.scheduler.reactor.poke();
    }

    /// Async-signal-safe: one atomic and one `write`.
    pub fn requestTrap(self: *Runtime) void {
        _ = self.interrupt.fetchOr(Interrupt.trap, .release);
        self.scheduler.reactor.poke();
    }

    /// From another Ractor: main's main thread takes its queued requests.
    pub fn requestService(self: *Runtime) void {
        _ = self.interrupt.fetchOr(Interrupt.request, .release);
        self.scheduler.reactor.poke();
    }

    pub fn requestFinalizers(self: *Runtime) void {
        _ = self.interrupt.fetchOr(Interrupt.finalizer, .release);
        self.scheduler.reactor.poke();
    }

    /// The parallel arrays can differ in length (or `finalizer_entries` can
    /// still be nil) if a collection fires mid-install.
    pub fn hasDeadFinalizers(self: *const Runtime) bool {
        if (!self.finalizer_targets.isHeapObject() or !self.finalizer_entries.isHeapObject()) return false;
        const targets = self.finalizer_targets.cast(WeakList).slots();
        const entries = self.finalizer_entries.cast(RArray).slice();
        const n = @min(targets.len, entries.len);
        for (targets[0..n], entries[0..n]) |slot, entry| {
            if (slot.isNil() and !entry.isNil()) return true;
        }
        return false;
    }

    /// Whether `checkInterrupts` would do something now. A regexp match stops early
    /// for it, so it must not stay true while the check does nothing.
    pub fn interruptActionable(self: *const Runtime) bool {
        const bits = self.interrupt.load(.acquire);
        if (bits & Interrupt.safepoint != 0) return true;
        if (!self.trapPending()) return false;
        if (self.scheduler.current != self.scheduler.main) return true;
        const fatal = Interrupt.fatal | Interrupt.deadlock | Interrupt.terminate;
        return bits & fatal != 0 or !self.scheduler.current.uninterruptible;
    }

    pub inline fn interruptPending(self: *const Runtime) bool {
        return self.interrupt.load(.monotonic) != 0;
    }

    /// Work only the main thread can do now: a fatal, a Ractor request, a trap
    /// handler, or dead finalizers. The scheduler wakes a parked main for it.
    pub fn trapPending(self: *const Runtime) bool {
        const bits = self.interrupt.load(.acquire);
        if (bits & (Interrupt.fatal | Interrupt.deadlock | Interrupt.terminate | Interrupt.request) != 0) return true;
        if (bits & Interrupt.trap != 0 and !self.in_trap) return true;
        return bits & Interrupt.finalizer != 0 and !self.in_trap and !self.in_finalizer;
    }

    pub fn checkInterrupts(self: *Runtime) Error!void {
        return self.checkInterruptsAt(false);
    }

    /// The check after a park (sleep, join, IO): where `handle_interrupt`'s
    /// `:on_blocking` lets an exception through.
    pub fn checkInterruptsBlocking(self: *Runtime) Error!void {
        return self.checkInterruptsAt(true);
    }

    fn checkInterruptsAt(self: *Runtime, blocking: bool) Error!void {
        if (self.interrupt.load(.acquire) & Interrupt.safepoint != 0) self.shared.barrier.safepoint(self);
        if (self.interrupt.load(.acquire) & Interrupt.timeslice != 0) {
            _ = self.interrupt.fetchAnd(~Interrupt.timeslice, .acq_rel);
            self.scheduler.preempt();
        }
        try self.checkThreadInterrupt(blocking);
        if (!self.trapPending()) return;
        if (self.scheduler.current != self.scheduler.main) {
            self.scheduler.yieldForInterrupt();
            return self.checkThreadInterrupt(blocking);
        }
        if (self.interrupt.load(.acquire) & Interrupt.fatal != 0) {
            _ = self.interrupt.fetchAnd(~Interrupt.fatal, .acq_rel);
            self.ec().errinfo = self.pending_fatal;
            self.pending_fatal = Value.qnil;
            return error.RubyException;
        }
        if (self.interrupt.load(.acquire) & Interrupt.deadlock != 0) {
            _ = self.interrupt.fetchAnd(~Interrupt.deadlock, .acq_rel);
            return self.raiseWith(self.eFatal, "No live threads left. Deadlock?");
        }
        if (self.interrupt.load(.acquire) & Interrupt.terminate != 0) {
            _ = self.interrupt.fetchAnd(~Interrupt.terminate, .acq_rel);
            return self.raiseKill();
        }
        if (self.interrupt.load(.acquire) & Interrupt.request != 0 and !self.scheduler.current.uninterruptible) {
            _ = self.interrupt.fetchAnd(~Interrupt.request, .acq_rel);
            const serve = try self.intern("__serve_requests");
            _ = try self.funcall(self.cRactor, serve, &.{});
        }
        if (self.interrupt.load(.acquire) & Interrupt.finalizer != 0 and
            !self.in_trap and !self.in_finalizer and !self.scheduler.current.uninterruptible)
        {
            self.runDeadFinalizers();
        }
        if (self.interrupt.load(.acquire) & Interrupt.trap == 0) return;
        // A signal during a handler waits for it to finish rather than nesting, and one
        // during a Mutex re-lock in `ensure` waits for the lock.
        if (self.in_trap or self.scheduler.current.uninterruptible) return;

        // Cleared first, so a signal that lands mid-handler sets it again.
        _ = self.interrupt.fetchAnd(~Interrupt.trap, .acq_rel);
        self.in_trap = true;
        defer self.in_trap = false;
        try self.runPending(&signal.pending);
    }

    /// Take the first kill or exception another thread sent the current one that the
    /// `Thread.handle_interrupt` masks let through; the rest stay queued in order.
    pub fn checkThreadInterrupt(self: *Runtime, blocking: bool) Error!void {
        if (!self.scheduler.initialized) return;
        const ts = self.scheduler.current;
        if (ts.uninterruptible) return;
        if (!ts.pending_interrupts.isHeapObject() or ts.pending_interrupts.cast(RArray).len() == 0) return;
        const never = try self.intern("never");
        const on_blocking = try self.intern("on_blocking");
        // Nothing allocates from here until the interrupt is taken.
        const queue = ts.pending_interrupts.cast(RArray);
        for (queue.slice(), 0..) |x, i| {
            switch (self.interruptTiming(ts.interrupt_masks, x, never, on_blocking)) {
                .immediate => {},
                .on_blocking => if (!blocking) continue,
                .never => continue,
            }
            if (x == kill_token) {
                queue.clear();
                return self.raiseKill();
            }
            self.ec().errinfo = try queue.deleteAt(self, i);
            if (self.trace_events != 0) self.ec().trace.raised = true;
            return error.RubyException;
        }
    }

    const InterruptTiming = enum { immediate, on_blocking, never };
    /// What a kill is queued and masked as (CRuby's too), so `Object => :never` holds
    /// it and `RuntimeError => :never` does not.
    pub const kill_token = Value.fromInt(0);

    /// What the innermost `handle_interrupt` mask naming `exc`'s class says about it;
    /// `:immediate` when none does.
    fn interruptTiming(self: *Runtime, masks: Value, exc: Value, never: SymbolId, on_blocking: SymbolId) InterruptTiming {
        if (!masks.isHeapObject()) return .immediate;
        const stack = masks.cast(RArray).slice();
        var i = stack.len;
        while (i > 0) {
            i -= 1;
            const flat = stack[i].cast(RArray).slice();
            var j: usize = 0;
            while (j + 1 < flat.len) : (j += 2) {
                if (!self.isKindOf(exc, flat[j])) continue;
                const action = flat[j + 1].toSymbolId();
                if (action == never) return .never;
                if (action == on_blocking) return .on_blocking;
                return .immediate;
            }
        }
        return .immediate;
    }

    /// Queue a kill (`exc == kill_token`) or an exception for `ts` to take.
    pub fn queueInterrupt(self: *Runtime, ts: *ThreadState, exc: Value) Error!void {
        const scope = self.newScope();
        defer scope.release();
        const h = scope.holdRef(exc);
        if (!ts.pending_interrupts.isHeapObject()) ts.pending_interrupts = try RArray.init(self, 2, self.cArray);
        try ts.pending_interrupts.cast(RArray).push(self, h.get());
    }

    fn runPending(self: *Runtime, pending: []std.atomic.Value(u32)) Error!void {
        errdefer for (pending) |*count| {
            if (count.load(.monotonic) > 0) {
                _ = self.interrupt.fetchOr(Interrupt.trap, .release);
                break;
            }
        };
        for (pending[1..], 1..) |*count, s| {
            while (takeOne(count)) {
                // Re-read each time: a handler can re-trap, and the call can move the Array.
                const h = self.trapHandler(s);
                if (h.isNil()) switch (signal.actionFor(self, s)) {
                    // Arrived before a re-trap took the Ruby handler away.
                    .none => continue,
                    .raise => return self.raiseSignal(s),
                    .exit => {
                        const msg = try self.newString("exit");
                        return self.raiseException(try self.callRuby(self.eSystemExit, "new", &.{msg}));
                    },
                };
                try self.runTrapHandler(h, s);
            }
        }
    }

    /// Ruby's default for an untrapped signal: `Interrupt` (with no message, as CRuby
    /// has it) for `INT`, `SignalException` for the rest.
    fn raiseSignal(self: *Runtime, signo: usize) Error {
        if (signo == @backingInt(std.c.SIG.INT)) {
            const empty = try self.newString("");
            return self.raiseException(try self.callRuby(self.eInterrupt, "new", &.{empty}));
        }
        return self.raiseException(try self.callRuby(self.eSignalException, "new", &.{Value.fromInt(@intCast(signo))}));
    }

    /// A String command is Ruby code, run at the top level.
    fn runTrapHandler(self: *Runtime, h: Value, signo: usize) Error!void {
        if (h.isString()) {
            const scope = self.newScope();
            defer scope.release();
            const code = scope.holdRef(h);
            const id = try self.intern("TOPLEVEL_BINDING");
            const top = self.cObject.cast(RClass).constGet(id) orelse return;
            _ = try self.dispatch(.eval, top, &.{code.get()});
            return;
        }
        _ = try self.callRuby(h, "call", &.{Value.fromInt(@intCast(signo))});
    }

    pub fn trapHandler(self: *const Runtime, signo: usize) Value {
        if (!self.shared.trap_handlers.isArray()) return Value.qnil;
        return self.shared.trap_handlers.cast(RArray).get(@intCast(signo)) catch Value.qnil;
    }

    /// `nil` clears the slot.
    pub fn setTrapHandler(self: *Runtime, signo: usize, handler: Value) Error!void {
        const scope = self.newScope();
        defer scope.release();
        const h = scope.holdRef(handler);
        if (!self.shared.trap_handlers.isArray()) {
            const fresh = try RArray.init(self, signal.nsig, self.cArray);
            for (0..signal.nsig) |_| fresh.cast(RArray).pushPresized(self.heap, Value.qnil);
            self.shared.trap_handlers = fresh;
        }
        _ = try self.shared.trap_handlers.cast(RArray).put(self, Value.fromInt(@intCast(signo)), h.get());
    }

    pub fn enableSignalWakeup(self: *Runtime) !void {
        return self.scheduler.reactor.enableWakeup(self.mem);
    }

    fn takeOne(count: *std.atomic.Value(u32)) bool {
        var cur = count.load(.monotonic);
        while (cur > 0) {
            cur = count.cmpxchgWeak(cur, cur - 1, .acq_rel, .monotonic) orelse return true;
        }
        return false;
    }

    pub fn ensure(self: *Runtime, b_proc: EnsureFn, data1: Value, e_proc: EnsureFn, data2: Value) Error!Value {
        if (b_proc(self, data1)) |result| {
            _ = try e_proc(self, data2);
            return result;
        } else |err| {
            // Hold the in-flight exception across the ensure proc. `errinfo` is a GC
            // root, but `e_proc` can allocate and relocate the exception object, so a
            // by-value copy would go stale; a handle re-reads the moved slot. `e_proc`
            // may also clobber `errinfo` itself (e.g. by rescuing), so we restore it.
            const scope = self.newScope();
            defer scope.release();
            const saved = scope.holdRef(self.ec().errinfo);
            _ = try e_proc(self, data2);
            self.ec().errinfo = saved.get();
            return err;
        }
    }

    pub fn setEndProc(self: *Runtime, blk: Value) !Value {
        const scope = self.newScope();
        defer scope.release();
        const b = scope.holdRef(blk);

        // Built on first use: a program that never registers a handler should not pay
        // for the array. `newArray` allocates, so the block is held across it.
        if (!self.shared.end_procs.isArray()) self.shared.end_procs = try RArray.init(self, 0, self.cArray);
        try self.shared.end_procs.cast(RArray).push(self, b.get());
        return b.get();
    }

    pub fn runEndProcs(self: *Runtime, report: RescueFn, data: Value) bool {
        var ok = true;
        const outer_scope = self.newScope();
        defer outer_scope.release();
        const initial_errinfo = outer_scope.holdRef(self.ec().errinfo);
        defer self.ec().errinfo = initial_errinfo.get();

        if (self.scheduler.current.fiber_scheduled) {
            _ = self.callRuby(self.cFiber, "finish_scheduler", &.{}) catch {};
            self.ec().errinfo = initial_errinfo.get();
        }
        // `trap("EXIT")` runs first, once.
        const trap_exit = self.trapHandler(0);
        if (!trap_exit.isNil()) {
            const scope = self.newScope();
            defer scope.release();
            const h = scope.holdRef(trap_exit);
            const saved = scope.holdRef(self.ec().errinfo);
            self.setTrapHandler(0, Value.qnil) catch {};
            self.runTrapHandler(h.get(), 0) catch |err| {
                ok = false;
                if (err == error.RubyException) {
                    const exc = self.ec().errinfo;
                    self.ec().errinfo = Value.qnil;
                    _ = report(self, exc, data) catch {};
                }
            };
            self.ec().errinfo = saved.get();
        }
        while (self.shared.end_procs.isArray()) {
            const scope = self.newScope();
            defer scope.release();

            if (self.shared.end_procs.cast(RArray).len() == 0) break;
            // Popped and rooted before the call: the handler runs arbitrary Ruby, and
            // the array slot it came from is no longer holding it.
            const blk = scope.holdRef(self.shared.end_procs.cast(RArray).pop());

            // `errinfo` is restored after each handler unless the handler itself
            // raises, in which case the new exception becomes `$!` for later ones.
            var saved = scope.holdRef(self.ec().errinfo);
            _ = self.vm.callBlock(blk.get(), &.{}) catch |err| {
                if (err != error.RubyException) {
                    // Out of memory or a VM limit: there is nothing left to run
                    // handlers with, so stop rather than loop on a failing call.
                    ok = false;
                    break;
                }
                const exc = scope.holdRef(self.ec().errinfo);
                self.ec().errinfo = Value.qnil;
                _ = report(self, exc.get(), data) catch {};
                saved = exc;
                ok = false;
            };
            self.ec().errinfo = saved.get();
        }
        self.runAllFinalizers();
        return ok;
    }

    pub fn defineFinalizer(self: *Runtime, obj_in: Value, action_in: Value) Error!Value {
        if (!obj_in.isHeapObject() or obj_in.isBignum() or obj_in.isFloat()) {
            return self.raisef(self.eArgumentError, "cannot define finalizer for {s}", .{self.nameOfClassOf(obj_in)});
        }
        if (obj_in.isFrozen()) return self.raiseFrozen(obj_in);

        const scope = self.newScope();
        defer scope.release();
        const obj = scope.holdRef(obj_in);
        const action = scope.holdRef(action_in);

        const refs_obj = (action.get().isLayout(.block) and action.get().cast(RBlock).self == obj.get()) or
            (action.get().isLayout(.bound_method) and action.get().cast(RMethodObj).recv == obj.get());
        if (refs_obj) {
            try self.warn(null, null, "finalizer references object to be finalized");
        }

        if (!self.finalizer_targets.isHeapObject()) {
            self.finalizer_targets = try WeakList.initDefault(self);
            self.finalizer_entries = try RArray.init(self, 0, self.cArray);
        }

        var found_idx: ?usize = null;
        var free_idx: ?usize = null;
        for (self.finalizer_targets.cast(WeakList).slots(), 0..) |slot, i| {
            if (slot == obj.get()) {
                found_idx = i;
                break;
            }
            if (free_idx == null and slot.isNil() and self.finalizer_entries.cast(RArray).slice()[i].isNil()) {
                free_idx = i;
            }
        }

        const chosen = scope.holdRef(action.get());
        if (found_idx) |idx| {
            const entry = self.finalizer_entries.cast(RArray).slice()[idx];
            const callables = scope.holdRef(entry.cast(RArray).slice()[1]);
            var dup_found = false;
            var j: usize = 0;
            while (j < callables.get().cast(RArray).len()) : (j += 1) {
                const existing = scope.holdRef(callables.get().cast(RArray).slice()[j]);
                const eq = try self.dispatch(.@"==", existing.get(), &.{action.get()});
                if (eq.isTruthy()) {
                    chosen.set(existing.get());
                    dup_found = true;
                    break;
                }
            }
            if (!dup_found) {
                try callables.get().cast(RArray).push(self, action.get());
            }
        } else {
            const obj_id = scope.holdRef(try RObject.objObjectId(self, obj.get()));
            const callables = scope.hold(RArray, try RArray.init(self, 1, self.cArray));
            callables.ptr().pushPresized(self.heap, action.get());
            const entry = scope.hold(RArray, try RArray.init(self, 2, self.cArray));
            entry.ptr().pushPresized(self.heap, obj_id.get());
            entry.ptr().pushPresized(self.heap, callables.get());

            try self.installFinalizerEntry(obj.get(), entry.get(), free_idx);
        }

        const ret = scope.hold(RArray, try RArray.init(self, 2, self.cArray));
        ret.ptr().pushPresized(self.heap, Value.fromInt(0));
        ret.ptr().pushPresized(self.heap, chosen.get());
        return ret.get();
    }

    /// Installs `entry_in` for `target_in` in `finalizer_targets`/`finalizer_entries`,
    /// reusing `free_idx` when available, and marks `target_in` as finalized.
    fn installFinalizerEntry(self: *Runtime, target_in: Value, entry_in: Value, free_idx: ?usize) Error!void {
        const scope = self.newScope();
        defer scope.release();
        const target = scope.holdRef(target_in);
        const entry = scope.holdRef(entry_in);
        if (free_idx) |idx| {
            self.finalizer_targets.cast(WeakList).setSlot(self, idx, target.get());
            _ = try self.finalizer_entries.cast(RArray).put(self, Value.fromInt(@intCast(idx)), entry.get());
        } else {
            self.finalizer_targets = try WeakList.push(self, self.finalizer_targets, target.get());
            errdefer self.finalizer_targets.cast(WeakList).pop();
            try self.finalizer_entries.cast(RArray).push(self, entry.get());
        }
        object.setHasFinalizer(target.get());
    }

    pub fn undefineFinalizer(self: *Runtime, obj_in: Value) Error!Value {
        if (!obj_in.isHeapObject() or obj_in.isBignum() or obj_in.isFloat() or obj_in.isFrozen()) {
            return self.raiseFrozen(obj_in);
        }
        if (!object.hasFinalizer(obj_in)) return obj_in;
        object.clearHasFinalizer(obj_in);
        if (self.finalizer_targets.isHeapObject()) {
            const scope = self.newScope();
            defer scope.release();
            const obj = scope.holdRef(obj_in);
            const targets = self.finalizer_targets.cast(WeakList);
            for (targets.slots(), 0..) |slot, i| {
                if (slot == obj.get()) {
                    targets.clearSlot(i);
                    _ = try self.finalizer_entries.cast(RArray).put(self, Value.fromInt(@intCast(i)), Value.qnil);
                    break;
                }
            }
            return obj.get();
        }
        return obj_in;
    }

    /// Copies finalizers registered on `orig_in` onto `dest_in` (used by `objInitCopy`),
    /// giving `dest_in` its own `object_id` and independent callable list.
    pub fn copyFinalizer(self: *Runtime, dest_in: Value, orig_in: Value) Error!void {
        std.debug.assert(dest_in != orig_in);
        std.debug.assert(dest_in.isHeapObject() and !dest_in.isBignum() and !dest_in.isFloat());
        std.debug.assert(object.hasFinalizer(orig_in));
        // A shareable frozen object finalized in another Ractor has no table entry here.
        if (!self.finalizer_targets.isHeapObject()) return;

        var orig_idx: ?usize = null;
        for (self.finalizer_targets.cast(WeakList).slots(), 0..) |slot, i| {
            if (slot == orig_in) {
                orig_idx = i;
                break;
            }
        }
        const idx = orig_idx orelse return;
        const orig_entry = self.finalizer_entries.cast(RArray).slice()[idx];
        std.debug.assert(orig_entry.isArray());

        const scope = self.newScope();
        defer scope.release();
        const dest = scope.holdRef(dest_in);
        const orig_callables = scope.holdRef(orig_entry.cast(RArray).slice()[1]);

        const obj_id = scope.holdRef(try RObject.objObjectId(self, dest.get()));
        const len = orig_callables.get().cast(RArray).len();
        const callables = scope.hold(RArray, try RArray.init(self, len, self.cArray));
        for (orig_callables.get().cast(RArray).slice()) |cb| {
            callables.ptr().pushPresized(self.heap, cb);
        }
        const entry = scope.hold(RArray, try RArray.init(self, 2, self.cArray));
        entry.ptr().pushPresized(self.heap, obj_id.get());
        entry.ptr().pushPresized(self.heap, callables.get());

        var dest_idx: ?usize = null;
        var free_idx: ?usize = null;
        for (self.finalizer_targets.cast(WeakList).slots(), 0..) |slot, i| {
            if (slot == dest.get()) {
                dest_idx = i;
                break;
            }
            if (free_idx == null and slot.isNil() and self.finalizer_entries.cast(RArray).slice()[i].isNil()) {
                free_idx = i;
            }
        }

        if (dest_idx) |di| {
            _ = try self.finalizer_entries.cast(RArray).put(self, Value.fromInt(@intCast(di)), entry.get());
            object.setHasFinalizer(dest.get());
        } else {
            try self.installFinalizerEntry(dest.get(), entry.get(), free_idx);
        }
    }

    fn invokeFinalizerEntry(self: *Runtime, entry_in: Value) void {
        const scope = self.newScope();
        defer scope.release();
        const entry = scope.holdRef(entry_in);
        const obj_id = scope.holdRef(entry.get().cast(RArray).slice()[0]);
        const callables = scope.holdRef(entry.get().cast(RArray).slice()[1]);
        const saved = scope.holdRef(self.ec().errinfo);
        defer self.ec().errinfo = saved.get();

        var j: usize = 0;
        while (j < callables.get().cast(RArray).len()) : (j += 1) {
            const callable = scope.holdRef(callables.get().cast(RArray).slice()[j]);
            _ = self.callRuby(callable.get(), "call", &.{obj_id.get()}) catch |err| {
                if (err != error.RubyException) break;
                const exc = scope.holdRef(self.ec().errinfo);
                self.ec().errinfo = Value.qnil;
                if (!self.isKindOf(exc.get(), self.eSystemExit)) {
                    const insp = self.callRuby(callable.get(), "inspect", &.{}) catch Value.qnil;
                    const c_str = if (insp.isString()) insp.cast(RString).slice() else "finalizer";
                    const e_cls = self.nameOfClassOf(exc.get());
                    const e_msg = if (self.isExceptionInstance(exc.get()) and exc.get().cast(RException).message.isString())
                        exc.get().cast(RException).message.cast(RString).slice()
                    else
                        "";
                    const warn_msg = std.fmt.allocPrint(self.mem, "Exception in finalizer {s}\n{s}: {s}", .{ c_str, e_cls, e_msg }) catch null;
                    if (warn_msg) |m| {
                        defer self.mem.free(m);
                        self.warn(null, null, m) catch {};
                    }
                }
            };
        }
    }

    pub fn runDeadFinalizers(self: *Runtime) void {
        if (self.in_finalizer) return;
        if (!self.finalizer_targets.isHeapObject() or !self.finalizer_entries.isHeapObject()) {
            _ = self.interrupt.fetchAnd(~Interrupt.finalizer, .acq_rel);
            return;
        }
        self.in_finalizer = true;
        defer self.in_finalizer = false;
        var progress = true;
        while (progress) {
            progress = false;
            var i: usize = 0;
            while (i < self.finalizer_targets.cast(WeakList).slots().len) : (i += 1) {
                if (self.finalizer_targets.cast(WeakList).slots()[i].isNil() and
                    !self.finalizer_entries.cast(RArray).slice()[i].isNil())
                {
                    const scope = self.newScope();
                    defer scope.release();
                    const entry = scope.holdRef(self.finalizer_entries.cast(RArray).slice()[i]);
                    _ = self.finalizer_entries.cast(RArray).put(self, Value.fromInt(@intCast(i)), Value.qnil) catch {};
                    progress = true;
                    self.invokeFinalizerEntry(entry.get());
                }
            }
        }
        // Clear before the final scan so a collection on another Ractor cannot
        // have its wakeup erased; anything still dead re-arms.
        _ = self.interrupt.fetchAnd(~Interrupt.finalizer, .acq_rel);
        if (self.hasDeadFinalizers()) self.requestFinalizers();
    }

    pub fn runAllFinalizers(self: *Runtime) void {
        if (!self.finalizer_targets.isHeapObject()) return;
        var progress = true;
        while (progress) {
            progress = false;
            var i: usize = 0;
            while (i < self.finalizer_entries.cast(RArray).len()) : (i += 1) {
                if (!self.finalizer_entries.cast(RArray).slice()[i].isNil()) {
                    const scope = self.newScope();
                    defer scope.release();
                    const entry = scope.holdRef(self.finalizer_entries.cast(RArray).slice()[i]);
                    self.finalizer_targets.cast(WeakList).slots()[i] = Value.qnil;
                    _ = self.finalizer_entries.cast(RArray).put(self, Value.fromInt(@intCast(i)), Value.qnil) catch {};
                    progress = true;
                    self.invokeFinalizerEntry(entry.get());
                }
            }
        }
    }

    pub fn symbolCount(self: *Runtime) usize {
        return self.shared.symbols.count();
    }

    pub fn newString(self: *Runtime, bytes: []const u8) !Value {
        return RString.init(self, bytes, self.cString);
    }

    pub fn newStringIn(self: *Runtime, bytes: []const u8, enc: encoding.Enc) !Value {
        return RString.initIn(self, bytes, self.cString, enc);
    }

    /// A frozen string literal, for an ISeq's constant pool.
    pub fn newFrozenString(self: *Runtime, bytes: []const u8) !Value {
        return RString.initFrozen(self, bytes, self.cString);
    }

    pub fn newFrozenStringIn(self: *Runtime, bytes: []const u8, enc: encoding.Enc) !Value {
        return RString.initFrozenIn(self, bytes, self.cString, enc);
    }

    /// Build an exception of `class` with `message`, for a raise from Zig. `class` is
    /// whatever `raise` was handed, so it is checked here rather than trusted.
    pub fn newException(self: *Runtime, class: Value, message: Value) !Value {
        if (!class.isClass()) return self.raiseWith(self.eTypeError, "exception class/object expected");
        return RException.init(self, class, message);
    }

    pub fn isExceptionInstance(self: *const Runtime, v: Value) bool {
        _ = self;
        return v.isHeapObject() and v.header().bits.layout == .exception;
    }

    /// Put `exc` in flight, chaining any current `$!` as its cause.
    pub fn raiseException(self: *Runtime, exc: Value) Error {
        RException.setupCause(self, exc, Value.qundef, false) catch {};
        self.ec().errinfo = exc;
        if (self.trace_events != 0) self.ec().trace.raised = true;
        return error.RubyException;
    }

    /// Build an exception and report it as in flight. Every interpreter site that
    /// used to `return error.SomethingRubyish` becomes a call to this.
    pub fn raiseWith(self: *Runtime, class: Value, message: []const u8) Error {
        // Not through `newException`: that one checks its class and reports the failure
        // by raising, which would come back here. Every caller below passes a class
        // straight out of a bootstrap field, so the assert is the whole check needed.
        std.debug.assert(class.isClass());
        // `class` is a by-value copy out of a root slot, and `newString` below allocates:
        // a compacting collection there moves the class and leaves this frame holding its
        // old address, which the exception would then carry as its class word.
        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        // If building the message or the exception fails there is nothing better to
        // report than the allocation failure itself, so let it propagate: an
        // out-of-memory during a raise is not a Ruby-level condition.
        const msg = self.newString(message) catch |err| return err;
        const exc = RException.init(self, cls.get(), msg) catch |err| return err;
        return self.raiseException(exc);
    }

    /// `raiseWith` with a formatted message, for the ones that name a class or a method.
    pub fn raisef(self: *Runtime, class: Value, comptime fmt: []const u8, args: anytype) Error {
        const msg = std.fmt.allocPrint(self.mem, fmt, args) catch |err| return err;
        defer self.mem.free(msg);
        return self.raiseWith(class, msg);
    }

    /// The `Warning[:performance]` warning for a class that reached `shape.max_variations`.
    pub fn warnShapeVariations(self: *Runtime, class: Value) Error!void {
        if (self.mWarning == Value.absent) return;
        const scope = self.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const category = self.id2sym(try self.intern("performance"));
        if (!(try self.callRuby(self.mWarning, "[]", &.{category})).isTruthy()) return;

        var buf: [128]u8 = undefined;
        const message = try std.fmt.allocPrint(
            self.mem,
            "The class {s} reached {d} shape variations, instance variables accesses will be slower and memory usage increased.\n" ++
                "It is recommended to define instance variables in a consistent order, for instance by eagerly defining them all in the #initialize method.",
            .{ cls.get().cast(RClass).class2name(&buf), shape.max_variations },
        );
        defer self.mem.free(message);
        try self.warnAtCaller(message);
    }

    /// `warn`, located at the nearest frame outside the builtins.
    pub fn warnAtCaller(self: *Runtime, message: []const u8) Error!void {
        const infos = try interp.resolveStack(self.mem, self.ec());
        defer self.mem.free(infos);
        const at: ?interp.FrameInfo = for (infos) |info| {
            const p = info.path orelse continue;
            if (!std.mem.startsWith(u8, self.id2name(p), "<internal:")) break info;
        } else null;
        const path = if (at) |a| self.id2name(a.path.?) else null;
        const line: ?i32 = if (at) |a| if (a.line) |l| @intCast(l) else null else null;
        try self.warn(path, line, message);
    }

    /// Reading a global that was never set warns when `$VERBOSE` is true.
    pub fn warnUnsetGlobal(self: *Runtime, id: SymbolId) Error!void {
        if (self.globalGet(.@"$VERBOSE") != Value.qtrue or self.globalDefined(id)) return;
        const message = try std.fmt.allocPrint(self.mem, "global variable '{s}' not initialized", .{self.id2name(id)});
        defer self.mem.free(message);
        try self.warnAtCaller(message);
    }

    pub fn warnDeprecatedConst(self: *Runtime, owner_in: Value, id: SymbolId, caller_pc: ?usize) Error!void {
        std.debug.assert(self.mWarning != Value.absent);
        const scope = self.newScope();
        defer scope.release();
        const owner = scope.holdRef(owner_in);

        const saved_pc = self.ec().pc;
        if (caller_pc) |pc| self.ec().pc = pc;
        defer self.ec().pc = saved_pc;

        const infos = try interp.resolveStack(self.mem, self.ec());
        defer self.mem.free(infos);
        const at: ?interp.FrameInfo = for (infos) |info| {
            const p = info.path orelse continue;
            if (!std.mem.startsWith(u8, self.id2name(p), "<internal:")) break info;
        } else null;

        const path_val = scope.holdRef(if (at) |a| try self.newString(self.id2name(a.path.?)) else Value.qnil);
        const line_val = if (at) |a| if (a.line) |l| Value.fromInt(@intCast(l)) else Value.qnil else Value.qnil;
        const method_id = try self.intern("deprecated_constant");
        _ = self.dispatch(method_id, self.mWarning, &.{ owner.get(), self.id2sym(id), path_val.get(), line_val }) catch |err| switch (err) {
            error.RubyException => self.ec().errinfo = Value.qnil,
            error.OutOfMemory => return error.OutOfMemory,
            error.NotImplemented => {},
        };
    }

    /// Emits a categorized warning through `Warning.emit_category` with the
    /// innermost non-internal Ruby caller frame's location. Caller checks
    /// `$VERBOSE` and `Warning[category]` first so disabled paths skip formatting.
    pub fn emitCategoryWarning(self: *Runtime, category: Value, message: []const u8) Error!void {
        const scope = self.newScope();
        defer scope.release();

        const at = try interp.innermostFrame(self.mem, self.ec(), self, isUserPath);
        const msg_val = scope.holdRef(try self.newString(message));
        const path_val = scope.holdRef(if (at) |a| try self.newString(self.id2name(a.path.?)) else Value.qnil);
        const line_val = if (at) |a| if (a.line) |l| Value.fromInt(@intCast(l)) else Value.qnil else Value.qnil;
        const method_id = try self.intern("emit_category");
        _ = try self.dispatch(method_id, self.mWarning, &.{ category, msg_val.get(), path_val.get(), line_val });
    }

    pub fn warn(self: *Runtime, path: ?[]const u8, line: ?i32, message: []const u8) Error!void {
        return self.warnLevel(path, line, message, false);
    }

    /// `verbose_only` warnings need `$VERBOSE` true; the rest just not nil.
    pub fn warnLevel(self: *Runtime, path: ?[]const u8, line: ?i32, message: []const u8, verbose_only: bool) Error!void {
        const verbose = self.globalGet(.@"$VERBOSE");
        if (verbose == Value.qnil or (verbose_only and verbose != Value.qtrue)) return;

        const formatted = if (path) |p|
            if (line) |l|
                try std.fmt.allocPrint(self.mem, "{s}:{d}: warning: {s}\n", .{ p, l, message })
            else
                try std.fmt.allocPrint(self.mem, "{s}: warning: {s}\n", .{ p, message })
        else
            try std.fmt.allocPrint(self.mem, "warning: {s}\n", .{message});
        defer self.mem.free(formatted);

        const scope = self.newScope();
        defer scope.release();

        const str = scope.holdRef(try self.newString(formatted));
        const warn_mod = self.mWarning;
        if (warn_mod != Value.absent) {
            _ = self.callRuby(warn_mod, "warn", &.{str.get()}) catch |err| switch (err) {
                error.RubyException => self.ec().errinfo = Value.qnil,
                error.OutOfMemory => return error.OutOfMemory,
                error.NotImplemented => {},
            };
        } else {
            const stderr_val = self.globalGet(.@"$stderr");
            if (stderr_val.isHeapObject()) {
                _ = self.dispatch(.write, stderr_val, &.{str.get()}) catch |err| switch (err) {
                    error.RubyException => self.ec().errinfo = Value.qnil,
                    error.OutOfMemory => return error.OutOfMemory,
                    error.NotImplemented => {},
                };
            }
        }
    }

    fn raiseNameError(self: *Runtime, comptime class_field: []const u8, msg_slice: []const u8, id: SymbolId, recv_in: Value, args_in: Value) Error {
        const scope = self.newScope();
        defer scope.release();
        const recv = scope.holdRef(recv_in);
        const args = scope.holdRef(args_in);
        const msg = scope.holdRef(try self.newString(msg_slice));
        const exc = scope.holdRef(try @import("exception.zig").RException.init(self, @field(self, class_field), msg.get()));
        const id_name = try self.intern("@name");
        try exc.get().writeIvar(self, id_name, self.id2sym(id));
        const id_recv = try self.intern("@receiver");
        try exc.get().writeIvar(self, id_recv, recv.get());
        if (self.isKindOf(exc.get(), self.eNoMethodError)) {
            const id_args = try self.intern("@args");
            try exc.get().writeIvar(self, id_args, args.get());
            const id_private_call = try self.intern("@private_call");
            try exc.get().writeIvar(self, id_private_call, Value.fromBool(self.ec().miss.self_call));
        }
        return self.raiseException(exc.get());
    }

    /// `NoMethodError` worded as CRuby words it, `prefix` naming the kind of miss. The
    /// receiver half is CRuby's `%3$s%4$s` (`rb_make_no_method_exception`): named by what
    /// it is where that reads better than naming its class.
    fn raiseNoMethodAs(self: *Runtime, comptime class_field: []const u8, comptime prefix: []const u8, recv: Value, id: SymbolId, args: Value) Error {
        const name = self.shared.symbols.nameOf(id);
        var buf: [128]u8 = undefined;
        const msg = if (recv == Value.qnil)
            try std.fmt.allocPrint(self.mem, prefix ++ " '{s}' for nil", .{name})
        else if (recv == Value.qtrue)
            try std.fmt.allocPrint(self.mem, prefix ++ " '{s}' for true", .{name})
        else if (recv == Value.qfalse)
            try std.fmt.allocPrint(self.mem, prefix ++ " '{s}' for false", .{name})
        else if (recv.isClass())
            try std.fmt.allocPrint(self.mem, prefix ++ " '{s}' for class {s}", .{ name, recv.cast(RClass).class2name(&buf) })
        else if (recv.isModule())
            try std.fmt.allocPrint(self.mem, prefix ++ " '{s}' for module {s}", .{ name, recv.cast(RClass).class2name(&buf) })
        else if (recv == self.top_self)
            try std.fmt.allocPrint(self.mem, prefix ++ " '{s}' for main", .{name})
        else if (self.hasSingletonClass(recv))
            try std.fmt.allocPrint(self.mem, prefix ++ " '{s}' for #<{s}:0x{x:0>16}>", .{ name, self.nameOfClassOf(recv), recv.raw() })
        else
            try std.fmt.allocPrint(self.mem, prefix ++ " '{s}' for an instance of {s}", .{ name, self.nameOfClassOf(recv) });
        defer self.mem.free(msg);
        return self.raiseNameError(class_field, msg, id, recv, args);
    }

    /// An object with its own singleton class is named in errors by its address, not
    /// its class.
    fn hasSingletonClass(self: *Runtime, recv: Value) bool {
        const cls = self.classOf(recv);
        return cls.isClass() and cls.cast(RClass).attached == recv;
    }

    pub fn findMethodMissing(self: *Runtime, recv: Value) ?Value {
        const class = self.classOf(recv);
        var m = self.findInstanceMethod(class, .method_missing) orelse {
            // Undefined, which leaves the default one to raise.
            const default = self.findInstanceMethod(self.cBasicObject, .method_missing) orelse return null;
            return if (isDefaultMethodMissing(default.cast(RMethod).body())) default else null;
        };
        if (m.cast(RMethod).body().kind == .zsuper) m = self.resolveZSuper(class, m) orelse return null;
        return m;
    }

    pub fn isDefaultMethodMissing(def: *const RMethodDef) bool {
        return def.kind == .native and def.func() == @intFromPtr(comptime nativeWrap(methodMissingDefault).func);
    }

    /// The error for the call in `ec.miss`. `args` is an Array of its arguments, or nil if
    /// they aren't known.
    pub fn raiseMissing(self: *Runtime, recv: Value, id: SymbolId, args: Value) Error {
        return switch (self.ec().miss.kind) {
            .undefined => self.raiseNoMethodAs("eNoMethodError", "undefined method", recv, id, args),
            // A bare name, `foo`, that is neither a local nor a method.
            .name => self.raiseNoMethodAs("eNameError", "undefined local variable or method", recv, id, args),
            // `super` found no method above the running entry (`../ruby/vm_eval.c:995`).
            .super => self.raiseNoMethodAs("eNoMethodError", "super: no superclass method", recv, id, args),
            .private => self.raiseHiddenMethod(recv, id, .private, args),
            .protected => self.raiseHiddenMethod(recv, id, .protected, args),
        };
    }

    pub fn raiseNoMethod(self: *Runtime, recv: Value, id: SymbolId) Error {
        self.ec().miss = .{};
        return self.raiseMissing(recv, id, .qnil);
    }

    /// `super` in a class body, a module body, or `eval` — the frame's entry carries
    /// `RMethod.no_name` (`../ruby/vm_insnhelper.c:5086`).
    pub fn raiseSuperOutsideMethod(self: *Runtime) Error {
        return self.raiseWith(self.eNoMethodError, "super called outside of method");
    }

    /// `NoMethodError` for a private method reached through a non-`self` receiver,
    /// worded as CRuby words it.
    fn raiseHiddenMethod(self: *Runtime, recv: Value, id: SymbolId, visibility: RMethod.Visibility, args: Value) Error {
        const vis = @tagName(visibility);
        const name = self.shared.symbols.nameOf(id);
        var buf: [128]u8 = undefined;
        const msg = if (recv.isClass())
            try std.fmt.allocPrint(self.mem, "{s} method '{s}' called for class {s}", .{ vis, name, recv.cast(RClass).class2name(&buf) })
        else if (recv.isModule())
            try std.fmt.allocPrint(self.mem, "{s} method '{s}' called for module {s}", .{ vis, name, recv.cast(RClass).class2name(&buf) })
        else if (self.hasSingletonClass(recv))
            try std.fmt.allocPrint(self.mem, "{s} method '{s}' called for #<{s}:0x{x:0>16}>", .{ vis, name, self.nameOfClassOf(recv), recv.raw() })
        else
            try std.fmt.allocPrint(self.mem, "{s} method '{s}' called for an instance of {s}", .{ vis, name, self.nameOfClassOf(recv) });
        defer self.mem.free(msg);
        return self.raiseNameError("eNoMethodError", msg, id, recv, args);
    }

    /// `FrozenError`, naming `recv`'s class and what it inspects as. That runs Ruby, and what
    /// it raises replaces the error. The error is always raised, so no caller has to care
    /// about its registers: a handler reads none.
    pub fn raiseFrozen(self: *Runtime, recv_in: Value) Error {
        const scope = self.newScope();
        defer scope.release();
        const recv = scope.holdRef(if (recv_in.isClass() and recv_in.cast(RClass).attached != Value.absent)
            recv_in.cast(RClass).attached
        else
            recv_in);

        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.mem);
        const to_s = try self.intern("to_s");
        const inspect = try self.intern("inspect");
        const class_name = try self.dispatch(to_s, self.realClassOf(recv.get()), &.{});
        try text.appendSlice(self.mem, "can't modify frozen ");
        if (class_name.isString()) try text.appendSlice(self.mem, class_name.cast(RString).slice());
        try text.appendSlice(self.mem, ": ");

        // An `inspect` that modifies the object would come back here forever.
        const mid_id = try self.intern("frozen_object");
        const context = self.ec();
        if (try context.recursionPush(self.mem, self.id2sym(mid_id), recv.get(), .qnil)) {
            defer context.recursionPop(self.id2sym(mid_id), recv.get(), .qnil);
            const inspected = scope.holdRef(try self.dispatch(inspect, recv.get(), &.{}));
            if (!inspected.get().isString()) inspected.set(try self.dispatch(to_s, inspected.get(), &.{}));
            if (inspected.get().isString()) try text.appendSlice(self.mem, inspected.get().cast(RString).slice());
        } else {
            try text.appendSlice(self.mem, " ...");
        }

        const msg = scope.holdRef(try self.newString(text.items));
        const exc = scope.holdRef(try @import("exception.zig").RException.init(self, self.eFrozenError, msg.get()));
        const id_recv = try self.intern("@receiver");
        try exc.get().writeIvar(self, id_recv, recv.get());
        return self.raiseException(exc.get());
    }

    /// `ArgumentError` for a fixed arity. A method whose arity is a range words its own.
    pub fn raiseArity(self: *Runtime, given: usize, expected: i32) Error {
        return self.raisef(
            self.eArgumentError,
            "wrong number of arguments (given {d}, expected {d})",
            .{ given, expected },
        );
    }

    /// `ArgumentError` for a variadic method (a `*rest` parameter): only a lower bound.
    pub fn raiseArityAtLeast(self: *Runtime, given: usize, min: usize) Error {
        return self.raisef(
            self.eArgumentError,
            "wrong number of arguments (given {d}, expected {d}+)",
            .{ given, min },
        );
    }

    pub fn raiseArityRange(self: *Runtime, given: usize, min: usize, max: usize) Error {
        return self.raisef(
            self.eArgumentError,
            "wrong number of arguments (given {d}, expected {d}..{d})",
            .{ given, min, max },
        );
    }

    pub fn raiseArityFor(self: *Runtime, arity: Arity, given: usize) Error {
        const min = arity.minPositional();
        const max = arity.maxPositional() orelse return self.raiseArityAtLeast(given, min);
        if (max == min) return self.raiseArity(given, @intCast(min));
        return self.raiseArityRange(given, min, max);
    }

    /// A keyword list as CRuby's messages write it: `:a, :b`.
    const KeywordList = struct {
        rt: *const Runtime,
        ids: []const SymbolId,

        pub fn format(self: KeywordList, w: *std.Io.Writer) std.Io.Writer.Error!void {
            for (self.ids, 0..) |id, i| {
                if (i > 0) try w.print(", ", .{});
                try w.print(":{s}", .{self.rt.shared.symbols.nameOf(id)});
            }
        }
    };

    /// Keywords the callee declares without a default that the call left out.
    pub fn raiseMissingKeywords(self: *Runtime, ids: []const SymbolId) Error {
        return self.raisef(self.eArgumentError, "missing keyword{s}: {f}", .{
            if (ids.len == 1) "" else "s",
            KeywordList{ .rt = self, .ids = ids },
        });
    }

    /// Keywords the call named that the callee never declared.
    pub fn raiseUnknownKeywords(self: *Runtime, ids: []const SymbolId) Error {
        return self.raisef(self.eArgumentError, "unknown keyword{s}: {f}", .{
            if (ids.len == 1) "" else "s",
            KeywordList{ .rt = self, .ids = ids },
        });
    }

    /// `raiseUnknownKeywords` for a `**` Hash, whose undeclared keys may be any
    /// object and are shown by `inspect`.
    pub fn raiseUnknownKeywordsIn(self: *Runtime, kw_hash: Value, declared: []const SymbolId) Error {
        const scope = self.newScope();
        defer scope.release();
        const held = scope.hold(RHash, kw_hash);
        const inspect_id = try self.intern("inspect");
        const keys = scope.hold(RArray, try RArray.init(self, held.ptr().size(), self.cArray));
        var it = held.ptr().iterator();
        while (it.next() catch unreachable) |pair| {
            keys.ptr().pushPresized(self.heap, pair.key);
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.mem);
        var count: usize = 0;
        for (0..keys.ptr().len()) |i| {
            const key = keys.ptr().get(@intCast(i)) catch unreachable;
            if (key.trySymbolId()) |kid| if (std.mem.indexOfScalar(SymbolId, declared, kid) != null) continue;
            const shown = try self.funcall(key, inspect_id, &.{});
            if (count > 0) try out.appendSlice(self.mem, ", ");
            try out.appendSlice(self.mem, if (shown.isString()) shown.cast(RString).slice() else "?");
            count += 1;
        }
        return self.raisef(self.eArgumentError, "unknown keyword{s}: {s}", .{ if (count == 1) "" else "s", out.items });
    }

    /// Use this for anything user facing that wants to look at the class
    pub fn realClassOf(self: *const Runtime, v: Value) Value {
        var cls = self.classOf(v);
        while (cls.isHeapObject() and cls.isFakeClass()) cls = cls.cast(RClass).getSuper();
        return cls;
    }

    /// The name of `v`'s class, for a message that has to say what something is.
    pub fn nameOfClassOf(self: *const Runtime, v: Value) []const u8 {
        return self.realClassOf(v).cast(RClass).class2name(&.{});
    }

    pub fn dupString(self: *Runtime, src: Value) !Value {
        return RString.initFrom(self, src, self.cString);
    }

    pub fn dupArray(self: *Runtime, src: Value) !Value {
        return RArray.toPlain(self, src);
    }

    pub fn dupFrozenString(self: *Runtime, src: Value) !Value {
        return RString.initFrozenFrom(self, src, self.cString);
    }

    pub fn newArray(self: *Runtime, cap: usize) !Value {
        return RArray.init(self, cap, self.cArray);
    }

    pub fn newRange(self: *Runtime, begin: Value, end: Value, exclude_end: bool) !Value {
        return RRange.init(self, self.cRange, begin, end, exclude_end);
    }

    pub fn newHash(self: *Runtime, cap: usize) !Value {
        return RHash.init(self, cap, self.cHash);
    }

    pub fn forEachRoot(self: *Runtime, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        // Every `Value`-typed field is a root and must be visited *as a slot*. A
        // parallel `globals` list once held **copies**; a moving collector updated the
        // copy and left the named field on a relocated cell, so `classOf` handed back a
        // dangling class for every fixnum. Walking the fields fixes that and retires
        // the list: a core class added later is rooted by construction. Roots that are
        // not named fields need their own walk, like the handle stack below.
        const info = @typeInfo(Runtime).@"struct";
        inline for (info.field_names, info.field_types) |name, FieldType| {
            if (FieldType == Value) {
                const slot = &@field(self, name);
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        }
        // The per-thread handle stacks are scanned via each thread's `scanRoots`; the
        // main thread exists from `makeMainThread` on, so there is no separate default.
        self.method_lookup_cache.clear();
    }

    pub fn gc(self: *Runtime) *Gc {
        return self.heap.gc;
    }

    pub fn collectNow(self: *Runtime) void {
        if (build_options.gc_backend == .zig) {
            self.gc().collectNow(self.heap);
        } else {
            self.heap.requestGc();
        }
    }

    pub fn gcForFd(self: *Runtime) void {
        // The bounded retry in `File.open` calls this again if one cycle freed nothing.
        @import("sampler.zig").saveGcReason(.fd_pressure);
        self.collectNow();
    }

    /// Fiber stacks live outside the heap, so only dead `Fiber`s' finalizers give
    /// them back.
    pub fn gcForStacks(self: *Runtime) void {
        @import("sampler.zig").saveGcReason(.stack_pressure);
        self.collectNow();
    }

    pub fn beforeFork(self: *Runtime) void {
        self.gc().beforeFork();
    }

    pub fn afterForkParent(self: *Runtime) void {
        self.gc().afterFork();
    }

    pub fn afterForkChild(self: *Runtime) void {
        self.gc().afterFork();
        self.scheduler.afterForkChild();
        var buffers = self.write_buffers;
        while (buffers) |b| : (buffers = b.next) {
            if (b.writer == null) continue;
            // The parent goes on writing these.
            b.consume(b.pending().len);
            b.writer = null;
        }
    }

    /// This Ractor's half of the teardown, before the `Gc` goes; `destroy` frees the
    /// rest after it. `Shared.deinit` does both.
    pub fn deinit(self: *Runtime) void {
        bridge.detachRuntime(self);
        // Frees the registry array only; the ECs it points at are owned by the VM
        // (main_ec) and by their fibers.
        self.scheduler.deinit(self.mem);
    }

    pub fn updateWatched(self: *Runtime) void {
        self.watched = self.profiler != null or self.trace_events != 0;
    }

    pub fn destroy(self: *Runtime) void {
        self.method_lookup_cache.deinit(self.mem);

        self.trace_lines.deinit(self.mem);
        self.mem.destroy(self.vm);
        self.heap.deinit(self.mem);
        self.mem.destroy(self);
    }
};

const class_mod = @import("class.zig");
const struct_mod = @import("struct.zig");
const Profiler = @import("profiler.zig").Profiler;
const testing = std.testing;
const Process = @import("process.zig").Process;

/// Expect `result` to have raised `class` with `message`, reading the object back out of
/// `errinfo` where a raise leaves it.
///
/// `class` comes in by pointer, not by value: `result` is evaluated before this call and
/// may have collected, so a `Value` argument would be the pre-collection address of a
/// class the compaction has since moved.
pub fn expectRaised(rt: *Runtime, class: *const Value, message: []const u8, result: anytype) !void {
    try testing.expect(class.isHeapObject());
    try testing.expectError(error.RubyException, result);
    try testing.expectEqual(class.*, rt.classOf(rt.ec().errinfo));
    try testing.expectEqualStrings(message, rt.ec().errinfo.cast(RException).message.cast(RString).slice());
}

pub fn expectRaised2(rt: *Runtime, class: Value, result: anytype) !void {
    try testing.expect(class.isHeapObject());
    try testing.expectError(error.RubyException, result);
    try testing.expectEqual(class, rt.classOf(rt.ec().errinfo));
}

test "an unset ivar reads as nil; a set one round-trips" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `@nope` is nil rather than an error, which is what keeps the eventual
    // `load_field` free of an allocator effect.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ unset = o.instance_variable_get(:@a)
        \\ o.instance_variable_set(:@a, 1)
        \\ [unset, o.instance_variable_get(:@a), o.instance_variable_get(:@b)]
    )).cast(RArray);

    try testing.expectEqual(Value.qnil, try out.get(0));
    try testing.expectEqual(Value.fromInt(1), try out.get(1));
    try testing.expectEqual(Value.qnil, try out.get(2));
}

test "the first ivar is embedded, and rebinding it does not advance the shape" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // One slot comes with the object, so the first ivar needs no cell at all. And
    // overwriting reuses the index, so the shape must not advance — an assignment to
    // a name the object already has is not a new variation.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@a, 1)
        \\ first = RubyVM::Shape.of(o)
        \\ o.instance_variable_set(:@a, 2)
        \\ again = RubyVM::Shape.of(o)
        \\ [first.storage, first.field_count, first.edge_name,
        \\  first.id == again.id, o.instance_variable_get(:@a), first.bound_types]
    )).cast(RArray);

    try testing.expectEqual(Value.fromSymbolId(try vm.intern("embedded")), try out.get(0));
    try testing.expectEqual(Value.fromInt(1), try out.get(1));
    try testing.expectEqual(Value.fromSymbolId(try vm.intern("@a")), try out.get(2));
    try testing.expectEqual(Value.qtrue, try out.get(3));
    try testing.expectEqual(Value.fromInt(2), try out.get(4));
    try testing.expectEqual(Value.qnil, try out.get(5));
}

test "a bound-type shape names its class by id, and the id finds the class again" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    const ints = object.TypeSet.initMany(&.{ .fixnum, .bignum }).toBits();
    const nil = object.TypeSet.initOne(.nil).toBits();
    // `[Integer, TFoo?]`
    const bound = try shape.boundTypeShape(rt, &.{
        .{ .atoms = ints },
        .{ .atoms = nil, .class = try vm.evalString(mem, "class TFoo; end; TFoo") },
    });
    try testing.expectEqual(bound, try shape.boundTypeShape(rt, &.{
        .{ .atoms = ints },
        .{ .atoms = nil, .class = try vm.evalString(mem, "TFoo") },
    }));

    _ = try vm.evalString(mem, "GC.start");
    const foo = try vm.evalString(mem, "TFoo");
    try testing.expectEqual(foo, shape.boundTypeClass(rt, foo.cast(RClass).type_id).?);
    try testing.expectEqual(null, shape.boundTypeClass(rt, foo.cast(RClass).type_id + 1_000_000));

    var src: [256]u8 = undefined;
    const out = try vm.evalString(mem, try std.fmt.bufPrint(&src,
        \\ s = RubyVM::Shape.find_by_id({d})
        \\ [s.bound_types == s.id, s.edge_name, s.field_count, s.bound_type, s.parent.bound_type, s.parent.parent.bound_type].inspect
    , .{@backingInt(bound)}));
    try testing.expectEqualStrings("[true, nil, 0, [TFoo, :nil], [:fixnum, :bignum], nil]", out.cast(RString).slice());
}

test "the second ivar spills, and takes the first with it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The second ivar cannot fit, so slot 0 stops being an ivar and becomes the
    // pointer. `@a` only survives if the spill copied it out first.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@a, 1)
        \\ before = RubyVM::Shape.of(o).storage
        \\ o.instance_variable_set(:@b, 2)
        \\ after = RubyVM::Shape.of(o)
        \\ [before, after.storage, after.field_count,
        \\  o.instance_variable_get(:@a), o.instance_variable_get(:@b), o.class]
    )).cast(RArray);

    try testing.expectEqual(Value.fromSymbolId(try vm.intern("embedded")), try out.get(0));
    try testing.expectEqual(Value.fromSymbolId(try vm.intern("spilled")), try out.get(1));
    try testing.expectEqual(Value.fromInt(2), try out.get(2));
    try testing.expectEqual(Value.fromInt(1), try out.get(3));
    try testing.expectEqual(Value.fromInt(2), try out.get(4));
    // Spilling must not change what the object *is*.
    try testing.expectEqual(vm.cObject(), try out.get(5));
}

test "a spilled object is the same size, and slot 0 becomes a fields cell" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const obj = try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@a, 1)
        \\ o.instance_variable_set(:@b, 2)
        \\ o
    );

    // Neither of these has a Ruby spelling: the cell size the collector reads back
    // out of the header, and the tag on whatever slot 0 now points at.
    try testing.expectEqual(object.RObject.cellSize(1), object.sizeOf(obj));
    try testing.expectEqual(object.Layout.fields, obj.cast(RObject).slots()[0].header().bits.layout);
}

/// A class whose `initialize` assigns three ivars, so its instances are born three
/// slots wide. `n` gates two of them, which is how a test gets a wide object with
/// slots nobody has written: the estimate counts assignments in the iseq, not the
/// ones a particular call reaches.
const wide_class =
    \\ class Wide
    \\   def initialize(n)
    \\     @a = 1
    \\     if n > 1
    \\       @b = 2
    \\       @c = 3
    \\     end
    \\   end
    \\ end
    \\
;

test "a wider-than-minimum object embeds more, and spills only once it is full" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem, wide_class ++
        \\ w = Wide.new(3)
        \\ born = RubyVM::Shape.of(w)
        \\ # Three ivars, three embedded slots: no cell at any point.
        \\ w.instance_variable_set(:@d, 4)
        \\ full = RubyVM::Shape.of(w)
        \\ [born.capacity, born.storage, born.field_count, full.storage, full.field_count,
        \\  w.instance_variable_get(:@a), w.instance_variable_get(:@d)]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(3), try out.get(0));
    try testing.expectEqual(Value.fromSymbolId(try vm.intern("embedded")), try out.get(1));
    try testing.expectEqual(Value.fromInt(3), try out.get(2));
    // The fourth is what spills, and the three earlier values have to come along.
    try testing.expectEqual(Value.fromSymbolId(try vm.intern("spilled")), try out.get(3));
    try testing.expectEqual(Value.fromInt(4), try out.get(4));
    try testing.expectEqual(Value.fromInt(1), try out.get(5));
    try testing.expectEqual(Value.fromInt(4), try out.get(6));
}

test "unwritten slots are undefined, and the collector sizes the object from the header" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Three slots wide with only `@a` assigned, so the slots past it stay unwritten —
    // including `baseSizeOf` recovering a size it cannot get from `@sizeOf`.
    const obj = try vm.evalString(mem, wide_class ++ "Wide.new(1)");

    try testing.expectEqual(3, obj.cast(RObject).capacity());
    try testing.expectEqual(object.RObject.cellSize(3), object.sizeOf(obj));
    try testing.expectEqual(Value.qundef, obj.cast(RObject).slots()[1]);
}

test "spilling drops the embedded references it copied out" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Three slots wide with two of them heap references, then a fourth ivar to force
    // the spill. The strings are now reachable only through the cell.
    const obj = try vm.evalString(mem,
        \\ class Spiller
        \\   def initialize; @a = "x"; @b = "y"; @c = 1; end
        \\ end
        \\ s = Spiller.new
        \\ s.instance_variable_set(:@d, 2)
        \\ s
    );
    try testing.expectEqual(.spilled, obj.cast(RObject).shape().layout);

    // The `.object` arm of `forEachReference` traces every slot holding a reference,
    // with no test for which layout the object is in. So a stale embedded copy of
    // `@a` would be traced as well and retain that string for the object's life. The
    // spill clearing the slots it copied out is what keeps that arm correct, and this
    // is that claim: two references out of a spilled object, its class and its cell.
    const Collect = struct {
        seen: [8]Value = undefined,
        n: usize = 0,
        fn f(c: *@This(), slot: *Value) void {
            c.seen[c.n] = slot.*;
            c.n += 1;
        }
        fn has(c: *const @This(), v: Value) bool {
            return std.mem.indexOfScalar(Value, c.seen[0..c.n], v) != null;
        }
    };
    var refs: Collect = .{};
    object.forEachReference(obj, &refs, Collect.f);
    try testing.expectEqual(2, refs.n);
    try testing.expect(refs.has(obj.classOf()));
    try testing.expect(refs.has(obj.cast(RObject).slots()[0]));
}

test "the fields cell grows, and the values set before the growth come with it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Six names against an initial capacity of four, so the cell is replaced part
    // way through and the earlier values only survive if the copy happens.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@v0, 0)
        \\ o.instance_variable_set(:@v1, 1)
        \\ o.instance_variable_set(:@v2, 2)
        \\ o.instance_variable_set(:@v3, 3)
        \\ o.instance_variable_set(:@v4, 4)
        \\ o.instance_variable_set(:@v5, 5)
        \\ [o.instance_variable_get(:@v0), o.instance_variable_get(:@v3),
        \\  o.instance_variable_get(:@v5), RubyVM::Shape.of(o).field_count, o]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(0), try out.get(0));
    try testing.expectEqual(Value.fromInt(3), try out.get(1));
    try testing.expectEqual(Value.fromInt(5), try out.get(2));
    try testing.expectEqual(Value.fromInt(6), try out.get(3));
    // No Ruby spelling: the cell has to have actually been replaced by a wider one.
    try testing.expect((try out.get(4)).cast(RObject).fieldsBase().len >= 6);
}

test "two objects written in the same order share a shape, and so share indices" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The whole point of a shape tree: `@a` then `@b` walks the same two edges the
    // second time, so one cached (shape, index) pair serves both receivers.
    const out = (try vm.evalString(mem,
        \\ a = Object.new
        \\ a.instance_variable_set(:@a, 1)
        \\ a.instance_variable_set(:@b, 2)
        \\ b = Object.new
        \\ b.instance_variable_set(:@a, 3)
        \\ b.instance_variable_set(:@b, 4)
        \\ [RubyVM::Shape.of(a).id, RubyVM::Shape.of(b).id, b.instance_variable_get(:@b)]
    )).cast(RArray);

    try testing.expectEqual(try out.get(0), try out.get(1));
    try testing.expectEqual(Value.fromInt(4), try out.get(2));
}

test "a frozen receiver raises FrozenError on an ivar store, and keeps the ivars it has" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A new name (which would transition the shape) and an overwrite of one it
    // already has (which would not). Both raise. Reads are unaffected and the
    // pre-freeze value is intact: `frozen` shares the shape word with `id`, so a
    // careless write to either would show up here.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@a, 1)
        \\ o.freeze
        \\ c = []
        \\ m = []
        \\ begin; o.instance_variable_set(:@b, 2); rescue => e; c << e.class; m << e.message; end
        \\ begin; o.instance_variable_set(:@a, 3); rescue => e; c << e.class; m << e.message; end
        \\ re = /\Acan't modify frozen Object: #<Object:0x[0-9a-f]{16} @a=1>\z/
        \\ [c.length, c[0], re.match?(m[0]), c[1], re.match?(m[1]),
        \\  o.instance_variable_get(:@a), o.instance_variable_get(:@b), o.frozen?]
    )).cast(RArray);

    // The class by identity, not by name: `expectRaised` checks it that way, and the
    // ported test would otherwise pass for any exception carrying the right message.
    try testing.expectEqual(Value.fromInt(2), try out.get(0));
    try testing.expectEqual(vm.eFrozenError(), try out.get(1));
    try testing.expectEqual(Value.qtrue, try out.get(2));
    try testing.expectEqual(vm.eFrozenError(), try out.get(3));
    try testing.expectEqual(Value.qtrue, try out.get(4));
    try testing.expectEqual(Value.fromInt(1), try out.get(5));
    try testing.expectEqual(Value.qnil, try out.get(6));
    try testing.expectEqual(Value.qtrue, try out.get(7));
}

test "FrozenError names the receiver" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `realClassOf` skips the metaclass, so a class reports `Class` and a module
    // `Module` — the same pair CRuby prints. Immediates are frozen by construction,
    // so they reach the same raise; nil is top-level `self`, which makes `@a = 1` at
    // the top level this error.
    const out = (try vm.evalString(mem,
        \\ class Sealed; end
        \\ Sealed.freeze
        \\ module Locked; end
        \\ Locked.freeze
        \\ r = []
        \\ [Sealed, Locked, nil, true, false, 1].each do |x|
        \\   begin
        \\     x.instance_variable_set(:@a, 1)
        \\   rescue => e
        \\     r << e.class
        \\     r << e.message
        \\   end
        \\ end
        \\ r
    )).cast(RArray);

    const expected = [_][]const u8{
        "can't modify frozen Class: Sealed",
        "can't modify frozen Module: Locked",
        "can't modify frozen NilClass: nil",
        "can't modify frozen TrueClass: true",
        "can't modify frozen FalseClass: false",
        "can't modify frozen Integer: 1",
    };
    try testing.expectEqual(expected.len * 2, out.len());
    for (expected, 0..) |want, i| {
        const at: i64 = @intCast(i * 2);
        try testing.expectEqual(vm.eFrozenError(), try out.get(at));
        try testing.expectEqualStrings(want, (try out.get(at + 1)).cast(RString).slice());
    }
}

test "a frozen class refuses a constant assignment" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The raise, and the constant genuinely not landing: a check that fired after
    // the store would still pass on the message alone.
    const out = (try vm.evalString(mem,
        \\ class Shut; end
        \\ Shut.freeze
        \\ c = nil
        \\ m = nil
        \\ begin; Shut::K = 1; rescue => e; c = e.class; m = e.message; end
        \\ after = nil
        \\ begin; Shut::K; rescue => e; after = e.class; end
        \\ [c, m, after]
    )).cast(RArray);

    try testing.expectEqual(vm.eFrozenError(), try out.get(0));
    try testing.expectEqualStrings("can't modify frozen Class: Shut", (try out.get(1)).cast(RString).slice());
    try testing.expectEqual(vm.eNameError(), try out.get(2));
}

test "FrozenError is a RuntimeError, so a bare rescue catches it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The ancestry stated as the behavior that depends on it: code meaning to catch
    // a frozen-object write writes `rescue RuntimeError` or less. An arm that failed
    // to match would let the exception out and fail the eval outright.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.freeze
        \\ r = []
        \\ begin; o.instance_variable_set(:@a, 1); rescue RuntimeError => e; r << e.class.name; end
        \\ begin; o.instance_variable_set(:@a, 1); rescue StandardError => e; r << e.class.name; end
        \\ begin; o.instance_variable_set(:@a, 1); rescue => e; r << e.class.name; end
        \\ r
    )).cast(RArray);

    try testing.expectEqual(3, out.len());
    for (0..3) |i| {
        try testing.expectEqualStrings("FrozenError", (try out.get(@intCast(i))).cast(RString).slice());
    }
}

test "a class stores its own ivars, and a subclass does not inherit them" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Class-level ivars are per-class storage, not looked up along the ancestor
    // chain — CRuby answers nil for the child too.
    const out = (try vm.evalString(mem,
        \\ class Parent; end
        \\ before = Parent.instance_variable_get(:@a)
        \\ Parent.instance_variable_set(:@a, 1)
        \\ class Child < Parent; end
        \\ [before, Parent.instance_variable_get(:@a), Child.instance_variable_get(:@a)]
    )).cast(RArray);

    try testing.expectEqual(Value.qnil, try out.get(0));
    try testing.expectEqual(Value.fromInt(1), try out.get(1));
    try testing.expectEqual(Value.qnil, try out.get(2));
}

test "a module and a singleton class have field storage too" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Both go through `RClass.initWithLayout`, so both are born spilled with a
    // fields cell. A singleton is the case that would break first if only `.class`
    // were wired up.
    const out = (try vm.evalString(mem,
        \\ module M; end
        \\ M.instance_variable_set(:@a, 1)
        \\ meta = class << Object.new; self; end
        \\ meta.instance_variable_set(:@a, 2)
        \\ [M.instance_variable_get(:@a), RubyVM::Shape.of(M).storage,
        \\  meta.instance_variable_get(:@a), RubyVM::Shape.of(meta).storage]
    )).cast(RArray);

    const spilled = Value.fromSymbolId(try vm.intern("spilled"));
    try testing.expectEqual(Value.fromInt(1), try out.get(0));
    try testing.expectEqual(spilled, try out.get(1));
    try testing.expectEqual(Value.fromInt(2), try out.get(2));
    try testing.expectEqual(spilled, try out.get(3));
}

test "a class past its initial fields capacity regrows and keeps every ivar" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A class is born `.spilled` with room for `RClass.initial_fields_cap`, so seven
    // names cross into `ensureFields`' grow-and-copy path. It stays spilled: there is
    // no embedded stage to leave.
    const out = (try vm.evalString(mem,
        \\ class Wide; end
        \\ Wide.instance_variable_set(:@a, 0)
        \\ Wide.instance_variable_set(:@b, 1)
        \\ Wide.instance_variable_set(:@c, 2)
        \\ Wide.instance_variable_set(:@d, 3)
        \\ Wide.instance_variable_set(:@e, 4)
        \\ Wide.instance_variable_set(:@f, 5)
        \\ Wide.instance_variable_set(:@g, 6)
        \\ [Wide.instance_variable_get(:@a), Wide.instance_variable_get(:@d),
        \\  Wide.instance_variable_get(:@g), RubyVM::Shape.of(Wide).storage,
        \\  RubyVM::Shape.of(Wide).field_count]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(0), try out.get(0));
    try testing.expectEqual(Value.fromInt(3), try out.get(1));
    try testing.expectEqual(Value.fromInt(6), try out.get(2));
    try testing.expectEqual(Value.fromSymbolId(try vm.intern("spilled")), try out.get(3));
    try testing.expectEqual(Value.fromInt(7), try out.get(4));
}

test "superclass mismatch" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.expectRaises(mem, vm.eTypeError(), "class Foo < String; end; class Foo < Object; end");

    try testing.expectEqualStrings("superclass mismatch for class Foo", result.getMessage().?.slice());
}

test "define class when original wasn't a class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // set Foo to 1
    const result = try vm.expectRaises(mem, vm.eTypeError(), "Foo = 1; class Foo < Object; end");

    try testing.expectEqualStrings("Foo is not a class\n-e:1: previous definition of Foo was here", result.getMessage().?.slice());
}

test "define class twice returns same value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Reopening `Foo` yields the same class object, and it is a `Class`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ x = class Foo; self; end
        \\ y = class Foo; self; end
        \\ x.equal?(y) && x.class.equal?(Class)
    ));
}

test "modules are tagged distinctly from classes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A module is a `Module` but not a `Class`...
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "module Foo; end; Foo.is_a?(Module) && !Foo.is_a?(Class)"));

    // ...so reopening it as a class is a TypeError.
    const err = try vm.expectRaises(mem, vm.eTypeError(), "class Foo; end");
    try testing.expectEqualStrings("Foo is not a class\n-e:1: previous definition of Foo was here", err.getMessage().?.slice());
}

test "method dispatch: definition, inheritance, and miss" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A method defined on a superclass is found on the subclass instance.
    try testing.expectEqual(Value.fromInt(42), try vm.evalString(mem, "class Numeric; def answer; 42; end; end; 7.answer"));

    // The real `Integer#+` registered by `RNumeric.initialize`.
    try testing.expectEqual(Value.fromInt(5), try vm.evalString(mem, "2 + 3"));

    // A miss is a NoMethodError.
    const err1 = try vm.expectRaises(mem, vm.eNoMethodError(), "2.nope");
    try testing.expectEqualStrings("undefined method 'nope' for an instance of Integer", err1.getMessage().?.slice());
}

test "the bootstrap classes including the knot Class.class == Class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const classes = [_]struct { class: Value, super: Value, name: []const u8 }{
        .{ .class = vm.cBasicObject(), .super = Value.qnil, .name = "BasicObject" }, // BasicObject < nil
        .{ .class = vm.cObject(), .super = vm.cBasicObject(), .name = "Object" }, // Object < BasicObject
        .{ .class = vm.cModule(), .super = vm.cObject(), .name = "Module" }, // Module < Object
        .{ .class = vm.cClass(), .super = vm.cModule(), .name = "Class" }, // Class < Module
        .{ .class = vm.cRefinement(), .super = vm.cModule(), .name = "Refinement" }, // Refinement < Module
        .{ .class = vm.cString(), .super = vm.cObject(), .name = "String" }, // String < Object
        .{ .class = vm.cArray(), .super = vm.cObject(), .name = "Array" }, // Array < Object
        .{ .class = vm.cNumeric(), .super = vm.cObject(), .name = "Numeric" }, // Numeric < Object
        .{ .class = vm.cInteger(), .super = vm.cNumeric(), .name = "Integer" }, // Integer < Numeric
        .{ .class = vm.cNilClass(), .super = vm.cObject(), .name = "NilClass" }, // NilClass < Object
        .{ .class = vm.cTrueClass(), .super = vm.cObject(), .name = "TrueClass" }, // TrueClass < Object
        .{ .class = vm.cFalseClass(), .super = vm.cObject(), .name = "FalseClass" }, // FalseClass < Object
    };

    for (classes) |c| {
        // `superclassOf`, not the raw `super`: `Object` includes `Kernel`, so its own
        // `super` is that iclass and `BasicObject` is one link further up.
        try testing.expectEqual(c.super, c.class.superclassOf());
        try testing.expectEqual(vm.cClass(), c.class.realClassOf());
        var buf: [128]u8 = undefined;
        try testing.expectEqualStrings(c.name, c.class.cast(RClass).class2name(&buf));
    }

    // And that link is really there, rather than the walk having been made lenient:
    // `Object`'s immediate superclass is the iclass standing for `Kernel`.
    const spliced = vm.cObject().cast(RClass).getSuper();
    try testing.expect(spliced.isIClass());
    try testing.expectEqual(vm.mKernel(), spliced.resolveIClass());
    try testing.expectEqual(vm.cBasicObject(), spliced.cast(RClass).getSuper());
}

test "classOf answers for every kind of Value, immediates included" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Immediates (fixnum, nil, true, false), a heap object (String), and a class itself.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ 1.class.equal?(Integer) &&
        \\   nil.class.equal?(NilClass) &&
        \\   true.class.equal?(TrueClass) &&
        \\   false.class.equal?(FalseClass) &&
        \\   "hello".class.equal?(String) &&
        \\   (class Foo; end; Foo.class.equal?(Class))
    ));
}

test "a core class outlives its own constant, because the class table roots it too" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    // Sealed, the rebinding raises.
    vm.setRelaxed();

    // Rebinding the `Integer` constant to `1` does not lose the class: `1.class` still
    // answers the same class object, because the class table roots it too.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ orig = 1.class
        \\ Integer = 1
        \\ 1.class.equal?(orig)
    ));
}

test "a constant read searches the lexical chain before the class hierarchy" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Note what `Inner` is *not*: a subclass of `Outer`. Both descend from `Object`,
    // so the lexical relationship between them exists nowhere in the class graph,
    // which is the entire reason a cref chain is a separate structure.
    const out = (try vm.evalString(mem,
        \\ Foo = 1
        \\ Bar = 3
        \\ class Outer
        \\   Foo = 2
        \\   class Inner
        \\     LEXICAL = Foo
        \\     TOPLEVEL = Bar
        \\     begin
        \\       Nope
        \\     rescue => e
        \\       MISSED = e.class
        \\     end
        \\   end
        \\ end
        \\ [Outer::Inner::LEXICAL, Foo, Outer::Inner::TOPLEVEL, Outer::Inner::MISSED == NameError,
        \\  Outer::Inner.new.is_a?(Outer)]
    )).cast(RArray);

    // `Inner` names no constant of its own and its ancestry runs straight to
    // `Object`, so a lookup that knew only the class graph would answer `::Foo` —
    // still 1, as the second element shows. The enclosing scope gets there first.
    try testing.expectEqual(Value.fromInt(2), try out.get(0));
    try testing.expectEqual(Value.fromInt(1), try out.get(1));

    // A name no enclosing scope binds still reaches the top level, because `Object`
    // is both the outermost scope and an ancestor of everything.
    try testing.expectEqual(Value.fromInt(3), try out.get(2));

    // And a name nothing binds is a miss rather than a nil, which `get_constant`
    // turns into a NameError.
    try testing.expectEqual(Value.qtrue, try out.get(3));

    // The premise, asserted rather than just described: lexical nesting is not
    // inheritance. Without this the test would pass on an ancestry search alone.
    try testing.expectEqual(Value.qfalse, try out.get(4));
}

test "a constant read falls back to the ancestors of the innermost scope" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The mirror of the test above: `Parent` appears in the cref chain nowhere — the
    // chain is `Child`, then top level — and is found only as `Child`'s superclass.
    // Inheritance and lexical nesting are separate searches and this is the other one.
    const out = (try vm.evalString(mem,
        \\ class Parent
        \\   Foo = 7
        \\ end
        \\ class Child < Parent
        \\   INHERITED = Foo
        \\ end
        \\ [Child::INHERITED, Child.new.is_a?(Parent)]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(7), try out.get(0));
    try testing.expectEqual(Value.qtrue, try out.get(1));
}

test "a constant assignment binds in the innermost lexical scope" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `Inner` and `Sibling` sit in the same lexical position. The read in `Sibling`
    // searches outward and finds `Outer::Foo`; the write in `Inner` does not search
    // at all, so it makes a new `Inner::Foo` and leaves both outer bindings alone.
    // That asymmetry is the rule, and showing it needs the middle scope.
    const out = (try vm.evalString(mem,
        \\ Foo = 0
        \\ class Outer
        \\   Foo = 1
        \\   class Inner
        \\     Foo = 2
        \\   end
        \\   class Sibling
        \\     SEEN = Foo
        \\   end
        \\ end
        \\ [Foo, Outer::Foo, Outer::Inner::Foo, Outer::Sibling::SEEN]
    )).cast(RArray);

    // Top level and `Outer` both untouched by the write one scope in. The first is
    // also what makes `Foo = 0` at the top of a file an `Object` constant.
    try testing.expectEqual(Value.fromInt(0), try out.get(0));
    try testing.expectEqual(Value.fromInt(1), try out.get(1));
    try testing.expectEqual(Value.fromInt(2), try out.get(2));
    // The premise the asymmetry rests on: from that same spot, a read reaches out.
    try testing.expectEqual(Value.fromInt(1), try out.get(3));
}

test "the class an object reports skips the singleton and iclass links" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The bug this guards against made `o.class` the singleton, whose `name` is nil,
    // so anything that printed the class raised instead.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ plain = o.class.equal?(Object)
        \\ def o.f; 1; end
        \\ with_singleton = o.class.equal?(Object)
        \\ sing = (class << o; self; end)
        \\
        \\ class Foo; end
        \\ module Mixin; end
        \\ class << o
        \\   include Mixin
        \\ end
        \\
        \\ [plain, with_singleton, o.class.equal?(Object), sing.name.nil?, !sing.equal?(Object),
        \\  Foo.class.equal?(Class), Mixin.class.equal?(Module), o.is_a?(Mixin), !Object.new.is_a?(Mixin)]
    )).cast(RArray);

    // `o.class` is `Object` bare...
    try testing.expectEqual(Value.qtrue, try out.get(0));
    // ...with a singleton...
    try testing.expectEqual(Value.qtrue, try out.get(1));
    // ...and with a module mixed into the singleton, which puts an iclass between the
    // two — no more of an answer than the singleton was.
    try testing.expectEqual(Value.qtrue, try out.get(2));

    // The premise: there really is a singleton to skip, and it is the anonymous class
    // whose nil name made the old answer unprintable.
    try testing.expectEqual(Value.qtrue, try out.get(3));
    try testing.expectEqual(Value.qtrue, try out.get(4));

    // A class reports `Class` for the same reason: every step up from its metaclass is
    // another metaclass until the chain bottoms out at a real one.
    try testing.expectEqual(Value.qtrue, try out.get(5));
    try testing.expectEqual(Value.qtrue, try out.get(6));

    // And the iclass premise, both halves: the module is in `o`'s lookup chain, and
    // only in `o`'s, so it sits above the singleton rather than in `Object`.
    try testing.expectEqual(Value.qtrue, try out.get(7));
    try testing.expectEqual(Value.qtrue, try out.get(8));
}

/// Distinguishable answers for the include-ordering tests below, where which method
/// was found matters and what it computes does not.
fn answers1(_: *Runtime, _: Value) Error!Value {
    return Value.fromInt(1);
}

fn answers2(_: *Runtime, _: Value) Error!Value {
    return Value.fromInt(2);
}

test "an included module's methods are callable on instances of the including class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `after` is defined on the module *after* the include. The iclass holds no table
    // of its own — only the module it stands for — so the lookup reaches it. An iclass
    // that copied `method_table` at include time would miss it.
    const out = (try vm.evalString(mem,
        \\ module M
        \\   def before; 1; end
        \\ end
        \\ class C
        \\   include M
        \\ end
        \\ module M
        \\   def after; 2; end
        \\ end
        \\ o = C.new
        \\ [o.before, o.after,
        \\  Object.new.respond_to?(:before), Object.new.respond_to?(:after)]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(1), try out.get(0));
    try testing.expectEqual(Value.fromInt(2), try out.get(1));
    // The premise: both live on `M`, not on something every object already sees.
    try testing.expectEqual(Value.qfalse, try out.get(2));
    try testing.expectEqual(Value.qfalse, try out.get(3));
}

test "a constant on an included module resolves through the including class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `M` is nowhere in `C`'s lexical nesting, so both reads can only be answered by
    // the ancestor walk: `SEEN` through the cref, `C::K` through the scoped path.
    const out = (try vm.evalString(mem,
        \\ module M
        \\   K = 99
        \\ end
        \\ class C
        \\   include M
        \\   SEEN = K
        \\ end
        \\ begin
        \\   K
        \\ rescue => e
        \\   missed = e.class
        \\ end
        \\ [C::SEEN, C::K, missed == NameError]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(99), try out.get(0));
    try testing.expectEqual(Value.fromInt(99), try out.get(1));
    // The premise: including `M` did not also put `K` at the top level, so neither
    // read above could have come from the lexical loop.
    try testing.expectEqual(Value.qtrue, try out.get(2));
}

test "including the same module twice does not lengthen the ancestry" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ module M; end
        \\ class C; end
        \\ before = C.ancestors.length
        \\ class C
        \\   include M
        \\ end
        \\ once = C.ancestors.length
        \\ class C
        \\   include M
        \\ end
        \\
        \\ class D < C; end
        \\ sub_before = D.ancestors.length
        \\ class D
        \\   include M
        \\ end
        \\ [before, once, C.ancestors.length, sub_before, D.ancestors.length]
    )).cast(RArray);

    // One link the first time, so the counts below are measuring something.
    try testing.expectEqual((try out.get(0)).toInt() + 1, (try out.get(1)).toInt());
    try testing.expectEqual(try out.get(1), try out.get(2));
    // The same skip covers inheritance: `D < C` already has `M` in its chain, so
    // including it again splices nothing.
    try testing.expectEqual(try out.get(3), try out.get(4));
}

test "including a module brings in what that module itself includes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ module A
        \\   def from_a; 1; end
        \\ end
        \\ module B
        \\   include A
        \\ end
        \\ class C
        \\   include B
        \\ end
        \\ [C.new.from_a, C.ancestors]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(1), try out.get(0));
    // And in Ruby's order, so `B` shadows `A` and not the other way round.
    try class_mod.expectAncestry(&.{ "C", "B", "A", "Object", "Kernel", "BasicObject" }, try out.get(1));
}

test "the last include wins when two modules define the same method" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ module A
        \\   def foo; 1; end
        \\ end
        \\ module B
        \\   def foo; 2; end
        \\ end
        \\ class C
        \\   include A
        \\   include B
        \\ end
        \\ [C.new.foo, C.ancestors]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(2), try out.get(0));
    // Because each include splices in directly above the class, so the later one ends
    // up nearer — the answer is the ordering, not a tie-break at lookup time.
    try class_mod.expectAncestry(&.{ "C", "B", "A", "Object", "Kernel", "BasicObject" }, try out.get(1));
}

test "a module's metaclass chain reaches Module, not Class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ module M
        \\   def self.foo; 1; end
        \\ end
        \\ class K; end
        \\ begin
        \\   M.new
        \\ rescue => e
        \\   klass = e.class
        \\   msg = e.message
        \\ end
        \\ [M.foo, M.respond_to?(:allocate), K.respond_to?(:allocate), klass.equal?(NoMethodError), msg]
    )).cast(RArray);

    // The premise: `M` has a metaclass at all, so there is a chain to ask about.
    try testing.expectEqual(Value.fromInt(1), try out.get(0));

    // `Class`'s own instance methods hang off a *class*'s metaclass. A module is not
    // a class, so putting `Class` above its metaclass would hand it `new`.
    try testing.expectEqual(Value.qfalse, try out.get(1));
    try testing.expectEqual(Value.qtrue, try out.get(2));
    try testing.expectEqual(Value.qtrue, try out.get(3));
    try testing.expectEqualStrings(
        "undefined method 'new' for module M",
        (try out.get(4)).cast(RString).slice(),
    );
}

test "a zsuper entry on a module delegates through the receiver's chain" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `private :foo` in `Outer` names a method `Outer` does not define, so it leaves a
    // delegating entry there rather than retagging `Inner`'s.
    const out = (try vm.evalString(mem,
        \\ module Inner
        \\   def foo; 1; end
        \\ end
        \\ module Outer
        \\   include Inner
        \\   private :foo
        \\ end
        \\ class Base
        \\   def foo; 2; end
        \\ end
        \\ class C < Base
        \\   include Outer
        \\ end
        \\ begin
        \\   C.new.foo
        \\ rescue => e
        \\   klass = e.class
        \\   msg = e.message
        \\ end
        \\ [C.new.send(:foo), Base.new.foo, klass.equal?(NoMethodError), msg]
    )).cast(RArray);

    // The body it resolves to is `Inner`'s, not `Base`'s, which the chain also reaches.
    try testing.expectEqual(Value.fromInt(1), try out.get(0));
    try testing.expectEqual(Value.fromInt(2), try out.get(1));
    // And the private tag on the delegating entry is what the call reports.
    try testing.expectEqual(Value.qtrue, try out.get(2));
    try testing.expectEqualStrings(
        "private method 'foo' called for an instance of C",
        (try out.get(3)).cast(RString).slice(),
    );
}

test "Module#include rejects an argument that is not a module" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A `Class` is rejected too, though `Class < Module`: `include` wants a module and
    // nothing else, and getting that wrong would splice a class into the chain.
    const out = (try vm.evalString(mem,
        \\ r = []
        \\ [1, Object].each do |x|
        \\   begin
        \\     class C
        \\     end
        \\     C.include(x)
        \\   rescue => e
        \\     r << (e.class == TypeError)
        \\     r << e.message
        \\   end
        \\ end
        \\ r
    )).cast(RArray);

    const expected = [_][]const u8{
        "wrong argument type Integer (expected Module)",
        "wrong argument type Class (expected Module)",
    };
    try testing.expectEqual(expected.len * 2, out.len());
    for (expected, 0..) |want, i| {
        const at: i64 = @intCast(i * 2);
        try testing.expectEqual(Value.qtrue, try out.get(at));
        try testing.expectEqualStrings(want, (try out.get(at + 1)).cast(RString).slice());
    }
}

test "Kernel owns hash, class and block_given?, and Object finds them through it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    // `Probe` is included into `Object` itself, which puts it *below* `Object`'s own
    // method table and *above* `Kernel`'s iclass. So it wins exactly for the names
    // `Object` does not define — which is how "owned by `Kernel`, not `Object`" gets
    // said without `instance_method` or `instance_methods`.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ def f; block_given?; end
        \\ found = [o.class.equal?(Object), o.hash.is_a?(Integer), f, f { 1 }, Object.ancestors]
        \\
        \\ module Probe
        \\   def hash; 42; end
        \\   def class; 43; end
        \\   def block_given?; 44; end
        \\ end
        \\ class Object
        \\   include Probe
        \\ end
        \\
        \\ p = Object.new
        \\ [found[0], found[1], found[2], found[3], found[4],
        \\  p.hash, p.class, p.send(:block_given?)]
    )).cast(RArray);

    // Reachable from any object, which is the half that has to keep working.
    try testing.expectEqual(Value.qtrue, try out.get(0));
    try testing.expectEqual(Value.qtrue, try out.get(1));
    try testing.expectEqual(Value.qfalse, try out.get(2));
    try testing.expectEqual(Value.qtrue, try out.get(3));
    // Through `Kernel`, not off `Object` directly.
    try class_mod.expectAncestry(&.{ "Object", "Kernel", "BasicObject" }, try out.get(4));

    // And not on `Object` itself — the whole point of the move. Any of these coming
    // back as the real answer would mean `Object` shadows the module below it.
    try testing.expectEqual(Value.fromInt(42), try out.get(5));
    try testing.expectEqual(Value.fromInt(43), try out.get(6));
    try testing.expectEqual(Value.fromInt(44), try out.get(7));
}

const expectInts = @import("array.zig").expectInts;

/// Collects the exceptions `runEndProcs` reports, so a test can assert that a failing
/// handler was reported exactly once instead of printing to stderr.
const Reported = struct {
    count: usize = 0,

    fn report(_: *Runtime, _: Value, this: Value) Error!Value {
        const self: *@This() = @ptrFromInt(this.raw());
        self.count += 1;
        return Value.qnil;
    }

    fn data(self: *@This()) Value {
        return Value.fromRaw(@intFromPtr(self));
    }
};

test "at_exit handlers run in reverse order of registration" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\ $log = []
        \\ at_exit { $log << 1 }
        \\ at_exit { $log << 2 }
        \\ at_exit { $log << 3 }
    );

    var reported: Reported = .{};
    try testing.expect(vm.runEndProcs(Reported.report, reported.data()));
    try testing.expectEqual(@as(usize, 0), reported.count);
    try expectInts(&.{ 3, 2, 1 }, try vm.globalGet("$log"));

    // Each handler is taken off the list before it runs, so a second teardown has
    // nothing left to do — a program cannot have its handlers run twice.
    try testing.expect(vm.runEndProcs(Reported.report, reported.data()));
    try expectInts(&.{ 3, 2, 1 }, try vm.globalGet("$log"));
}

test "an at_exit handler still reads the locals of the frame that registered it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The registering frame is long gone, and the calls after it have reused its
    // stack. Binding the block to `&blk` is what moved those locals to the heap; a
    // stack-resident env would read whatever `noise` left behind.
    _ = try vm.evalString(mem,
        \\ $log = []
        \\ def setup(n)
        \\   doubled = n * 2
        \\   at_exit { $log << doubled }
        \\ end
        \\ setup(7)
        \\ def noise(a, b, c) = [a, b, c].map { |v| v + 1 }
        \\ 20.times { noise(1, 2, 3) }
    );

    var reported: Reported = .{};
    try testing.expect(vm.runEndProcs(Reported.report, reported.data()));
    try expectInts(&.{14}, try vm.globalGet("$log"));
}

test "a handler registered while exiting runs next" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\ $log = []
        \\ at_exit { $log << 1 }
        \\ at_exit { $log << 2; at_exit { $log << 3 } }
    );

    var reported: Reported = .{};
    try testing.expect(vm.runEndProcs(Reported.report, reported.data()));
    // 3 was pushed onto the list after 2 popped itself off, so it lands on top of 1
    // rather than after it. CRuby's head-push list does the same.
    try expectInts(&.{ 2, 3, 1 }, try vm.globalGet("$log"));
}

test "a handler that raises is reported once and does not cancel the others" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\ $log = []
        \\ at_exit { $log << 1 }
        \\ at_exit { raise "boom" }
        \\ at_exit { $log << 3 }
    );

    var reported: Reported = .{};
    try testing.expect(!vm.runEndProcs(Reported.report, reported.data()));
    try testing.expectEqual(@as(usize, 1), reported.count);
    try expectInts(&.{ 3, 1 }, try vm.globalGet("$log"));

    // Reported, not left standing: the exception that ended the program is what
    // `errinfo` has to still hold once teardown is over.
    try testing.expectEqual(Value.qnil, vm.runtime().ec().errinfo);
}

test "trap(\"EXIT\") runs once at teardown, before the at_exit handlers" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\ $log = []
        \\ at_exit { $log << :at_exit }
        \\ trap("EXIT") { |signo| $log << signo }
    );

    var reported: Reported = .{};
    try testing.expect(vm.runEndProcs(Reported.report, reported.data()));
    try testing.expect(vm.runEndProcs(Reported.report, reported.data()));
    try testing.expectEqualStrings("[0, :at_exit]", (try vm.evalString(mem, "$log.inspect")).cast(RString).slice());
}

test "at_exit needs a block, and answers the Proc it registered" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eArgumentError(), "at_exit");
    try testing.expectEqualStrings("called without a block", ex.getMessage().?.slice());

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "at_exit { }.is_a?(Proc)"));
}

test "method_serial bumps on class mutations and propagates downward" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const scope = vm.runtime().newScope();
    defer scope.release();

    _ = try vm.evalString(mem,
        \\ class Parent; end
        \\ class Child < Parent; end
        \\ class GrandChild < Child; end
        \\ class Sibling; end
        \\ $obj = Child.new
        \\ $sclass = $obj.singleton_class
        \\ $grand_meta = GrandChild.singleton_class
        \\ $dup_child = Child.dup
    );

    const parent = scope.holdRef(try vm.evalString(mem, "Parent"));
    const child = scope.holdRef(try vm.evalString(mem, "Child"));
    const grand = scope.holdRef(try vm.evalString(mem, "GrandChild"));
    const sibling = scope.holdRef(try vm.evalString(mem, "Sibling"));
    const sclass = scope.holdRef(try vm.evalString(mem, "$sclass"));
    const grand_meta = scope.holdRef(try vm.evalString(mem, "$grand_meta"));
    const dup_child = scope.holdRef(try vm.evalString(mem, "$dup_child"));

    const s_sibling = sibling.get().cast(RClass).methodSerial();
    try testing.expect(parent.get().cast(RClass).methodSerial() >= 1);

    // def, alias_method, private, undef_method, remove_method on Parent
    for ([_][]const u8{
        "class Parent; def foo; 1; end; end",
        "class Parent; alias_method :bar, :foo; end",
        "class Parent; private :bar; end",
        "class Parent; undef_method :bar; end",
        "class Parent; remove_method :foo; end",
    }) |code| {
        const p0 = parent.get().cast(RClass).methodSerial();
        const c0 = child.get().cast(RClass).methodSerial();
        const g0 = grand.get().cast(RClass).methodSerial();
        const sc0 = sclass.get().cast(RClass).methodSerial();
        const d0 = dup_child.get().cast(RClass).methodSerial();

        _ = try vm.evalString(mem, code);

        try testing.expect(parent.get().cast(RClass).methodSerial() > p0);
        try testing.expect(child.get().cast(RClass).methodSerial() > c0);
        try testing.expect(grand.get().cast(RClass).methodSerial() > g0);
        try testing.expect(sclass.get().cast(RClass).methodSerial() > sc0);
        try testing.expect(dup_child.get().cast(RClass).methodSerial() > d0);
        try testing.expectEqual(s_sibling, sibling.get().cast(RClass).methodSerial());
    }

    // Class method on Parent bumps subclass metaclasses
    const gm0 = grand_meta.get().cast(RClass).methodSerial();
    _ = try vm.evalString(mem, "def Parent.cm; 1; end");
    try testing.expect(grand_meta.get().cast(RClass).methodSerial() > gm0);
    try testing.expectEqual(s_sibling, sibling.get().cast(RClass).methodSerial());
}

test "method_serial bumps across include, prepend, dynamic module inclusion, and refinements" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const scope = vm.runtime().newScope();
    defer scope.release();

    _ = try vm.evalString(mem,
        \\ module M1; end
        \\ module M2; end
        \\ module MP; end
        \\ class Host; end
        \\ class SubHost < Host; end
        \\ class Unrelated; end
    );

    const host = scope.holdRef(try vm.evalString(mem, "Host"));
    const sub_host = scope.holdRef(try vm.evalString(mem, "SubHost"));
    const unrelated = scope.holdRef(try vm.evalString(mem, "Unrelated"));
    const unrel0 = unrelated.get().cast(RClass).methodSerial();

    // include M1 bumps Host and SubHost
    var h0 = host.get().cast(RClass).methodSerial();
    var sh0 = sub_host.get().cast(RClass).methodSerial();
    _ = try vm.evalString(mem, "Host.include M1");
    try testing.expect(host.get().cast(RClass).methodSerial() > h0);
    try testing.expect(sub_host.get().cast(RClass).methodSerial() > sh0);

    // mutating M1 bumps Host and SubHost
    h0 = host.get().cast(RClass).methodSerial();
    sh0 = sub_host.get().cast(RClass).methodSerial();
    _ = try vm.evalString(mem, "module M1; def m1; 1; end; end");
    try testing.expect(host.get().cast(RClass).methodSerial() > h0);
    try testing.expect(sub_host.get().cast(RClass).methodSerial() > sh0);

    // dynamic module-into-module: M1 includes M2, then M2 is mutated
    h0 = host.get().cast(RClass).methodSerial();
    sh0 = sub_host.get().cast(RClass).methodSerial();
    _ = try vm.evalString(mem, "M1.include M2");
    try testing.expect(host.get().cast(RClass).methodSerial() > h0);
    try testing.expect(sub_host.get().cast(RClass).methodSerial() > sh0);

    h0 = host.get().cast(RClass).methodSerial();
    sh0 = sub_host.get().cast(RClass).methodSerial();
    _ = try vm.evalString(mem, "module M2; def m2; 2; end; end");
    try testing.expect(host.get().cast(RClass).methodSerial() > h0);
    try testing.expect(sub_host.get().cast(RClass).methodSerial() > sh0);

    // prepend MP and mutating MP bumps Host and SubHost
    h0 = host.get().cast(RClass).methodSerial();
    sh0 = sub_host.get().cast(RClass).methodSerial();
    _ = try vm.evalString(mem, "Host.prepend MP");
    try testing.expect(host.get().cast(RClass).methodSerial() > h0);
    try testing.expect(sub_host.get().cast(RClass).methodSerial() > sh0);

    h0 = host.get().cast(RClass).methodSerial();
    sh0 = sub_host.get().cast(RClass).methodSerial();
    _ = try vm.evalString(mem, "module MP; def mp; 3; end; end");
    try testing.expect(host.get().cast(RClass).methodSerial() > h0);
    try testing.expect(sub_host.get().cast(RClass).methodSerial() > sh0);

    // Refinement mutation bumps refined_class and its subclasses
    h0 = host.get().cast(RClass).methodSerial();
    sh0 = sub_host.get().cast(RClass).methodSerial();
    _ = try vm.evalString(mem,
        \\ module RefMod
        \\   refine Host do
        \\     def refined_m; 4; end
        \\   end
        \\ end
    );
    try testing.expect(host.get().cast(RClass).methodSerial() > h0);
    try testing.expect(sub_host.get().cast(RClass).methodSerial() > sh0);

    try testing.expectEqual(unrel0, unrelated.get().cast(RClass).methodSerial());
}

test "overriding an inherited @final method in relaxed mode emits a performance warning" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.runtime().relaxed = true;

    const out = try vm.evalString(mem,
        \\captured = []
        \\Warning.singleton_class.prepend(Module.new {
        \\  define_method(:warn) { |msg, category: nil| captured << [msg, category]; nil }
        \\})
        \\Warning[:performance] = true
        \\class Base
        \\  # @final
        \\  def work = 1
        \\end
        \\class Sub < Base
        \\  def work = 2
        \\end
        \\captured.map { |m, c| [m, c] }.inspect
    );
    try testing.expectEqualStrings("[[\"-e:11: warning: Redefining 'Sub#work' disables interpreter and JIT optimizations\\n\", :performance]]", out.cast(RString).slice());
}
