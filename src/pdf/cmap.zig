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

pub const Cmap = struct {
    spaces: [spaces_max]Space = undefined,
    spaces_count: u32 = 0,
    cids: Cids,

    /// Codes to CIDs: each its own, or by the ranges an embedded CMap gives.
    pub const Cids = union(enum) {
        identity,
        ranges: []const CidRange, // Sorted by `first`
    };

    /// `Identity-H` (and `-V`): two bytes a code, the code its own CID.
    pub const identity: Cmap = identity: {
        var c: Cmap = .{ .cids = .identity };
        c.spaces[0] = .{ .len = 2, .low = @splat(0), .high = @splat(0xff) };
        c.spaces_count = 1;
        break :identity c;
    };

    /// The next code at the start of `bytes`: the shortest that falls in a codespace
    /// range of its length; one no range holds takes the shortest range's length, as
    /// other readers read past it. Null when `bytes` can't hold one.
    pub fn next(c: *const Cmap, bytes: []const u8) ?Code {
        assert(c.spaces_count > 0);
        assert(c.spaces_count <= spaces_max);
        var shortest: u8 = code_bytes_max;
        for (1..code_bytes_max + 1) |n| {
            for (c.spaces[0..c.spaces_count]) |s| {
                if (s.len != n) continue;
                shortest = @min(shortest, s.len);
                if (n > bytes.len) continue;
                if (s.holds(bytes[0..n])) return .{ .value = value_of(bytes[0..n]), .len = s.len };
            }
        }
        if (shortest > bytes.len) return null;
        return .{ .value = value_of(bytes[0..shortest]), .len = shortest };
    }

    /// The CID `code` selects; 0 (`.notdef`) for one no range maps.
    pub fn cid(c: *const Cmap, code: u32) u32 {
        assert(c.spaces_count > 0);
        const ranges = switch (c.cids) {
            .identity => return code,
            .ranges => |r| r,
        };
        // The ranges starting at or before it, the last of them the one that may hold it
        const before = std.sort.partitionPoint(CidRange, ranges, code, starts_by);
        if (before == 0) return 0;
        const r = ranges[before - 1];
        assert(r.first <= code);
        return if (code <= r.last) r.cid + (code - r.first) else 0;
    }

    /// The codespace range `<low> <high>`, when there's room and its ends are of one
    /// length; passed over when not.
    fn add_space(c: *Cmap, low: lexer.Token, high: lexer.Token) void {
        assert(c.spaces_count <= spaces_max);
        defer assert(c.spaces_count <= spaces_max);
        if (c.spaces_count == spaces_max) return;
        if (low != .hex or high != .hex) return;
        var s: Space = .{ .len = 0, .low = undefined, .high = undefined };
        const n = hex.decode(&s.low, low.hex) orelse return;
        if (hex.decode(&s.high, high.hex) != n) return;
        if (n == 0 or n > code_bytes_max) return;
        s.len = @intCast(n);
        c.spaces[c.spaces_count] = s;
        c.spaces_count += 1;
    }

    /// The CMap with its ranges copied into `alloc`, to outlast the page it was read in.
    pub fn copy(c: *const Cmap, alloc: std.mem.Allocator) error{OutOfMemory}!Cmap {
        assert(c.spaces_count > 0);
        var kept = c.*;
        switch (c.cids) {
            .identity => {},
            .ranges => |r| kept.cids = .{ .ranges = try alloc.dupe(CidRange, r) },
        }
        assert(kept.spaces_count == c.spaces_count);
        return kept;
    }
};

/// A codespace range: codes of `len` bytes, each byte within the range's own (9.7.6.2).
const Space = struct {
    len: u8,
    low: [code_bytes_max]u8,
    high: [code_bytes_max]u8,

    fn holds(s: Space, bytes: []const u8) bool {
        assert(bytes.len == s.len);
        for (bytes, s.low[0..s.len], s.high[0..s.len]) |b, lo, hi| {
            if (b < lo or b > hi) return false;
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
    pub fn part(r: CidRange, first: u32, last: u32) CidRange {
        assert(r.first <= first);
        assert(last <= r.last);
        return .{ .first = first, .last = last, .cid = r.cid + (first - r.first) };
    }
};

fn value_of(bytes: []const u8) u32 {
    assert(bytes.len <= code_bytes_max);
    var v: u32 = 0;
    for (bytes) |b| v = v << 8 | b;
    return v;
}

/// Whether range `r` starts at or before `code`: true for a sorted list's first ones.
fn starts_by(code: u32, r: CidRange) bool {
    return r.first <= code;
}

/// The CMap a stream embeds (9.7.5.3): its codespace ranges and its CIDs, from `cidrange`
/// and `cidchar`, in `alloc`, the first `ranges.ranges_max` of them, where they overlap
/// each code the last's. The identity when it names no codespace.
pub fn read(alloc: std.mem.Allocator, data: []const u8) error{OutOfMemory}!Cmap {
    assert(data.len <= lexer.file_size_max);
    var c: Cmap = .{ .cids = .identity };
    var ranges: std.ArrayList(CidRange) = .empty;
    var l = Lexer.init(data, 0);
    var mode: Mode = .none;
    var held: [3]lexer.Token = undefined;
    var count: u32 = 0;
    // Each turn takes a token, and a stream has no more tokens than bytes
    for (0..data.len) |_| {
        if (ranges.items.len == ranges_mod.ranges_max) break;
        const token = (l.next() catch break) orelse break;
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
            .space => c.add_space(held[0], held[1]),
            .range => if (range_of(held[0], held[1], held[2])) |r| try ranges.append(alloc, r),
            .char => if (range_of(held[0], held[0], held[1])) |r| try ranges.append(alloc, r),
        }
    }
    if (c.spaces_count == 0) return .identity;
    if (ranges.items.len > 0) {
        c.cids = .{ .ranges = try ranges_mod.disjoint(CidRange, alloc, ranges.items) };
    }
    assert(c.spaces_count <= spaces_max);
    assert(ranges.items.len <= ranges_mod.ranges_max);
    return c;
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
    const lo = hex.value(first.hex) orelse return null;
    const hi = hex.value(last.hex) orelse return null;
    if (hi < lo) return null;
    // Its first CID held to those left, so its last is a CID too
    const cid_bounds: lexer.Bounds = .{ .min = 0, .max = std.math.maxInt(u32) - (hi - lo) };
    const from = cid.int_in(u32, cid_bounds) orelse return null;
    assert(lo <= hi);
    return .{ .first = lo, .last = hi, .cid = from };
}

test "an embedded CMap's codespaces split a string into codes of their own lengths" {
    // One byte below 0x81, two from it on, as Shift-JIS has them
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = "begincmap 2 begincodespacerange <00> <80> <8140> <9ffc> endcodespacerange " ++
        "2 begincidrange <20> <7e> 1 <8140> <817e> 633 endcidrange " ++
        "1 begincidchar <8150> 700 endcidchar endcmap";
    const c = try read(arena.allocator(), text);
    const s = "A\x81\x41\x81\x50";
    const first = c.next(s).?;
    try std.testing.expectEqual(Code{ .value = 'A', .len = 1 }, first);
    try std.testing.expectEqual(@as(u32, 'A' - 0x20 + 1), c.cid(first.value));
    const second = c.next(s[1..]).?;
    try std.testing.expectEqual(Code{ .value = 0x8141, .len = 2 }, second);
    try std.testing.expectEqual(@as(u32, 634), c.cid(second.value));
    try std.testing.expectEqual(@as(u32, 700), c.cid(c.next(s[3..]).?.value));
    try std.testing.expectEqual(@as(u32, 0), c.cid(0x9000)); // No range maps it
    // Half a code, which no range holds: read past as the shortest, so nothing stalls
    try std.testing.expectEqual(Code{ .value = 0x81, .len = 1 }, c.next("\x81").?);
    try std.testing.expect(c.next("") == null);
    // The identity: two bytes a code, each its own CID
    const ab = Cmap.identity.next("AB").?;
    try std.testing.expectEqual(@as(u32, 0x4142), Cmap.identity.cid(ab.value));
}

test "overlapping CID ranges give each code the last range's that holds it" {
    // A wide range, then a narrow one inside it: once a code past the narrow one was
    // looked for in it alone, the last starting before it, and found in none
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = "begincodespacerange <00> <ff> endcodespacerange " ++
        "2 begincidrange <00> <40> 100 <10> <1f> 500 endcidrange";
    const c = try read(arena.allocator(), text);
    try std.testing.expectEqual(@as(u32, 105), c.cid(5));
    try std.testing.expectEqual(@as(u32, 505), c.cid(0x15));
    try std.testing.expectEqual(@as(u32, 100 + 0x30), c.cid(0x30));
}
