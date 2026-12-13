//! The PIN the hidden books are kept behind (screens/pin.zig): four digits, kept as a
//! salted SHA-256 hash, one line of a small file in the data folder (sys/paths.zig
//! `data.hidden_pin`). A privacy curtain, not encryption: the hidden books' list stays
//! as it is (model/hidden.zig), and four digits are few enough to try every one against
//! the hash. Deleting the file resets it: the books stay hidden, and the next visit to
//! them asks for a new PIN. A file that doesn't read back as one counts as none.
const std = @import("std");
const assert = std.debug.assert;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// How many digits a PIN has.
pub const digits_count = 4;
/// How many random bytes salt a PIN's hash.
pub const salt_bytes = 16;
const hash_bytes = Sha256.digest_length;

/// What the file's line starts with: what it is, and the version of how it's written.
const head = "noface-pin 1 ";
/// The file's whole text: its head, the salt and the hash in hexadecimal, a space
/// between them, and the line's end.
pub const text_bytes = head.len + 2 * salt_bytes + 1 + 2 * hash_bytes + 1;

/// A PIN as typed: its digits, as characters.
pub const Pin = [digits_count]u8;

/// Wrong PINs in a row before the next has to wait (`Tries`), and how long it waits.
pub const tries_before_wait = 5;
pub const wait_us = 30 * std.time.us_per_s;

comptime {
    // Every try at a PIN can be waited for: as few as there are PINs, at most
    assert(tries_before_wait < std.math.pow(u32, 10, digits_count));
    assert(wait_us > 0);
}

/// Whether `typed` is a whole PIN: exactly its digits, each one.
pub fn is_pin(typed: []const u8) bool {
    if (typed.len != digits_count) return false;
    for (typed) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// A PIN as kept: the salt and the hash of the salt and the PIN.
pub const Kept = struct {
    salt: [salt_bytes]u8,
    hash: [hash_bytes]u8,

    /// `pin` kept with `salt`.
    pub fn made(pin: *const Pin, salt: *const [salt_bytes]u8) Kept {
        assert(is_pin(pin));
        const result: Kept = .{ .salt = salt.*, .hash = hashed(pin, salt) };
        assert(result.matches(pin));
        return result;
    }

    /// Whether `pin` is the one kept, compared in the same time whatever it is.
    pub fn matches(k: *const Kept, pin: *const Pin) bool {
        assert(is_pin(pin));
        const typed = hashed(pin, &k.salt);
        return std.crypto.timing_safe.eql([hash_bytes]u8, typed, k.hash);
    }

    /// The file's whole text for it, in `buffer`.
    pub fn text(k: *const Kept, buffer: *[text_bytes]u8) []const u8 {
        const salt = std.fmt.bytesToHex(k.salt, .lower);
        const hash = std.fmt.bytesToHex(k.hash, .lower);
        // Each part in its place, the buffer sized for exactly them
        const gap_at = head.len + salt.len;
        @memcpy(buffer[0..head.len], head);
        @memcpy(buffer[head.len..gap_at], &salt);
        buffer[gap_at] = ' ';
        @memcpy(buffer[gap_at + 1 ..][0..hash.len], &hash);
        buffer[text_bytes - 1] = '\n';
        comptime assert(gap_at + 1 + hash.len + 1 == text_bytes);
        assert(read(buffer) != null);
        return buffer;
    }

    /// The PIN kept in the file's text `data`, or null for any text that isn't one
    /// written as `text` writes it: outside data, never asserted.
    pub fn read(data: []const u8) ?Kept {
        const line = std.mem.trimEnd(u8, data, "\r\n");
        if (line.len != text_bytes - 1) return null;
        if (!std.mem.startsWith(u8, line, head)) return null;
        const salt_hex = line[head.len..][0 .. 2 * salt_bytes];
        const gap = line[head.len + salt_hex.len];
        const hash_hex = line[head.len + salt_hex.len + 1 ..];
        if (gap != ' ') return null;
        var result: Kept = undefined;
        const salt = std.fmt.hexToBytes(&result.salt, salt_hex) catch return null;
        const hash = std.fmt.hexToBytes(&result.hash, hash_hex) catch return null;
        assert(salt.len == salt_bytes);
        assert(hash.len == hash_bytes);
        return result;
    }
};

/// The hash of `salt` followed by `pin`.
fn hashed(pin: *const Pin, salt: *const [salt_bytes]u8) [hash_bytes]u8 {
    assert(is_pin(pin));
    var h = Sha256.init(.{});
    h.update(salt);
    h.update(pin);
    var result: [hash_bytes]u8 = undefined;
    h.final(&result);
    assert(result.len == hash_bytes);
    return result;
}

/// Wrong PINs typed in a row, and once there have been `tries_before_wait` of them, when
/// the next may be typed: a pause on guessing that loses nothing, as nothing is ever
/// locked for good. On noface's monotonic clock; kept while noface runs.
pub const Tries = struct {
    wrong: u32 = 0,
    wait_until_us: u64 = 0,

    /// A wrong PIN typed at `now_us`: the next waits once there have been enough.
    pub fn wrong_at(t: *Tries, now_us: u64) void {
        assert(t.wait_left_us(now_us) == 0); // Typed only once it may be
        t.wrong += 1;
        if (t.wrong % tries_before_wait == 0) t.wait_until_us = now_us + wait_us;
        assert(t.wrong > 0);
    }

    /// The right PIN typed: none wrong in a row now.
    pub fn right(t: *Tries) void {
        t.* = .{};
    }

    /// How long from `now_us` till a PIN may be typed again: none while it may.
    pub fn wait_left_us(t: *const Tries, now_us: u64) u64 {
        const result = t.wait_until_us -| now_us;
        assert(result <= wait_us);
        return result;
    }
};

test "a PIN kept matches itself alone, and reads back from its text" {
    const salt: [salt_bytes]u8 = @splat(7);
    const kept = Kept.made("1234", &salt);
    try std.testing.expect(kept.matches("1234"));
    try std.testing.expect(!kept.matches("1235"));
    var buffer: [text_bytes]u8 = undefined;
    const written = kept.text(&buffer);
    const back = Kept.read(written).?;
    try std.testing.expect(back.matches("1234"));
    try std.testing.expect(!back.matches("4321"));
    // Another salt, another hash: the same PIN never reads the same
    const other = Kept.made("1234", &@as([salt_bytes]u8, @splat(8)));
    try std.testing.expect(!std.mem.eql(u8, &kept.hash, &other.hash));
}

test "a file that isn't a PIN written whole reads as none" {
    const salt: [salt_bytes]u8 = @splat(1);
    var buffer: [text_bytes]u8 = undefined;
    const written = Kept.made("0000", &salt).text(&buffer);
    try std.testing.expect(Kept.read("") == null);
    try std.testing.expect(Kept.read(written[0 .. written.len - 2]) == null);
    var damaged = buffer;
    damaged[head.len] = 'z';
    try std.testing.expect(Kept.read(&damaged) == null);
    damaged = buffer;
    damaged[0] = 'N';
    try std.testing.expect(Kept.read(&damaged) == null);
    damaged = buffer;
    damaged[head.len + 2 * salt_bytes] = 'x';
    try std.testing.expect(Kept.read(&damaged) == null);
}

test "a PIN is its digits, all of them" {
    try std.testing.expect(is_pin("0912"));
    try std.testing.expect(!is_pin("091"));
    try std.testing.expect(!is_pin("09123"));
    try std.testing.expect(!is_pin("09a2"));
}

test "wrong PINs in a row wait a while, then go on; the right one starts again" {
    var tries: Tries = .{};
    var now: u64 = 1000;
    for (0..tries_before_wait - 1) |_| {
        tries.wrong_at(now);
        try std.testing.expectEqual(@as(u64, 0), tries.wait_left_us(now));
    }
    tries.wrong_at(now);
    try std.testing.expectEqual(@as(u64, wait_us), tries.wait_left_us(now));
    now += wait_us / 2;
    try std.testing.expectEqual(@as(u64, wait_us / 2), tries.wait_left_us(now));
    now += wait_us / 2;
    try std.testing.expectEqual(@as(u64, 0), tries.wait_left_us(now));
    tries.wrong_at(now);
    try std.testing.expectEqual(@as(u64, 0), tries.wait_left_us(now));
    tries.right();
    try std.testing.expectEqual(@as(u32, 0), tries.wrong);
}
