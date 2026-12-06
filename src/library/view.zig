//! Looking through the library's index (index.zig): every book's id sorted in memory,
//! 8 bytes a book, by the same comparisons `model/catalog.zig` sorts a list with; then,
//! beside each, how many of the books up to it the filter and search let through, so
//! the page shown is found by halves. The rest (the book to continue, a series' next,
//! the totals for the stats) are each one pass over the records.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("../model/catalog.zig");
const memory = @import("../base/memory.zig");
const index = @import("index.zig");
const builder = @import("builder.zig");

const Item = index.Item;

/// What the library uses beside its books read back, taken once at startup: an item for
/// every book it can hold, and the buffers a build writes through. One library uses
/// them at a time.
pub const Shared = struct {
    items: []Item,
    buffers: builder.Buffers,
    in_use: bool = false,

    /// What `init` takes, at most, its blocks rounded up to whole units of the region.
    pub const bytes_max: u64 = @as(u64, index.books_max) * @sizeOf(Item) +
        builder.Buffers.bytes_max + memory.unit_bytes;

    pub fn init(s: *Shared, budget: *memory.Budget) !void {
        s.* = .{
            .items = try budget.untouched(Item, index.books_max),
            .buffers = try builder.Buffers.init(budget),
        };
        assert(s.items.len == index.books_max);
        assert(!s.in_use);
    }
};

/// What a filter and a search let through.
pub const Look = struct {
    filter: catalog.Filter,
    words: []const u8, // Empty: no search
};

/// The books of `ix` in `part` (listed, or hidden) in `items`, sorted by `order`: as
/// many of them as there are.
pub fn sort(
    ix: *const index.Index,
    items: []Item,
    order: catalog.Order,
    part: index.Part,
) []Item {
    const ids = ix.header.ids(part);
    assert(items.len >= ids.len);
    const sorted = items[0..ids.len];
    for (sorted, 0..) |*item, i| {
        item.* = .{ .id = ids.first + @as(u32, @intCast(i)), .key = 0 };
    }
    catalog.sort_by(Item, sorted, order, Books{ .ix = ix, .order = order });
    assert(sorted.len == ids.len);
    return sorted;
}

/// The books of an index, for `catalog.sort_by`: by their numbers first, which needn't
/// find their texts, and whole only where those don't tell. Recently, an item's key is
/// when its book was last read; by date added, when it was added: each seconds since
/// 1970, which a u32 holds till 2106 (`catalog.series_last_max`), so comparing two
/// reads no record. By series, it's when its series was last read; by author, where its
/// author's surname is in their name: its start, then its length, 16 bits each.
const Books = struct {
    ix: *const index.Index,
    order: catalog.Order,

    pub fn entry(b: Books, item: Item) catalog.Entry {
        assert(item.id < b.ix.header.records());
        var e = b.ix.entry(item.id);
        switch (b.order) {
            .series => if (e.series) |*s| {
                s.last = item.key;
            },
            .author => e.surname = e.author[item.key >> 16 ..][0 .. item.key & 0xffff],
            // The key's numbers, compared before the entry is found
            .recent, .progress, .title, .added => {},
        }
        if (b.order == .author) assert(e.surname.len <= e.author.len);
        return e;
    }

    /// What book `item` is compared by first, only what the order compares filled: from
    /// its key (`set_numbers`), or its record.
    pub fn numbers(b: Books, item: Item) catalog.Numbers {
        assert(b.order.numbers_first()); // Asked only in an order that goes by them
        assert(item.id < b.ix.header.records());
        return switch (b.order) {
            .recent => .{ .last_read = item.key, .added = 0, .stage = 0, .percent = 0 },
            .added => .{ .last_read = 0, .added = item.key, .stage = 0, .percent = 0 },
            .progress => .of(b.ix.numbers(item.id)),
            .title, .author, .series => unreachable, // Asserted above
        };
    }

    /// Book `item`'s key set to the number its order compares first, when one fits it.
    pub fn set_numbers(b: Books, item: *Item) void {
        assert(b.order.numbers_first());
        const max = catalog.series_last_max;
        const of_book: catalog.Numbers = .of(b.ix.numbers(item.id));
        item.key = switch (b.order) {
            .recent => @intCast(@min(of_book.last_read, max)),
            .added => @intCast(@min(of_book.added, max)),
            .progress => 0, // Its record read as it's compared: more than a key holds
            .title, .author, .series => unreachable, // Asserted above
        };
        if (b.order == .recent) assert(item.key <= of_book.last_read);
    }

    pub fn set_surname(b: Books, item: *Item) void {
        assert(b.order == .author);
        const author = b.ix.entry(item.id).author;
        const surname = catalog.surname(author);
        const start = @intFromPtr(surname.ptr) - @intFromPtr(author.ptr);
        comptime assert(index.text_bytes_max <= std.math.maxInt(u16));
        assert(start + surname.len <= author.len); // A part of the name
        item.key = @intCast(start << 16 | surname.len);
    }

    pub fn set_series_last(_: Books, item: *Item, last: u64) void {
        comptime assert(catalog.series_last_max == std.math.maxInt(u32));
        item.key = @intCast(last); // At most `series_last_max`, as sort_by gives it
    }
};

/// Sets each item's key to how many of the books up to it `look` lets through, but
/// `leave_out`: how many in all. `sorted` is a part's books, as `sort` gave them.
pub fn count_through(
    ix: *const index.Index,
    sorted: []Item,
    look: Look,
    leave_out: ?u32,
) u32 {
    assert(sorted.len <= ix.header.records());
    var through: u32 = 0;
    for (sorted) |*item| {
        const e = ix.entry(item.id);
        if (item.id != leave_out and catalog.lets_through(e, look.filter, look.words)) {
            through += 1;
        }
        item.key = through;
    }
    assert(through <= sorted.len);
    return through;
}

/// The ids of the books let through from the `first`th to before the `end`th, in order,
/// into `ids`: how many. `sorted` holds their counts, as `count_through` set them.
pub fn page(sorted: []const Item, first: u32, end: u32, ids: []u32) u32 {
    assert(first <= end);
    assert(end - first <= ids.len);
    // The first book let through after `first` others: its count is `first + 1`
    var at = std.sort.lowerBound(Item, sorted, first + 1, struct {
        fn order(through: u32, item: Item) std.math.Order {
            return std.math.order(through, item.key);
        }
    }.order);
    var filled: u32 = 0;
    var before: u32 = first;
    for (sorted[at..]) |item| {
        if (filled == end - first) break;
        at += 1;
        if (item.key == before) continue; // Not let through: its count is the last one's
        assert(item.key == before + 1);
        ids[filled] = item.id;
        filled += 1;
        before = item.key;
    }
    assert(filled <= end - first);
    return filled;
}

/// The books of an index by id, for the catalog's rules that look through books.
pub const ById = struct {
    ix: *const index.Index,

    pub fn count(b: ById) u32 {
        return b.ix.header.count;
    }

    pub fn at(b: ById, id: u32) catalog.Entry {
        return b.ix.entry(id);
    }
};

/// The ids of the first `ids.len` books of `sorted` whose title, author or series has
/// `words`: how many there are, up to one more than fit.
pub fn first_matches(
    ix: *const index.Index,
    sorted: []const Item,
    words: []const u8,
    ids: []u32,
) u32 {
    assert(words.len > 0);
    assert(ids.len > 0);
    var found: u32 = 0;
    for (sorted) |item| {
        if (!catalog.matches_query(ix.entry(item.id), words)) continue;
        if (found == ids.len) return found + 1; // More than fit
        ids[found] = item.id;
        found += 1;
    }
    assert(found <= ids.len);
    return found;
}

/// What the stats screen counts of the library, in one pass over the records.
pub const Totals = struct {
    books: u32 = 0,
    finished: u32 = 0,
    in_progress: u32 = 0,
    finished_this_year: u32 = 0,
    seconds_this_year: u64 = 0,
};

/// The library's totals; "this year" is from `year_start`, a day as the journal counts
/// them, by `day_of`.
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
        t.seconds_this_year += e.seconds_read;
    }
    assert(t.books == ix.header.count);
    assert(t.finished + t.in_progress <= t.books);
    return t;
}
