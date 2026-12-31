//! The head every file noface saves for itself starts with: which store's file it is, the
//! version of how that store works out and writes what it holds, and the key of what it was
//! made from. A file of another store, version or key is never read: it's made again
//! (docs/SAVED_DATA.md says when a version is raised).
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

/// The first bytes of every saved file, written as the struct lies in memory, little-endian.
pub const Head = extern struct {
    magic: [4]u8,
    version: u32,
    key: u64,
};

pub const head_bytes: u32 = @sizeOf(Head);

comptime {
    assert(head_bytes == 16);
    assert(builtin.cpu.arch.endian() == .little);
}

/// A store's kind of file: its magic, four letters no other store's has, and the
/// version of how it writes it.
pub const Format = struct {
    magic: [4]u8,
    version: u32,

    /// The head of a file of this format made from what `key` stands for.
    pub fn head(f: Format, key: u64) Head {
        assert(f.version > 0);
        assert(f.magic[0] != 0);
        return .{ .magic = f.magic, .version = f.version, .key = key };
    }

    /// The key a file of this format, `data`, was made from: null when it's too short,
    /// or another store's, or written by another version.
    pub fn key_of(f: Format, data: []const u8) ?u64 {
        if (data.len < head_bytes) return null;
        const found = std.mem.bytesToValue(Head, data[0..head_bytes]);
        if (!std.mem.eql(u8, &found.magic, &f.magic)) return null;
        if (found.version != f.version) return null;
        return found.key;
    }

    /// Whether `data` is a file of this format made from what `key` stands for.
    pub fn holds(f: Format, data: []const u8, key: u64) bool {
        const found = f.key_of(data) orelse return false;
        return found == key;
    }
};

/// The print of a store's file, `bytes`, as its test records it beside its version.
pub fn print(bytes: []const u8) u64 {
    assert(bytes.len >= head_bytes);
    return std.hash.Wyhash.hash(0, bytes);
}

/// For a store's test: `found`, the print of what it writes now from its fixed input, is
/// the one recorded with its version; the new print is said when it isn't.
pub fn expect_print(store: []const u8, recorded: u64, found: u64) !void {
    assert(store.len > 0);
    if (found != recorded) {
        std.debug.print("{s}: raise its version; its print now 0x{x:0>16}\n", .{ store, found });
    }
    try std.testing.expectEqual(recorded, found);
}

test "a file is read only by its own store, version and key" {
    const format: Format = .{ .magic = "TEST".*, .version = 3 };
    const head = format.head(42);
    const bytes = std.mem.asBytes(&head);
    try std.testing.expectEqual(@as(?u64, 42), format.key_of(bytes));
    try std.testing.expect(format.holds(bytes, 42));
    try std.testing.expect(!format.holds(bytes, 43));
    const raised: Format = .{ .magic = format.magic, .version = 4 };
    try std.testing.expectEqual(@as(?u64, null), raised.key_of(bytes));
    const other: Format = .{ .magic = "ELSE".*, .version = 3 };
    try std.testing.expectEqual(@as(?u64, null), other.key_of(bytes));
    try std.testing.expectEqual(@as(?u64, null), format.key_of(bytes[0 .. head_bytes - 1]));
}
