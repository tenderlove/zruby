//! What `lib/prism/ffi.rb` reaches through FFI in the prism gem, called directly
//! on the prism ZRuby links.

const std = @import("std");
const c = @import("prism_c");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;

/// A NUL-terminated copy of a String's bytes, which stay put while prism reads
/// them; a String's buffer can move.
fn dupeZ(rt: *Runtime, v: Value) Error![:0]u8 {
    if (!v.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(v)});
    return rt.mem.dupeSentinel(u8, v.cast(RString).slice(), 0);
}

fn binaryString(rt: *Runtime, buffer: *c.pm_buffer_t) Error!Value {
    const bytes = c.pm_buffer_value(buffer)[0..c.pm_buffer_length(buffer)];
    return rt.newStringIn(bytes, .ascii_8bit);
}

/// `Primitive.rb_prism_serialize(mode, source, options)`: the serialized
/// result of `:parse`, `:lex`, `:parse_lex` or `:parse_comments`.
pub fn primSerialize(rt: *Runtime, mode: Value, source_v: Value, options_v: Value) Error!Value {
    const source = try dupeZ(rt, source_v);
    defer rt.mem.free(source);
    const options = try dupeZ(rt, options_v);
    defer rt.mem.free(options);
    const serialize = &.{
        .{ "parse", c.pm_serialize_parse },
        .{ "lex", c.pm_serialize_lex },
        .{ "parse_lex", c.pm_serialize_parse_lex },
        .{ "parse_comments", c.pm_serialize_parse_comments },
    };
    const name = rt.id2name(mode.toSymbolId());
    const buffer = c.pm_buffer_new() orelse return error.OutOfMemory;
    defer c.pm_buffer_free(buffer);
    inline for (serialize) |entry| {
        if (std.mem.eql(u8, name, entry[0])) {
            entry[1](buffer, source.ptr, source.len, options.ptr);
            return binaryString(rt, buffer);
        }
    }
    return rt.raisef(rt.eArgumentError, "unknown prism mode {s}", .{name});
}

/// `Primitive.rb_prism_parse_success_p(source, options)`
pub fn primParseSuccessP(rt: *Runtime, source_v: Value, options_v: Value) Error!Value {
    const source = try dupeZ(rt, source_v);
    defer rt.mem.free(source);
    const options = try dupeZ(rt, options_v);
    defer rt.mem.free(options);
    return Value.fromBool(c.pm_serialize_parse_success_p(source.ptr, source.len, options.ptr));
}

/// `Primitive.rb_prism_errors_format(source, options, format)`: nil when the
/// source parses, otherwise `[level, "encoding\0message"]`.
pub fn primErrorsFormat(rt: *Runtime, source_v: Value, options_v: Value, format: Value) Error!Value {
    const source = try dupeZ(rt, source_v);
    defer rt.mem.free(source);
    const options = try dupeZ(rt, options_v);
    defer rt.mem.free(options);
    const buffer = c.pm_buffer_new() orelse return error.OutOfMemory;
    defer c.pm_buffer_free(buffer);
    const level = c.pm_serialize_parse_errors_format(buffer, source.ptr, source.len, options.ptr, @intCast(format.toInt()));
    if (level == -1) return Value.qnil;

    const scope = rt.newScope();
    defer scope.release();
    const message = scope.holdRef(try binaryString(rt, buffer));
    const out = try RArray.init(rt, 2, rt.cArray);
    out.cast(RArray).pushPresized(rt.heap, Value.fromInt(level));
    out.cast(RArray).pushPresized(rt.heap, message.get());
    return out;
}

/// `Primitive.rb_prism_string_query(mode, string, encoding_name, version)`:
/// 1 or 0, -1 for an encoding prism can't query, -2 for a bad version. A nil
/// version is the latest.
pub fn primStringQuery(rt: *Runtime, mode: Value, string_v: Value, encoding_v: Value, version_v: Value) Error!Value {
    const string = try dupeZ(rt, string_v);
    defer rt.mem.free(string);
    const encoding = try dupeZ(rt, encoding_v);
    defer rt.mem.free(encoding);
    const version: ?[:0]u8 = if (version_v.isNil()) null else try dupeZ(rt, version_v);
    defer if (version) |v| rt.mem.free(v);
    const queries = &.{
        .{ "local", c.pm_string_query_local },
        .{ "constant", c.pm_string_query_constant },
        .{ "method_name", c.pm_string_query_method_name },
        .{ "keyword", c.pm_string_query_keyword },
    };
    const name = rt.id2name(mode.toSymbolId());
    inline for (queries) |entry| {
        if (std.mem.eql(u8, name, entry[0])) {
            const v_ptr = if (version) |v| v.ptr else null;
            const v_len = if (version) |v| v.len else 0;
            return Value.fromInt(entry[1](string.ptr, string.len, encoding.ptr, encoding.len, v_ptr, v_len));
        }
    }
    return rt.raisef(rt.eArgumentError, "unknown prism query {s}", .{name});
}

/// `Primitive.rb_prism_version_supported_p(version)`
pub fn primVersionSupportedP(rt: *Runtime, version_v: Value) Error!Value {
    const version = try dupeZ(rt, version_v);
    defer rt.mem.free(version);
    return Value.fromBool(c.pm_options_version_supported_p(version.ptr, version.len));
}

/// `Primitive.rb_prism_version`
pub fn primVersion(rt: *Runtime) Error!Value {
    return rt.newString(std.mem.span(c.pm_version()));
}

test "ZRuby::Prism serializes, checks and formats errors with the linked prism" {
    const testing = std.testing;
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\o = [0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0].pack("LlLCCCCCCCCL")
        \\d = ZRuby::Prism.serialize(:parse, "1 + 2", o)
        \\level, msg = ZRuby::Prism.errors_format("1 +", o, 1)
        \\[d.encoding, d.start_with?("PRISM"), ZRuby::Prism.serialize(:lex, "a", o).empty?,
        \\ ZRuby::Prism.parse_success?("1 + 2", o), ZRuby::Prism.parse_success?("1 +", o),
        \\ ZRuby::Prism.errors_format("1", o, 1), level, msg.split("\0").first,
        \\ ZRuby::Prism.string_query(:local, "foo", nil), ZRuby::Prism.string_query(:constant, "foo", "3.4"),
        \\ ZRuby::Prism.string_query(:local, "foo", "9.9"), ZRuby::Prism.version_supported?("3.4"),
        \\ ZRuby::Prism.version.match?(/\A\d+\.\d+\.\d+\z/), (ZRuby::Prism.serialize(:nope, "", o) rescue $!.message)].inspect
    );
    try testing.expectEqualStrings(
        "[#<Encoding:BINARY (ASCII-8BIT)>, true, false, true, false, nil, 0, \"UTF-8\", 1, 0, -2, true, true, \"unknown prism mode nope\"]",
        out.cast(RString).slice(),
    );
}
