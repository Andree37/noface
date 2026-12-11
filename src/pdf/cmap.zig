//! A composite font's encoding CMap (ISO 32000-1, 9.7.5 and 9.7.6): how a string's bytes
//! split into codes, by its codespace ranges, each code from one to four bytes, and the
//! CID each code selects. `Identity-H` and `-V` are two bytes a code, each its own CID;
//! a CMap the file embeds gives its own; one predefined for Chinese, Japanese or Korean
//! by name (9.7.5.2, table 118) gives Adobe's, from its table as stored
//! (cjk_tables.zig), in the form `table_bytes` writes and `Table.of` reads.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const hex = @import("hex.zig");
const ranges_mod = @import("ranges.zig");
const cjk = @import("cjk.zig");
const Lexer = lexer.Lexer;

/// The longest code, in bytes (9.7.6.2).
pub const code_bytes_max = 4;
/// The most codespace ranges kept: past any real CMap's handful.
const spaces_max = 16;

/// One code read from a string: its value and how many bytes it took.
pub const Code = struct { value: u32, len: u8 };

/// Which way a CMap's glyphs are set (9.7.4.3, its `/WMode`): across, each advancing by
/// its width, or down, by its vertical metrics. Four bytes wide, as wide as the numbers
/// beside it in a page's characters (walk.zig `Char`): they're compared by their bytes,
/// which padding after a narrower one would leave undefined.
pub const Writing = enum(u32) { horizontal, vertical };

/// The `/WMode` that sets a CMap's glyphs down (9.7.5.3, table 120); 0, across, else.
const wmode_vertical = 1;

pub const Cmap = struct {
    spaces: [spaces_max]Space = undefined,
    spaces_count: u32 = 0,
    cids: Cids,
    writing: Writing = .horizontal,

    /// Codes to CIDs: each its own, by the ranges an embedded CMap gives, or by a
    /// predefined CMap's table.
    pub const Cids = union(enum) {
        identity,
        ranges: []const CidRange, // Sorted by `first`
        table: Table,
    };

    /// `Identity-H` (and `-V`): two bytes a code, the code its own CID.
    pub const identity: Cmap = identity: {
        var cmap: Cmap = .{ .cids = .identity };
        cmap.spaces[0] = .{ .len = 2, .low = @splat(0), .high = @splat(0xff) };
        cmap.spaces_count = 1;
        break :identity cmap;
    };

    /// The next code at the start of `bytes`: the shortest that falls in a codespace
    /// range of its length; one no range holds takes the shortest range's length, as
    /// other readers read past it. Null when `bytes` can't hold one.
    pub fn next(cmap: *const Cmap, bytes: []const u8) ?Code {
        assert(cmap.spaces_count > 0);
        assert(cmap.spaces_count <= spaces_max);
        var shortest: u8 = code_bytes_max;
        for (1..code_bytes_max + 1) |length| {
            for (cmap.spaces[0..cmap.spaces_count]) |space| {
                if (space.len != length) continue;
                shortest = @min(shortest, space.len);
                if (length > bytes.len) continue;
                if (space.holds(bytes[0..length])) {
                    return .{ .value = value_of(bytes[0..length]), .len = space.len };
                }
            }
        }
        if (shortest > bytes.len) return null;
        return .{ .value = value_of(bytes[0..shortest]), .len = shortest };
    }

    /// The predefined CMap `table`: its codespaces, the way it sets its glyphs, and its
    /// CIDs, read from the table wherever they're looked for.
    pub fn of_table(table: Table) Cmap {
        assert(table.spaces.len > 0); // Every predefined CMap names its codespaces
        assert(table.spaces.len <= spaces_max);
        var cmap: Cmap = .{ .cids = .{ .table = table }, .writing = table.writing };
        @memcpy(cmap.spaces[0..table.spaces.len], table.spaces);
        cmap.spaces_count = @intCast(table.spaces.len);
        return cmap;
    }

    /// The CID `code` selects; 0 (`.notdef`) for one no range maps.
    pub fn cid(cmap: *const Cmap, code: u32) u32 {
        assert(cmap.spaces_count > 0);
        return switch (cmap.cids) {
            .identity => code,
            .ranges => |sorted| found(sorted, code) orelse 0,
            .table => |*table| table.cid(code),
        };
    }

    /// The codespace range `<low> <high>`, when there's room and its ends are of one
    /// length; passed over when not.
    fn add_space(cmap: *Cmap, low: lexer.Token, high: lexer.Token) void {
        assert(cmap.spaces_count <= spaces_max);
        defer assert(cmap.spaces_count <= spaces_max);
        if (cmap.spaces_count == spaces_max) return;
        if (low != .hex or high != .hex) return;
        var space: Space = .{ .len = 0, .low = undefined, .high = undefined };
        const length = hex.decode(&space.low, low.hex) orelse return;
        if (hex.decode(&space.high, high.hex) != length) return;
        if (length == 0 or length > code_bytes_max) return;
        space.len = @intCast(length);
        cmap.spaces[cmap.spaces_count] = space;
        cmap.spaces_count += 1;
    }

    /// The CMap with its ranges copied into `alloc`, to outlast the page it was read in.
    pub fn copy(cmap: *const Cmap, alloc: std.mem.Allocator) error{OutOfMemory}!Cmap {
        assert(cmap.spaces_count > 0);
        var kept = cmap.*;
        switch (cmap.cids) {
            .identity, .table => {}, // A table is the program's own, never copied
            .ranges => |ranges| kept.cids = .{ .ranges = try alloc.dupe(CidRange, ranges) },
        }
        assert(kept.spaces_count == cmap.spaces_count);
        return kept;
    }
};

/// A predefined CMap as stored (cjk_tables.zig): its codespaces, the way it sets its
/// glyphs, its collection, and its CID ranges, each sorted and disjoint: its own, then
/// those of the CMap it's stored as changes to, and so on (cjk.zig `Predefined.base`).
/// A code selects the CID of the first that holds it, even 0: what a CMap gives a code
/// its base maps and it doesn't.
pub const Table = struct {
    layers: [cjk.depth_max][]const CidRange,
    spaces: []const Space,
    writing: Writing,
    ordering: cjk.Ordering,

    /// The CID `code` selects; 0 (`.notdef`) for one no layer maps.
    pub fn cid(table: *const Table, code: u32) u32 {
        assert(table.spaces.len > 0);
        assert(table.layers.len == cjk.depth_max);
        for (table.layers) |layer| {
            if (found(layer, code)) |selected| return selected;
        }
        return 0;
    }
};

/// How a table is stored, little-endian as every machine noface runs on is: this head,
/// its codespaces, then from the next four bytes on its own CID ranges, read in place.
const TableHead = extern struct { writing: u32, spaces_count: u32 };

comptime {
    assert(builtin.cpu.arch.endian() == .little);
    assert(@sizeOf(TableHead) == 8);
    assert(@sizeOf(Space) == 1 + 2 * code_bytes_max);
    assert(@sizeOf(CidRange) == 12);
}

/// Where a stored table's ranges start, past its head and `spaces_count` codespaces.
fn ranges_at(spaces_count: u32) u32 {
    assert(spaces_count <= spaces_max);
    const end: u32 = @sizeOf(TableHead) + spaces_count * @sizeOf(Space);
    return std.mem.alignForward(u32, end, @alignOf(CidRange));
}

/// A table as stored, in `alloc`: codespaces `spaces`, set the way `writing` says, its
/// own ranges `ranges` (tools/cjk_tables.zig writes them).
pub fn table_bytes(
    alloc: std.mem.Allocator,
    spaces: []const Space,
    writing: Writing,
    ranges: []const CidRange,
) error{OutOfMemory}![]align(@alignOf(CidRange)) u8 {
    assert(spaces.len > 0);
    assert(spaces.len <= spaces_max);
    const count: u32 = @intCast(spaces.len);
    const start = ranges_at(count);
    const size = start + ranges.len * @sizeOf(CidRange);
    const bytes = try alloc.alignedAlloc(u8, .of(CidRange), size);
    @memset(bytes, 0);
    const head: TableHead = .{ .writing = @backingInt(writing), .spaces_count = count };
    @memcpy(bytes[0..@sizeOf(TableHead)], std.mem.asBytes(&head));
    @memcpy(bytes[@sizeOf(TableHead)..][0 .. count * @sizeOf(Space)], std.mem.sliceAsBytes(spaces));
    @memcpy(bytes[start..], std.mem.sliceAsBytes(ranges));
    assert(stored(bytes).ranges.len == ranges.len);
    return bytes;
}

/// What a stored table holds: its codespaces, the way it sets its glyphs, and its own
/// ranges, read in place from `bytes`, which are noface's own, four-byte aligned.
pub const Stored = struct {
    spaces: []const Space,
    writing: Writing,
    ranges: []const CidRange,
};

/// The table stored as `bytes`.
pub fn stored(bytes: []align(@alignOf(CidRange)) const u8) Stored {
    assert(bytes.len >= @sizeOf(TableHead));
    const head = std.mem.bytesToValue(TableHead, bytes[0..@sizeOf(TableHead)]);
    assert(head.spaces_count > 0);
    assert(head.writing <= wmode_vertical);
    const start = ranges_at(head.spaces_count);
    const spaces_bytes = bytes[@sizeOf(TableHead)..][0 .. head.spaces_count * @sizeOf(Space)];
    assert((bytes.len - start) % @sizeOf(CidRange) == 0);
    return .{
        .spaces = std.mem.bytesAsSlice(Space, spaces_bytes),
        .writing = @fromBackingInt(@intCast(head.writing)),
        .ranges = @alignCast(std.mem.bytesAsSlice(CidRange, bytes[start..])),
    };
}

/// A codespace range: codes of `len` bytes, each byte within the range's own (9.7.6.2).
/// Laid out as a table stores it.
pub const Space = extern struct {
    len: u8,
    low: [code_bytes_max]u8,
    high: [code_bytes_max]u8,

    fn holds(space: Space, bytes: []const u8) bool {
        assert(bytes.len == space.len);
        for (bytes, space.low[0..space.len], space.high[0..space.len]) |byte, low, high| {
            if (byte < low or byte > high) return false;
        }
        return true;
    }
};

/// Codes `first` to `last` selecting CIDs from `cid` on. Laid out as a table stores it.
pub const CidRange = extern struct {
    first: u32,
    last: u32,
    cid: u32,

    /// Its codes from `first` to `last`, the CIDs they select with them (ranges.zig).
    pub fn part(range: CidRange, first: u32, last: u32) CidRange {
        assert(range.first <= first);
        assert(last <= range.last);
        return .{ .first = first, .last = last, .cid = range.cid + (first - range.first) };
    }
};

/// The CID the range of `ranges` (sorted by `first`, disjoint) holding `code` gives it;
/// null for none.
pub fn found(ranges: []const CidRange, code: u32) ?u32 {
    // The ranges starting at or before it, the last of them the one that may hold it
    const before = std.sort.partitionPoint(CidRange, ranges, code, starts_by);
    if (before == 0) return null;
    const range = ranges[before - 1];
    assert(range.first <= code);
    assert(range.first <= range.last);
    return if (code <= range.last) range.cid + (code - range.first) else null;
}

fn value_of(bytes: []const u8) u32 {
    assert(bytes.len <= code_bytes_max);
    var value: u32 = 0;
    for (bytes) |byte| value = value << 8 | byte;
    return value;
}

/// Whether `range` starts at or before `code`: true for a sorted list's first ones.
fn starts_by(code: u32, range: CidRange) bool {
    return range.first <= code;
}

/// The CMap a stream embeds (9.7.5.3): its codespace ranges and its CIDs, from `cidrange`
/// and `cidchar`, in `alloc`, the first `ranges.ranges_max` of them, where they overlap
/// each code the last's, and the way it sets its glyphs (`/WMode`). The identity when it
/// names no codespace, set the way it says.
pub fn read(alloc: std.mem.Allocator, data: []const u8) error{OutOfMemory}!Cmap {
    assert(data.len <= lexer.file_size_max);
    var reader: CidReader = .{ .alloc = alloc };
    const writing = try scan(data, &reader);
    if (reader.cmap.spaces_count == 0) {
        var identity: Cmap = .identity;
        identity.writing = writing;
        return identity;
    }
    var cmap = reader.cmap;
    cmap.writing = writing;
    const ranges = reader.ranges.items;
    if (ranges.len > 0) {
        cmap.cids = .{ .ranges = try ranges_mod.disjoint(CidRange, alloc, ranges) };
    }
    assert(cmap.spaces_count <= spaces_max);
    assert(ranges.len <= ranges_mod.ranges_max);
    return cmap;
}

/// What `read` keeps of a CMap's entries as `scan` hands them: its codespaces and its
/// CIDs' ranges, the first `ranges.ranges_max` of them.
const CidReader = struct {
    alloc: std.mem.Allocator,
    cmap: Cmap = .{ .cids = .identity },
    ranges: std.ArrayList(CidRange) = .empty,

    pub fn full(reader: *const CidReader) bool {
        assert(reader.ranges.items.len <= ranges_mod.ranges_max);
        return reader.ranges.items.len == ranges_mod.ranges_max;
    }

    pub fn entry(
        reader: *CidReader,
        section: Section,
        held: []const lexer.Token,
        _: *Lexer,
    ) error{OutOfMemory}!void {
        assert(held.len <= section.entry_tokens());
        assert(!reader.full());
        switch (section) {
            .codespace => reader.cmap.add_space(held[0], held[1]),
            .cid_range => if (range_of(held[0], held[1], held[2])) |range| {
                try reader.ranges.append(reader.alloc, range);
            },
            .cid_char => if (range_of(held[0], held[0], held[1])) |range| {
                try reader.ranges.append(reader.alloc, range);
            },
            .bf_char, .bf_range => {}, // A `ToUnicode` map's characters: no CIDs
            .none => unreachable, // `scan` hands only a section's entries
        }
    }
};

/// The sections of a CMap whose entries are read (9.7.5.3, 9.10.3): its codespace
/// ranges, its CIDs by range and by code, and a `ToUnicode` map's characters by code
/// and by range.
pub const Section = enum {
    none,
    codespace,
    cid_range,
    cid_char,
    bf_char,
    bf_range,

    /// The tokens an entry of the section takes: two codes and a value for a range, a
    /// code and a value for one code, a range's ends for a codespace.
    pub fn entry_tokens(section: Section) u32 {
        assert(section != .none);
        return switch (section) {
            .codespace, .cid_char, .bf_char => 2,
            .cid_range, .bf_range => 3,
            .none => unreachable, // No entries outside a section
        };
    }
};

/// Each entry of the sections of the CMap in `data`, handed whole to `reader` as its
/// tokens (`reader.entry`), until `reader.full()`, `data`'s end or a token that can't
/// be read: a `bfrange` whose destination is an array of strings (9.10.3) handed as its
/// two codes, the lexer just past the array's `[` for `reader` to read the strings
/// from. The way the CMap's last `/WMode` sets its glyphs given back.
pub fn scan(data: []const u8, reader: anytype) error{OutOfMemory}!Writing {
    assert(data.len <= lexer.file_size_max);
    var tokens = Lexer.init(data, 0);
    var section: Section = .none;
    var held: [3]lexer.Token = undefined;
    var count: u32 = 0;
    var writing: Writing = .horizontal;
    var after_wmode = false; // The token before was the name `/WMode`
    // Each turn takes a token, and a stream has no more tokens than bytes
    for (0..data.len) |_| {
        if (reader.full()) break;
        const token = (tokens.next() catch break) orelse break;
        if (after_wmode) writing = writing_of(token);
        after_wmode = token == .name and std.mem.eql(u8, token.name, "WMode");
        if (token == .keyword) {
            section = section_of(token.keyword) orelse section;
            count = 0;
            continue;
        }
        if (section == .none) continue;
        if (section == .bf_range and token == .array_open) {
            if (count == 2) try reader.entry(section, held[0..2], &tokens);
            count = 0;
            continue;
        }
        assert(count < held.len);
        held[count] = token;
        count += 1;
        const needed = section.entry_tokens();
        if (count < needed) continue;
        count = 0;
        try reader.entry(section, held[0..needed], &tokens);
    }
    return writing;
}

/// The way `/WMode`'s value `token` sets a CMap's glyphs: down for 1, else across.
fn writing_of(token: lexer.Token) Writing {
    const bounds: lexer.Bounds = .{ .min = 0, .max = wmode_vertical };
    const wmode = token.int_in(u32, bounds) orelse return .horizontal;
    return if (wmode == wmode_vertical) .vertical else .horizontal;
}

/// The section `keyword` starts or ends; null for any other word, which leaves it.
// Assertions: a lookup of the file's words, each answer valid.
fn section_of(keyword: []const u8) ?Section {
    assert(keyword.len > 0);
    if (std.mem.eql(u8, keyword, "begincodespacerange")) return .codespace;
    if (std.mem.eql(u8, keyword, "begincidrange")) return .cid_range;
    if (std.mem.eql(u8, keyword, "begincidchar")) return .cid_char;
    if (std.mem.eql(u8, keyword, "beginbfchar")) return .bf_char;
    if (std.mem.eql(u8, keyword, "beginbfrange")) return .bf_range;
    if (std.mem.startsWith(u8, keyword, "end")) return .none;
    return null;
}

/// `<first> <last> cid`: codes to CIDs from `cid` on; null for entries that aren't.
fn range_of(first: lexer.Token, last: lexer.Token, cid: lexer.Token) ?CidRange {
    if (first != .hex or last != .hex) return null;
    const low = hex.value(first.hex) orelse return null;
    const high = hex.value(last.hex) orelse return null;
    if (high < low) return null;
    // Its first CID held to those left, so its last is a CID too
    const cid_bounds: lexer.Bounds = .{ .min = 0, .max = std.math.maxInt(u32) - (high - low) };
    const from = cid.int_in(u32, cid_bounds) orelse return null;
    assert(low <= high);
    return .{ .first = low, .last = high, .cid = from };
}

test "an embedded CMap's codespaces split a string into codes of their own lengths" {
    // One byte below 0x81, two from it on, as Shift-JIS has them
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = "begincmap 2 begincodespacerange <00> <80> <8140> <9ffc> endcodespacerange " ++
        "2 begincidrange <20> <7e> 1 <8140> <817e> 633 endcidrange " ++
        "1 begincidchar <8150> 700 endcidchar endcmap";
    const cmap = try read(arena.allocator(), text);
    const bytes = "A\x81\x41\x81\x50";
    const first = cmap.next(bytes).?;
    try std.testing.expectEqual(Code{ .value = 'A', .len = 1 }, first);
    try std.testing.expectEqual(@as(u32, 'A' - 0x20 + 1), cmap.cid(first.value));
    const second = cmap.next(bytes[1..]).?;
    try std.testing.expectEqual(Code{ .value = 0x8141, .len = 2 }, second);
    try std.testing.expectEqual(@as(u32, 634), cmap.cid(second.value));
    try std.testing.expectEqual(@as(u32, 700), cmap.cid(cmap.next(bytes[3..]).?.value));
    try std.testing.expectEqual(@as(u32, 0), cmap.cid(0x9000)); // No range maps it
    // Half a code, which no range holds: read past as the shortest, so nothing stalls
    try std.testing.expectEqual(Code{ .value = 0x81, .len = 1 }, cmap.next("\x81").?);
    try std.testing.expect(cmap.next("") == null);
    // The identity: two bytes a code, each its own CID
    const code = Cmap.identity.next("AB").?;
    try std.testing.expectEqual(@as(u32, 0x4142), Cmap.identity.cid(code.value));
    try std.testing.expectEqual(Writing.horizontal, cmap.writing);
}

test "a CMap's /WMode 1 sets its glyphs down, any other value across" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const down = try read(alloc, "/WMode 1 def begincodespacerange <00> <ff> endcodespacerange");
    try std.testing.expectEqual(Writing.vertical, down.writing);
    try std.testing.expectEqual(1, down.spaces[0].len);
    try std.testing.expectEqual(Writing.vertical, (try read(alloc, "/WMode 1 def")).writing);
    try std.testing.expectEqual(Writing.horizontal, (try read(alloc, "/WMode 7 def")).writing);
    try std.testing.expectEqual(Writing.horizontal, (try read(alloc, "/WMode /x")).writing);
}

test "overlapping CID ranges give each code the last range's that holds it" {
    // A wide range, then a narrow one inside it: once a code past the narrow one was
    // looked for in it alone, the last starting before it, and found in none
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = "begincodespacerange <00> <ff> endcodespacerange " ++
        "2 begincidrange <00> <40> 100 <10> <1f> 500 endcidrange";
    const cmap = try read(arena.allocator(), text);
    try std.testing.expectEqual(@as(u32, 105), cmap.cid(5));
    try std.testing.expectEqual(@as(u32, 505), cmap.cid(0x15));
    try std.testing.expectEqual(@as(u32, 100 + 0x30), cmap.cid(0x30));
}

test "a stored table reads back as written, its layers each code's first to hold it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Shift-JIS's codespaces: one byte below 0x81, two from it on
    const base_text = "begincodespacerange <00> <80> <8140> <9ffc> endcodespacerange " ++
        "2 begincidrange <20> <7e> 1 <8140> <817e> 633 endcidrange";
    const base = try read(alloc, base_text);
    const spaces = base.spaces[0..base.spaces_count];
    const base_bytes = try table_bytes(alloc, spaces, .horizontal, base.cids.ranges);
    // Set down: one code changed, one its base maps given none
    const changes = [_]CidRange{
        .{ .first = 0x8141, .last = 0x8141, .cid = 7887 },
        .{ .first = 0x8142, .last = 0x8142, .cid = 0 },
    };
    const own_bytes = try table_bytes(alloc, spaces, .vertical, &changes);
    const own = stored(own_bytes);
    try std.testing.expectEqual(Writing.vertical, own.writing);
    try std.testing.expectEqualSlices(Space, spaces, own.spaces);
    const table: Table = .{
        .layers = .{ own.ranges, stored(base_bytes).ranges, &.{} },
        .spaces = own.spaces,
        .writing = own.writing,
        .ordering = .japan1,
    };
    const cmap = Cmap.of_table(table);
    try std.testing.expectEqual(Writing.vertical, cmap.writing);
    try std.testing.expectEqual(Code{ .value = 0x8141, .len = 2 }, cmap.next("\x81\x41").?);
    try std.testing.expectEqual(@as(u32, 7887), cmap.cid(0x8141));
    try std.testing.expectEqual(@as(u32, 0), cmap.cid(0x8142));
    try std.testing.expectEqual(@as(u32, 636), cmap.cid(0x8143)); // The base's
    try std.testing.expectEqual(@as(u32, 'A' - 0x20 + 1), cmap.cid('A'));
    try std.testing.expectEqual(@as(u32, 0), cmap.cid(0x9000)); // In none
}
