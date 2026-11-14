const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;

/// `std.c` has no `struct tm` or the calls that fill one. This is the layout glibc,
/// musl and Darwin share on 64-bit targets.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(clock: *const std.c.time_t, result: *Tm) ?*Tm;
extern "c" fn gmtime_r(clock: *const std.c.time_t, result: *Tm) ?*Tm;

/// `Primitive.rb_time_fields(sec, utc)` -> `[year, mon, mday, hour, min, sec, utc_offset,
/// wday, yday, isdst, zone]` for the epoch second `sec`, in UTC or the process's local
/// zone. `yday` counts from 0; `zone` is the abbreviation, or nil when libc has none.
pub fn builtinTimeFields(rt: *Runtime, sec_arg: Value, utc: Value) Error!Value {
    if (!sec_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(sec_arg)});
    const clock: std.c.time_t = std.math.cast(std.c.time_t, sec_arg.toInt()) orelse return rt.raiseWith(rt.eArgumentError, "time out of range");
    var tm: Tm = undefined;
    const got = if (utc.isTruthy()) gmtime_r(&clock, &tm) else localtime_r(&clock, &tm);
    if (got == null) return rt.raiseWith(rt.eArgumentError, "time out of range");

    const fields = [_]i64{ tm.year + 1900, tm.mon + 1, tm.mday, tm.hour, tm.min, tm.sec, tm.gmtoff, tm.wday, tm.yday, @intFromBool(tm.isdst > 0) };
    const scope = rt.newScope();
    defer scope.release();
    const zone = scope.holdRef(if (tm.zone) |z| try rt.newString(std.mem.span(z)) else Value.qnil);
    const ary = try RArray.init(rt, fields.len + 1, rt.cArray);
    for (fields) |f| ary.cast(RArray).pushPresized(rt.heap, Value.fromInt(f));
    ary.cast(RArray).pushPresized(rt.heap, zone.get());
    return ary;
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

test "Time#utc switches the zone in place, and inspect shows the fraction and zone" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Time.at(1.25)
        \\local = [t.utc?, t.inspect =~ /\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.25 [+-]\d{4}\z/, t.to_s =~ /\A\d{4}-\d\d-\d\d \d\d:\d\d:\d\d [+-]\d{4}\z/]
        \\same = t.utc.equal?(t)
        \\[local, same, t.utc?, t.inspect, t.to_s, t.gmtime.utc?,
        \\ Time.at(0).utc.inspect, Time.at(-1).utc.to_s, Time.at(1.5).utc.inspect, Time.at(1700000000).utc.inspect].inspect
    );
    try testing.expectEqualStrings(
        "[[false, 0, 0], true, true, \"1970-01-01 00:00:01.25 UTC\", \"1970-01-01 00:00:01 UTC\", true, " ++
            "\"1970-01-01 00:00:00 UTC\", \"1969-12-31 23:59:59 UTC\", \"1970-01-01 00:00:01.5 UTC\", \"2023-11-14 22:13:20 UTC\"]",
        out.cast(RString).slice(),
    );
}

test "Time#dup copies the instant and zone, and getutc is a UTC copy" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Time.at(1.5)
        \\d = t.dup
        \\u = t.getutc
        \\from_at = Time.at(u)
        \\[d.equal?(t), d == t, d.utc?, u.equal?(t), u == t, u.utc?, t.utc?, u.inspect,
        \\ t.utc.dup.utc?, t.getgm.utc?, from_at.utc?, from_at == u, Time.at(t).equal?(t)].inspect
    );
    try testing.expectEqualStrings(
        "[false, true, false, false, true, true, false, \"1970-01-01 00:00:01.5 UTC\", true, true, true, true, false]",
        out.cast(RString).slice(),
    );
}

test "a local Time's offset agrees with its UTC fields" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Rebuild the local wall clock from UTC plus the reported offset, so the check
    // holds in any zone the tests run in.
    const out = try vm.evalString(mem,
        \\t = Time.at(1700000000)
        \\shifted = Time.at(t.to_i + t.utc_offset).utc.to_s.sub(" UTC", "")
        \\[t.to_s.start_with?(shifted), t.to_s =~ / [+-]\d{4}\z/ ? true : false, t.utc_offset.abs < 86400].inspect
    );
    try testing.expectEqualStrings("[true, true, true]", out.cast(RString).slice());
}

test "Time#year, Time#month, and Time#day return calendar fields" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Time.at(1700000000).utc
        \\[t.year, t.month, t.mon, t.day, t.mday].inspect
    );
    try testing.expectEqualStrings("[2023, 11, 11, 14, 14]", out.cast(RString).slice());
}

test "Time.utc and Time.gm construct UTC time from calendar components" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t1 = Time.utc(2023, 11, 14, 22, 13, 20)
        \\t2 = Time.gm(2023, "Nov", 14, 22, 13, 20)
        \\t3 = Time.utc(2000, 1, 1, 0, 0, 1.5)
        \\t4 = Time.utc(2000, 1, 1, 0, 0, 1, 500000)
        \\t5 = Time.utc(2000)
        \\t6 = Time.utc(20, 13, 22, 14, 11, 2023, 2, 318, false, "UTC")
        \\[t1.to_i, t1.utc?, t1 == t2, t1 == t6, t3.to_i, t3.nsec, t4.nsec, t5.to_s].inspect
    );
    try testing.expectEqualStrings("[1700000000, true, true, true, 946684801, 500000000, 500000000, \"2000-01-01 00:00:00 UTC\"]", out.cast(RString).slice());
}

test "Time#strftime formats directives with flags, widths and zone offsets" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Time.utc(2004, 12, 31, 13, 5, 9) + 0.25
        \\bad = begin
        \\  t.strftime("abc%")
        \\rescue ArgumentError => e
        \\  e.message
        \\end
        \\[t.strftime("%F %T.%L %z %Z"), t.strftime("%a %^b %e %-d %_m %j %I%P %s"),
        \\ t.strftime("%c|%10A|%010a|%-10d|%:z|%::z|%:::z|%-z"), t.strftime("%G-W%V-%u %U %W %y %C"),
        \\ t.strftime("%3N %12N %Ey %Ed %q %:d %::::z %5%"), t.zone, bad].inspect
    );
    try testing.expectEqualStrings(
        \\["2004-12-31 13:05:09.250 +0000 UTC", "Fri DEC 31 31 12 366 01pm 1104498309", "Fri Dec 31 13:05:09 2004|    Friday|0000000Fri|31|+00:00|+00:00:00|+00|-0000", "2004-W53-5 52 52 04 20", "250 250000000000 04 %Ed %q %:d %::::z     %", "UTC", "invalid format: abc%"]
    , out.cast(RString).slice());
}
