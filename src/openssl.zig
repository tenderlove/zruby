const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RData = @import("data.zig").RData;
const DataType = @import("data.zig").DataType;
const RClass = @import("class.zig").RClass;
const io_mod = @import("io.zig");
const RIO = io_mod.RIO;
const crypto = std.crypto;
const Certificate = crypto.Certificate;
const tls = crypto.tls;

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
            .md5 => .{ .md5 = crypto.hash.Md5.init(.{}) },
            .sha1 => .{ .sha1 = crypto.hash.Sha1.init(.{}) },
            .sha224 => .{ .sha224 = crypto.hash.sha2.Sha224.init(.{}) },
            .sha256 => .{ .sha256 = crypto.hash.sha2.Sha256.init(.{}) },
            .sha384 => .{ .sha384 = crypto.hash.sha2.Sha384.init(.{}) },
            .sha512 => .{ .sha512 = crypto.hash.sha2.Sha512.init(.{}) },
            .sha512_256 => .{ .sha512_256 = crypto.hash.sha2.Sha512_256.init(.{}) },
            .sha3_224 => .{ .sha3_224 = crypto.hash.sha3.Sha3_224.init(.{}) },
            .sha3_256 => .{ .sha3_256 = crypto.hash.sha3.Sha3_256.init(.{}) },
            .sha3_384 => .{ .sha3_384 = crypto.hash.sha3.Sha3_384.init(.{}) },
            .sha3_512 => .{ .sha3_512 = crypto.hash.sha3.Sha3_512.init(.{}) },
        };
    }

    fn update(self: *DigestState, bytes: []const u8) void {
        switch (self.*) {
            inline else => |*h| h.update(bytes),
        }
    }

    fn finish(self: *const DigestState, out: *[64]u8) []const u8 {
        var copy = self.*;
        switch (copy) {
            inline else => |*h| {
                const len = @TypeOf(h.*).digest_length;
                h.final(out[0..len]);
                return out[0..len];
            },
        }
    }
};

const Digest = struct {
    alg: Algorithm = .sha256,
    state: DigestState = DigestState.init(.sha256),
    initialized: bool = false,

    const data_type: DataType = .{
        .name = "OpenSSL::Digest",
        .free = free,
        .size = size,
    };

    fn free(ptr: *anyopaque) callconv(.c) void {
        const self: *Digest = @ptrCast(@alignCast(ptr));
        std.heap.c_allocator.destroy(self);
    }

    fn size(_: *const anyopaque) callconv(.c) usize {
        return @sizeOf(Digest);
    }

    fn unwrap(rt: *Runtime, v: Value, require_init: bool) Error!*Digest {
        if (!v.isHeapObject() or v.header().bits.layout != .data) {
            return rt.raiseWith(rt.eTypeError, "wrong argument type (expected OpenSSL::Digest)");
        }
        const d = v.cast(RData);
        if (d.dtype != &data_type or d.data == null) {
            return rt.raiseWith(rt.eTypeError, "wrong argument type (expected OpenSSL::Digest)");
        }
        const self: *Digest = @ptrCast(@alignCast(d.data.?));
        if (require_init and !self.initialized) {
            return rt.raiseWith(rt.eRuntimeError, "Digest initialization failed");
        }
        return self;
    }
};

fn parseAlgorithmOrRaise(rt: *Runtime, name_v: Value) Error!Algorithm {
    const raw = name_v.cast(RString).slice();
    if (Algorithm.fromName(raw)) |alg| return alg;
    const msg = try std.fmt.allocPrint(rt.mem, "Unsupported digest algorithm ({s}).", .{raw});
    defer rt.mem.free(msg);
    return raiseOpenSSLError(rt, "Digest", "DigestError", msg);
}

pub fn primDigestAlloc(rt: *Runtime, klass: Value) Error!Value {
    const p = std.heap.c_allocator.create(Digest) catch return error.OutOfMemory;
    p.* = .{};
    return RData.init(rt, klass, &Digest.data_type, p) catch |err| {
        std.heap.c_allocator.destroy(p);
        return err;
    };
}

pub fn primDigestInit(rt: *Runtime, self: Value, name_v: Value, data_v: Value) Error!Value {
    const p = try Digest.unwrap(rt, self, false);
    const alg = try parseAlgorithmOrRaise(rt, name_v);
    p.alg = alg;
    p.state = DigestState.init(alg);
    p.initialized = true;
    if (!data_v.isNil()) {
        p.state.update(data_v.cast(RString).slice());
    }
    return self;
}

pub fn primDigestCopy(rt: *Runtime, self: Value, other: Value) Error!Value {
    const dst = try Digest.unwrap(rt, self, false);
    const src = try Digest.unwrap(rt, other, true);
    dst.* = src.*;
    return self;
}

pub fn primDigestReset(rt: *Runtime, self: Value) Error!Value {
    const p = try Digest.unwrap(rt, self, true);
    p.state = DigestState.init(p.alg);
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

// ============================================================================
// X.509 Certificate & Store
// ============================================================================

const pem_base64 = std.base64.standard.decoderWithIgnore(" \t\r\n");

fn decodeCertDer(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    if (std.mem.find(u8, raw, begin_marker)) |begin_idx| {
        const start = begin_idx + begin_marker.len;
        const end_idx = std.mem.findPos(u8, raw, start, end_marker) orelse
            return error.InvalidCertificate;
        const b64_slice = std.mem.trim(u8, raw[start..end_idx], " \t\r\n");
        const max_len = pem_base64.calcSizeUpperBound(b64_slice.len);
        const buf = try gpa.alloc(u8, max_len);
        errdefer gpa.free(buf);
        const decoded_len = try pem_base64.decode(buf, b64_slice);
        return gpa.realloc(buf, decoded_len);
    }
    return gpa.dupe(u8, raw);
}

fn attributeShortName(attr: Certificate.Attribute) []const u8 {
    return switch (attr) {
        .commonName => "CN",
        .serialNumber => "serialNumber",
        .countryName => "C",
        .localityName => "L",
        .stateOrProvinceName => "ST",
        .streetAddress => "street",
        .organizationName => "O",
        .organizationalUnitName => "OU",
        .postalCode => "postalCode",
        .organizationIdentifier => "organizationIdentifier",
        .pkcs9_emailAddress => "emailAddress",
        .domainComponent => "DC",
    };
}

fn parseDerNameEntries(rt: *Runtime, cert_bytes: []const u8, slice: Certificate.der.Element.Slice) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const list_h = scope.hold(RArray, try RArray.init(rt, 4, rt.cArray));

    var name_i = slice.start;
    while (name_i < slice.end) {
        const rdn = Certificate.der.Element.parse(cert_bytes, name_i) catch break;
        var rdn_i = rdn.slice.start;
        while (rdn_i < rdn.slice.end) {
            const atav = Certificate.der.Element.parse(cert_bytes, rdn_i) catch break;
            var atav_i = atav.slice.start;
            while (atav_i < atav.slice.end) {
                const ty_elem = Certificate.der.Element.parse(cert_bytes, atav_i) catch break;
                const val_elem = Certificate.der.Element.parse(cert_bytes, ty_elem.slice.end) catch break;
                atav_i = val_elem.slice.end;
                const attr = Certificate.parseAttribute(cert_bytes, ty_elem) catch continue;
                const oid_s = scope.holdRef(try rt.newString(attributeShortName(attr)));
                const val_s = scope.holdRef(try rt.newString(cert_bytes[val_elem.slice.start..val_elem.slice.end]));
                const pair = scope.hold(RArray, try RArray.init(rt, 2, rt.cArray));
                try pair.ptr().push(rt, oid_s.get());
                try pair.ptr().push(rt, val_s.get());
                try list_h.ptr().push(rt, pair.get());
            }
            rdn_i = atav.slice.end;
        }
        name_i = rdn.slice.end;
    }
    return list_h.get();
}

pub fn primX509CertParse(rt: *Runtime, raw_v: Value) Error!Value {
    const raw = raw_v.cast(RString).slice();
    const der = decodeCertDer(rt.mem, raw) catch
        return raiseOpenSSLError(rt, "X509", "CertificateError", "nested asn1 error");
    defer rt.mem.free(der);

    const cert: Certificate = .{ .buffer = der, .index = 0 };
    const parsed = cert.parse() catch
        return raiseOpenSSLError(rt, "X509", "CertificateError", "nested asn1 error");

    const scope = rt.newScope();
    defer scope.release();
    const res_h = scope.hold(RArray, try RArray.init(rt, 6, rt.cArray));
    const der_s = scope.holdRef(try rt.newStringIn(der, .ascii_8bit));
    const subj_arr = scope.holdRef(try parseDerNameEntries(rt, der, parsed.subject_slice));
    const iss_arr = scope.holdRef(try parseDerNameEntries(rt, der, parsed.issuer_slice));
    const ver_i: i64 = switch (parsed.version) {
        .v1 => 0,
        .v2 => 1,
        .v3 => 2,
    };

    try res_h.ptr().push(rt, der_s.get());
    try res_h.ptr().push(rt, subj_arr.get());
    try res_h.ptr().push(rt, iss_arr.get());
    try res_h.ptr().push(rt, Value.fromInt(@intCast(parsed.validity.not_before)));
    try res_h.ptr().push(rt, Value.fromInt(@intCast(parsed.validity.not_after)));
    try res_h.ptr().push(rt, Value.fromInt(ver_i));
    return res_h.get();
}

const X509Store = struct {
    bundle: Certificate.Bundle = .empty,
    lock: std.Io.RwLock = .init,
    err_code: i64 = 0,
    err_str: []const u8 = "ok",

    const data_type: DataType = .{
        .name = "OpenSSL::X509::Store",
        .free = free,
        .size = size,
    };

    fn free(ptr: *anyopaque) callconv(.c) void {
        const self: *X509Store = @ptrCast(@alignCast(ptr));
        self.bundle.deinit(std.heap.c_allocator);
        std.heap.c_allocator.destroy(self);
    }

    fn size(_: *const anyopaque) callconv(.c) usize {
        return @sizeOf(X509Store);
    }

    fn unwrap(rt: *Runtime, v: Value) Error!*X509Store {
        if (!v.isHeapObject() or v.header().bits.layout != .data) {
            return rt.raiseWith(rt.eTypeError, "wrong argument type (expected OpenSSL::X509::Store)");
        }
        const d = v.cast(RData);
        if (d.dtype != &data_type or d.data == null) {
            return rt.raiseWith(rt.eTypeError, "wrong argument type (expected OpenSSL::X509::Store)");
        }
        return @ptrCast(@alignCast(d.data.?));
    }

    fn addDerCert(self: *X509Store, der: []const u8) !void {
        const gpa = std.heap.c_allocator;
        const decoded_start: u32 = @intCast(self.bundle.bytes.items.len);
        try self.bundle.bytes.appendSlice(gpa, der);
        const parsed_cert = Certificate.parse(.{
            .buffer = self.bundle.bytes.items,
            .index = decoded_start,
        }) catch |err| {
            self.bundle.bytes.items.len = decoded_start;
            return err;
        };
        const gop = try self.bundle.map.getOrPutContext(gpa, parsed_cert.subject_slice, .{ .cb = &self.bundle });
        if (gop.found_existing) {
            self.bundle.bytes.items.len = decoded_start;
        } else {
            gop.value_ptr.* = decoded_start;
        }
    }
};

pub fn primX509StoreAlloc(rt: *Runtime, klass: Value) Error!Value {
    const p = std.heap.c_allocator.create(X509Store) catch return error.OutOfMemory;
    p.* = .{};
    return RData.init(rt, klass, &X509Store.data_type, p) catch |err| {
        std.heap.c_allocator.destroy(p);
        return err;
    };
}

pub fn primX509StoreSetDefaultPaths(rt: *Runtime, self_v: Value) Error!Value {
    const store = try X509Store.unwrap(rt, self_v);
    const now = std.Io.Clock.real.now(rt.io);
    store.bundle.rescan(std.heap.c_allocator, rt.io, now) catch
        return raiseOpenSSLError(rt, "X509", "StoreError", "X509_STORE_set_default_paths");
    return Value.qnil;
}

pub fn primX509StoreAddFile(rt: *Runtime, self_v: Value, path_v: Value) Error!Value {
    const store = try X509Store.unwrap(rt, self_v);
    const path = path_v.cast(RString).slice();
    const now = std.Io.Clock.real.now(rt.io);
    const res = if (std.Io.Dir.path.isAbsolute(path))
        store.bundle.addCertsFromFilePathAbsolute(std.heap.c_allocator, rt.io, now, path)
    else
        store.bundle.addCertsFromFilePath(std.heap.c_allocator, rt.io, now, std.Io.Dir.cwd(), path);
    res catch return raiseOpenSSLError(rt, "X509", "StoreError", "X509_LOOKUP_load_file");
    return self_v;
}

pub fn primX509StoreAddCert(rt: *Runtime, self_v: Value, der_v: Value) Error!Value {
    const store = try X509Store.unwrap(rt, self_v);
    const der = der_v.cast(RString).slice();
    store.addDerCert(der) catch
        return raiseOpenSSLError(rt, "X509", "StoreError", "X509_STORE_add_cert");
    return self_v;
}

pub fn primX509StoreVerify(rt: *Runtime, self_v: Value, der_v: Value) Error!Value {
    const store = try X509Store.unwrap(rt, self_v);
    const der = der_v.cast(RString).slice();
    const cert: Certificate = .{ .buffer = der, .index = 0 };
    const parsed = cert.parse() catch {
        store.err_code = 1;
        store.err_str = "certificate parse error";
        return Value.qfalse;
    };
    const now_sec = std.Io.Clock.real.now(rt.io).toSeconds();
    store.bundle.verify(parsed, now_sec) catch |err| {
        switch (err) {
            error.CertificateExpired => {
                store.err_code = 10;
                store.err_str = "certificate has expired";
            },
            error.CertificateNotYetValid => {
                store.err_code = 9;
                store.err_str = "certificate is not yet valid";
            },
            error.CertificateIssuerNotFound => {
                store.err_code = 20;
                store.err_str = "unable to get local issuer certificate";
            },
            error.CertificateSignatureInvalid => {
                store.err_code = 7;
                store.err_str = "certificate signature failure";
            },
            else => {
                store.err_code = 1;
                store.err_str = "certificate verification failed";
            },
        }
        return Value.qfalse;
    };
    store.err_code = 0;
    store.err_str = "ok";
    return Value.qtrue;
}

pub fn primX509StoreError(rt: *Runtime, self_v: Value) Error!Value {
    const store = try X509Store.unwrap(rt, self_v);
    return Value.fromInt(store.err_code);
}

pub fn primX509StoreErrorString(rt: *Runtime, self_v: Value) Error!Value {
    const store = try X509Store.unwrap(rt, self_v);
    return rt.newString(store.err_str);
}

// ============================================================================
// SSL / TLS Client Socket
// ============================================================================

const tls_buf_len = tls.max_ciphertext_record_len;

const RubyIoAdapter = struct {
    rt: *Runtime,
    io_slot: *const Value,
    reader: std.Io.Reader,
    writer: std.Io.Writer,
    input_buf: [tls_buf_len]u8 = undefined,
    output_buf: [tls_buf_len]u8 = undefined,
    ruby_err: ?Error = null,

    fn init(self: *RubyIoAdapter, rt: *Runtime, io_slot: *const Value) void {
        self.rt = rt;
        self.io_slot = io_slot;
        self.ruby_err = null;
        self.reader = .{
            .vtable = &.{
                .stream = readerStream,
                .readVec = readerReadVec,
            },
            .buffer = &self.input_buf,
            .seek = 0,
            .end = 0,
        };
        self.writer = .{
            .vtable = &.{
                .drain = writerDrain,
            },
            .buffer = &self.output_buf,
            .end = 0,
        };
    }

    fn readFromRubyIo(self: *RubyIoAdapter, dest: []u8) std.Io.Reader.Error!usize {
        const rt = self.rt;
        const io_v = self.io_slot.*;
        if (io_v.isHeapObject() and io_v.header().bits.layout == .io) {
            while (true) {
                const rio = io_v.cast(RIO);
                if (rio.fd < 0) return error.EndOfStream;
                if (io_mod.readOnce(rio.fd, dest)) |maybe_n| {
                    if (maybe_n) |n| {
                        if (n == 0) return error.EndOfStream;
                        return n;
                    }
                    rt.checkThreadInterrupt(true) catch |e| {
                        self.ruby_err = e;
                        return error.ReadFailed;
                    };
                    io_mod.parkIo(rt, rio, .read, "IO read failed") catch |e| {
                        self.ruby_err = e;
                        return error.ReadFailed;
                    };
                    rt.checkInterruptsBlocking() catch |e| {
                        self.ruby_err = e;
                        return error.ReadFailed;
                    };
                } else |_| {
                    return error.ReadFailed;
                }
            }
        }
        const res = rt.callRuby(io_v, "readpartial", &.{Value.fromInt(@intCast(dest.len))}) catch |e| {
            if (e == error.RubyException) {
                const err = rt.ec().errinfo;
                if (err.isHeapObject()) {
                    if (rt.intern("EOFError")) |eof_id| {
                        if (rt.cObject.cast(RClass).constGet(eof_id)) |e_eof| {
                            if (rt.isKindOf(err, e_eof)) {
                                rt.ec().errinfo = Value.qnil;
                                return error.EndOfStream;
                            }
                        }
                    } else |_| {}
                }
            }
            self.ruby_err = e;
            return error.ReadFailed;
        };
        if (res.isNil() or !res.isString()) return error.EndOfStream;
        const slice = res.cast(RString).slice();
        if (slice.len == 0) return error.EndOfStream;
        const n = @min(dest.len, slice.len);
        @memcpy(dest[0..n], slice[0..n]);
        return n;
    }

    fn writeAllToRubyIo(self: *RubyIoAdapter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        const rt = self.rt;
        const io_v = self.io_slot.*;
        if (io_v.isHeapObject() and io_v.header().bits.layout == .io) {
            var off: usize = 0;
            while (off < bytes.len) {
                const rio = io_v.cast(RIO);
                if (rio.fd < 0) return error.WriteFailed;
                if (io_mod.writeOnce(rio.fd, bytes[off..])) |maybe_n| {
                    if (maybe_n) |n| {
                        off += n;
                    } else {
                        rt.checkThreadInterrupt(true) catch |e| {
                            self.ruby_err = e;
                            return error.WriteFailed;
                        };
                        io_mod.parkIo(rt, rio, .write, "IO write failed") catch |e| {
                            self.ruby_err = e;
                            return error.WriteFailed;
                        };
                        rt.checkInterruptsBlocking() catch |e| {
                            self.ruby_err = e;
                            return error.WriteFailed;
                        };
                    }
                } else |_| {
                    return error.WriteFailed;
                }
            }
            return;
        }
        const s = rt.newStringIn(bytes, .ascii_8bit) catch |e| {
            self.ruby_err = e;
            return error.WriteFailed;
        };
        _ = rt.callRuby(io_v, "write", &.{s}) catch |e| {
            self.ruby_err = e;
            return error.WriteFailed;
        };
    }

    fn readerStream(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readerReadVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readerReadVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *RubyIoAdapter = @alignCast(@fieldParentPtr("reader", io_r));
        var iovecs_buf: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buf, data);
        const dest = iovecs_buf[0..dest_n];
        const n = try self.readFromRubyIo(dest[0]);
        if (n > data_size) {
            io_r.end += n - data_size;
            return data_size;
        }
        return n;
    }

    fn writerDrain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *RubyIoAdapter = @alignCast(@fieldParentPtr("writer", io_w));
        const buffered = io_w.buffered();
        if (buffered.len > 0) {
            try self.writeAllToRubyIo(buffered);
            io_w.end = 0;
        }
        var consumed: usize = 0;
        if (data.len > 1) {
            for (data[0 .. data.len - 1]) |slice| {
                try self.writeAllToRubyIo(slice);
                consumed += slice.len;
            }
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.writeAllToRubyIo(pattern);
            consumed += pattern.len;
        }
        return consumed;
    }
};

const SSLSocket = struct {
    adapter: RubyIoAdapter = undefined,
    client: tls.Client = undefined,
    tls_read_buf: [tls_buf_len + 16384]u8 = undefined,
    tls_write_buf: [tls_buf_len]u8 = undefined,
    default_bundle: Certificate.Bundle = .empty,
    default_lock: std.Io.RwLock = .init,
    connected: bool = false,
    closed: bool = false,

    const data_type: DataType = .{
        .name = "OpenSSL::SSL::SSLSocket",
        .free = free,
        .size = size,
    };

    fn free(ptr: *anyopaque) callconv(.c) void {
        const self: *SSLSocket = @ptrCast(@alignCast(ptr));
        self.default_bundle.deinit(std.heap.c_allocator);
        std.heap.c_allocator.destroy(self);
    }

    fn size(_: *const anyopaque) callconv(.c) usize {
        return @sizeOf(SSLSocket);
    }

    fn unwrap(rt: *Runtime, v: Value) Error!*SSLSocket {
        if (!v.isHeapObject() or v.header().bits.layout != .data) {
            return rt.raiseWith(rt.eTypeError, "wrong argument type (expected OpenSSL::SSL::SSLSocket)");
        }
        const d = v.cast(RData);
        if (d.dtype != &data_type or d.data == null) {
            return rt.raiseWith(rt.eTypeError, "wrong argument type (expected OpenSSL::SSL::SSLSocket)");
        }
        return @ptrCast(@alignCast(d.data.?));
    }
};

pub fn primSslSocketAlloc(rt: *Runtime, klass: Value) Error!Value {
    const p = std.heap.c_allocator.create(SSLSocket) catch return error.OutOfMemory;
    p.* = .{};
    return RData.init(rt, klass, &SSLSocket.data_type, p) catch |err| {
        std.heap.c_allocator.destroy(p);
        return err;
    };
}

pub fn primSslSocketConnect(
    rt: *Runtime,
    self_v: Value,
    io_v: Value,
    hostname_v: Value,
    verify_mode_v: Value,
    store_v: Value,
    ca_file_v: Value,
) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const self_h = scope.holdRef(self_v);
    const io_h = scope.holdRef(io_v);
    const host_h = scope.holdRef(hostname_v);
    const store_h = scope.holdRef(store_v);
    const ca_file_h = scope.holdRef(ca_file_v);

    const sock = try SSLSocket.unwrap(rt, self_h.get());
    if (sock.connected) return self_h.get();

    sock.adapter.init(rt, io_h.slotPtr());

    const verify_peer = (verify_mode_v.toInt() & 1) != 0;
    const host_slice: []const u8 = if (host_h.get().isString()) host_h.get().cast(RString).slice() else "";

    const now = std.Io.Clock.real.now(rt.io);

    const CaOption = @FieldType(tls.Client.Options, "ca");
    const ca_opt: CaOption = if (!verify_peer)
        .no_verification
    else if (!store_h.get().isNil()) blk: {
        const store = try X509Store.unwrap(rt, store_h.get());
        if (!ca_file_h.get().isNil() and ca_file_h.get().isString()) {
            const path = ca_file_h.get().cast(RString).slice();
            const res = if (std.Io.Dir.path.isAbsolute(path))
                store.bundle.addCertsFromFilePathAbsolute(std.heap.c_allocator, rt.io, now, path)
            else
                store.bundle.addCertsFromFilePath(std.heap.c_allocator, rt.io, now, std.Io.Dir.cwd(), path);
            res catch return raiseOpenSSLError(rt, "SSL", "SSLError", "SSL_CTX_load_verify_locations");
        }
        break :blk .{ .bundle = .{
            .gpa = std.heap.c_allocator,
            .io = rt.io,
            .lock = &store.lock,
            .bundle = &store.bundle,
        } };
    } else blk: {
        if (!ca_file_h.get().isNil() and ca_file_h.get().isString()) {
            const path = ca_file_h.get().cast(RString).slice();
            const res = if (std.Io.Dir.path.isAbsolute(path))
                sock.default_bundle.addCertsFromFilePathAbsolute(std.heap.c_allocator, rt.io, now, path)
            else
                sock.default_bundle.addCertsFromFilePath(std.heap.c_allocator, rt.io, now, std.Io.Dir.cwd(), path);
            res catch return raiseOpenSSLError(rt, "SSL", "SSLError", "SSL_CTX_load_verify_locations");
        } else if (sock.default_bundle.bytes.items.len == 0) {
            sock.default_bundle.rescan(std.heap.c_allocator, rt.io, now) catch
                return raiseOpenSSLError(rt, "SSL", "SSLError", "certificate verify failed: unable to load system CA bundle");
        }
        break :blk .{ .bundle = .{
            .gpa = std.heap.c_allocator,
            .io = rt.io,
            .lock = &sock.default_lock,
            .bundle = &sock.default_bundle,
        } };
    };

    var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
    rt.io.randomSecure(&entropy) catch
        return raiseOpenSSLError(rt, "SSL", "SSLError", "RAND_bytes failed");

    var alert: tls.Alert = undefined;
    sock.client = tls.Client.init(&sock.adapter.reader, &sock.adapter.writer, .{
        .host = if (!verify_peer or host_slice.len == 0) .no_verification else .{ .explicit = host_slice },
        .ca = ca_opt,
        .read_buffer = &sock.tls_read_buf,
        .write_buffer = &sock.tls_write_buf,
        .entropy = &entropy,
        .realtime_now = now,
        .allow_truncation_attacks = true,
        .alert = &alert,
    }) catch |err| {
        if (sock.adapter.ruby_err) |re| return re;
        const msg = try std.fmt.allocPrint(rt.mem, "SSL_connect returned=1 errno=0 state=error: {s}", .{@errorName(err)});
        defer rt.mem.free(msg);
        return raiseOpenSSLError(rt, "SSL", "SSLError", msg);
    };

    sock.connected = true;
    return self_h.get();
}

pub fn primSslSocketRead(rt: *Runtime, self_v: Value, io_v: Value, len_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const self_h = scope.holdRef(self_v);
    const io_h = scope.holdRef(io_v);

    const sock = try SSLSocket.unwrap(rt, self_h.get());
    if (!sock.connected or sock.closed) {
        return raiseOpenSSLError(rt, "SSL", "SSLError", "SSL session is not started yet");
    }
    const max_len: usize = @intCast(@max(0, len_v.toInt()));
    if (max_len == 0) return rt.newStringIn("", .ascii_8bit);

    sock.adapter.rt = rt;
    sock.adapter.io_slot = io_h.slotPtr();
    sock.adapter.ruby_err = null;

    const buf = try rt.mem.alloc(u8, max_len);
    defer rt.mem.free(buf);

    var vecs: [1][]u8 = .{buf};
    while (true) {
        const n = sock.client.reader.readVec(&vecs) catch |err| switch (err) {
            error.EndOfStream => return Value.qnil,
            error.ReadFailed => {
                if (sock.adapter.ruby_err) |re| return re;
                if (sock.client.read_err) |te| {
                    const msg = try std.fmt.allocPrint(rt.mem, "SSL_read: {s}", .{@errorName(te)});
                    defer rt.mem.free(msg);
                    return raiseOpenSSLError(rt, "SSL", "SSLError", msg);
                }
                return raiseOpenSSLError(rt, "SSL", "SSLError", "SSL_read failed");
            },
        };
        if (n > 0) {
            return rt.newStringIn(buf[0..n], .ascii_8bit);
        }
        const buffered = sock.client.reader.buffered();
        if (buffered.len > 0) {
            const copy_len = @min(max_len, buffered.len);
            @memcpy(buf[0..copy_len], buffered[0..copy_len]);
            sock.client.reader.toss(copy_len);
            return rt.newStringIn(buf[0..copy_len], .ascii_8bit);
        }
        if (sock.client.eof()) return Value.qnil;
    }
}

pub fn primSslSocketWrite(rt: *Runtime, self_v: Value, io_v: Value, str_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const self_h = scope.holdRef(self_v);
    const io_h = scope.holdRef(io_v);
    const str_h = scope.holdRef(str_v);

    const sock = try SSLSocket.unwrap(rt, self_h.get());
    if (!sock.connected or sock.closed) {
        return raiseOpenSSLError(rt, "SSL", "SSLError", "SSL session is not started yet");
    }

    const bytes = str_h.get().cast(RString).slice();
    if (bytes.len == 0) return Value.fromInt(0);

    const copy = try rt.mem.dupe(u8, bytes);
    defer rt.mem.free(copy);

    sock.adapter.rt = rt;
    sock.adapter.io_slot = io_h.slotPtr();
    sock.adapter.ruby_err = null;

    sock.client.writer.writeAll(copy) catch {
        if (sock.adapter.ruby_err) |re| return re;
        return raiseOpenSSLError(rt, "SSL", "SSLError", "SSL_write failed");
    };
    sock.client.writer.flush() catch {
        if (sock.adapter.ruby_err) |re| return re;
        return raiseOpenSSLError(rt, "SSL", "SSLError", "SSL_write flush failed");
    };
    sock.adapter.writer.flush() catch {
        if (sock.adapter.ruby_err) |re| return re;
        return raiseOpenSSLError(rt, "SSL", "SSLError", "SSL_write socket flush failed");
    };

    return Value.fromInt(@intCast(copy.len));
}

pub fn primSslSocketClose(rt: *Runtime, self_v: Value, io_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const self_h = scope.holdRef(self_v);
    const io_h = scope.holdRef(io_v);

    const sock = try SSLSocket.unwrap(rt, self_h.get());
    if (sock.connected and !sock.closed) {
        sock.adapter.rt = rt;
        sock.adapter.io_slot = io_h.slotPtr();
        sock.adapter.ruby_err = null;
        sock.client.end() catch {};
        sock.adapter.writer.flush() catch {};
        sock.closed = true;
    }
    return Value.qnil;
}

pub fn primSslSocketVersion(rt: *Runtime, self_v: Value) Error!Value {
    const sock = try SSLSocket.unwrap(rt, self_v);
    if (!sock.connected) return Value.qnil;
    const ver: []const u8 = switch (sock.client.tls_version) {
        .tls_1_3 => "TLSv1.3",
        .tls_1_2 => "TLSv1.2",
        else => "TLS",
    };
    return rt.newString(ver);
}

pub fn primSslSocketCipher(rt: *Runtime, self_v: Value) Error!Value {
    const sock = try SSLSocket.unwrap(rt, self_v);
    if (!sock.connected) return Value.qnil;
    const name: []const u8, const bits: i64 = switch (sock.client.application_cipher) {
        .AEGIS_128L_SHA256 => .{ "TLS_AEGIS_128L_SHA256", 128 },
        .AEGIS_256_SHA512 => .{ "TLS_AEGIS_256_SHA512", 256 },
        .AES_128_GCM_SHA256 => .{ "TLS_AES_128_GCM_SHA256", 128 },
        .AES_256_GCM_SHA384 => .{ "TLS_AES_256_GCM_SHA384", 256 },
        .CHACHA20_POLY1305_SHA256 => .{ "TLS_CHACHA20_POLY1305_SHA256", 256 },
    };
    const ver: []const u8 = switch (sock.client.tls_version) {
        .tls_1_3 => "TLSv1.3",
        .tls_1_2 => "TLSv1.2",
        else => "TLSv1.3",
    };
    const scope = rt.newScope();
    defer scope.release();
    const arr_h = scope.hold(RArray, try RArray.init(rt, 4, rt.cArray));
    const name_s = scope.holdRef(try rt.newString(name));
    const ver_s = scope.holdRef(try rt.newString(ver));
    try arr_h.ptr().push(rt, name_s.get());
    try arr_h.ptr().push(rt, ver_s.get());
    try arr_h.ptr().push(rt, Value.fromInt(bits));
    try arr_h.ptr().push(rt, Value.fromInt(bits));
    return arr_h.get();
}

const testing = std.testing;
const Process = @import("process.zig").Process;

test "ZRuby::OpenSSL::X509::Certificate and Store parse and verify certificates" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\ca_pem = <<~PEM
        \\-----BEGIN CERTIFICATE-----
        \\MIIBdDCCARugAwIBAgIBATAKBggqhkjOPQQDAjBEMRMwEQYKCZImiZPyLGQBGRYD
        \\b3JnMRUwEwYKCZImiZPyLGQBGRYFenJ1YnkxFjAUBgNVBAMMDVpSdWJ5IFRlc3Qg
        \\Q0EwHhcNMjAwMTAxMDAwMDAwWhcNNDAwMTAxMDAwMDAwWjBEMRMwEQYKCZImiZPy
        \\LGQBGRYDb3JnMRUwEwYKCZImiZPyLGQBGRYFenJ1YnkxFjAUBgNVBAMMDVpSdWJ5
        \\IFRlc3QgQ0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASlRWtqcYaaPNgTPzuB
        \\ikRRyHhz+m2Dh4VE7cua5W8/LLGpwHWOlYDqwX8VqIBYv8LK0R146F9vXEZxrV/k
        \\wNhAMAoGCCqGSM49BAMCA0cAMEQCIHYZQhLkKa0b60G5JfY8sGJzmSy1ml+rmOy8
        \\cy+UCTstAiBterX+Ie5GzP4Z9ldmbl1xhqGXDoWtG/4HvcUsct70lw==
        \\-----END CERTIFICATE-----
        \\PEM
        \\exp_pem = <<~PEM
        \\-----BEGIN CERTIFICATE-----
        \\MIIBczCCARqgAwIBAgIBAjAKBggqhkjOPQQDAjBEMRMwEQYKCZImiZPyLGQBGRYD
        \\b3JnMRUwEwYKCZImiZPyLGQBGRYFenJ1YnkxFjAUBgNVBAMMDVpSdWJ5IFRlc3Qg
        \\Q0EwHhcNMjAwMTAxMDAwMDAwWhcNMjEwMTAxMDAwMDAwWjBDMRMwEQYKCZImiZPy
        \\LGQBGRYDb3JnMRUwEwYKCZImiZPyLGQBGRYFenJ1YnkxFTATBgNVBAMMDEV4cGly
        \\ZWQgQ2VydDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABKVFa2pxhpo82BM/O4GK
        \\RFHIeHP6bYOHhUTty5rlbz8ssanAdY6VgOrBfxWogFi/wsrRHXjoX29cRnGtX+TA
        \\2EAwCgYIKoZIzj0EAwIDRwAwRAIgLIwJcEZr3T8qt5NuYRbBM0F/hG/YuqeCo+5l
        \\hTCt4dQCIGQMi/nR/9B2K28/2/pCE6c+k/orkxWSVtr9m+pxAc1T
        \\-----END CERTIFICATE-----
        \\PEM
        \\ca = ZRuby::OpenSSL::X509::Certificate.new(ca_pem)
        \\exp = ZRuby::OpenSSL::X509::Certificate.new(exp_pem)
        \\store = ZRuby::OpenSSL::X509::Store.new
        \\store.add_cert(ca)
        \\ok = [store.verify(ca), store.error, store.error_string]
        \\bad = [store.verify(exp), store.error]
        \\[ca.subject.to_s, ca.version, ok, bad].inspect
    );
    try testing.expectEqualStrings("[\"/DC=org/DC=zruby/CN=ZRuby Test CA\", 2, [true, 0, \"ok\"], [false, 10]]", v.cast(RString).slice());
}

