const std = @import("std");
const errno = @import("errno.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;
const RString = @import("string.zig").RString;

const SIG = std.c.SIG;

pub const nsig: usize = blk: {
    var max: usize = 0;
    for (@typeInfo(SIG).@"enum".field_values) |v| max = @max(max, v);
    break :blk max + 1;
};

/// What `trap` last set a signal to. `untouched` means whatever the process had when
/// the Runtime started, which `saved` restores on teardown. `exit` raises `SystemExit`.
pub const Disposition = enum { untouched, ruby, ignore, ignore_nil, default, system_default, exit };

pub const State = struct {
    disposition: [nsig]Disposition = @splat(.untouched),
    saved: [nsig]std.posix.Sigaction = undefined,

    fn get(self: *const State, signo: usize) Disposition {
        return self.disposition[signo];
    }

    /// Keeps the action from before the first change, for `restore`.
    fn record(self: *State, signo: usize, kind: Disposition, old: std.posix.Sigaction) void {
        if (self.disposition[signo] == .untouched) self.saved[signo] = old;
        self.disposition[signo] = kind;
    }

    fn restore(self: *State) void {
        for (self.disposition[1..], 1..) |d, s| {
            if (d != .untouched) _ = setAction(s, &self.saved[s]) catch {};
        }
        self.* = .{};
    }
};

// Process-global, because signals are. Only `target` ever sees them: tests build many
// Processes in one OS process, and the first to trap claims it for its main Ractor
// until `release`.
pub var pending: [nsig]std.atomic.Value(u32) = @splat(.init(0));
var target = std.atomic.Value(?*Runtime).init(null);

fn handle(sig: SIG) callconv(.c) void {
    const n: usize = @backingInt(sig);
    const rt = target.load(.acquire) orelse return;
    if (n >= nsig) return;
    // Counted before the request, so whoever sees the request finds the count.
    _ = pending[n].fetchAdd(1, .monotonic);
    rt.requestTrap();
}

/// Send this process's signals to `rt`'s main Ractor, whichever Ractor traps. The
/// wakeup pipe exists before `target` is published, so the first signal `handle`
/// sees has somewhere to write.
fn claim(rt: *Runtime) Error!void {
    tryClaim(rt) catch |e| return switch (e) {
        error.Wakeup => rt.raiseWith(rt.eRuntimeError, "could not set up signal wakeup"),
        error.Taken => rt.raiseWith(rt.eRuntimeError, "another Runtime in this process already traps signals"),
    };
}

fn tryClaim(rt: *Runtime) error{ Wakeup, Taken }!void {
    const main = rt.shared.main_ractor.?.rt;
    if (target.load(.acquire) == main) return;
    // Another Ractor can't touch main's reactor; main set up the pipe before
    // making its first Ractor.
    if (rt == main) rt.enableSignalWakeup() catch return error.Wakeup;
    if (target.cmpxchgStrong(null, main, .acq_rel, .acquire) != null) return error.Taken;
}

/// Ruby's boot-time handlers: the signals that raise by default do, unless the process
/// started with them ignored (`nohup`). Skipped if another Runtime has the signals.
pub fn installDefaults(rt: *Runtime) void {
    tryClaim(rt) catch return;
    for (1..nsig) |signo| {
        if (!raisesByDefault(signo)) continue;
        const cur = currentAction(signo) orelse continue;
        if (cur.handler.handler != SIG.DFL) continue;
        const old = install(signo, .default) catch continue;
        rt.shared.signals.record(signo, .default, old);
    }
}

/// What a signal with no Ruby handler does once it reaches the main thread.
pub const Action = enum { none, raise, exit };

pub fn actionFor(rt: *const Runtime, signo: usize) Action {
    return switch (rt.shared.signals.get(signo)) {
        .exit => .exit,
        .default => if (raisesByDefault(signo)) .raise else .none,
        else => .none,
    };
}

/// Die by `signo`, so whoever waits on us sees the signal and not an exit status.
pub fn killSelf(signo: u8) noreturn {
    const dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    _ = setAction(signo, &dfl) catch {};
    var set = std.posix.sigemptyset();
    std.posix.sigaddset(&set, @fromBackingInt(signo));
    std.posix.sigprocmask(SIG.UNBLOCK, &set, null);
    _ = std.c.kill(std.c.getpid(), @fromBackingInt(signo));
    std.process.exit(128 +| signo);
}

/// Put back every disposition this Runtime changed and give up the process's signals.
pub fn release(rt: *Runtime) void {
    if (target.load(.acquire) != rt) return;
    rt.shared.signals.restore();
    target.store(null, .release);
    for (&pending) |*p| p.store(0, .monotonic);
}

/// Point `signo` at `kind`'s OS action, returning the one it replaced. Fails for
/// signals the OS will not let go of (KILL, STOP).
fn install(signo: usize, kind: Disposition) error{InvalidSignal}!std.posix.Sigaction {
    const act: std.posix.Sigaction = .{
        .handler = .{
            .handler = switch (kind) {
                .ruby, .exit => handle,
                .ignore, .ignore_nil => SIG.IGN,
                .default => if (raisesByDefault(signo)) handle else SIG.DFL,
                .system_default => SIG.DFL,
                .untouched => unreachable,
            },
        },
        .mask = std.posix.sigemptyset(),
        // Blocking `read`s and `write`s resume; `kevent` and `epoll_wait` return `EINTR`, which the
        // reactor already treats as a wakeup with nothing ready.
        .flags = std.posix.SA.RESTART,
    };
    return setAction(signo, &act);
}

fn setAction(signo: usize, act: *const std.posix.Sigaction) error{InvalidSignal}!std.posix.Sigaction {
    var old: std.posix.Sigaction = undefined;
    if (std.c.sigaction(@fromBackingInt(@intCast(signo)), act, &old) != 0) return error.InvalidSignal;
    return old;
}

fn currentAction(signo: usize) ?std.posix.Sigaction {
    var cur: std.posix.Sigaction = undefined;
    if (std.c.sigaction(@fromBackingInt(@intCast(signo)), null, &cur) != 0) return null;
    return cur;
}

const Name = struct { name: []const u8, signo: u32 };

/// `Signal.list`, in CRuby's order (`signal.c`'s `siglist`), keeping the names this
/// platform has.
const names: []const Name = blk: {
    const order = [_][]const u8{
        "EXIT",  "HUP",     "INT",   "QUIT", "ILL",    "TRAP",   "IOT",     "ABRT",
        "EMT",   "FPE",     "KILL",  "BUS",  "SEGV",   "SYS",    "PIPE",    "ALRM",
        "TERM",  "URG",     "STOP",  "TSTP", "CONT",   "CHLD",   "CLD",     "TTIN",
        "TTOU",  "IO",      "XCPU",  "XFSZ", "VTALRM", "PROF",   "WINCH",   "USR1",
        "USR2",  "LOST",    "MSG",   "PWR",  "POLL",   "DANGER", "MIGRATE", "PRE",
        "GRANT", "RETRACT", "SOUND", "INFO",
    };
    var out: [order.len]Name = undefined;
    var n: usize = 0;
    for (order) |nm| {
        const signo: ?u32 = if (std.mem.eql(u8, nm, "EXIT"))
            0
        else if (@hasField(SIG, nm))
            @backingInt(@field(SIG, nm))
        else if (@hasDecl(SIG, nm) and @TypeOf(@field(SIG, nm)) == SIG)
            @backingInt(@field(SIG, nm))
        else
            null;
        if (signo) |v| {
            out[n] = .{ .name = nm, .signo = v };
            n += 1;
        }
    }
    const final = out[0..n].*;
    break :blk &final;
};

fn nameOf(signo: usize) ?[]const u8 {
    for (names) |e| if (e.signo == signo) return e.name;
    return null;
}

fn numberOf(name: []const u8) ?u32 {
    for (names) |e| if (std.mem.eql(u8, e.name, name)) return e.signo;
    return null;
}

fn reserved(signo: usize) bool {
    inline for (.{ "SEGV", "BUS", "ILL", "FPE", "VTALRM", "PROF" }) |nm| {
        if (@hasField(SIG, nm) and signo == @backingInt(@field(SIG, nm))) return true;
    }
    return false;
}

/// The signals Ruby's default handler turns into `Interrupt` or `SignalException`.
fn raisesByDefault(signo: usize) bool {
    inline for (.{ "HUP", "INT", "QUIT", "ALRM", "TERM", "USR1", "USR2" }) |nm| {
        if (@hasField(SIG, nm) and signo == @backingInt(@field(SIG, nm))) return true;
    }
    return false;
}

/// The ones `trap` reports as "DEFAULT" rather than "SYSTEM_DEFAULT".
fn rubyDefault(signo: usize) bool {
    inline for (.{ "HUP", "INT", "QUIT", "ALRM", "TERM", "USR1", "USR2", "CHLD" }) |nm| {
        if (@hasField(SIG, nm) and signo == @backingInt(@field(SIG, nm))) return true;
    }
    return false;
}

/// `Primitive.rb_signal_names` -> `[[name, signo], ...]` for `Signal.list`.
pub fn primNames(rt: *Runtime) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.hold(RArray, try RArray.init(rt, names.len, rt.cArray));
    for (names) |e| {
        const pair = scope.hold(RArray, try RArray.init(rt, 2, rt.cArray));
        const name = try rt.newString(e.name);
        pair.ptr().pushPresized(rt.heap, name);
        pair.ptr().pushPresized(rt.heap, Value.fromInt(e.signo));
        out.ptr().pushPresized(rt.heap, pair.get());
    }
    return out.get();
}

/// `Primitive.rb_signal_number(sig)` -> the number for an Integer, Symbol or String
/// signal, with or without the `SIG` prefix, raising the way CRuby's `trap_signm` does.
pub fn primNumber(rt: *Runtime, sig: Value) Error!Value {
    if (sig.isFixnum()) {
        const n = sig.toInt();
        if (n < 0 or n >= nsig) return rt.raisef(rt.eArgumentError, "invalid signal number ({d})", .{n});
        return sig;
    }
    const full: []const u8 = if (sig.isSymbol())
        rt.id2name(sig.toSymbolId())
    else if (sig.isString())
        sig.cast(RString).slice()
    else
        return rt.raisef(rt.eArgumentError, "bad signal type {s}", .{rt.nameOfClassOf(sig)});
    const bare = if (std.mem.startsWith(u8, full, "SIG")) full[3..] else full;
    if (numberOf(bare)) |n| return Value.fromInt(n);
    return rt.raisef(rt.eArgumentError, "unsupported signal 'SIG{s}'", .{bare});
}

/// `Primitive.rb_signal_signame(signo)` -> the name without `SIG`, or nil.
pub fn primSigname(rt: *Runtime, signo: Value) Error!Value {
    if (!signo.isFixnum() or signo.toInt() < 0) return Value.qnil;
    const name = nameOf(@intCast(signo.toInt())) orelse return Value.qnil;
    return rt.newString(name);
}

/// `Primitive.rb_signal_trap(signo, kind, handler)`: install `kind` (one of `:ruby`,
/// `:ignore`, `:ignore_nil`, `:default`, `:system_default`, `:exit`) for `signo`,
/// `handler` being the callable or String of code for `:ruby`. Returns what CRuby's
/// `trap` returns: the previous handler, or the string naming the previous disposition.
pub fn primTrap(rt: *Runtime, signo_v: Value, kind_v: Value, handler: Value) Error!Value {
    const signo: usize = @intCast(signo_v.toInt());
    const name = nameOf(signo) orelse "?";
    if (reserved(signo)) return rt.raisef(rt.eArgumentError, "can't trap reserved signal: SIG{s}", .{name});
    const kind = std.meta.stringToEnum(Disposition, rt.id2name(kind_v.toSymbolId())) orelse unreachable;
    std.debug.assert(kind != .untouched);
    if (signo == 0) return trapExit(rt, kind, handler);

    rt.lockTraps();
    defer rt.unlockTraps();
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.holdRef(handler);
    const prev = scope.holdRef(try previous(rt, signo));

    try claim(rt);
    // The handler goes in before the OS action, so a signal that lands in between
    // finds it.
    try rt.setTrapHandler(signo, if (kind == .ruby) h.get() else Value.qnil);
    const old = install(signo, kind) catch {
        try rt.setTrapHandler(signo, Value.qnil);
        return errno.raisef(rt, .INVAL, null, "SIG{s}", .{name});
    };
    rt.shared.signals.record(signo, kind, old);
    return prev.get();
}

/// `trap("EXIT")`: nothing at the OS level, just the handler teardown runs.
fn trapExit(rt: *Runtime, kind: Disposition, handler: Value) Error!Value {
    rt.lockTraps();
    defer rt.unlockTraps();
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.holdRef(handler);
    const prev = scope.holdRef(switch (rt.shared.signals.get(0)) {
        .ruby => rt.trapHandler(0),
        .exit => try rt.newString("EXIT"),
        else => Value.qnil,
    });
    try rt.setTrapHandler(0, if (kind == .ruby) h.get() else Value.qnil);
    rt.shared.signals.disposition[0] = switch (kind) {
        .ruby, .exit => kind,
        else => .untouched,
    };
    return prev.get();
}

fn previous(rt: *Runtime, signo: usize) Error!Value {
    return switch (rt.shared.signals.get(signo)) {
        .exit => rt.newString("EXIT"),
        .ruby => rt.trapHandler(signo),
        .ignore => rt.newString("IGNORE"),
        .ignore_nil => Value.qnil,
        .default => rt.newString(if (rubyDefault(signo)) "DEFAULT" else "SYSTEM_DEFAULT"),
        .system_default => rt.newString("SYSTEM_DEFAULT"),
        .untouched => blk: {
            const cur = currentAction(signo) orelse break :blk Value.qnil;
            const f = cur.handler.handler;
            if (f == SIG.IGN) break :blk rt.newString("IGNORE");
            if (f == SIG.DFL) break :blk rt.newString(if (rubyDefault(signo)) "DEFAULT" else "SYSTEM_DEFAULT");
            // Someone else's handler, like the do-nothing one Zig's `Io.Threaded`
            // puts on `PIPE`. CRuby answers nil for a handler it did not install.
            break :blk Value.qnil;
        },
    };
}

/// `Primitive.rb_process_kill(signo, pid)`: send `signo` to `pid`, or to process group
/// `pid` for a negative `signo`. A signal that reaches us is handled before this
/// returns, as in CRuby's `rb_f_kill`.
pub fn primKill(rt: *Runtime, signo: Value, pid: Value) Error!Value {
    if (!pid.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(pid)});
    const n = signo.toInt();
    var p: std.c.pid_t = @intCast(pid.toInt());
    // `killpg` as `kill(-pgid)`: std has no `killpg`. Group 0 is our own.
    if (n < 0) {
        if (p < 0) return errno.raise(rt, .INVAL, null, null);
        p = -p;
    }
    const rc = std.c.kill(p, @fromBackingInt(@intCast(@abs(n))));
    if (rc != 0) {
        return errno.raise(rt, std.c.errno(rc), null, null);
    }
    if (n != 0) try rt.checkInterrupts();
    return Value.qnil;
}

const testing = std.testing;
const Process = @import("process.zig").Process;

fn evalInspect(proc: *Process, src: []const u8) ![]const u8 {
    const v = try proc.evalString(testing.allocator, src);
    return v.cast(RString).slice();
}

test "trap answers the previous disposition, and a self-sent signal runs before kill returns" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const usr1 = @backingInt(std.posix.SIG.USR1);
    const usr2 = @backingInt(std.posix.SIG.USR2);
    const expected = try std.fmt.allocPrint(mem,
        \\[["DEFAULT", [{d}, {d}]], [Proc, "DEFAULT", "IGNORE", "SYSTEM_DEFAULT", nil, "IGNORE"], ["DEFAULT", "SYSTEM_DEFAULT"], "boom", ["INT", nil, 0, {d}]]
    , .{ usr1, usr1, usr2 });
    defer mem.free(expected);
    try testing.expectEqualStrings(expected, try evalInspect(proc,
        \\got = []
        \\prev = trap(:USR1) { |s| got << s }
        \\# Two before a safe point run the handler twice.
        \\Process.kill(:USR1, Process.pid, Process.pid)
        \\a = [prev, got]
        \\b = [trap("SIGUSR1", "DEFAULT").class, trap(:USR1, "IGNORE"), trap(:USR1, "SYSTEM_DEFAULT"),
        \\     trap(:USR1, nil), trap(:USR1, ""), trap(:USR1, "SIG_DFL")]
        \\c = [trap(:INT) {}, trap(:WINCH) {}]
        \\trap(:USR2) { raise "boom" }
        \\d = begin
        \\  Process.kill(:USR2, Process.pid)
        \\rescue => e
        \\  e.message
        \\end
        \\[a, b, c, d, [Signal.signame(2), Signal.signame(99), Signal.list["EXIT"], Signal.list["USR2"]]].inspect
    ));
}

test "trap rejects reserved, unknown and badly typed signals" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    try testing.expectEqualStrings(
        \\[[ArgumentError, "can't trap reserved signal: SIGSEGV"], [ArgumentError, "can't trap reserved signal: SIGPROF"], [ArgumentError, "unsupported signal 'SIGFOO'"], [ArgumentError, "invalid signal number (99)"], [ArgumentError, "tried to create Proc object without a block"], [ArgumentError, "bad signal type Float"], [Errno::EINVAL, "Invalid argument - SIGKILL"], [ArgumentError, "wrong number of arguments (given 1, expected 2+)"]]
    , try evalInspect(proc,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\[t { trap(:SEGV) {} }, t { trap(:PROF) {} }, t { trap(:FOO) {} }, t { trap(99) {} }, t { trap(:INT) },
        \\ t { trap(1.5) {} }, t { trap(:KILL) {} }, t { Process.kill(:USR1) }].inspect
    ));
}

/// Sends `sig` to this process from another OS thread once `delay_ms` has passed, the
/// way a signal from outside arrives: at whatever the interpreter is doing.
const Sender = struct {
    sig: SIG,
    delay_ms: u32,

    fn run(self: Sender) void {
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = @as(isize, self.delay_ms) * std.time.ns_per_ms }, null);
        _ = std.c.kill(std.c.getpid(), self.sig);
    }

    fn start(sig: SIG, delay_ms: u32) !std.Thread {
        return std.Thread.spawn(.{}, run, .{Sender{ .sig = sig, .delay_ms = delay_ms }});
    }
};

test "a signal from outside runs its handler at the next back edge of a busy loop" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    _ = try proc.evalString(mem, "$done = false; trap(:USR1) { $done = true }");
    const sender = try Sender.start(.USR1, 20);
    defer sender.join();
    try testing.expectEqual(Value.qtrue, try proc.evalString(mem,
        \\i = 0
        \\i += 1 until $done
        \\$done
    ));
}

test "a signal wakes the main thread parked on a read, which retries once the handler has run" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    _ = try proc.evalString(mem, "r, w = IO.pipe; $r = r; $w = w; trap(:USR1) { $w.close }");
    const sender = try Sender.start(.USR1, 20);
    defer sender.join();
    // The handler closes the write end, so the retried read sees EOF.
    try testing.expectEqualStrings("\"\"", try evalInspect(proc, "$r.read.inspect"));
}

test "a signal wakes the main thread out of join; a spinning thread steps aside for it" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    _ = try proc.evalString(mem,
        \\$done = false
        \\$on_main = nil
        \\trap(:USR1) { $on_main = Thread.current == Thread.main; $done = true }
        \\$t = Thread.new do
        \\  n = 0
        \\  n += 1 until $done
        \\  :finished
        \\end
    );
    const sender = try Sender.start(.USR1, 20);
    defer sender.join();
    try testing.expectEqualStrings("[:finished, true]", try evalInspect(proc, "[$t.value, $on_main].inspect"));
}

test "only one Runtime traps at a time, and teardown hands the signals back" {
    const mem = testing.allocator;
    const a = try Process.init(mem);
    const b = try Process.init(mem);
    defer b.deinit(mem);

    _ = try a.evalString(mem, "trap(:USR1) {}");
    try testing.expectEqualStrings(
        \\[RuntimeError, "another Runtime in this process already traps signals"]
    , try evalInspect(b, "begin; trap(:USR1) {}; rescue => e; [e.class, e.message].inspect; end"));

    a.deinit(mem);
    // The OS action is back to what it was, so `b` sees an untouched signal.
    try testing.expectEqualStrings("\"DEFAULT\"", try evalInspect(b, "trap(:USR1) {}.inspect"));
}

test "a trap set from another Ractor is isolated and runs on the main Ractor's main thread" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    try testing.expectEqualStrings(
        \\[[Ractor::IsolationError, "can not isolate a Proc because it accesses outer variables (x)."], "DEFAULT", [true, true, "nil"], "ran"]
    , try evalInspect(proc,
        \\$got = []
        \\r = Ractor.new do
        \\  x = 1
        \\  err = begin; trap(:USR1) { x }; rescue => e; [e.class, e.message]; end
        \\  prev = trap(:USR1) { $got << [Ractor.main?, Thread.current == Thread.main, self.inspect] }
        \\  trap(:USR2, "$got << 'ran'")
        \\  [err, prev]
        \\end
        \\out = r.value
        \\Process.kill(:USR1, Process.pid)
        \\Process.kill(:USR2, Process.pid)
        \\(out + $got).inspect
    ));
}

test "SignalException and Interrupt take a signal by name or number" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const usr1 = @backingInt(SIG.USR1);
    const expected = try std.fmt.allocPrint(mem,
        \\[["SIGINT", 2], ["SIGHUP", 1], ["custom", 15], ["SIGUSR1", {d}], ["Interrupt", 2], ["hey", 2], true, [ArgumentError, "unsupported signal 'SIGFOO'"], [ArgumentError, "wrong number of arguments (given 2, expected 1)"], [ArgumentError, "wrong number of arguments (given 0, expected 1)"]]
    , .{usr1});
    defer mem.free(expected);
    try testing.expectEqualStrings(expected, try evalInspect(proc,
        \\def t; yield; rescue Exception => e; [e.class, e.message]; end
        \\o = Object.new
        \\def o.to_str = "USR1"
        \\[[SignalException.new("INT").message, SignalException.new("SIGINT").signo],
        \\ [SignalException.new(:HUP).signm, SignalException.new(:HUP).signo],
        \\ [SignalException.new(15, "custom").message, SignalException.new(15).signo],
        \\ [SignalException.new(o).message, SignalException.new(o).signo],
        \\ [Interrupt.new.message, Interrupt.new.signo], [Interrupt.new("hey").message, Interrupt.new.signo],
        \\ Interrupt.ancestors[1] == SignalException,
        \\ t { SignalException.new("FOO") }, t { SignalException.new("INT", "x") }, t { SignalException.new }].inspect
    ));
}

test "an untrapped default signal raises on the main thread, and EXIT and String commands run" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    // A negative signal goes to a process group; a real one would reach the test
    // runner too, so only the refusal of a negative group is checked.
    try testing.expectEqualStrings(
        \\[[Interrupt, "", 2], [SignalException, "SIGUSR1"], [SystemExit, "exit", 0], [:ran, "$ran = :ran"], "EXIT", Errno::EINVAL]
    , try evalInspect(proc,
        \\def t; yield; rescue Exception => e; e; end
        \\trap(:INT, "DEFAULT")
        \\a = t { Process.kill(:INT, $$); :not_reached }
        \\trap(:USR1, "DEFAULT")
        \\b = t { Process.kill(:USR1, $$); :not_reached }
        \\trap(:USR1, "EXIT")
        \\c = t { Process.kill(:USR1, $$); :not_reached }
        \\trap(:USR1, "$ran = :ran")
        \\Process.kill(:USR1, $$)
        \\d = trap(:USR1, "EXIT")
        \\o = Object.new
        \\def o.to_str = "-USR2"
        \\e = t { Process.kill(o, -1) }
        \\[[a.class, a.message, a.signo], [b.class, b.message], [c.class, c.message, c.status],
        \\ [$ran, d], trap(:USR1, "DEFAULT"), e.class].inspect
    ));
}

test "trap(\"EXIT\") answers its previous handler and keeps nothing at the OS level" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    try testing.expectEqualStrings(
        \\[nil, true, nil, "EXIT", nil]
    , try evalInspect(proc,
        \\p1 = proc {}
        \\[trap("EXIT", p1), trap(0, "IGNORE").equal?(p1), trap("EXIT", "EXIT"), trap(:EXIT) {}, trap("EXIT", nil).class.name == "Proc" ? nil : :wrong].inspect
    ));
}
