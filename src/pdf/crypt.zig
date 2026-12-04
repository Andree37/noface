//! A PDF's standard security handler (ISO 32000-2, 7.6.4): the password checked and the
//! file key found, then each string and stream undone with it, RC4 or AES-CBC. Both
//! passwords open a document: the owner's (the author's) and the user's, which is empty
//! for a file that only limits printing or copying. Encryption here is the file's own
//! lock with a key the reader is given, not DRM: no Amazon or Adobe DRM is touched.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const Dict = object.Dict;
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

pub const Error = error{ Malformed, Unsupported, NeedsPassword, OutOfMemory };

/// The 32 bytes a password is padded with (7.6.4.3.2, step a).
const padding = [32]u8{
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
    0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
};

/// The longest password a revision 6 handler reads, in bytes (7.6.4.3.3).
const password_max = 127;

/// How a string or a stream is undone: by its crypt filter (7.6.5).
pub const Method = enum { none, rc4, aes_128, aes_256 };

pub const Handler = struct {
    key: [32]u8 = undefined,
    key_len: u8,
    revision: u8,
    strings: Method,
    streams: Method,
    encrypt_metadata: bool,

    /// The handler for the `/Encrypt` dictionary `e`, the document's first ID `id`, opened
    /// with `password`, the owner's or the user's. `NeedsPassword` when it is neither.
    pub fn of(e: Dict, id: []const u8, password: []const u8) Error!Handler {
        const filter = e.get("Filter") orelse return error.Malformed;
        if (!std.mem.eql(u8, filter.as_name() orelse "", "Standard")) return error.Unsupported;
        const v = int(e, "V") orelse 0;
        const r = int(e, "R") orelse return error.Malformed;
        if (r < 2 or r > 6) return error.Unsupported;
        var h: Handler = .{
            .key_len = try key_length(e, v),
            .revision = @intCast(r),
            .strings = try method(e, v, "StrF"),
            .streams = try method(e, v, "StmF"),
            .encrypt_metadata = encrypts_metadata(e),
        };
        const found = if (r >= 5) h.open_aes_256(e, password) else h.open_md5(e, id, password);
        if (!try found) return error.NeedsPassword;
        assert(h.key_len <= h.key.len);
        assert(h.key_len >= 5);
        return h;
    }

    /// `data`, of object `num` `gen`, undone into `alloc`; a string when `string`, else a
    /// stream's data.
    pub fn decrypt(
        h: *const Handler,
        alloc: std.mem.Allocator,
        data: []const u8,
        num: u32,
        gen: u16,
        string: bool,
    ) Error![]const u8 {
        assert(h.key_len >= 5);
        const m = if (string) h.strings else h.streams;
        if (m == .none) return data;
        var key: [32]u8 = undefined;
        const len = h.object_key(&key, num, gen, m);
        assert(len <= key.len);
        return switch (m) {
            .none => unreachable, // Returned above
            .rc4 => try rc4_copy(alloc, key[0..len], data),
            .aes_128, .aes_256 => try aes_cbc(alloc, key[0..len], data),
        };
    }

    /// The key for one object (7.6.3.2 algorithm 1): the file key salted with the
    /// object's number for RC4 and AES-128; AES-256 uses the file key as it is.
    fn object_key(h: *const Handler, out: *[32]u8, num: u32, gen: u16, m: Method) u32 {
        assert(m != .none);
        if (m == .aes_256) {
            @memcpy(out, &h.key);
            return 32;
        }
        var md5 = Md5.init(.{});
        md5.update(h.key[0..h.key_len]);
        md5.update(&.{ @truncate(num), @truncate(num >> 8), @truncate(num >> 16) });
        md5.update(&.{ @truncate(gen), @truncate(gen >> 8) });
        if (m == .aes_128) md5.update("sAlT");
        var digest: [16]u8 = undefined;
        md5.final(&digest);
        const len = @min(@as(u32, h.key_len) + 5, 16);
        @memcpy(out[0..len], digest[0..len]);
        assert(len >= 10);
        return len;
    }

    /// Revisions 2 to 4: the key made from `password` as the user's, else (as the
    /// owner's) from the user password the owner's unlocks. Whether either opened it.
    fn open_md5(h: *Handler, e: Dict, id: []const u8, password: []const u8) Error!bool {
        assert(h.revision <= 4);
        const o = bytes(e, "O", 32) orelse return error.Malformed;
        const u = bytes(e, "U", 32) orelse return error.Malformed;
        const p = int(e, "P") orelse return error.Malformed;
        const values: Md5Values = .{
            .o = o[0..32],
            .u = u[0..32],
            .p = @truncate(@as(u64, @bitCast(p))), // The permission bits, as a u32's
            .id = id,
        };
        if (h.md5_user(values, password)) return true;
        var user: [32]u8 = undefined;
        h.owner_to_user(values.o, password, &user);
        const opened = h.md5_user(values, &user);
        assert(h.key_len <= 16);
        return opened;
    }

    /// Algorithm 2 then 4 or 5: the key from `password` as the user's, kept when `U`
    /// agrees with it.
    fn md5_user(h: *Handler, values: Md5Values, password: []const u8) bool {
        assert(h.revision <= 4);
        var md5 = Md5.init(.{});
        md5.update(pad(password)[0..]);
        md5.update(values.o);
        md5.update(&std.mem.toBytes(std.mem.nativeToLittle(u32, values.p)));
        md5.update(values.id);
        if (h.revision >= 4 and !h.encrypt_metadata) md5.update(&.{ 0xff, 0xff, 0xff, 0xff });
        var digest: [16]u8 = undefined;
        md5.final(&digest);
        const n = h.key_len;
        assert(n <= 16);
        if (h.revision >= 3) {
            for (0..50) |_| Md5.hash(digest[0..n], &digest, .{});
        }
        @memcpy(h.key[0..n], digest[0..n]);
        return h.check_user(values);
    }

    /// Whether `U` is what the key makes of the padding (2) or of the padding and ID (3+).
    fn check_user(h: *const Handler, values: Md5Values) bool {
        const key = h.key[0..h.key_len];
        assert(key.len >= 5);
        assert(h.revision >= 2);
        if (h.revision == 2) {
            var out = padding;
            rc4(key, &out);
            return std.mem.eql(u8, &out, values.u);
        }
        var md5 = Md5.init(.{});
        md5.update(&padding);
        md5.update(values.id);
        var out: [16]u8 = undefined;
        md5.final(&out);
        rc4_rounds(key, &out, false);
        return std.mem.eql(u8, &out, values.u[0..16]);
    }

    /// Algorithm 7: the user password `O` holds, unlocked with the owner's.
    fn owner_to_user(h: *const Handler, o: *const [32]u8, owner: []const u8, user: *[32]u8) void {
        assert(h.revision <= 4);
        var digest: [16]u8 = undefined;
        Md5.hash(pad(owner)[0..], &digest, .{});
        if (h.revision >= 3) {
            for (0..50) |_| Md5.hash(&digest, &digest, .{});
        }
        user.* = o.*;
        const key = digest[0..h.key_len];
        if (h.revision == 2) {
            rc4(key, user);
        } else rc4_rounds(key, user, true);
        assert(key.len <= 16);
    }

    /// Revisions 5 and 6 (7.6.4.3.3 and 4): the password as the user's, then as the
    /// owner's, each checked by its hash and then unlocking the file key.
    fn open_aes_256(h: *Handler, e: Dict, password: []const u8) Error!bool {
        assert(h.revision >= 5);
        const o = bytes(e, "O", 48) orelse return error.Malformed;
        const u = bytes(e, "U", 48) orelse return error.Malformed;
        const oe = bytes(e, "OE", 32) orelse return error.Malformed;
        const ue = bytes(e, "UE", 32) orelse return error.Malformed;
        const pw = password[0..@min(password.len, password_max)];
        const r6 = h.revision == 6;
        if (std.mem.eql(u8, &hash_2b(r6, pw, u[32..40], ""), u[0..32])) {
            const k = hash_2b(r6, pw, u[40..48], "");
            h.key = aes_256_unwrap(&k, ue[0..32]);
            return true;
        }
        if (std.mem.eql(u8, &hash_2b(r6, pw, o[32..40], u[0..48]), o[0..32])) {
            const k = hash_2b(r6, pw, o[40..48], u[0..48]);
            h.key = aes_256_unwrap(&k, oe[0..32]);
            return true;
        }
        assert(pw.len <= password_max);
        return false;
    }
};

const Md5Values = struct { o: *const [32]u8, u: *const [32]u8, p: u32, id: []const u8 };

/// The password padded or cut to 32 bytes.
fn pad(password: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    const n = @min(password.len, 32);
    @memcpy(out[0..n], password[0..n]);
    @memcpy(out[n..], padding[0 .. 32 - n]);
    assert(n <= 32);
    if (n < 32) assert(out[n] == padding[0]);
    return out;
}

/// The file key's length in bytes: 5 for V1, `/Length` bits for V2 and V4, 32 for V5.
fn key_length(e: Dict, v: i64) Error!u8 {
    assert(e.entries.len > 0); // /Filter at least
    if (v == 5) return 32;
    if (v == 1 or v == 0) return 5;
    const bits = int(e, "Length") orelse 40;
    if (bits < 40 or bits > 128 or @mod(bits, 8) != 0) return error.Malformed;
    assert(bits >= 40);
    return @intCast(@divExact(bits, 8));
}

/// How strings or streams are undone: RC4 below V4, else by their named crypt filter.
fn method(e: Dict, v: i64, which: []const u8) Error!Method {
    assert(which.len == 4); // StrF or StmF
    if (v < 4) return .rc4;
    const name = (e.get(which) orelse return .none).as_name() orelse return error.Malformed;
    if (std.mem.eql(u8, name, "Identity")) return .none;
    const filters = (e.get("CF") orelse return error.Malformed);
    if (filters != .dict) return error.Malformed;
    const f = filters.dict.get(name) orelse return error.Malformed;
    if (f != .dict) return error.Malformed;
    const cfm = (f.dict.get("CFM") orelse return .none).as_name() orelse return error.Malformed;
    if (std.mem.eql(u8, cfm, "V2")) return .rc4;
    if (std.mem.eql(u8, cfm, "AESV2")) return .aes_128;
    if (std.mem.eql(u8, cfm, "AESV3")) return .aes_256;
    if (std.mem.eql(u8, cfm, "None")) return .none;
    return error.Unsupported;
}

/// Whether the metadata stream is encrypted too: yes unless the handler says not.
fn encrypts_metadata(e: Dict) bool {
    const m = e.get("EncryptMetadata") orelse return true;
    return m != .boolean or m.boolean;
}

fn int(e: Dict, key: []const u8) ?i64 {
    const v = e.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

/// A string entry of at least `len` bytes.
fn bytes(e: Dict, key: []const u8, len: u32) ?[]const u8 {
    const v = e.get(key) orelse return null;
    if (v != .string or v.string.len < len) return null;
    return v.string;
}

/// Algorithm 2.B (revision 6), or plain SHA-256 (revision 5): the hash of the
/// password, a salt and (for the owner) the user's `U`.
fn hash_2b(r6: bool, password: []const u8, salt: []const u8, udata: []const u8) [32]u8 {
    assert(salt.len == 8);
    var sha = Sha256.init(.{});
    sha.update(password);
    sha.update(salt);
    sha.update(udata);
    var k: [64]u8 = undefined;
    sha.final(k[0..32]);
    if (!r6) return k[0..32].*;
    var k_len: u32 = 32;
    // At least 64 rounds; ends once a round's last byte is at most its number less 32,
    // which a byte's 255 makes true by round 287
    for (0..288) |round| {
        const e_last = round_2b(password, &k, &k_len, udata);
        if (round >= 63 and e_last <= round - 31) break;
    }
    assert(k_len >= 32);
    return k[0..32].*;
}

/// One round of algorithm 2.B on `k`: the last byte of its AES output, for the end test.
fn round_2b(password: []const u8, k: *[64]u8, k_len: *u32, udata: []const u8) u8 {
    assert(password.len <= password_max);
    assert(udata.len == 0 or udata.len == 48);
    var k1: [64 * (password_max + 64 + 48)]u8 = undefined;
    const one = password.len + k_len.* + udata.len;
    for (0..64) |i| {
        const at = i * one;
        @memcpy(k1[at..][0..password.len], password);
        @memcpy(k1[at + password.len ..][0..k_len.*], k[0..k_len.*]);
        @memcpy(k1[at + password.len + k_len.* ..][0..udata.len], udata);
    }
    const e = k1[0 .. 64 * one];
    aes_128_cbc_encrypt(k[0..16].*, k[16..32].*, e);
    var sum: u32 = 0;
    for (e[0..16]) |b| sum += b;
    switch (sum % 3) {
        0 => Sha256.hash(e, k[0..32], .{}),
        1 => Sha384.hash(e, k[0..48], .{}),
        else => Sha512.hash(e, k[0..64], .{}),
    }
    k_len.* = switch (sum % 3) {
        0 => 32,
        1 => 48,
        else => 64,
    };
    return e[e.len - 1];
}

/// `data` encrypted in place, AES-128-CBC without padding: its length a multiple of 16.
fn aes_128_cbc_encrypt(key: [16]u8, iv: [16]u8, data: []u8) void {
    assert(data.len % 16 == 0);
    const ctx = Aes128.initEnc(key);
    var previous = iv;
    var i: u32 = 0;
    while (i < data.len) : (i += 16) {
        const block = data[i..][0..16];
        for (block, previous) |*b, p| b.* ^= p;
        ctx.encrypt(block, block);
        previous = block.*;
    }
    assert(i == data.len);
}

/// The file key that `wrapped` (`UE` or `OE`) holds, unwrapped with the intermediate key
/// `k`: AES-256 with a zero IV and no padding.
fn aes_256_unwrap(k: *const [32]u8, wrapped: *const [32]u8) [32]u8 {
    assert(k.len == 32);
    assert(wrapped.len == 32);
    const ctx = Aes256.initDec(k.*);
    var out: [32]u8 = undefined;
    var previous: [16]u8 = @splat(0);
    for (0..2) |i| {
        const block = wrapped[i * 16 ..][0..16];
        var plain: [16]u8 = undefined;
        ctx.decrypt(&plain, block);
        for (out[i * 16 ..][0..16], plain, previous) |*o, p, v| o.* = p ^ v;
        previous = block.*;
    }
    assert(out.len == 32);
    return out;
}

/// AES-CBC with the IV as the data's first 16 bytes, and its PKCS#5 padding removed
/// when it reads as padding; a key of 16 bytes is AES-128, of 32 AES-256.
fn aes_cbc(alloc: std.mem.Allocator, key: []const u8, data: []const u8) Error![]const u8 {
    assert(key.len <= 32);
    if (data.len <= 16) return &.{}; // No more than its IV: an empty string
    if (data.len % 16 != 0) return error.Malformed;
    const out = try alloc.alloc(u8, data.len - 16);
    if (key.len == 32) {
        cbc_decrypt(Aes256.initDec(key[0..32].*), data, out);
    } else {
        var k: [16]u8 = @splat(0);
        @memcpy(k[0..key.len], key);
        cbc_decrypt(Aes128.initDec(k), data, out);
    }
    assert(out.len > 0); // More than the IV, as checked above
    const last = out[out.len - 1];
    const padded = last >= 1 and last <= 16 and for (out[out.len - last ..]) |b| {
        if (b != last) break false;
    } else true;
    return if (padded) out[0 .. out.len - last] else out;
}

fn cbc_decrypt(ctx: anytype, data: []const u8, out: []u8) void {
    assert(data.len == out.len + 16);
    assert(out.len % 16 == 0);
    var previous: [16]u8 = data[0..16].*;
    var i: u32 = 16;
    while (i < data.len) : (i += 16) {
        const block = data[i..][0..16];
        var plain: [16]u8 = undefined;
        ctx.decrypt(&plain, block);
        for (out[i - 16 ..][0..16], plain, previous) |*o, p, v| o.* = p ^ v;
        previous = block.*;
    }
}

fn rc4_copy(alloc: std.mem.Allocator, key: []const u8, data: []const u8) Error![]const u8 {
    const out = try alloc.dupe(u8, data);
    rc4(key, out);
    assert(out.len == data.len);
    return out;
}

/// RC4 over `data` in place.
fn rc4(key: []const u8, data: []u8) void {
    assert(key.len > 0);
    assert(key.len <= 256);
    var s: [256]u8 = undefined;
    for (&s, 0..) |*b, i| b.* = @intCast(i);
    var j: u8 = 0;
    for (0..256) |i| {
        j +%= s[i] +% key[i % key.len];
        std.mem.swap(u8, &s[i], &s[j]);
    }
    var a: u8 = 0;
    j = 0;
    for (data) |*b| {
        a +%= 1;
        j +%= s[a];
        std.mem.swap(u8, &s[a], &s[j]);
        b.* ^= s[s[a] +% s[j]];
    }
}

/// RC4 twenty times with the key XORed with the round's number (algorithms 5 and 7):
/// counting down when `backward`, as the owner's unlocking undoes the user's.
fn rc4_rounds(key: []const u8, data: []u8, backward: bool) void {
    assert(key.len <= 16);
    assert(key.len >= 5);
    var k: [16]u8 = undefined;
    for (0..20) |n| {
        const round: u8 = @intCast(if (backward) 19 - n else n);
        for (k[0..key.len], key) |*o, b| o.* = b ^ round;
        rc4(k[0..key.len], data);
    }
}

test "RC4 is its own inverse and matches a known vector" {
    var data = "Plaintext".*;
    rc4("Key", &data);
    const expected = [_]u8{ 0xBB, 0xF3, 0x16, 0xE8, 0xD9, 0x40, 0xAF, 0x0A, 0xD3 };
    try std.testing.expectEqualSlices(u8, &expected, &data);
    rc4("Key", &data);
    try std.testing.expectEqualStrings("Plaintext", &data);
}
