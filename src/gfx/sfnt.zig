//! An sfnt font file's table directory (OpenType, "Organization of an OpenType Font";
//! TrueType's alike) and the big-endian reads every table of it is read by: zeros
//! outside the file, so a damaged font reads as less, never past its end. Apart from
//! truetype.zig, which reads the tables, so a test of a font's table alone (cff.zig's)
//! finds it without reaching the reader that needs that table.
const std = @import("std");
const assert = std.debug.assert;

// Reading big-endian numbers anywhere in the font, as zeros outside it.

/// Offsets are worked out in 64 bits, so no sum of a font's 32-bit offsets wraps.
pub fn byte_at(data: []const u8, at: i64) u8 {
    assert(data.len <= std.math.maxInt(u32));
    if (at < 0 or at >= data.len) return 0;
    return data[@intCast(at)];
}

pub fn ushort(data: []const u8, at: i64) u16 {
    assert(data.len <= std.math.maxInt(u32));
    if (at < 0 or at + 2 > data.len) return 0;
    return std.mem.readInt(u16, data[@intCast(at)..][0..2], .big);
}

pub fn short(data: []const u8, at: i64) i16 {
    return @bitCast(ushort(data, at));
}

pub fn ulong(data: []const u8, at: i64) u32 {
    assert(data.len <= std.math.maxInt(u32));
    if (at < 0 or at + 4 > data.len) return 0;
    return std.mem.readInt(u32, data[@intCast(at)..][0..4], .big);
}

pub fn tag_at(data: []const u8, at: i64, tag: *const [4]u8) bool {
    return ulong(data, at) == std.mem.readInt(u32, tag, .big);
}

/// A font's table directory: version, table count and search hints, then a record a
/// table: its tag, checksum, offset and length.
pub const table_directory_size = 12;
const table_record_size = 16;
/// Where a table's offset and length are in its record.
const record_offset_at = 8;
pub const record_length_at = 12;

comptime {
    assert(table_directory_size >= 4 + 2); // The version and the table count read from it
    assert(table_record_size == 4 * 4);
    assert(record_length_at + 4 == table_record_size);
}

/// Whether `data` holds a font (the first, in a collection) whose every table lies
/// within it, by the same rules truetype.zig `init` reads it by: what's checked before a font file
/// is offered at all.
pub fn tables_inside(data: []const u8) bool {
    if (data.len < table_directory_size) return false;
    // Offsets in a font are 32 bits: a larger file isn't a font
    if (data.len > std.math.maxInt(u32)) return false;
    const at = first_font_offset(data) orelse return false;
    if (at > data.len - table_directory_size) return false;
    if (!is_font(data[at..])) return false; // A collection's first is a font too
    const tables = std.mem.readInt(u16, data[at + 4 ..][0..2], .big);
    if (tables == 0) return false;
    const records_size = @as(u32, tables) * table_record_size;
    if (@as(u64, at) + table_directory_size + records_size > data.len) return false;
    const records = data[at + table_directory_size ..][0..records_size];
    for (0..tables) |i| {
        const record = records[i * table_record_size ..][0..table_record_size];
        const offset = std.mem.readInt(u32, record[record_offset_at..][0..4], .big);
        const length = std.mem.readInt(u32, record[record_length_at..][0..4], .big);
        if (@as(u64, offset) + length > data.len) return false;
    }
    assert(records.len == records_size);
    return true;
}

/// Whether a font's version says it's one: TrueType, OpenType, or Apple's.
fn is_font(data: []const u8) bool {
    assert(data.len <= std.math.maxInt(u32));
    comptime assert(std.mem.readInt(u32, "OTTO", .big) == 0x4f54544f);
    return tag_at(data, 0, "1\x00\x00\x00") or tag_at(data, 0, "typ1") or
        tag_at(data, 0, "OTTO") or tag_at(data, 0, "\x00\x01\x00\x00") or
        tag_at(data, 0, "true");
}

/// Where the first font starts: the file's start, or a collection's first.
// Assertions: it reads a font, outside data: what isn't one gives null.
pub fn first_font_offset(data: []const u8) ?u32 {
    assert(data.len <= std.math.maxInt(u32));
    if (is_font(data)) return 0;
    if (!tag_at(data, 0, "ttcf")) return null;
    const version = ulong(data, 4);
    if (version != 0x00010000 and version != 0x00020000) return null;
    const count: i32 = @bitCast(ulong(data, 8));
    if (count <= 0) return null;
    return ulong(data, 12);
}

/// The offset of table `tag`, or null if the font has none. Offset 0, where the font
/// itself starts, is no table: stb_truetype took it as none, and so does this.
pub fn find_table(data: []const u8, start: u32, tag: *const [4]u8) ?u32 {
    const table = table_at(data, start, tag) orelse return null;
    return if (table.offset == 0) null else table.offset;
}

/// Where table `tag` of the font starting at `start` lies, as its record gives it: its
/// offset and length, read whatever they are. Null for a font without one.
pub const Table = struct { offset: u32, length: u32 };

pub fn table_at(data: []const u8, start: u32, tag: *const [4]u8) ?Table {
    assert(data.len <= std.math.maxInt(u32));
    const record = find_record(data, start, tag) orelse return null;
    assert(record >= start);
    return .{
        .offset = ulong(data, record + record_offset_at),
        .length = ulong(data, record + record_length_at),
    };
}

/// Where table `tag`'s record is in the font's directory: its tag, checksum, offset and
/// length. Null for a font without one.
// Assertions: it reads a font's directory, outside data: a table it lacks is null.
pub fn find_record(data: []const u8, start: u32, tag: *const [4]u8) ?i64 {
    const tables = ushort(data, @as(i64, start) + 4);
    const directory = @as(i64, start) + table_directory_size;
    for (0..tables) |i| {
        const record = directory + table_record_size * @as(i64, @intCast(i));
        if (tag_at(data, record, tag)) return record;
    }
    return null;
}
