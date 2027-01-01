//! A PDF's standard security handler (ISO 32000-2, 7.6.4): the password checked and the
//! file key found, then each string and stream undone with it, RC4 or AES-CBC. The user's
//! password is empty for a file that only limits printing or copying. This is the file's
//! own lock with a key the reader is given, not DRM: no Amazon or Adobe DRM is touched.
const std = @import("std");
const assert = std.debug.assert;
const encodings = @import("encodings.zig");
const key_aes = @import("key_aes.zig");
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const unicode = @import("../text/unicode.zig");
const Dict = object.Dict;
const Object = object.Object;
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

pub const Error = error{ Malformed, Unsupported, OutOfMemory };
/// Opening a handler can fail for a password that opens neither lock.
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
/// its number less `rounds_margin`.
const rounds_min = 64;
const rounds_margin = 32;
const rounds_max = std.math.maxInt(u8) + rounds_margin;
/// RC4's state: one byte of each value.
const rc4_state_len = 256;

comptime {
    assert(aes_128_key_len == md5_key_len_max);
    assert(aes_256_key_len == hash_len);
    assert(md5_key_len_max <= padded_bytes);
    assert(aes_256_entry_len == 48);
}

/// Revisions 2 to 4, which make the file key with MD5 (7.6.4.3.2): 2 with RC4 of 40
/// bits, 3 longer and hashed again, 4 by crypt filters too.
const Md5Revision = enum(u8) { two = 2, three = 3, four = 4 };
/// Revisions 5 and 6, AES-256's alone, which version 5 alone names (7.6.4.2): 5 hashes
/// the password once, 6 by algorithm 2.B.
const Aes256Revision = enum(u8) { five = 5, six = 6 };

/// A file key made by MD5: its first `len` bytes, 5 to 16, and the revision it's of.
const Md5Key = struct {
    bytes: [md5_key_len_max]u8 = undefined,
    len: u8,
    revision: Md5Revision,

    fn slice(key: *const Md5Key) []const u8 {
        assert(key.len >= md5_key_len_min);
        assert(key.len <= md5_key_len_max);
        return key.bytes[0..key.len];
    }
};

/// An AES-256 file key, and the revision it's of.
const Aes256Key = struct {
    bytes: [aes_256_key_len]u8 = undefined,
    revision: Aes256Revision,
};

/// The file key, by the revision that made it: MD5's, salted for each object, or
/// AES-256's, used as it is.
pub const Key = union(enum) {
    md5: Md5Key,
    aes_256: Aes256Key,

    /// Whether strings or streams undone by `cipher` can be with this key.
    fn fits(key: Key, cipher: Method) bool {
        if (key == .md5) assert(key.md5.len >= md5_key_len_min);
        if (key == .md5) assert(key.md5.len <= md5_key_len_max);
        return switch (cipher) {
            .none => true,
            .rc4 => key == .md5,
            .aes_128 => key == .md5 and key.md5.len == aes_128_key_len,
            .aes_256 => key == .aes_256,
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
    /// The document's `/Encrypt` dictionary, whose crypt filters (`/CF`) a stream's own
    /// `/Crypt` filter names.
    dict: Dict,

    /// The handler for the `/Encrypt` dictionary `encrypt`, the document's first ID `id`,
    /// opened with `password`: `NeedsPassword` when it's neither the owner's nor the user's.
    pub fn of(encrypt: Dict, id: []const u8, password: []const u8) OpenError!Handler {
        const filter = encrypt.get("Filter") orelse return error.Malformed;
        if (!std.mem.eql(u8, filter.as_name() orelse "", "Standard")) return error.Unsupported;
        const given_version: Object = encrypt.get("V") orelse .{ .integer = 0 };
        const version = given_version.int_in(u8, version_bounds) orelse return error.Unsupported;
        const given_revision = encrypt.get("R") orelse return error.Malformed;
        const revision = given_revision.int_in(u8, revision_bounds) orelse
            return error.Unsupported;
        const key = try key_kind(encrypt, version, revision);
        const strings = try method(encrypt, version, "StrF");
        const streams = try method(encrypt, version, "StmF");
        if (!key.fits(strings) or !key.fits(streams)) return error.Malformed;
        var handler: Handler = .{
            .key = key,
            .version = version,
            .strings = strings,
            .streams = streams,
            .encrypt_metadata = encrypts_metadata(encrypt),
            .dict = encrypt,
        };
        const found = switch (key) {
            .md5 => handler.open_md5(encrypt, id, password),
            .aes_256 => open_aes_256(&handler, encrypt, password),
        };
        if (!try found) return error.NeedsPassword;
        assert(handler.key.fits(handler.strings));
        assert(handler.key.fits(handler.streams));
        return handler;
    }

    /// How a stream is undone (7.4.10, 7.6.5): by the crypt filter its own `/Crypt` filter
    /// names, or, naming none, as the document's streams are.
    pub fn stream_method(handler: *const Handler, name: ?[]const u8) Error!Method {
        assert(handler.key.fits(handler.streams));
        const named = name orelse return handler.streams;
        const cipher = try method_named(handler.dict, handler.version, named);
        if (!handler.key.fits(cipher)) return error.Malformed;
        assert(handler.key.fits(cipher));
        return cipher;
    }

    /// `data`, of object `num` `gen`, undone into `alloc` by method `cipher`: `strings`
    /// for a string, `stream_method`'s for a stream.
    pub fn decrypt(
        handler: *const Handler,
        alloc: std.mem.Allocator,
        data: []const u8,
        num: u32,
        gen: u16,
        cipher: Method,
    ) Error![]const u8 {
        assert(handler.key.fits(cipher));
        return switch (cipher) {
            .none => data,
            .rc4 => {
                const key = object_key(&handler.key.md5, num, gen, false);
                return try rc4_copy(alloc, key.slice(), data);
            },
            .aes_128 => {
                const key = object_key(&handler.key.md5, num, gen, true);
                assert(key.len == aes_128_key_len);
                return try aes_cbc(alloc, Aes128.initDec(key.bytes), data);
            },
            .aes_256 => try aes_cbc(alloc, Aes256.initDec(handler.key.aes_256.bytes), data),
        };
    }

    /// Revisions 2 to 4: the key made from `password` as the user's, or from the user
    /// password it unlocks as the owner's. Whether either opened it.
    fn open_md5(
        handler: *Handler,
        encrypt: Dict,
        id: []const u8,
        password: []const u8,
    ) Error!bool {
        const key_len = handler.key.md5.len;
        assert(key_len >= md5_key_len_min);
        const owner_entry = bytes(encrypt, "O", padded_bytes) orelse return error.Malformed;
        const user_entry = bytes(encrypt, "U", padded_bytes) orelse return error.Malformed;
        const given_permissions = encrypt.get("P") orelse return error.Malformed;
        const signed_or_not: lexer.Bounds = .{
            .min = std.math.minInt(i32),
            .max = std.math.maxInt(u32),
        };
        const permissions = given_permissions.int_in(i64, signed_or_not) orelse
            return error.Malformed;
        const values: Md5Values = .{
            .owner = owner_entry[0..padded_bytes],
            .user = user_entry[0..padded_bytes],
            .permissions = @truncate(@as(u64, @bitCast(permissions))),
            .id = id,
        };
        var encoded: [padded_bytes]u8 = undefined;
        const as_specified = pdf_doc_password(password, &encoded);
        const as_utf_8 = password;
        var key = handler.key.md5;
        const opened = for ([_][]const u8{ as_specified, as_utf_8 }) |candidate| {
            if (handler.md5_user(&key, values, candidate)) break true;
            var user: [padded_bytes]u8 = undefined;
            owner_to_user(key, values.owner, candidate, &user);
            if (handler.md5_user(&key, values, &user)) break true;
        } else false;
        handler.key = .{ .md5 = key };
        assert(handler.key.md5.len == key_len);
        return opened;
    }

    /// Algorithm 2 then 4 or 5: `key` made from `password` as the user's; whether `U`
    /// agrees with it.
    fn md5_user(
        handler: *const Handler,
        key: *Md5Key,
        values: Md5Values,
        password: []const u8,
    ) bool {
        assert(key.len >= md5_key_len_min);
        var md5 = Md5.init(.{});
        md5.update(pad(password)[0..]);
        md5.update(values.owner);
        md5.update(&std.mem.toBytes(std.mem.nativeToLittle(u32, values.permissions)));
        md5.update(values.id);
        const metadata_plain = switch (key.revision) {
            .two, .three => false,
            .four => !handler.encrypt_metadata,
        };
        const metadata_mark: [@sizeOf(u32)]u8 = @splat(std.math.maxInt(u8));
        if (metadata_plain) md5.update(&metadata_mark);
        var digest: [Md5.digest_length]u8 = undefined;
        md5.final(&digest);
        const length = key.len;
        assert(length <= digest.len);
        switch (key.revision) {
            .two => {},
            .three, .four => for (0..md5_rounds) |_| Md5.hash(digest[0..length], &digest, .{}),
        }
        @memcpy(key.bytes[0..length], digest[0..length]);
        return check_user(key, values);
    }
};

/// The key's kind for version `version` and revision `revision`, its length for MD5's:
/// `Malformed` for a pair that doesn't go together (7.6.4.2).
fn key_kind(encrypt: Dict, version: u8, revision: u8) Error!Key {
    assert(version <= version_bounds.max);
    assert(revision >= revision_bounds.min);
    const aes_256_version = version == version_aes_256;
    const aes_256_named = revision >= @backingInt(Aes256Revision.five);
    if (aes_256_version != aes_256_named) return error.Malformed;
    if (std.enums.fromInt(Aes256Revision, revision)) |aes_256_revision| {
        return .{ .aes_256 = .{ .revision = aes_256_revision } };
    }
    const md5_revision = std.enums.fromInt(Md5Revision, revision) orelse
        return error.Unsupported;
    const len = try md5_key_length(encrypt, version, md5_revision);
    return .{ .md5 = .{ .len = len, .revision = md5_revision } };
}

/// Whether `U` is what `key` makes of the padding (2) or of the padding and ID (3, 4).
fn check_user(key: *const Md5Key, values: Md5Values) bool {
    assert(key.len >= md5_key_len_min);
    assert(values.user.len == padded_bytes);
    switch (key.revision) {
        .two => {
            var out = padding;
            rc4(key.slice(), &out);
            return std.mem.eql(u8, &out, values.user);
        },
        .three, .four => {
            var md5 = Md5.init(.{});
            md5.update(&padding);
            md5.update(values.id);
            var out: [Md5.digest_length]u8 = undefined;
            md5.final(&out);
            rc4_rounds(key.slice(), &out, false);
            return std.mem.eql(u8, &out, values.user[0..out.len]);
        },
    }
}

/// Algorithm 7: the user password `O` holds, unlocked with the owner's, through a key
/// of `key`'s length and revision.
fn owner_to_user(
    key: Md5Key,
    owner_entry: *const [padded_bytes]u8,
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
    user.* = owner_entry.*;
    const owner_key = digest[0..key.len];
    switch (key.revision) {
        .two => rc4(owner_key, user),
        .three, .four => rc4_rounds(owner_key, user, true),
    }
}

/// Revisions 5 and 6 (7.6.4.3.3 and 4): the password as the user's, then as the
/// owner's, each checked by its hash and then unlocking the file key.
fn open_aes_256(handler: *Handler, encrypt: Dict, password: []const u8) Error!bool {
    const owner_entry = bytes(encrypt, "O", aes_256_entry_len) orelse return error.Malformed;
    const user_entry = bytes(encrypt, "U", aes_256_entry_len) orelse return error.Malformed;
    const owner_wrapped = bytes(encrypt, "OE", aes_256_key_len) orelse return error.Malformed;
    const user_wrapped = bytes(encrypt, "UE", aes_256_key_len) orelse return error.Malformed;
    const revision = handler.key.aes_256.revision;
    const cut = password[0..@min(password.len, password_max)];
    assert(cut.len <= password_max);
    const user: Entry256 = .of(user_entry[0..aes_256_entry_len]);
    const owner: Entry256 = .of(owner_entry[0..aes_256_entry_len]);
    const user_whole = user_entry[0..aes_256_entry_len];
    if (std.mem.eql(u8, &hash_2b(revision, cut, user.check_salt, ""), user.hash)) {
        var intermediate = hash_2b(revision, cut, user.key_salt, "");
        defer std.crypto.secureZero(u8, &intermediate);
        handler.key.aes_256.bytes =
            aes_256_unwrap(&intermediate, user_wrapped[0..aes_256_key_len]);
        return true;
    }
    if (std.mem.eql(u8, &hash_2b(revision, cut, owner.check_salt, user_whole), owner.hash)) {
        var intermediate = hash_2b(revision, cut, owner.key_salt, user_whole);
        defer std.crypto.secureZero(u8, &intermediate);
        handler.key.aes_256.bytes =
            aes_256_unwrap(&intermediate, owner_wrapped[0..aes_256_key_len]);
        return true;
    }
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
    owner: *const [padded_bytes]u8,
    user: *const [padded_bytes]u8,
    permissions: u32,
    id: []const u8,
};

/// `password`, typed as UTF-8, as revisions 2 to 4 take it, in PDFDocEncoding (7.6.4.3.1),
/// cut to the bytes that are padded: a byte that starts no character of it as itself.
fn pdf_doc_password(password: []const u8, out: *[padded_bytes]u8) []const u8 {
    var len: u32 = 0;
    var at: u32 = 0;
    while (at < password.len and len < padded_bytes) {
        const character = unicode.character_at(password, at);
        const byte: ?u8 = if (character) |c| pdf_doc_byte(c.cp) else null;
        out[len] = byte orelse password[at];
        len += 1;
        at += if (byte != null) character.?.len else 1;
    }
    assert(at <= password.len);
    assert(len <= at);
    return out[0..len];
}

/// The PDFDocEncoding byte standing for `cp` (annex D), null for none.
fn pdf_doc_byte(cp: u21) ?u8 {
    for (encodings.pdf_doc, 0..) |encoded, byte| {
        if (encoded == cp) return @intCast(byte);
    }
    return null;
}

/// The password padded or cut to `padded_bytes`.
fn pad(password: []const u8) [padded_bytes]u8 {
    var out: [padded_bytes]u8 = undefined;
    const length = @min(password.len, padded_bytes);
    @memcpy(out[0..length], password[0..length]);
    @memcpy(out[length..], padding[0 .. padded_bytes - length]);
    assert(length <= padded_bytes);
    if (length < padded_bytes) assert(out[length] == padding[0]);
    return out;
}

/// An MD5 file key's length in bytes: the least for V1 and for revision 2 whatever its
/// `/Length` (7.6.4.3.2 algorithm 2 step i), else what its version gives.
fn md5_key_length(encrypt: Dict, version: u8, revision: Md5Revision) Error!u8 {
    assert(version < version_aes_256);
    if (version == 0 or version == 1 or revision == .two) return md5_key_len_min;
    const bits = if (version < version_crypt_filters)
        try length_or(encrypt.get("Length"), md5_key_bits_min)
    else
        try crypt_filter_key_bits(encrypt);
    if (bits < md5_key_bits_min or bits > md5_key_bits_max) return error.Malformed;
    if (bits % bits_per_byte != 0) return error.Malformed;
    return @intCast(@divExact(bits, bits_per_byte));
}

/// The bits of a V4 key: the streams' crypt filter's `/Length` (7.6.5) or the strings',
/// else the document's, else 128; a number too small for bits is a count of bytes.
fn crypt_filter_key_bits(encrypt: Dict) Error!u32 {
    const named = filter_named(encrypt, "StmF") orelse filter_named(encrypt, "StrF");
    const own = if (named) |filter| length_given(filter) else null;
    const length = try length_or(own orelse encrypt.get("Length"), md5_key_bits_max);
    const in_bytes = length < md5_key_bits_min;
    return if (in_bytes) length * bits_per_byte else length;
}

/// The `/Length` a crypt filter gives: null for none, or for one not given as an integer.
fn length_given(filter: Dict) ?Object {
    const entry = filter.get("Length") orelse return null;
    return if (entry == .integer) entry else null;
}

/// A key's `/Length` as `given`, or `otherwise` for one not given as an integer: held to
/// the most bits there may be.
fn length_or(given: ?Object, otherwise: u32) Error!u32 {
    const entry = given orelse return otherwise;
    if (entry != .integer) return otherwise;
    const bounds: lexer.Bounds = .{ .min = 0, .max = md5_key_bits_max };
    return entry.int_in(u32, bounds) orelse error.Malformed;
}

/// The crypt filter dictionary `which`, `/StmF` or `/StrF`, names in `/CF`; null for
/// none there.
fn filter_named(encrypt: Dict, which: []const u8) ?Dict {
    assert(encrypt.entries.len > 0);
    assert(which.len == "StmF".len);
    const name = (encrypt.get(which) orelse return null).as_name() orelse return null;
    const filters = encrypt.get("CF") orelse return null;
    if (filters != .dict) return null;
    const filter = filters.dict.get(name) orelse return null;
    return if (filter == .dict) filter.dict else null;
}

/// How strings (`which` is `/StrF`) or streams (`/StmF`) are undone: RC4 below V4, else
/// by the crypt filter it names.
fn method(encrypt: Dict, version: u8, which: []const u8) Error!Method {
    assert(version <= version_bounds.max);
    assert(which.len == "StmF".len);
    if (version < version_crypt_filters) return .rc4;
    const name = (encrypt.get(which) orelse return .none).as_name() orelse
        return error.Malformed;
    return method_named(encrypt, version, name);
}

/// How the crypt filter `name` undoes what it's named for: RC4 below V4, else as its
/// dictionary in `/CF` says; `Identity` leaves it as it is.
fn method_named(encrypt: Dict, version: u8, name: []const u8) Error!Method {
    assert(version <= version_bounds.max);
    if (std.mem.eql(u8, name, "Identity")) return .none;
    if (version < version_crypt_filters) return .rc4;
    const filters = encrypt.get("CF") orelse return error.Malformed;
    if (filters != .dict) return error.Malformed;
    const named = filters.dict.get(name) orelse return error.Malformed;
    if (named != .dict) return error.Malformed;
    const filter = named.dict;
    const cfm = (filter.get("CFM") orelse return .none).as_name() orelse return error.Malformed;
    if (std.mem.eql(u8, cfm, "V2")) return .rc4;
    if (std.mem.eql(u8, cfm, "AESV2")) return .aes_128;
    if (std.mem.eql(u8, cfm, "AESV3")) return .aes_256;
    if (std.mem.eql(u8, cfm, "None")) return .none;
    return error.Unsupported;
}

/// Whether the metadata stream is encrypted too, as it is when the handler doesn't say.
fn encrypts_metadata(encrypt: Dict) bool {
    const entry = encrypt.get("EncryptMetadata") orelse return true;
    return entry != .boolean or entry.boolean;
}

/// A string entry of at least `length` bytes.
fn bytes(encrypt: Dict, key: []const u8, length: u32) ?[]const u8 {
    const value = encrypt.get(key) orelse return null;
    if (value != .string or value.string.len < length) return null;
    return value.string;
}

/// Algorithm 2.B (revision 6), or plain SHA-256 (revision 5): the hash of the
/// password, a salt and (for the owner) the user's `U`.
fn hash_2b(
    revision: Aes256Revision,
    password: []const u8,
    salt: *const [salt_len]u8,
    user_entry: []const u8,
) [hash_len]u8 {
    assert(password.len <= password_max);
    var sha256 = Sha256.init(.{});
    sha256.update(password);
    sha256.update(salt);
    sha256.update(user_entry);
    var key: [Sha512.digest_length]u8 = undefined;
    sha256.final(key[0..hash_len]);
    std.crypto.secureZero(u8, std.mem.asBytes(&sha256));
    defer std.crypto.secureZero(u8, &key);
    switch (revision) {
        .five => return key[0..hash_len].*,
        .six => {},
    }
    var key_len: u32 = hash_len;
    for (1..rounds_max + 1) |number| {
        const encrypted_last: u32 = round_2b(password, &key, &key_len, user_entry);
        if (number >= rounds_min and encrypted_last + rounds_margin <= number) break;
    }
    assert(key_len >= hash_len);
    return key[0..hash_len].*;
}

/// Algorithm 2.B's repeats of its input in a round, each the password, the key so far
/// and the user's `U`.
const round_repeats = 64;

/// One round of algorithm 2.B on `key`: the last byte of its AES output, for the end test.
fn round_2b(
    password: []const u8,
    key: *[Sha512.digest_length]u8,
    key_len: *u32,
    user_entry: []const u8,
) u8 {
    assert(password.len <= password_max);
    assert(user_entry.len == 0 or user_entry.len == aes_256_entry_len);
    const one_max = password_max + Sha512.digest_length + aes_256_entry_len;
    var repeated: [round_repeats * one_max]u8 = undefined;
    const one = password.len + key_len.* + user_entry.len;
    defer std.crypto.secureZero(u8, repeated[0 .. round_repeats * one]);
    for (0..round_repeats) |i| {
        const at = i * one;
        @memcpy(repeated[at..][0..password.len], password);
        @memcpy(repeated[at + password.len ..][0..key_len.*], key[0..key_len.*]);
        @memcpy(repeated[at + password.len + key_len.* ..][0..user_entry.len], user_entry);
    }
    const encrypted = repeated[0 .. round_repeats * one];
    key_aes.cbc_encrypt(key[0..key_aes.key_len], key[key_aes.key_len..][0..aes_block], encrypted);
    var sum: u32 = 0;
    for (encrypted[0..aes_block]) |byte| sum += byte;
    const Next = enum { sha256, sha384, sha512 };
    const next: Next = @fromBackingInt(@intCast(sum % 3));
    key_len.* = switch (next) {
        .sha256 => hashed(Sha256, encrypted, key),
        .sha384 => hashed(Sha384, encrypted, key),
        .sha512 => hashed(Sha512, encrypted, key),
    };
    return encrypted[encrypted.len - 1];
}

/// `data` hashed by `Hash` into the start of `key`: how many bytes it took.
fn hashed(comptime Hash: type, data: []const u8, key: *[Sha512.digest_length]u8) u32 {
    comptime assert(Hash.digest_length <= Sha512.digest_length);
    Hash.hash(data, key[0..Hash.digest_length], .{});
    return Hash.digest_length;
}

/// The file key that `wrapped` (`UE` or `OE`) holds, unwrapped with the intermediate key
/// `intermediate`: AES-256 with a zero IV and no padding.
fn aes_256_unwrap(
    intermediate: *const [aes_256_key_len]u8,
    wrapped: *const [aes_256_key_len]u8,
) [aes_256_key_len]u8 {
    var decryptor = Aes256.initDec(intermediate.*);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&decryptor));
    var out: [aes_256_key_len]u8 = undefined;
    var previous: [aes_block]u8 = @splat(0);
    const blocks = aes_256_key_len / aes_block;
    comptime assert(blocks * aes_block == aes_256_key_len);
    for (0..blocks) |i| {
        const block = wrapped[i * aes_block ..][0..aes_block];
        var plain: [aes_block]u8 = undefined;
        decryptor.decrypt(&plain, block);
        for (
            out[i * aes_block ..][0..aes_block],
            plain,
            previous,
        ) |*byte, plain_byte, previous_byte| byte.* = plain_byte ^ previous_byte;
        previous = block.*;
    }
    return out;
}

/// AES-CBC through `decryptor`, AES-128's or AES-256's (7.6.3.2 algorithm 1): the whole
/// blocks past the first, the IV, with their PKCS#5 padding removed when they end in it.
fn aes_cbc(alloc: std.mem.Allocator, decryptor: anytype, data: []const u8) Error![]const u8 {
    const whole = data[0 .. data.len - data.len % aes_block];
    const no_more_than_its_iv = whole.len <= aes_block;
    if (no_more_than_its_iv) return &.{};
    assert(whole.len % aes_block == 0);
    const out = try alloc.alloc(u8, whole.len - aes_block);
    cbc_decrypt(decryptor, whole, out);
    assert(out.len > 0);
    const last = out[out.len - 1];
    const padded = last >= 1 and last <= aes_block and for (out[out.len - last ..]) |byte| {
        if (byte != last) break false;
    } else true;
    return if (padded) out[0 .. out.len - last] else out;
}

fn cbc_decrypt(decryptor: anytype, data: []const u8, out: []u8) void {
    assert(data.len == out.len + aes_block);
    assert(out.len % aes_block == 0);
    var previous: [aes_block]u8 = data[0..aes_block].*;
    var i: u32 = aes_block;
    while (i < data.len) : (i += aes_block) {
        const block = data[i..][0..aes_block];
        var plain: [aes_block]u8 = undefined;
        decryptor.decrypt(&plain, block);
        for (
            out[i - aes_block ..][0..aes_block],
            plain,
            previous,
        ) |*byte, plain_byte, previous_byte| byte.* = plain_byte ^ previous_byte;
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
    var state: [rc4_state_len]u8 = undefined;
    for (&state, 0..) |*byte, i| byte.* = @intCast(i);
    var j: u8 = 0;
    for (0..rc4_state_len) |i| {
        j +%= state[i] +% key[i % key.len];
        std.mem.swap(u8, &state[i], &state[j]);
    }
    var index: u8 = 0;
    j = 0;
    for (data) |*byte| {
        index +%= 1;
        j +%= state[index];
        std.mem.swap(u8, &state[index], &state[j]);
        byte.* ^= state[state[index] +% state[j]];
    }
}

/// RC4 twenty times with the key XORed with the round's number (algorithms 5 and 7):
/// counting down when `backward`, as the owner's unlocking undoes the user's.
fn rc4_rounds(key: []const u8, data: []u8, backward: bool) void {
    assert(key.len <= md5_key_len_max);
    assert(key.len >= md5_key_len_min);
    var round_key: [md5_key_len_max]u8 = undefined;
    for (0..rc4_rounds_count) |step| {
        const round: u8 = @intCast(if (backward) rc4_rounds_count - 1 - step else step);
        for (round_key[0..key.len], key) |*out, byte| out.* = byte ^ round;
        rc4(round_key[0..key.len], data);
    }
}

/// A 32-byte `/O` or `/U` of zeros, as a hex string.
const test_zeros = "<0000000000000000000000000000000000000000000000000000000000000000>";

/// The `/Encrypt` dictionary `text` read as a file gives it.
fn test_dict(alloc: std.mem.Allocator, text: []const u8) !Dict {
    var tokens = lexer.Lexer.init(text, 0);
    return (try object.parse(alloc, &tokens)).dict;
}

test "a version and revision that don't go together are refused, never a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const mismatched = [_][]const u8{
        "<< /Filter /Standard /V 5 /R 4 /O " ++ test_zeros ++ " /U " ++ test_zeros ++ " /P -4 >>",
        "<< /Filter /Standard /V 4 /R 6 /O " ++ test_zeros ++ " /U " ++ test_zeros ++ " /P -4 >>",
    };
    for (mismatched) |text| {
        const encrypt = try test_dict(alloc, text);
        try std.testing.expectError(error.Malformed, Handler.of(encrypt, "", ""));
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
    for (filters) |filter| {
        const format = "<< /Filter /Standard /V 4 /R 4 /StmF /StdCF /StrF /StdCF {s} " ++
            "/O {s} /U {s} /P -4 >>";
        const text = try std.fmt.allocPrint(alloc, format, .{ filter, test_zeros, test_zeros });
        const encrypt = try test_dict(alloc, text);
        try std.testing.expectError(error.Malformed, Handler.of(encrypt, "", ""));
    }
}

test "an AES value cut inside a block, or no longer than its IV, gives what's whole" {
    const alloc = std.testing.allocator;
    const key: [aes_128_key_len]u8 = @splat(0);
    const decryptor = Aes128.initDec(key);
    const two_blocks_and_a_tail: [2 * aes_block + 5]u8 = @splat(7);
    const undone = try aes_cbc(alloc, decryptor, &two_blocks_and_a_tail);
    defer alloc.free(undone);
    try std.testing.expectEqual(aes_block, undone.len);
    const iv_alone = two_blocks_and_a_tail[0..aes_block];
    try std.testing.expectEqual(0, (try aes_cbc(alloc, decryptor, iv_alone)).len);
    try std.testing.expectEqual(0, (try aes_cbc(alloc, decryptor, "cut")).len);
}

test "a V4 key's length is its filter's or the document's, in bits or bytes, 128 for none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = .{
        .{ "/Length 64", 8 },
        .{ "/Length 40 /StmF /A /CF << /A << /Length 16 >> >>", 16 },
        .{ "/Length 40 /StrF /A /CF << /A << /Length 128 >> >>", 16 },
        .{ "/Length 3 0 R", 16 },
        .{ "/Length 64 /StmF /A /CF << /A << /Length null >> >>", 8 },
        .{ "/Length 9999 /StmF /A /CF << /A << /Length 16 >> >>", 16 },
        .{ "", 16 },
    };
    inline for (cases) |case| {
        const text = "<< /Filter /Standard " ++ case[0] ++ " >>";
        const encrypt = try test_dict(arena.allocator(), text);
        const length = try md5_key_length(encrypt, version_crypt_filters, .four);
        try std.testing.expectEqual(case[1], length);
    }
}

test "a key length or crypt filter name of any value is refused, never a crash" {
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
        const encrypt = try test_dict(alloc, text);
        if (Handler.of(encrypt, "", "")) |_| {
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

const test_id = "\x00\x11\x22\x33\x44\x55\x66\x77\x88\x99\xaa\xbb\xcc\xdd\xee\xff";
/// A revision 3 `/Encrypt` dictionary, its `/O` and `/U`, of 32 bytes each, in hex.
const test_revision_3 =
    "<< /Filter /Standard /V 2 /R 3 /Length 128 /P -4 /O <{s}> /U <{s}> >>";

/// `/O` and `/U` made outside noface (algorithms 3 and 5) for an owner password `owner`
/// and the user password each is named for.
const test_locked = struct {
    const user = .{
        "0ba3835f88f90388e74e54584125ce142be0de24c6b0d37746e075b891756671",
        "d798239dd347dc3afe3dd10515bb584300000000000000000000000000000000",
    };
    const cafe_in_pdf_doc_encoding = .{
        "1db180c488f90388e74e54584125ce142be0de24c6b0d37746e075b891756671",
        "fcb7d2dcae54647e7c36ad830239f72c00000000000000000000000000000000",
    };
    const cafe_in_utf_8 = .{
        "1db180ee096ef298f775ab936441800c82e5252de0b0fdc1205823063e56c326",
        "bbd93309381b7447521326c92c67e88c00000000000000000000000000000000",
    };
};

// ISO 32000-1, 7.6.3.3
test "a revision 3 password typed with an accent opens what it locked in PDFDocEncoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const user = std.fmt.comptimePrint(test_revision_3, test_locked.user);
    _ = try Handler.of(try test_dict(alloc, user), test_id, "user");
    const text = std.fmt.comptimePrint(test_revision_3, test_locked.cafe_in_pdf_doc_encoding);
    const accented = try test_dict(alloc, text);
    const in_pdf_doc_encoding = "caf\xe9";
    const as_typed = "caf\u{e9}";
    _ = try Handler.of(accented, test_id, in_pdf_doc_encoding);
    _ = try Handler.of(accented, test_id, as_typed);
}

test "a revision 3 file a writer locked with the password's UTF-8 bytes opens as typed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = std.fmt.comptimePrint(test_revision_3, test_locked.cafe_in_utf_8);
    const accented = try test_dict(arena.allocator(), text);
    _ = try Handler.of(accented, test_id, "caf\u{e9}");
    _ = try Handler.of(accented, test_id, "owner");
    try std.testing.expectError(error.NeedsPassword, Handler.of(accented, test_id, "cafe"));
}

// ISO 32000-1, 7.6.3.3
test "a revision 2 key is 5 bytes whatever /Length says" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const entries = "/R 2 /P -4 " ++
        "/O <94e8094419662a774442fb072e3d9f19e9d130ec09a4d0061e78fe920f7ab62f> " ++
        "/U <b1f625689bca1356d125453c43cfa750c0296b5c271c03f1cc359fa658a4fa21> >>";
    const one = try test_dict(alloc, "<< /Filter /Standard /V 1 " ++ entries);
    _ = try Handler.of(one, test_id, "user");
    const two = try test_dict(alloc, "<< /Filter /Standard /V 2 /Length 128 " ++ entries);
    _ = try Handler.of(two, test_id, "user");
}
