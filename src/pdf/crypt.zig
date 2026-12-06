//! A PDF's standard security handler (ISO 32000-2, 7.6.4): the password checked and the
//! file key found, then each string and stream undone with it, RC4 or AES-CBC. Both
//! passwords open a document: the owner's (the author's) and the user's, which is empty
//! for a file that only limits printing or copying. Encryption here is the file's own
//! lock with a key the reader is given, not DRM: no Amazon or Adobe DRM is touched.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const Dict = object.Dict;
const Object = object.Object;
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

pub const Error = error{ Malformed, Unsupported, OutOfMemory };
/// Opening a handler can fail as anything else can, or for a password that opens neither
/// lock.
pub const OpenError = Error || error{NeedsPassword};

/// The bytes a password is padded or cut to for MD5 (7.6.4.3.2, step a), as long as
/// revisions 2 to 4 make `/O` and `/U`.
const padded_bytes = 32;
/// What a password is padded with.
const padding = [padded_bytes]u8{
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
    0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
};

/// The longest password a revision 6 handler reads, in bytes (7.6.4.3.3).
const password_max = 127;

/// How a string or a stream is undone: by its crypt filter (7.6.5).
pub const Method = enum { none, rc4, aes_128, aes_256 };

/// The shortest and longest MD5-made file key, in bytes: 40 to 128 bits (7.6.4.3.2).
const md5_key_len_min = 5;
const md5_key_len_max = Md5.digest_length;
const bits_per_byte = 8;
const md5_key_bits_min = md5_key_len_min * bits_per_byte;
const md5_key_bits_max = md5_key_len_max * bits_per_byte;
/// AES-128's key, in bytes: AESV2 takes the longest MD5 key there is.
const aes_128_key_len = 16;
/// AES's block, in bytes: an encrypted string or stream starts with one as its IV.
const aes_block = Aes128.block.block_length;
/// An AES-256 file key, in bytes, and the SHA-256 hash its revisions check passwords by.
const aes_256_key_len = 32;
const hash_len = Sha256.digest_length;
/// Revisions 5 and 6's salts after the hash in `/O` and `/U`: one checking the password,
/// one making the key that unwraps the file key (7.6.4.4.7).
const salt_len = 8;
const aes_256_entry_len = hash_len + 2 * salt_len;
/// The bytes of an object's number and generation an MD5 object key is salted with
/// (7.6.3.2, algorithm 1): three of the number, two of the generation.
const object_salt_len = 5;
/// Algorithm 2's step h and algorithm 3's step b for revisions 3 and 4: MD5 again, this
/// many times over (7.6.4.3.2).
const md5_rounds = 50;
/// Algorithms 5 and 7: RC4 this many times over, the key XORed with each round's number.
const rc4_rounds_count = 20;
/// Algorithm 2.B: at least this many rounds, then until a round's last byte is at most
/// its number less `rounds_margin`, which a byte's most makes true by `rounds_max`.
const rounds_min = 64;
const rounds_margin = 32;
const rounds_max = std.math.maxInt(u8) + rounds_margin;
/// RC4's state: one byte of each value.
const rc4_state_len = 256;

comptime {
    assert(aes_128_key_len == md5_key_len_max);
    assert(aes_256_key_len == hash_len);
    assert(md5_key_len_max <= padded_bytes); // `/U`'s first 16 bytes checked for 3 and 4
    assert(aes_256_entry_len == 48); // As `/O` and `/U` hold for revisions 5 and 6
}

/// Revisions 2 to 4, which make the file key with MD5 (7.6.4.3.2): 2 with RC4 of 40
/// bits, 3 longer and hashed again, 4 by crypt filters too.
const Md5Revision = enum(u8) { two = 2, three = 3, four = 4 };
/// Revisions 5 and 6, AES-256's alone (7.6.4.3.3): 5 hashes the password once, 6 by
/// algorithm 2.B.
const Aes256Revision = enum(u8) { five = 5, six = 6 };

/// A file key made by MD5: its first `len` bytes, 5 to 16, and the revision it's of.
const Md5Key = struct {
    bytes: [md5_key_len_max]u8 = undefined,
    len: u8,
    revision: Md5Revision,

    fn slice(k: *const Md5Key) []const u8 {
        assert(k.len >= md5_key_len_min);
        assert(k.len <= md5_key_len_max);
        return k.bytes[0..k.len];
    }
};

/// An AES-256 file key, and the revision it's of.
const Aes256Key = struct {
    bytes: [aes_256_key_len]u8 = undefined,
    revision: Aes256Revision,
};

/// The file key, by the revision that made it: MD5's, salted for each object, or
/// AES-256's (revisions 5 and 6), used as it is. Each fits its own methods alone.
pub const Key = union(enum) {
    md5: Md5Key,
    aes_256: Aes256Key,

    /// Whether strings or streams undone by `m` can be with this key.
    fn fits(k: Key, m: Method) bool {
        if (k == .md5) assert(k.md5.len >= md5_key_len_min);
        if (k == .md5) assert(k.md5.len <= md5_key_len_max);
        return switch (m) {
            .none => true,
            .rc4 => k == .md5,
            .aes_128 => k == .md5 and k.md5.len == aes_128_key_len,
            .aes_256 => k == .aes_256,
        };
    }
};

/// The handler's versions (7.6.4.1, table 20): 0 to 5, 4 and 5 by crypt filters.
const version_bounds: lexer.Bounds = .{ .min = 0, .max = 5 };
const version_crypt_filters = 4;
const version_aes_256 = 5;
/// The revisions read, the lowest and the highest.
const revision_bounds: lexer.Bounds = .{ .min = 2, .max = 6 };

pub const Handler = struct {
    key: Key,
    version: u8,
    /// How strings, and streams that name no crypt filter of their own, are undone.
    strings: Method,
    streams: Method,
    encrypt_metadata: bool,
    /// The `/Encrypt` dictionary, the document's: its crypt filters (`/CF`) by name,
    /// which a stream's own `/Crypt` filter names.
    dict: Dict,

    /// The handler for the `/Encrypt` dictionary `e`, the document's first ID `id`, opened
    /// with `password`, the owner's or the user's. `NeedsPassword` when it is neither.
    pub fn of(e: Dict, id: []const u8, password: []const u8) OpenError!Handler {
        const filter = e.get("Filter") orelse return error.Malformed;
        if (!std.mem.eql(u8, filter.as_name() orelse "", "Standard")) return error.Unsupported;
        const given_version: Object = e.get("V") orelse .{ .integer = 0 };
        const v = given_version.int_in(u8, version_bounds) orelse return error.Unsupported;
        const given_revision = e.get("R") orelse return error.Malformed;
        const r = given_revision.int_in(u8, revision_bounds) orelse return error.Unsupported;
        // Revisions 5 and 6 are AES-256's alone, which version 5 alone names (7.6.4.2)
        const key = try key_kind(e, v, r);
        const strings = try method(e, v, "StrF");
        const streams = try method(e, v, "StmF");
        if (!key.fits(strings) or !key.fits(streams)) return error.Malformed;
        var h: Handler = .{
            .key = key,
            .version = v,
            .strings = strings,
            .streams = streams,
            .encrypt_metadata = encrypts_metadata(e),
            .dict = e,
        };
        const found = switch (key) {
            .md5 => h.open_md5(e, id, password),
            .aes_256 => open_aes_256(&h, e, password),
        };
        if (!try found) return error.NeedsPassword;
        assert(h.key.fits(h.strings));
        assert(h.key.fits(h.streams));
        return h;
    }

    /// How a stream is undone: by the crypt filter its own `/Crypt` filter names
    /// (`name`), `Identity` leaving it as it is, else as the document's streams are
    /// (7.4.10, 7.6.5).
    pub fn stream_method(h: *const Handler, name: ?[]const u8) Error!Method {
        assert(h.key.fits(h.streams));
        const named = name orelse return h.streams;
        const m = try method_named(h.dict, h.version, named);
        if (!h.key.fits(m)) return error.Malformed;
        assert(h.key.fits(m));
        return m;
    }

    /// `data`, of object `num` `gen`, undone into `alloc` by method `m`: `strings` for
    /// a string, `stream_method`'s for a stream.
    pub fn decrypt(
        h: *const Handler,
        alloc: std.mem.Allocator,
        data: []const u8,
        num: u32,
        gen: u16,
        m: Method,
    ) Error![]const u8 {
        assert(h.key.fits(m)); // As `of` and `stream_method` checked
        return switch (m) {
            .none => data,
            .rc4 => {
                const k = object_key(&h.key.md5, num, gen, false);
                return try rc4_copy(alloc, k.slice(), data);
            },
            .aes_128 => {
                const k = object_key(&h.key.md5, num, gen, true);
                assert(k.len == aes_128_key_len);
                return try aes_cbc(alloc, Aes128.initDec(k.bytes), data);
            },
            .aes_256 => try aes_cbc(alloc, Aes256.initDec(h.key.aes_256.bytes), data),
        };
    }

    /// Revisions 2 to 4: the key made from `password` as the user's, else (as the
    /// owner's) from the user password the owner's unlocks. Whether either opened it.
    fn open_md5(h: *Handler, e: Dict, id: []const u8, password: []const u8) Error!bool {
        const key_len = h.key.md5.len;
        assert(key_len >= md5_key_len_min);
        const o = bytes(e, "O", padded_bytes) orelse return error.Malformed;
        const u = bytes(e, "U", padded_bytes) orelse return error.Malformed;
        const p = e.get("P") orelse return error.Malformed;
        // The permission bits, a 32-bit integer, signed or not as writers give them
        const permission_bounds: lexer.Bounds = .{
            .min = std.math.minInt(i32),
            .max = std.math.maxInt(u32),
        };
        const permissions = p.int_in(i64, permission_bounds) orelse return error.Malformed;
        const values: Md5Values = .{
            .o = o[0..padded_bytes],
            .u = u[0..padded_bytes],
            .p = @truncate(@as(u64, @bitCast(permissions))),
            .id = id,
        };
        var key = h.key.md5;
        const opened = opened: {
            if (h.md5_user(&key, values, password)) break :opened true;
            var user: [padded_bytes]u8 = undefined;
            owner_to_user(key, values.o, password, &user);
            break :opened h.md5_user(&key, values, &user);
        };
        h.key = .{ .md5 = key };
        assert(h.key.md5.len == key_len);
        return opened;
    }

    /// Algorithm 2 then 4 or 5: `key` made from `password` as the user's; whether `U`
    /// agrees with it.
    fn md5_user(h: *const Handler, key: *Md5Key, values: Md5Values, password: []const u8) bool {
        assert(key.len >= md5_key_len_min);
        var md5 = Md5.init(.{});
        md5.update(pad(password)[0..]);
        md5.update(values.o);
        md5.update(&std.mem.toBytes(std.mem.nativeToLittle(u32, values.p)));
        md5.update(values.id);
        const metadata_plain = switch (key.revision) {
            .two, .three => false,
            .four => !h.encrypt_metadata,
        };
        // Step f: four bytes of 0xFF for metadata left unencrypted
        const metadata_mark: [@sizeOf(u32)]u8 = @splat(std.math.maxInt(u8));
        if (metadata_plain) md5.update(&metadata_mark);
        var digest: [Md5.digest_length]u8 = undefined;
        md5.final(&digest);
        const n = key.len;
        assert(n <= digest.len);
        switch (key.revision) {
            .two => {},
            .three, .four => for (0..md5_rounds) |_| Md5.hash(digest[0..n], &digest, .{}),
        }
        @memcpy(key.bytes[0..n], digest[0..n]);
        return check_user(key, values);
    }
};

/// The key's kind for version `v` and revision `r`, its length for MD5's: the
/// revisions 5 and 6 AES-256's alone, which version 5 alone names (7.6.4.2).
fn key_kind(e: Dict, v: u8, r: u8) Error!Key {
    assert(v <= version_bounds.max);
    assert(r >= revision_bounds.min);
    if ((v == version_aes_256) != (r >= @backingInt(Aes256Revision.five))) {
        return error.Malformed;
    }
    if (std.enums.fromInt(Aes256Revision, r)) |revision| {
        return .{ .aes_256 = .{ .revision = revision } };
    }
    const revision = std.enums.fromInt(Md5Revision, r) orelse return error.Unsupported;
    return .{ .md5 = .{ .len = try md5_key_length(e, v), .revision = revision } };
}

/// Whether `U` is what `key` makes of the padding (2) or of the padding and ID (3, 4).
fn check_user(key: *const Md5Key, values: Md5Values) bool {
    assert(key.len >= md5_key_len_min);
    assert(values.u.len == padded_bytes);
    switch (key.revision) {
        .two => {
            var out = padding;
            rc4(key.slice(), &out);
            return std.mem.eql(u8, &out, values.u);
        },
        .three, .four => {
            var md5 = Md5.init(.{});
            md5.update(&padding);
            md5.update(values.id);
            var out: [Md5.digest_length]u8 = undefined;
            md5.final(&out);
            rc4_rounds(key.slice(), &out, false);
            return std.mem.eql(u8, &out, values.u[0..out.len]);
        },
    }
}

/// Algorithm 7: the user password `O` holds, unlocked with the owner's, through a key
/// of `key`'s length and revision.
fn owner_to_user(
    key: Md5Key,
    o: *const [padded_bytes]u8,
    owner: []const u8,
    user: *[padded_bytes]u8,
) void {
    assert(key.len >= md5_key_len_min);
    assert(key.len <= md5_key_len_max);
    var digest: [Md5.digest_length]u8 = undefined;
    Md5.hash(pad(owner)[0..], &digest, .{});
    switch (key.revision) {
        .two => {},
        .three, .four => for (0..md5_rounds) |_| Md5.hash(&digest, &digest, .{}),
    }
    user.* = o.*;
    const owner_key = digest[0..key.len];
    switch (key.revision) {
        .two => rc4(owner_key, user),
        .three, .four => rc4_rounds(owner_key, user, true),
    }
}

/// Revisions 5 and 6 (7.6.4.3.3 and 4): the password as the user's, then as the
/// owner's, each checked by its hash and then unlocking the file key.
fn open_aes_256(h: *Handler, e: Dict, password: []const u8) Error!bool {
    const o = bytes(e, "O", aes_256_entry_len) orelse return error.Malformed;
    const u = bytes(e, "U", aes_256_entry_len) orelse return error.Malformed;
    const oe = bytes(e, "OE", aes_256_key_len) orelse return error.Malformed;
    const ue = bytes(e, "UE", aes_256_key_len) orelse return error.Malformed;
    const revision = h.key.aes_256.revision;
    const pw = password[0..@min(password.len, password_max)];
    const user: Entry256 = .of(u[0..aes_256_entry_len]);
    const owner: Entry256 = .of(o[0..aes_256_entry_len]);
    const u_whole = u[0..aes_256_entry_len];
    if (std.mem.eql(u8, &hash_2b(revision, pw, user.check_salt, ""), user.hash)) {
        const k = hash_2b(revision, pw, user.key_salt, "");
        h.key.aes_256.bytes = aes_256_unwrap(&k, ue[0..aes_256_key_len]);
        return true;
    }
    if (std.mem.eql(u8, &hash_2b(revision, pw, owner.check_salt, u_whole), owner.hash)) {
        const k = hash_2b(revision, pw, owner.key_salt, u_whole);
        h.key.aes_256.bytes = aes_256_unwrap(&k, oe[0..aes_256_key_len]);
        return true;
    }
    assert(pw.len <= password_max);
    return false;
}

/// `/O` or `/U` for revisions 5 and 6: the password's hash, then its two salts.
const Entry256 = struct {
    hash: *const [hash_len]u8,
    check_salt: *const [salt_len]u8,
    key_salt: *const [salt_len]u8,

    fn of(entry: *const [aes_256_entry_len]u8) Entry256 {
        return .{
            .hash = entry[0..hash_len],
            .check_salt = entry[hash_len..][0..salt_len],
            .key_salt = entry[hash_len + salt_len ..][0..salt_len],
        };
    }
};

/// The key for one object (7.6.3.2 algorithm 1): the file key salted with the object's
/// number and generation, and for AES-128 with `sAlT`.
fn object_key(file_key: *const Md5Key, num: u32, gen: u16, aes: bool) Md5Key {
    assert(file_key.len >= md5_key_len_min);
    var md5 = Md5.init(.{});
    md5.update(file_key.slice());
    md5.update(&.{ @truncate(num), @truncate(num >> 8), @truncate(num >> 16) });
    md5.update(&.{ @truncate(gen), @truncate(gen >> 8) });
    if (aes) md5.update("sAlT");
    var out: Md5Key = .{
        .len = @min(file_key.len + object_salt_len, md5_key_len_max),
        .revision = file_key.revision,
    };
    md5.final(&out.bytes);
    assert(out.len >= file_key.len);
    return out;
}

const Md5Values = struct {
    o: *const [padded_bytes]u8,
    u: *const [padded_bytes]u8,
    p: u32,
    id: []const u8,
};

/// The password padded or cut to `padded_bytes`.
fn pad(password: []const u8) [padded_bytes]u8 {
    var out: [padded_bytes]u8 = undefined;
    const n = @min(password.len, padded_bytes);
    @memcpy(out[0..n], password[0..n]);
    @memcpy(out[n..], padding[0 .. padded_bytes - n]);
    assert(n <= padded_bytes);
    if (n < padded_bytes) assert(out[n] == padding[0]);
    return out;
}

/// An MD5 file key's length in bytes: 5 for V1; `/Length` bits for V2 and V3, 40 when
/// it gives none; for V4 its crypt filter's (7.6.5), else the top one's, else 128 bits,
/// as AESV2 needs. The streams' filter first, as theirs is the most read.
fn md5_key_length(e: Dict, v: u8) Error!u8 {
    assert(v < version_aes_256);
    if (v == 0 or v == 1) return md5_key_len_min;
    // Held to the most bits before it's scaled, so a byte count can't overflow
    const length_bounds: lexer.Bounds = .{ .min = 0, .max = md5_key_bits_max };
    const given: ?Object = if (v < version_crypt_filters) e.get("Length") else given: {
        const named = filter_named(e, "StmF") orelse filter_named(e, "StrF");
        const own = if (named) |f| f.get("Length") else null;
        break :given own orelse e.get("Length");
    };
    const fallback: u32 = if (v < version_crypt_filters) md5_key_bits_min else md5_key_bits_max;
    const length = length: {
        const g = given orelse break :length fallback;
        // One not given as an integer here (a reference, a real) is read as none, as other
        // readers take it
        if (g != .integer) break :length fallback;
        break :length g.int_in(u32, length_bounds) orelse return error.Malformed;
    };
    // Some writers give it in bytes, as the spec's first edition read
    const bits = if (v >= version_crypt_filters and length < md5_key_bits_min)
        length * bits_per_byte
    else
        length;
    if (bits < md5_key_bits_min or bits > md5_key_bits_max) return error.Malformed;
    if (bits % bits_per_byte != 0) return error.Malformed;
    return @intCast(@divExact(bits, bits_per_byte));
}

/// The crypt filter dictionary `/StmF` or `/StrF` names in `/CF`; null for none there.
fn filter_named(e: Dict, which: []const u8) ?Dict {
    assert(e.entries.len > 0); // /Filter at least
    assert(which.len == "StmF".len); // StrF or StmF
    const name = (e.get(which) orelse return null).as_name() orelse return null;
    const filters = e.get("CF") orelse return null;
    if (filters != .dict) return null;
    const f = filters.dict.get(name) orelse return null;
    return if (f == .dict) f.dict else null;
}

/// How strings or streams are undone: RC4 below V4, else by their named crypt filter.
fn method(e: Dict, v: u8, which: []const u8) Error!Method {
    assert(v <= version_bounds.max);
    assert(which.len == "StmF".len); // StrF or StmF
    if (v < version_crypt_filters) return .rc4;
    const name = (e.get(which) orelse return .none).as_name() orelse return error.Malformed;
    return method_named(e, v, name);
}

/// How the crypt filter `name` undoes what it's named for: RC4 below V4, else as its
/// dictionary in `/CF` says; `Identity` leaves it as it is.
fn method_named(e: Dict, v: u8, name: []const u8) Error!Method {
    assert(v <= version_bounds.max);
    if (std.mem.eql(u8, name, "Identity")) return .none;
    if (v < version_crypt_filters) return .rc4;
    const filters = e.get("CF") orelse return error.Malformed;
    if (filters != .dict) return error.Malformed;
    const named = filters.dict.get(name) orelse return error.Malformed;
    if (named != .dict) return error.Malformed;
    const f = named.dict;
    const cfm = (f.get("CFM") orelse return .none).as_name() orelse return error.Malformed;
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

/// A string entry of at least `len` bytes.
fn bytes(e: Dict, key: []const u8, len: u32) ?[]const u8 {
    const v = e.get(key) orelse return null;
    if (v != .string or v.string.len < len) return null;
    return v.string;
}

/// Algorithm 2.B (revision 6), or plain SHA-256 (revision 5): the hash of the
/// password, a salt and (for the owner) the user's `U`.
fn hash_2b(
    revision: Aes256Revision,
    password: []const u8,
    salt: *const [salt_len]u8,
    udata: []const u8,
) [hash_len]u8 {
    assert(password.len <= password_max);
    var sha = Sha256.init(.{});
    sha.update(password);
    sha.update(salt);
    sha.update(udata);
    var k: [Sha512.digest_length]u8 = undefined;
    sha.final(k[0..hash_len]);
    switch (revision) {
        .five => return k[0..hash_len].*,
        .six => {},
    }
    var k_len: u32 = hash_len;
    for (0..rounds_max) |round| {
        const e_last: u32 = round_2b(password, &k, &k_len, udata);
        const number: u32 = @intCast(round + 1); // Rounds are counted from 1
        if (number >= rounds_min and e_last + rounds_margin <= number) break;
    }
    assert(k_len >= hash_len);
    return k[0..hash_len].*;
}

/// Algorithm 2.B's repeats of its input in a round, each the password, the key so far
/// and the user's `U`.
const round_repeats = 64;

/// One round of algorithm 2.B on `k`: the last byte of its AES output, for the end test.
fn round_2b(
    password: []const u8,
    k: *[Sha512.digest_length]u8,
    k_len: *u32,
    udata: []const u8,
) u8 {
    assert(password.len <= password_max);
    assert(udata.len == 0 or udata.len == aes_256_entry_len);
    const one_max = password_max + Sha512.digest_length + aes_256_entry_len;
    var k1: [round_repeats * one_max]u8 = undefined;
    const one = password.len + k_len.* + udata.len;
    for (0..round_repeats) |i| {
        const at = i * one;
        @memcpy(k1[at..][0..password.len], password);
        @memcpy(k1[at + password.len ..][0..k_len.*], k[0..k_len.*]);
        @memcpy(k1[at + password.len + k_len.* ..][0..udata.len], udata);
    }
    const e = k1[0 .. round_repeats * one];
    aes_128_cbc_encrypt(k[0..aes_block].*, k[aes_block..][0..aes_block].*, e);
    var sum: u32 = 0;
    for (e[0..aes_block]) |b| sum += b;
    // The sum's remainder by three picks the next hash (step c)
    const Next = enum { sha256, sha384, sha512 };
    const next: Next = @fromBackingInt(@intCast(sum % 3));
    k_len.* = switch (next) {
        .sha256 => hashed(Sha256, e, k),
        .sha384 => hashed(Sha384, e, k),
        .sha512 => hashed(Sha512, e, k),
    };
    return e[e.len - 1];
}

/// `data` hashed by `Hash` into the start of `k`: how many bytes it took.
fn hashed(comptime Hash: type, data: []const u8, k: *[Sha512.digest_length]u8) u32 {
    comptime assert(Hash.digest_length <= Sha512.digest_length);
    Hash.hash(data, k[0..Hash.digest_length], .{});
    return Hash.digest_length;
}

/// `data` encrypted in place, AES-128-CBC without padding: its length a multiple of 16.
fn aes_128_cbc_encrypt(key: [aes_block]u8, iv: [aes_block]u8, data: []u8) void {
    assert(data.len % aes_block == 0);
    const ctx = Aes128.initEnc(key);
    var previous = iv;
    var i: u32 = 0;
    while (i < data.len) : (i += aes_block) {
        const block = data[i..][0..aes_block];
        for (block, previous) |*b, p| b.* ^= p;
        ctx.encrypt(block, block);
        previous = block.*;
    }
    assert(i == data.len);
}

/// The file key that `wrapped` (`UE` or `OE`) holds, unwrapped with the intermediate key
/// `k`: AES-256 with a zero IV and no padding.
fn aes_256_unwrap(
    k: *const [aes_256_key_len]u8,
    wrapped: *const [aes_256_key_len]u8,
) [aes_256_key_len]u8 {
    const ctx = Aes256.initDec(k.*);
    var out: [aes_256_key_len]u8 = undefined;
    var previous: [aes_block]u8 = @splat(0);
    const blocks = aes_256_key_len / aes_block;
    comptime assert(blocks * aes_block == aes_256_key_len);
    for (0..blocks) |i| {
        const block = wrapped[i * aes_block ..][0..aes_block];
        var plain: [aes_block]u8 = undefined;
        ctx.decrypt(&plain, block);
        for (out[i * aes_block ..][0..aes_block], plain, previous) |*o, p, v| o.* = p ^ v;
        previous = block.*;
    }
    return out;
}

/// AES-CBC through `ctx`, AES-128's or AES-256's, with the IV as the data's first 16
/// bytes, and its PKCS#5 padding removed when it reads as padding.
fn aes_cbc(alloc: std.mem.Allocator, ctx: anytype, data: []const u8) Error![]const u8 {
    if (data.len <= aes_block) return &.{}; // No more than its IV: an empty string
    if (data.len % aes_block != 0) return error.Malformed;
    assert(data.len > aes_block);
    const out = try alloc.alloc(u8, data.len - aes_block);
    cbc_decrypt(ctx, data, out);
    assert(out.len > 0); // More than the IV, as checked above
    const last = out[out.len - 1];
    const padded = last >= 1 and last <= aes_block and for (out[out.len - last ..]) |b| {
        if (b != last) break false;
    } else true;
    return if (padded) out[0 .. out.len - last] else out;
}

fn cbc_decrypt(ctx: anytype, data: []const u8, out: []u8) void {
    assert(data.len == out.len + aes_block);
    assert(out.len % aes_block == 0);
    var previous: [aes_block]u8 = data[0..aes_block].*;
    var i: u32 = aes_block;
    while (i < data.len) : (i += aes_block) {
        const block = data[i..][0..aes_block];
        var plain: [aes_block]u8 = undefined;
        ctx.decrypt(&plain, block);
        for (out[i - aes_block ..][0..aes_block], plain, previous) |*o, p, v| o.* = p ^ v;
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
    assert(key.len <= rc4_state_len);
    var s: [rc4_state_len]u8 = undefined;
    for (&s, 0..) |*b, i| b.* = @intCast(i);
    var j: u8 = 0;
    for (0..rc4_state_len) |i| {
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
    assert(key.len <= md5_key_len_max);
    assert(key.len >= md5_key_len_min);
    var k: [md5_key_len_max]u8 = undefined;
    for (0..rc4_rounds_count) |n| {
        const round: u8 = @intCast(if (backward) rc4_rounds_count - 1 - n else n);
        for (k[0..key.len], key) |*o, b| o.* = b ^ round;
        rc4(k[0..key.len], data);
    }
}

/// A 32-byte `/O` or `/U` of zeros, as a hex string.
const test_zeros = "<0000000000000000000000000000000000000000000000000000000000000000>";

/// The `/Encrypt` dictionary `text` read as a file gives it.
fn test_dict(alloc: std.mem.Allocator, text: []const u8) !Dict {
    var l = lexer.Lexer.init(text, 0);
    return (try object.parse(alloc, &l)).dict;
}

test "a version and revision that don't go together are refused, never a crash" {
    // Version 5 is AES-256's 32-byte key, revision 4 an MD5 key of 16 bytes at most: once,
    // the one was made with the other's length and read past its digest
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const mismatched = [_][]const u8{
        "<< /Filter /Standard /V 5 /R 4 /O " ++ test_zeros ++ " /U " ++ test_zeros ++ " /P -4 >>",
        "<< /Filter /Standard /V 4 /R 6 /O " ++ test_zeros ++ " /U " ++ test_zeros ++ " /P -4 >>",
    };
    for (mismatched) |text| {
        const e = try test_dict(alloc, text);
        try std.testing.expectError(error.Malformed, Handler.of(e, "", ""));
    }
}

test "AES-256 named under an MD5 key, or AES-128 with a short one, is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const filters = [_][]const u8{
        "/CF << /StdCF << /CFM /AESV3 >> >>",
        "/CF << /StdCF << /CFM /AESV2 /Length 5 >> >>",
    };
    for (filters) |cf| {
        const format = "<< /Filter /Standard /V 4 /R 4 /StmF /StdCF /StrF /StdCF {s} " ++
            "/O {s} /U {s} /P -4 >>";
        const text = try std.fmt.allocPrint(alloc, format, .{ cf, test_zeros, test_zeros });
        const e = try test_dict(alloc, text);
        try std.testing.expectError(error.Malformed, Handler.of(e, "", ""));
    }
}

test "a key length or crypt filter name of any value is refused, never a crash" {
    // A /Length of minus most of an i64 was once scaled from bytes to bits and overflowed,
    // and the empty name as /StmF once tripped an assertion in looking it up: both read
    // as a document's library entry, at every start
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const entries = [_][]const u8{
        "/V 4 /R 4 /Length -9223372036854775807",
        "/V 4 /R 4 /Length 9223372036854775807",
        "/V 2 /R 3 /Length -9223372036854775807",
        "/V 4 /R 4 /CF << /StdCF << /CFM /V2 >> >> /StmF / /StrF /StdCF",
        "/V -9223372036854775807 /R 4",
        "/V 4 /R 9223372036854775807",
    };
    for (entries) |entry| {
        const format = "<< /Filter /Standard {s} /O {s} /U {s} /P -4 >>";
        const text = try std.fmt.allocPrint(alloc, format, .{ entry, test_zeros, test_zeros });
        const e = try test_dict(alloc, text);
        if (Handler.of(e, "", "")) |_| {
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.Malformed, error.Unsupported => {},
            error.NeedsPassword, error.OutOfMemory => return err,
        }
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
