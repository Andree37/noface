//! Looking through the library's index (index.zig): the ids of the books a filter and a search
//! let through, sorted by `model/catalog.zig`'s keys (sorter.zig) and found by rank. Ids are in
//! order by title, which every other order goes by between books alike in it.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("../model/catalog.zig");
const Key = @import("../model/sort_key.zig").Key;
const memory = @import("../base/memory.zig");
const index = @import("index.zig");
const builder = @import("builder.zig");
const sorter = @import("sorter.zig");

/// A book in an arrangement, at most: its order's key, and its id.
pub const element_bytes_max = sorter.element_bytes(Key.bytes_max, @sizeOf(u32));

/// What the library uses beside its books read back, taken once at startup and used by one
/// library at a time: memory to sort books in, however many, and a build's buffers.
pub const Shared = struct {
    /// A build's two. Between builds, the first is the library's arrangement's, and the second
    /// a search's.
    arenas: builder.Arenas,
    buffers: builder.Buffers,
    in_use: bool = false,

    const arena_bytes: u32 = 16 << 20;

    /// What `init` takes, at most, its blocks rounded up to whole units of the region.
    pub const bytes_max: u64 = 2 * (arena_bytes + memory.unit_bytes) + builder.Buffers.bytes_max;

    pub fn init(s: *Shared, budget: *memory.Budget) !void {
        s.* = .{ .arenas = undefined, .buffers = try builder.Buffers.init(budget) };
        for (&s.arenas) |*arena| {
            const words = try budget.untouched(u32, arena_bytes / @sizeOf(u32));
            arena.* = std.mem.sliceAsBytes(words);
            assert(arena.len == arena_bytes);
        }
        assert(!s.in_use);
    }
};

/// Sorts into `s`, empty, the ids of the books of `ix` in `part` that `through` lets through, but
/// `leave_out`: each then found by its rank in `order`.
pub fn arrange(
    s: *sorter.Sorter,
    ix: *const index.Index,
    part: index.Part,
    order: catalog.Order,
    through: catalog.Through,
    leave_out: ?u32,
) sorter.Error!void {
    assert(s.pushed == 0);
    const books: InPart = .{ .ix = ix, .part = part };
    var run: catalog.SeriesRun = .{ .end = 0, .last = 0 };
    for (0..books.count()) |i| {
        const place: u32 = @intCast(i);
        if (order == .series and place == run.end) run = catalog.series_run(books, place);
        const id = books.id(place);
        var e = books.at(place);
        if (id == leave_out or !catalog.lets_through(e, through)) continue;
        if (e.series) |*series| series.last = run.last;
        var key: Key = .{};
        catalog.add_order(&key, order, &e);
        try s.push(key.bytes(), std.mem.asBytes(&id));
    }
    try s.finish();
    try s.rank();
    assert(s.pushed <= books.count());
}

/// The ids of the books ranked from `first` to before `end` in `s`, as `arrange` left it, into
/// `ids`: fewer when a run file can't be read.
pub fn page(s: *sorter.Sorter, first: u32, end: u32, ids: []u32) []const u32 {
    assert(first <= end);
    assert(end <= s.pushed);
    assert(end - first <= ids.len);
    for (ids[0 .. end - first], first..) |*id, rank| {
        id.* = s.at(u32, @intCast(rank)) catch return ids[0 .. rank - first];
    }
    return ids[0 .. end - first];
}

/// The books of one part of an index, by their place in it, the first 0: for the catalog's
/// rules that look through books, one part alone, and give back a place.
pub const InPart = struct {
    ix: *const index.Index,
    part: index.Part,

    pub fn count(b: InPart) u32 {
        return b.ix.header.ids(b.part).len;
    }

    pub fn at(b: InPart, place: u32) catalog.Entry {
        return b.ix.entry(b.id(place));
    }

    pub fn id(b: InPart, place: u32) u32 {
        assert(place < b.count());
        const ids = b.ix.header.ids(b.part);
        assert(ids.first + place < b.ix.header.records());
        return ids.first + place;
    }
};

/// What the stats screen counts of the library, in one pass over the records.
pub const Totals = struct {
    books: u32 = 0,
    finished: u32 = 0,
    in_progress: u32 = 0,
    finished_this_year: u32 = 0,
    seconds_this_year: u64 = 0,
};

/// The library's totals; "this year" is from `year_start`, a day as `day_of` gives one.
pub fn totals(
    ix: *const index.Index,
    year_start: i32,
    utc_offset: i64,
    comptime day_of: fn (u64, i64) i32,
) Totals {
    var t: Totals = .{};
    for (0..ix.header.count) |i| {
        const e = ix.entry(@intCast(i));
        t.books += 1;
        if (e.is_read()) t.finished += 1;
        if (e.in_progress()) t.in_progress += 1;
        if (e.last == 0 or day_of(e.last, utc_offset) < year_start) continue;
        if (e.is_read()) t.finished_this_year += 1;
        t.seconds_this_year +|= e.seconds_read;
    }
    assert(t.books == ix.header.count);
    assert(t.finished + t.in_progress <= t.books);
    return t;
}
