//! AES-128 encryption (FIPS-197) and its CBC mode without padding (NIST SP 800-38A, 6.2),
//! for deriving a PDF's file key from a password typed on the device by its reader, and
//! never for data from the network: it isn't constant-time, how long its table lookups
//! take telling of the key and the data.
const std = @import("std");
const assert = std.debug.assert;

/// A block, and a key, in bytes (FIPS-197 3.1, 5).
pub const block_len = 16;
pub const key_len = 16;
/// FIPS-197's Nr, Nb and Nk for a 128-bit key (5, table 4).
const rounds = 10;
const block_words = 4;
const key_words = 4;
/// The key schedule's words (5.2): a round key for each round and one before them.
const schedule_words = block_words * (rounds + 1);
/// A state's columns (3.4), each a word, its first row the high byte.
const State = [block_words]u32;
const rows = 4;
const bits_per_byte = @bitSizeOf(u8);
/// The field's elements: one of each byte.
const field_size = 1 << bits_per_byte;
/// The field's reduction polynomial, x^8 + x^4 + x^3 + x + 1 less its x^8 (4.2).
const reduction = 0x1B;
/// The highest power of x a byte holds, x^7, which `xtime` reduces past.
const high_bit = 1 << (bits_per_byte - 1);
/// The S-box's affine transformation's constant (5.1.1).
const affine_constant = 0x63;

comptime {
    assert(block_words * @sizeOf(u32) == block_len);
    assert(key_words * @sizeOf(u32) == key_len);
    assert(rows == @sizeOf(u32));
}

/// A byte times x in the field (4.2.1, `xtime`).
fn xtime(byte: u8) u8 {
    const high = byte & high_bit != 0;
    const reduced: u8 = if (high) reduction else 0;
    return (byte << 1) ^ reduced;
}

/// Two bytes multiplied in the field (4.2): `b` times each power of x `a` holds.
fn multiply(a: u8, b: u8) u8 {
    var product: u8 = 0;
    var power = b;
    for (0..bits_per_byte) |bit| {
        if ((a >> @intCast(bit)) & 1 != 0) product ^= power;
        power = xtime(power);
    }
    if (a == 1) assert(product == b);
    if (a == 0 or b == 0) assert(product == 0);
    return product;
}

/// A byte's multiplicative inverse in the field (5.1.1), 0 for 0: the byte to the 254th
/// power, as every nonzero element's 255th is 1.
fn inverse(byte: u8) u8 {
    var result: u8 = 1;
    var square = byte;
    var exponent: u32 = field_size - 2;
    for (0..bits_per_byte) |_| {
        if (exponent & 1 != 0) result = multiply(result, square);
        square = multiply(square, square);
        exponent >>= 1;
    }
    assert(exponent == 0);
    if (byte != 0) assert(multiply(result, byte) == 1);
    return if (byte == 0) 0 else result;
}

/// The S-box (5.1.1): the inverse, then the affine transformation.
const sbox: [field_size]u8 = sbox: {
    @setEvalBranchQuota(1 << 20);
    var out: [field_size]u8 = undefined;
    for (&out, 0..) |*entry, i| {
        const b = inverse(i);
        entry.* = b ^ std.math.rotl(u8, b, 1) ^ std.math.rotl(u8, b, 2) ^
            std.math.rotl(u8, b, 3) ^ std.math.rotl(u8, b, 4) ^ affine_constant;
    }
    break :sbox out;
};

/// SubBytes then MixColumns of a byte in a column's first row (5.1.1, 5.1.3): the column
/// `{02}s, s, s, {03}s` as a word. A byte in row r gives this rotated r bytes right.
const mix_table: [field_size]u32 = table: {
    var out: [field_size]u32 = undefined;
    for (&out, sbox) |*entry, s| {
        const doubled: u32 = xtime(s);
        const tripled: u32 = xtime(s) ^ s;
        entry.* = (doubled << 24) | (@as(u32, s) << 16) | (@as(u32, s) << 8) | tripled;
    }
    break :table out;
};

comptime {
    // FIPS-197, figure 7
    assert(sbox[0x00] == 0x63);
    assert(sbox[0x01] == 0x7C);
    assert(sbox[0x53] == 0xED);
    assert(sbox[0xFF] == 0x16);
}

/// Rcon's first constant, x^0, and the one after its last used, x^10 reduced (5.2).
const round_constant_first = 1;
const round_constant_unused = 0x6C;

/// AES-128 encryption with one key: the key's schedule (5.2), made once.
pub const Encryptor = struct {
    round_keys: [schedule_words]u32,

    /// The schedule of `key` (5.2, KeyExpansion).
    pub fn init(key: *const [key_len]u8) Encryptor {
        var e: Encryptor = undefined;
        for (e.round_keys[0..key_words], 0..) |*word, i| {
            word.* = std.mem.readInt(u32, key[i * rows ..][0..rows], .big);
        }
        var round_constant: u8 = round_constant_first;
        for (key_words..schedule_words) |i| {
            var word = e.round_keys[i - 1];
            if (i % key_words == 0) {
                word = sub_word(std.math.rotl(u32, word, bits_per_byte)) ^
                    (@as(u32, round_constant) << row_shift(0));
                round_constant = xtime(round_constant);
            }
            e.round_keys[i] = e.round_keys[i - key_words] ^ word;
        }
        assert(round_constant == round_constant_unused);
        assert(e.round_keys[0] == std.mem.readInt(u32, key[0..rows], .big));
        return e;
    }

    /// `block` encrypted in place (5.1, Cipher), nothing of it on the way left in memory.
    pub fn encrypt(e: *const Encryptor, block: *[block_len]u8) void {
        var state: State = undefined;
        for (&state, 0..) |*column, c| {
            column.* = std.mem.readInt(u32, block[c * rows ..][0..rows], .big) ^ e.round_keys[c];
        }
        var next: State = undefined;
        for (1..rounds) |round| {
            const keys = e.round_keys[round * block_words ..][0..block_words];
            for (&next, keys, 0..) |*column, key, c| {
                var mixed = key;
                inline for (0..rows) |row| {
                    const s = shifted_byte(&state, @intCast(c), row);
                    mixed ^= std.math.rotr(u32, mix_table[s], bits_per_byte * row);
                }
                column.* = mixed;
            }
            state = next;
        }
        const last_keys = e.round_keys[rounds * block_words ..][0..block_words];
        for (last_keys, 0..) |key, c| {
            var unmixed: u32 = 0;
            inline for (0..rows) |row| {
                const s: u32 = sbox[shifted_byte(&state, @intCast(c), row)];
                unmixed |= s << row_shift(row);
            }
            std.mem.writeInt(u32, block[c * rows ..][0..rows], unmixed ^ key, .big);
        }
        std.crypto.secureZero(u32, &state);
        std.crypto.secureZero(u32, &next);
    }

    /// The schedule overwritten with zeros, once the key is used.
    pub fn forget(e: *Encryptor) void {
        std.crypto.secureZero(u32, &e.round_keys);
    }
};

/// Row `row`'s byte of column `column` once ShiftRows has moved it there (5.1.2).
inline fn shifted_byte(state: *const State, column: u32, comptime row: u32) u8 {
    return byte_of(state[(column + row) % block_words], row);
}

/// How far row `row`'s byte is shifted up in a column word, its first row the high byte.
fn row_shift(comptime row: u32) u5 {
    comptime assert(row < rows);
    return bits_per_byte * (rows - 1 - row);
}

/// Row `row`'s byte of a column word.
fn byte_of(column: u32, comptime row: u32) u8 {
    comptime assert(row < rows);
    return @truncate(column >> row_shift(row));
}

/// SubWord (5.2): the S-box on each byte of a word.
fn sub_word(word: u32) u32 {
    var out: u32 = 0;
    inline for (0..rows) |row| out |= @as(u32, sbox[byte_of(word, row)]) << row_shift(row);
    return out;
}

/// `data` encrypted in place by AES-128-CBC with `key` and `iv` (SP 800-38A 6.2), no
/// padding: its length a whole number of blocks. The key's schedule is forgotten after.
pub fn cbc_encrypt(key: *const [key_len]u8, iv: *const [block_len]u8, data: []u8) void {
    assert(data.len % block_len == 0);
    var encryptor: Encryptor = .init(key);
    defer encryptor.forget();
    var previous: *const [block_len]u8 = iv;
    var at: u32 = 0;
    while (at < data.len) : (at += block_len) {
        const block = data[at..][0..block_len];
        for (block, previous) |*byte, previous_byte| byte.* ^= previous_byte;
        encryptor.encrypt(block);
        previous = block;
    }
    assert(at == data.len);
}

/// The bytes of `text`, hex, made as the tests compile.
fn test_hex(comptime text: []const u8) [text.len / 2]u8 {
    const out = comptime out: {
        var bytes: [text.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, text) catch @compileError("not hex: " ++ text);
        break :out bytes;
    };
    return out;
}

// FIPS-197, annex B and C.1
test "AES-128 encrypts FIPS-197's examples as it gives them" {
    const Example = struct { key: [16]u8, plain: [16]u8, cipher: [16]u8 };
    const examples = [_]Example{
        .{
            .key = test_hex("2b7e151628aed2a6abf7158809cf4f3c"),
            .plain = test_hex("3243f6a8885a308d313198a2e0370734"),
            .cipher = test_hex("3925841d02dc09fbdc118597196a0b32"),
        },
        .{
            .key = test_hex("000102030405060708090a0b0c0d0e0f"),
            .plain = test_hex("00112233445566778899aabbccddeeff"),
            .cipher = test_hex("69c4e0d86a7b0430d8cdb78070b4c55a"),
        },
    };
    for (examples) |example| {
        var block = example.plain;
        const encryptor: Encryptor = .init(&example.key);
        encryptor.encrypt(&block);
        try std.testing.expectEqualSlices(u8, &example.cipher, &block);
    }
}

test "AES-128-CBC encrypts SP 800-38A's example (F.2.1) as it gives it" {
    const key = test_hex("2b7e151628aed2a6abf7158809cf4f3c");
    const iv = test_hex("000102030405060708090a0b0c0d0e0f");
    var data = test_hex("6bc1bee22e409f96e93d7e117393172a" ++
        "ae2d8a571e03ac9c9eb76fac45af8e51" ++
        "30c81c46a35ce411e5fbc1191a0a52ef" ++
        "f69f2445df4f9b17ad2b417be66c3710");
    const cipher = test_hex("7649abac8119b246cee98e9b12e9197d" ++
        "5086cb9b507219ee95db113a917678b2" ++
        "73bed6b8e3c1743b7116e69e22229516" ++
        "3ff1caa1681fac09120eca307586e1a7");
    cbc_encrypt(&key, &iv, &data);
    try std.testing.expectEqualSlices(u8, &cipher, &data);
}

test "AES-128 encrypts as std's does, for many keys and blocks" {
    var prng = std.Random.DefaultPrng.init(0x4145_5331);
    const random = prng.random();
    for (0..256) |_| {
        var key: [16]u8 = undefined;
        var block: [16]u8 = undefined;
        random.bytes(&key);
        random.bytes(&block);
        var expected: [16]u8 = undefined;
        std.crypto.core.aes.Aes128.initEnc(key).encrypt(&expected, &block);
        const encryptor: Encryptor = .init(&key);
        encryptor.encrypt(&block);
        try std.testing.expectEqualSlices(u8, &expected, &block);
    }
}
