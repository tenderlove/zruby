const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RData = @import("data.zig").RData;
const DataType = @import("data.zig").DataType;
const RClass = @import("class.zig").RClass;
const crypto = std.crypto;

fn raiseOpenSSLError(rt: *Runtime, submod_opt: ?[]const u8, class_name: []const u8, msg: []const u8) Error {
    const zruby_id = try rt.intern("ZRuby");
    const ossl_id = try rt.intern("OpenSSL");
    const m_ossl = blk: {
        if (rt.cObject.cast(RClass).constGet(zruby_id)) |m_zruby| {
            if (m_zruby.cast(RClass).constGet(ossl_id)) |mo| break :blk mo;
        }
        break :blk rt.cObject.cast(RClass).constGet(ossl_id) orelse
            return rt.raiseWith(rt.eStandardError, msg);
    };
    const parent = if (submod_opt) |sub| blk: {
        const sub_id = try rt.intern(sub);
        break :blk m_ossl.cast(RClass).constGet(sub_id) orelse m_ossl;
    } else m_ossl;
    const err_id = try rt.intern(class_name);
    const err_cls = parent.cast(RClass).constGet(err_id) orelse
        return rt.raiseWith(rt.eStandardError, msg);
    return rt.raiseWith(err_cls, msg);
}

const Algorithm = enum {
    md5,
    sha1,
    sha224,
    sha256,
    sha384,
    sha512,
    sha512_256,
    sha3_224,
    sha3_256,
    sha3_384,
    sha3_512,

    const by_name = std.StaticStringMap(Algorithm).initComptime(.{
        .{ "MD5", .md5 },
        .{ "SHA", .sha1 },
        .{ "SHA1", .sha1 },
        .{ "SHA224", .sha224 },
        .{ "SHA256", .sha256 },
        .{ "SHA384", .sha384 },
        .{ "SHA512", .sha512 },
        .{ "SHA512256", .sha512_256 },
        .{ "SHA3224", .sha3_224 },
        .{ "SHA3256", .sha3_256 },
        .{ "SHA3384", .sha3_384 },
        .{ "SHA3512", .sha3_512 },
    });

    fn fromName(raw: []const u8) ?Algorithm {
        var buf: [32]u8 = undefined;
        if (raw.len == 0 or raw.len > buf.len) return null;
        var len: usize = 0;
        for (raw) |c| {
            if (c == '-' or c == '_') continue;
            buf[len] = std.ascii.toUpper(c);
            len += 1;
        }
        return by_name.get(buf[0..len]);
    }

    fn canonicalName(self: Algorithm) []const u8 {
        return switch (self) {
            .md5 => "MD5",
            .sha1 => "SHA1",
            .sha224 => "SHA224",
            .sha256 => "SHA256",
            .sha384 => "SHA384",
            .sha512 => "SHA512",
            .sha512_256 => "SHA512-256",
            .sha3_224 => "SHA3-224",
            .sha3_256 => "SHA3-256",
            .sha3_384 => "SHA3-384",
            .sha3_512 => "SHA3-512",
        };
    }

    fn digestLength(self: Algorithm) usize {
        return switch (self) {
            .md5 => crypto.hash.Md5.digest_length,
            .sha1 => crypto.hash.Sha1.digest_length,
            .sha224 => crypto.hash.sha2.Sha224.digest_length,
            .sha256 => crypto.hash.sha2.Sha256.digest_length,
            .sha384 => crypto.hash.sha2.Sha384.digest_length,
            .sha512 => crypto.hash.sha2.Sha512.digest_length,
            .sha512_256 => crypto.hash.sha2.Sha512_256.digest_length,
            .sha3_224 => crypto.hash.sha3.Sha3_224.digest_length,
            .sha3_256 => crypto.hash.sha3.Sha3_256.digest_length,
            .sha3_384 => crypto.hash.sha3.Sha3_384.digest_length,
            .sha3_512 => crypto.hash.sha3.Sha3_512.digest_length,
        };
    }

    fn blockLength(self: Algorithm) usize {
        return switch (self) {
            .md5 => crypto.hash.Md5.block_length,
            .sha1 => crypto.hash.Sha1.block_length,
            .sha224 => crypto.hash.sha2.Sha224.block_length,
            .sha256 => crypto.hash.sha2.Sha256.block_length,
            .sha384 => crypto.hash.sha2.Sha384.block_length,
            .sha512 => crypto.hash.sha2.Sha512.block_length,
            .sha512_256 => crypto.hash.sha2.Sha512_256.block_length,
            .sha3_224 => crypto.hash.sha3.Sha3_224.block_length,
            .sha3_256 => crypto.hash.sha3.Sha3_256.block_length,
            .sha3_384 => crypto.hash.sha3.Sha3_384.block_length,
            .sha3_512 => crypto.hash.sha3.Sha3_512.block_length,
        };
    }
};

const DigestState = union(Algorithm) {
    md5: crypto.hash.Md5,
    sha1: crypto.hash.Sha1,
    sha224: crypto.hash.sha2.Sha224,
    sha256: crypto.hash.sha2.Sha256,
    sha384: crypto.hash.sha2.Sha384,
    sha512: crypto.hash.sha2.Sha512,
    sha512_256: crypto.hash.sha2.Sha512_256,
    sha3_224: crypto.hash.sha3.Sha3_224,
    sha3_256: crypto.hash.sha3.Sha3_256,
    sha3_384: crypto.hash.sha3.Sha3_384,
    sha3_512: crypto.hash.sha3.Sha3_512,

    fn init(alg: Algorithm) DigestState {
        return switch (alg) {
            .md5 => .{ .md5 = .init(.{}) },
            .sha1 => .{ .sha1 = .init(.{}) },
            .sha224 => .{ .sha224 = .init(.{}) },
            .sha256 => .{ .sha256 = .init(.{}) },
            .sha384 => .{ .sha384 = .init(.{}) },
            .sha512 => .{ .sha512 = .init(.{}) },
            .sha512_256 => .{ .sha512_256 = .init(.{}) },
            .sha3_224 => .{ .sha3_224 = .init(.{}) },
            .sha3_256 => .{ .sha3_256 = .init(.{}) },
            .sha3_384 => .{ .sha3_384 = .init(.{}) },
            .sha3_512 => .{ .sha3_512 = .init(.{}) },
        };
    }

    fn update(self: *DigestState, bytes: []const u8) void {
        switch (self.*) {
            inline else => |*h| h.update(bytes),
        }
    }

    fn finish(self: *const DigestState, out: []u8) []const u8 {
        var copy = self.*;
        return switch (copy) {
            inline else => |*h| blk: {
                const len = @TypeOf(h.*).digest_length;
                h.final(out[0..len]);
                break :blk out[0..len];
            },
        };
    }
};

const Digest = struct {
    mem: std.mem.Allocator,
    ready: bool = false,
    alg: Algorithm = .sha256,
    state: DigestState = DigestState.init(.sha256),

    const rdata_type: DataType = .{
        .name = "openssl/digest",
        .free = free,
        .size = size,
    };

    fn free(data: *anyopaque) callconv(.c) void {
        const self: *Digest = @ptrCast(@alignCast(data));
        self.mem.destroy(self);
    }

    fn size(_: *const anyopaque) callconv(.c) usize {
        return @sizeOf(Digest);
    }

    fn unwrap(rt: *Runtime, obj: Value, check_ready: bool) Error!*Digest {
        const ptr = RData.unwrap(obj, &rdata_type) orelse
            return raiseOpenSSLError(rt, "Digest", "DigestError", "Digest not initialized");
        const self: *Digest = @ptrCast(@alignCast(ptr));
        if (check_ready and !self.ready) {
            return raiseOpenSSLError(rt, "Digest", "DigestError", "Digest not initialized");
        }
        return self;
    }

    fn reset(self: *Digest) void {
        self.state = DigestState.init(self.alg);
    }
};

fn parseAlgorithmOrRaise(rt: *Runtime, name_v: Value) Error!Algorithm {
    if (!name_v.isString()) {
        return rt.raisef(rt.eTypeError, "wrong argument ({s})! (Expected kind of String or OpenSSL::Digest)", .{rt.nameOfClassOf(name_v)});
    }
    const name = name_v.cast(RString).slice();
    return Algorithm.fromName(name) orelse {
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Digest initialization failed: initialization error ({s})", .{name}) catch "Digest initialization failed: initialization error";
        return raiseOpenSSLError(rt, "Digest", "DigestError", msg);
    };
}

pub fn primDigestAlloc(rt: *Runtime, class: Value) Error!Value {
    const p = try rt.mem.create(Digest);
    p.* = .{ .mem = rt.mem };
    errdefer rt.mem.destroy(p);
    return RData.init(rt, class, &Digest.rdata_type, p);
}

pub fn primDigestInit(rt: *Runtime, self: Value, name_v: Value, data_v: Value) Error!Value {
    const alg = try parseAlgorithmOrRaise(rt, name_v);
    const p = try Digest.unwrap(rt, self, false);
    p.alg = alg;
    p.state = DigestState.init(alg);
    p.ready = true;
    if (!data_v.isNil()) {
        p.state.update(data_v.cast(RString).slice());
    }
    return self;
}

pub fn primDigestCopy(rt: *Runtime, self: Value, orig: Value) Error!Value {
    const dst = try Digest.unwrap(rt, self, false);
    const src = try Digest.unwrap(rt, orig, true);
    dst.alg = src.alg;
    dst.state = src.state;
    dst.ready = true;
    return self;
}

pub fn primDigestReset(rt: *Runtime, self: Value) Error!Value {
    const p = try Digest.unwrap(rt, self, true);
    p.reset();
    return self;
}

pub fn primDigestUpdate(rt: *Runtime, self: Value, data_v: Value) Error!Value {
    const p = try Digest.unwrap(rt, self, true);
    p.state.update(data_v.cast(RString).slice());
    return self;
}

pub fn primDigestFinish(rt: *Runtime, self: Value) Error!Value {
    const p = try Digest.unwrap(rt, self, true);
    var buf: [64]u8 = undefined;
    const slice = p.state.finish(&buf);
    return rt.newStringIn(slice, .ascii_8bit);
}

pub fn primDigestName(rt: *Runtime, self: Value) Error!Value {
    const p = try Digest.unwrap(rt, self, true);
    return rt.newString(p.alg.canonicalName());
}

pub fn primDigestLength(rt: *Runtime, self: Value) Error!Value {
    const p = try Digest.unwrap(rt, self, true);
    return Value.fromInt(@intCast(p.alg.digestLength()));
}

pub fn primDigestBlockLength(rt: *Runtime, self: Value) Error!Value {
    const p = try Digest.unwrap(rt, self, true);
    return Value.fromInt(@intCast(p.alg.blockLength()));
}

pub fn primHmacDigest(rt: *Runtime, alg_v: Value, key_v: Value, data_v: Value) Error!Value {
    const alg = try parseAlgorithmOrRaise(rt, alg_v);
    const key = key_v.cast(RString).slice();
    const data = data_v.cast(RString).slice();
    var out: [64]u8 = undefined;
    const len = alg.digestLength();
    switch (alg) {
        .md5 => crypto.auth.hmac.HmacMd5.create(out[0..crypto.auth.hmac.HmacMd5.mac_length], data, key),
        .sha1 => crypto.auth.hmac.HmacSha1.create(out[0..crypto.auth.hmac.HmacSha1.mac_length], data, key),
        .sha224 => crypto.auth.hmac.sha2.HmacSha224.create(out[0..crypto.auth.hmac.sha2.HmacSha224.mac_length], data, key),
        .sha256 => crypto.auth.hmac.sha2.HmacSha256.create(out[0..crypto.auth.hmac.sha2.HmacSha256.mac_length], data, key),
        .sha384 => crypto.auth.hmac.sha2.HmacSha384.create(out[0..crypto.auth.hmac.sha2.HmacSha384.mac_length], data, key),
        .sha512 => crypto.auth.hmac.sha2.HmacSha512.create(out[0..crypto.auth.hmac.sha2.HmacSha512.mac_length], data, key),
        .sha512_256 => crypto.auth.hmac.Hmac(crypto.hash.sha2.Sha512_256).create(out[0..32], data, key),
        .sha3_224 => crypto.auth.hmac.Hmac(crypto.hash.sha3.Sha3_224).create(out[0..28], data, key),
        .sha3_256 => crypto.auth.hmac.Hmac(crypto.hash.sha3.Sha3_256).create(out[0..32], data, key),
        .sha3_384 => crypto.auth.hmac.Hmac(crypto.hash.sha3.Sha3_384).create(out[0..48], data, key),
        .sha3_512 => crypto.auth.hmac.Hmac(crypto.hash.sha3.Sha3_512).create(out[0..64], data, key),
    }
    return rt.newStringIn(out[0..len], .ascii_8bit);
}

pub fn primKdfPbkdf2Hmac(
    rt: *Runtime,
    pass_v: Value,
    salt_v: Value,
    iters_v: Value,
    len_v: Value,
    alg_v: Value,
) Error!Value {
    const alg = try parseAlgorithmOrRaise(rt, alg_v);
    const iters_i = iters_v.toInt();
    if (iters_i <= 0) {
        return raiseOpenSSLError(rt, "KDF", "KDFError", "PKCS5_PBKDF2_HMAC: invalid iteration count");
    }
    const len_i = len_v.toInt();
    if (len_i < 0) {
        return rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)");
    }
    if (len_i == 0) return rt.newStringIn("", .ascii_8bit);

    const rounds: u32 = @intCast(iters_i);
    const dk_len: usize = @intCast(len_i);
    const dk = try rt.mem.alloc(u8, dk_len);
    defer rt.mem.free(dk);

    const pass = pass_v.cast(RString).slice();
    const salt = salt_v.cast(RString).slice();

    const res = switch (alg) {
        .md5 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.HmacMd5),
        .sha1 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.HmacSha1),
        .sha224 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.sha2.HmacSha224),
        .sha256 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.sha2.HmacSha256),
        .sha384 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.sha2.HmacSha384),
        .sha512 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.sha2.HmacSha512),
        .sha512_256 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.Hmac(crypto.hash.sha2.Sha512_256)),
        .sha3_224 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.Hmac(crypto.hash.sha3.Sha3_224)),
        .sha3_256 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.Hmac(crypto.hash.sha3.Sha3_256)),
        .sha3_384 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.Hmac(crypto.hash.sha3.Sha3_384)),
        .sha3_512 => crypto.pwhash.pbkdf2(dk, pass, salt, rounds, crypto.auth.hmac.Hmac(crypto.hash.sha3.Sha3_512)),
    };
    res catch return raiseOpenSSLError(rt, "KDF", "KDFError", "PKCS5_PBKDF2_HMAC");
    return rt.newStringIn(dk, .ascii_8bit);
}

pub fn primKdfScrypt(
    rt: *Runtime,
    pass_v: Value,
    salt_v: Value,
    n_v: Value,
    r_v: Value,
    p_v: Value,
    len_v: Value,
) Error!Value {
    const n_i = n_v.toInt();
    const r_i = r_v.toInt();
    const p_i = p_v.toInt();
    const len_i = len_v.toInt();

    if (len_i < 0) {
        return rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)");
    }
    if (n_i < 2 or (@as(u64, @intCast(n_i)) & (@as(u64, @intCast(n_i)) - 1)) != 0 or r_i <= 0 or p_i <= 0) {
        return raiseOpenSSLError(rt, "KDF", "KDFError", "EVP_PBE_scrypt");
    }
    if (len_i == 0) return rt.newStringIn("", .ascii_8bit);

    const n_u64: u64 = @intCast(n_i);
    const ln_usize = std.math.log2_int(u64, n_u64);
    if (ln_usize > std.math.maxInt(u6) or r_i > std.math.maxInt(u30) or p_i > std.math.maxInt(u30)) {
        return raiseOpenSSLError(rt, "KDF", "KDFError", "EVP_PBE_scrypt");
    }

    const dk_len: usize = @intCast(len_i);
    const dk = try rt.mem.alloc(u8, dk_len);
    defer rt.mem.free(dk);

    const pass = pass_v.cast(RString).slice();
    const salt = salt_v.cast(RString).slice();

    crypto.pwhash.scrypt.kdf(rt.mem, dk, pass, salt, .{
        .ln = @intCast(ln_usize),
        .r = @intCast(r_i),
        .p = @intCast(p_i),
    }) catch return raiseOpenSSLError(rt, "KDF", "KDFError", "EVP_PBE_scrypt");

    return rt.newStringIn(dk, .ascii_8bit);
}

pub fn primRandomBytes(rt: *Runtime, len_v: Value) Error!Value {
    const n = len_v.toInt();
    if (n < 0) return rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)");
    if (n == 0) return rt.newStringIn("", .ascii_8bit);
    const len: usize = @intCast(n);
    const buf = try rt.mem.alloc(u8, len);
    defer rt.mem.free(buf);
    rt.io.randomSecure(buf) catch return raiseOpenSSLError(rt, "Random", "RandomError", "RAND_bytes");
    return rt.newStringIn(buf, .ascii_8bit);
}

pub fn primFixedLengthSecureCompare(rt: *Runtime, a_v: Value, b_v: Value) Error!Value {
    const a = a_v.cast(RString).slice();
    const b = b_v.cast(RString).slice();
    if (a.len != b.len) {
        return rt.raiseWith(rt.eArgumentError, "inputs must be of equal length");
    }
    var diff: u8 = 0;
    for (a, b) |x, y| {
        diff |= crypto.timing_safe.valueBarrier(x ^ y);
    }
    return Value.fromBool(diff == 0);
}

pub fn primHexEncode(rt: *Runtime, str_v: Value) Error!Value {
    const bytes = str_v.cast(RString).slice();
    if (bytes.len == 0) return rt.newString("");
    const hex_chars = "0123456789abcdef";
    const out = try rt.mem.alloc(u8, bytes.len * 2);
    defer rt.mem.free(out);
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return rt.newString(out);
}

pub fn primBase64Encode(rt: *Runtime, str_v: Value) Error!Value {
    const bytes = str_v.cast(RString).slice();
    if (bytes.len == 0) return rt.newString("");
    const enc = std.base64.standard.Encoder;
    const out_len = enc.calcSize(bytes.len);
    const out = try rt.mem.alloc(u8, out_len);
    defer rt.mem.free(out);
    _ = enc.encode(out, bytes);
    return rt.newString(out);
}

