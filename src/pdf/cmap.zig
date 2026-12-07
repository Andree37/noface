//! A composite font's encoding CMap (ISO 32000-1, 9.7.5 and 9.7.6): how a string's bytes
//! split into codes, by its codespace ranges, each code from one to four bytes, and the
//! CID each code selects. `Identity-H` and `-V` are two bytes a code, each its own CID;
//! a CMap the file embeds gives its own. The predefined CJK CMaps by name need Adobe's
//! tables, which noface doesn't carry: they're read as the identity, as before them.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const hex = @import("hex.zig");
const ranges_mod = @import("ranges.zig");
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

    /// Codes to CIDs: each its own, or by the ranges an embedded CMap gives.
    pub const Cids = union(enum) {
        identity,
        ranges: []const CidRange, // Sorted by `first`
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

    /// The CID `code` selects; 0 (`.notdef`) for one no range maps.
    pub fn cid(cmap: *const Cmap, code: u32) u32 {
        assert(cmap.spaces_count > 0);
        const ranges = switch (cmap.cids) {
            .identity => return code,
            .ranges => |sorted| sorted,
        };
        // The ranges starting at or before it, the last of them the one that may hold it
        const before = std.sort.partitionPoint(CidRange, ranges, code, starts_by);
        if (before == 0) return 0;
        const range = ranges[before - 1];
        assert(range.first <= code);
        return if (code <= range.last) range.cid + (code - range.first) else 0;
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
            .identity => {},
            .ranges => |ranges| kept.cids = .{ .ranges = try alloc.dupe(CidRange, ranges) },
        }
        assert(kept.spaces_count == cmap.spaces_count);
        return kept;
    }
};

/// A codespace range: codes of `len` bytes, each byte within the range's own (9.7.6.2).
const Space = struct {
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

/// Codes `first` to `last` selecting CIDs from `cid` on.
pub const CidRange = struct {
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
    var cmap: Cmap = .{ .cids = .identity };
    var ranges: std.ArrayList(CidRange) = .empty;
    var tokens = Lexer.init(data, 0);
    var mode: Mode = .none;
    var held: [3]lexer.Token = undefined;
    var count: u32 = 0;
    var after_wmode = false; // The token before was the name `/WMode`
    // Each turn takes a token, and a stream has no more tokens than bytes
    for (0..data.len) |_| {
        if (ranges.items.len == ranges_mod.ranges_max) break;
        const token = (tokens.next() catch break) orelse break;
        if (after_wmode) cmap.writing = writing_of(token);
        after_wmode = token == .name and std.mem.eql(u8, token.name, "WMode");
        if (token == .keyword) {
            mode = mode_of(token.keyword) orelse mode;
            count = 0;
            continue;
        }
        if (mode == .none) continue;
        held[count] = token;
        count += 1;
        const needed: u32 = if (mode == .range) 3 else 2;
        if (count < needed) continue;
        count = 0;
        switch (mode) {
            .none => unreachable, // Passed over above
            .space => cmap.add_space(held[0], held[1]),
            .range => if (range_of(held[0], held[1], held[2])) |range| {
                try ranges.append(alloc, range);
            },
            .char => if (range_of(held[0], held[0], held[1])) |range| {
                try ranges.append(alloc, range);
            },
        }
    }
    if (cmap.spaces_count == 0) {
        var identity: Cmap = .identity;
        identity.writing = cmap.writing;
        return identity;
    }
    if (ranges.items.len > 0) {
        cmap.cids = .{ .ranges = try ranges_mod.disjoint(CidRange, alloc, ranges.items) };
    }
    assert(cmap.spaces_count <= spaces_max);
    assert(ranges.items.len <= ranges_mod.ranges_max);
    return cmap;
}

/// The way `/WMode`'s value `token` sets a CMap's glyphs: down for 1, else across.
fn writing_of(token: lexer.Token) Writing {
    const bounds: lexer.Bounds = .{ .min = 0, .max = wmode_vertical };
    const wmode = token.int_in(u32, bounds) orelse return .horizontal;
    return if (wmode == wmode_vertical) .vertical else .horizontal;
}

/// What a CMap's entries are, by the section they're in.
const Mode = enum { none, space, range, char };

/// The section `keyword` starts or ends; null for any other word, which leaves it.
// Assertions: a lookup of the file's words, each answer valid.
fn mode_of(keyword: []const u8) ?Mode {
    assert(keyword.len > 0);
    if (std.mem.eql(u8, keyword, "begincodespacerange")) return .space;
    if (std.mem.eql(u8, keyword, "begincidrange")) return .range;
    if (std.mem.eql(u8, keyword, "begincidchar")) return .char;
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
