//! The Kindle's book catalog, as the family's catalog (platform/contracts.zig
//! `Catalog`): exported by `noface-launch export` into library.tsv, and read back a
//! line at a time into the library model.
//!
//! The catalog is outside data: a row it can't read is skipped or read as empty, never
//! asserted.
const std = @import("std");
const assert = std.debug.assert;
const paths = @import("paths.zig");
const library = @import("../model/catalog.zig");
const process = @import("../sys/process.zig");
const os = @import("../sys/os.zig");
const file = @import("../sys/file.zig");
const catalog_export = @import("catalog_export.zig");
const kfx = @import("kfx.zig");

const read_state_finished = 2; // Kindle's own "finished" mark

const percent_max = 100;

/// Its list names books in Amazon's cloud too, which the store downloads.
pub const lists_cloud: bool = true;

/// Amazon's catalog, and the log its changes go to first: either changing says the
/// list may be out of date.
pub const watched: []const [:0]const u8 = &.{ paths.catalog, paths.catalog ++ "-wal" };

/// Writes the book list from the catalog, as the launcher does before noface starts.
pub const export_now = catalog_export.run;

/// Whether a book being downloaded is whole: the catalog's flag can stay set long after
/// a download ended, so the file decides, by its kind: a KFX book pointing past its own
/// end is partial; a PDF the store sent is whole once its file ends with `%%EOF`, which
/// a PDF's last line is (ISO 32000-1, 7.5.5), within the last kilobyte readers look in.
pub fn downloaded(book: [:0]const u8) bool {
    if (book.len == 0) return false;
    const data = file.map(book) catch return false;
    defer file.unmap(data);
    if (std.ascii.endsWithIgnoreCase(book, ".pdf")) {
        const end = data[data.len - @min(data.len, pdf_end_bytes) ..];
        assert(end.len <= pdf_end_bytes);
        assert(end.len > 0); // A mapped file holds a byte at least
        return std.mem.indexOf(u8, end, "%%EOF") != null;
    }
    return kfx.is_complete(data);
}

/// How far from a PDF's end its `%%EOF` is looked for, as readers look.
const pdf_end_bytes = 1024;

/// Converted filenames look like "Title -- Author -- Year -- junk".
pub fn clean_title(raw: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, raw, " -- ") orelse raw.len;
    const result = std.mem.trim(u8, raw[0..end], " ");
    assert(result.len <= raw.len);
    return result;
}

/// Rebuilds library.tsv from the catalog, by the launcher.
pub fn refresh() void {
    // By the launcher, which writes it the same way before noface starts
    // (src/kindle/catalog_export.zig).
    comptime assert(std.mem.endsWith(u8, paths.launcher, "/noface-launch"));
    comptime assert(paths.launcher[0] == '/');
    const argv = [_:null]?[*:0]const u8{ paths.launcher, "export" };
    var out: [16]u8 = undefined;
    // It prints nothing worth reading: library.tsv is what it makes. Given time past
    // its own limit, so it's never stopped before removing its copy of the catalog
    const grace_ms = 5_000;
    const deadline = os.now_us() + (catalog_export.time_max_ms + grace_ms) * std.time.us_per_ms;
    // Ignored: the export says how it went in the file it leaves
    _ = process.run_until(&argv, &out, deadline);
}

/// Filename conversion turned ":" into "_", and some titles carry a series prefix
/// like "[Bobiverse 01] \u{2022} We Are Legion".
// Assertions: it cleans a title from the Kindle's catalog, which is outside data.
pub fn fix_title(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    var title = clean_title(raw);
    const bullet = "\u{2022} ";
    if (title.len > 0 and title[0] == '[') {
        if (std.mem.indexOf(u8, title, bullet)) |at| title = title[at + bullet.len ..];
    }
    var out: std.ArrayList(u8) = .empty;
    var rest = title;
    // Bounded: every step takes at least a byte off what's left.
    while (rest.len > 0) {
        if (std.mem.startsWith(u8, rest, " _ ")) {
            try out.appendSlice(alloc, ": ");
            rest = rest[3..];
        } else if (std.mem.startsWith(u8, rest, "_ ")) {
            try out.appendSlice(alloc, ": ");
            rest = rest[2..];
        } else {
            try out.append(alloc, rest[0]);
            rest = rest[1..];
        }
    }
    // A colon is never longer than what it replaces.
    assert(out.items.len <= title.len);
    const result = std.mem.trimEnd(u8, out.items, "_ ");
    return result;
}

/// What a row's book is called: the catalog's title, cleaned (`fix_title`); where that
/// leaves nothing, its file's name, as a book noface's walk finds is named when it gives
/// no title (`library.file_name`); for a book in the cloud, without a file, the store's
/// key. Empty only for a row that gives none of them. Its texts in `alloc`.
fn title_of(
    alloc: std.mem.Allocator,
    raw: []const u8,
    name: library.FileName,
    key: []const u8,
) error{OutOfMemory}![]const u8 {
    const fixed = try fix_title(alloc, raw);
    if (fixed.len > 0) return fixed;
    if (name.title.len > 0) {
        const from_name = name.title_into(try alloc.alloc(u8, name.title.len));
        assert(from_name.len > 0); // `title_into` keeps a title
        return from_name;
    }
    const from_key = try alloc.dupe(u8, key);
    assert(from_key.len == key.len);
    return from_key;
}

/// Authors can repeat as "Liu, Cixin [Liu, Cixin]".
pub fn clean_author(raw: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, raw, " [") orelse raw.len;
    const result = std.mem.trim(u8, raw[0..end], " ");
    assert(result.len <= raw.len);
    return result;
}

pub fn parse(alloc: std.mem.Allocator, data: []const u8) error{OutOfMemory}![]library.Entry {
    const entries = try library.parse_list(alloc, data, parse_row);
    for (entries) |entry| assert(entry.percent <= percent_max);
    for (entries) |entry| assert(entry.title.len > 0); // Its file's name at least
    return entries;
}

/// The latest date a row's date columns hold, in seconds since 1970, as the export
/// writes them (catalog_export.zig `query`): what a u32 holds, till 2106, as the
/// library's record keeps them (library/index.zig `Record.outside_last`). A number past
/// it is a date in milliseconds, which would sort as a date thousands of years on, or
/// none at all: read as none.
const date_s_max: u64 = std.math.maxInt(u32);

/// A date column, in seconds: none (0) for one that isn't a number, or isn't seconds.
fn seconds(text: []const u8) u64 {
    const number = std.fmt.parseInt(u64, text, 10) catch return 0;
    const date_s = if (number <= date_s_max) number else 0;
    assert(date_s <= date_s_max);
    return date_s;
}

/// Amazon's latest place, from any device, from its columns: its short position and its
/// time in milliseconds. None in a list from before the columns.
fn outside_place(short_text: []const u8, ms_text: []const u8) ?library.OutsidePlace {
    const short = std.fmt.parseInt(u32, short_text, 10) catch return null;
    const ms = std.fmt.parseInt(u64, ms_text, 10) catch 0;
    const whole_s = ms / std.time.ms_per_s;
    // Past any date in seconds: not a date this column holds, so none
    const last = if (whole_s <= date_s_max) whole_s else 0;
    assert(last <= date_s_max);
    assert(last == 0 or last == whole_s); // Its seconds, or none
    return .{ .short = short, .last = last };
}

/// One book's row: its fields, tab separated. Null for a row that names no book.
pub fn parse_row(alloc: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?library.Entry {
    assert(line.len > 0);
    assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    var fields = std.mem.splitScalar(u8, line, '\t');
    const book_path = fields.next() orelse return null;
    const title = fields.next() orelse return null;
    const author = fields.next() orelse return null;
    // A percent that isn't a number counts as none, as one that isn't there does
    const percent_read = std.fmt.parseFloat(f32, fields.next() orelse "0") catch 0;
    const percent = if (std.math.isFinite(percent_read)) percent_read else 0;
    const last = seconds(fields.next() orelse "0");
    const read_state = std.fmt.parseInt(u32, fields.next() orelse "0", 10) catch 0;
    const thumbnail = fields.next() orelse "";
    const added = seconds(fields.next() orelse "0");
    const availability_code = std.fmt.parseInt(u32, fields.next() orelse "0", 10) catch 0;
    const availability: library.Availability = switch (availability_code) {
        1 => .cloud,
        2 => .downloading,
        else => .local,
    };
    const key = fields.next() orelse "";
    const kind = fields.next() orelse "";
    const guid = fields.next() orelse "";
    // A list from before the column, or a flag that isn't one, counts as bought or sent
    const sideloaded = std.mem.eql(u8, fields.next() orelse "0", "1");
    const outside = outside_place(fields.next() orelse "", fields.next() orelse "");
    if (book_path.len == 0 and availability == .local) return null;
    // A book in the cloud the store has no key for can be neither downloaded nor opened:
    // not listed, as a book on the Kindle without a path isn't
    if (availability == .cloud and key.len == 0) return null;
    // The export lists only KFX files and cloud books, so never an EPUB; one that came
    // anyway is left to the library's own walk of the folder, which lists every EPUB
    if (std.ascii.endsWithIgnoreCase(book_path, ".epub")) return null;
    const owned_path = try alloc.dupeSentinel(u8, book_path, 0);
    // From the copy: its name borrows the path it's read from
    const name = library.file_name(owned_path);
    const named = try title_of(alloc, title, name, key);
    if (named.len == 0) return null; // Nothing to call it by: no book it names
    const percent_whole: u32 = @intFromFloat(std.math.clamp(percent, 0, percent_max));
    return .{
        .path = owned_path,
        .title = named,
        // Every text copied into `alloc`: none borrows `line`, which the next is read into
        .author = try alloc.dupe(u8, clean_author(author)),
        .percent = percent_whole,
        .last = last,
        // The Kindle's own mark, which marking as unread clears.
        .finished = read_state == read_state_finished,
        .device_percent = percent_whole,
        .device_last = last,
        .thumbnail = if (thumbnail.len > 0) try alloc.dupeSentinel(u8, thumbnail, 0) else null,
        // The device's own picture, kept where it says, or none
        .cover = if (thumbnail.len > 0) .saved else .none,
        .added = added,
        .availability = availability,
        .key = try alloc.dupe(u8, key),
        .kind = try alloc.dupe(u8, kind),
        .guid = try alloc.dupe(u8, guid),
        .sideloaded = sideloaded,
        .outside = outside,
        .series = name.series,
    };
}

test "a book coming down is listed without a key of the store's, one in the cloud isn't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const coming = "/mnt/us/documents/A.kfx\tA\tB\t0\t0\t0\t\t0\t2\t\t\tCR!A\t0\t\t";
    const row = (try parse_row(alloc, coming)).?;
    try std.testing.expectEqual(library.Availability.downloading, row.availability);
    try std.testing.expect(!row.in_store());
    const cloud = "\tA\tB\t0\t0\t0\t\t0\t1\t\t\tCR!A\t0\t\t";
    try std.testing.expectEqual(@as(?library.Entry, null), try parse_row(alloc, cloud));
}

test "titles lose filename junk" {
    const title = clean_title("Snow Crash -- Stephenson, Neal -- 2010");
    try std.testing.expectEqualStrings("Snow Crash", title);
    const plain = "Prisoners of Geography";
    try std.testing.expectEqualStrings(plain, clean_title(plain));
}

test "authors lose repeated names" {
    try std.testing.expectEqualStrings("Liu, Cixin", clean_author("Liu, Cixin [Liu, Cixin]"));
}

test "rows parse and library.sort newest first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Both read: the one read last comes first
    const data = "/a.kfx\tOld -- x\tA\t12.7\t100\n/b.kfx\tNew\tB\t3\t200\n\n";
    const rows = try parse(arena.allocator(), data);
    library.sort(rows, .recent);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("New", rows[0].title);
    try std.testing.expectEqual(@as(u32, 12), rows[1].percent);
    try std.testing.expectEqualStrings("Old", rows[1].title);
}

test "read is the device's finished mark, never how far in a book is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = "/a\tA\tx\t99.1\t1\t1\n/b\tB\tx\t40\t1\t2\n" ++
        "/c\tC\tx\t40\t1\t1\n/d\tD\tx\t0\t1\t0\n";
    const rows = try parse(arena.allocator(), data);
    try std.testing.expect(!rows[0].is_read()); // At its end, not marked
    try std.testing.expect(rows[0].in_progress());
    try std.testing.expect(rows[1].is_read()); // Marked, partway in
    rows[1].percent = 3; // Read again from the start: still marked
    try std.testing.expect(rows[1].is_read());
    try std.testing.expect(!rows[2].is_read());
    try std.testing.expect(rows[2].in_progress());
    try std.testing.expect(!rows[3].in_progress());
}

test "cloud books list without a path and never lead; one with no key isn't listed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = "\tCloud\tx\t50\t9\t0\t\t1\t1\tKEY\tPDOC\n/b\tHere\tx\t20\t1\t0\t\t1\t0\n" ++
        "/c\tGetting\tx\t0\t2\t0\t\t1\t2\n\tNoPath\tx\t0\t2\t0\t\t1\t0\n" ++
        "\tNoKey\tx\t0\t2\t0\t\t1\t1\n";
    const rows = try parse(arena.allocator(), data);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqual(library.Availability.cloud, rows[0].availability);
    try std.testing.expectEqual(library.Availability.downloading, rows[2].availability);
    const listed: library.InList = .{ .entries = rows };
    try std.testing.expectEqual(@as(u32, 1), library.pick_hero(listed).?);
}

test "a series place or percent that isn't a number counts as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = "/d/A -- x -- Saga #nan.kfx\tA\tx\tnan\t1\n" ++
        "/d/B -- x -- Saga #inf.kfx\tB\tx\tinf\t1\n" ++
        "/d/C -- x -- Saga #2.kfx\tC\tx\t-inf\t1\n";
    const rows = try parse(arena.allocator(), data);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    for (rows) |row| {
        if (row.series) |series| try std.testing.expect(std.math.isFinite(series.index));
        try std.testing.expectEqual(@as(u32, 0), row.percent);
    }
    try std.testing.expect(rows[0].series == null);
    try std.testing.expect(rows[1].series == null);
    try std.testing.expectEqual(@as(f32, 2), rows[2].series.?.index);
    for ([_]library.Order{ .title, .author, .series }) |order| library.sort(rows, order);
}

test "Amazon's latest place is read with its time in seconds, and none when it's not there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const columns = "\tB0\tEBOK\tg\t0";
    const data = "/a.kfx\tA\tx\t10\t1\t0\t\t1\t0" ++ columns ++ "\t4321\t1800000000123\n" ++
        "/b.kfx\tB\tx\t10\t1\t0\t\t1\t0" ++ columns ++ "\t\t\n" ++
        "/c.kfx\tC\tx\t10\t1\t0\t\t1\t0" ++ columns ++ "\n";
    const rows = try parse(arena.allocator(), data);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    const outside = rows[0].outside.?;
    try std.testing.expectEqual(@as(u32, 4321), outside.short);
    try std.testing.expectEqual(@as(u64, 1_800_000_000), outside.last);
    try std.testing.expect(rows[1].outside == null);
    try std.testing.expect(rows[2].outside == null);
}

test "a date that isn't in seconds, one in milliseconds, is read as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const columns = "\tB0\tEBOK\tg\t0\t4321\t";
    const seconds_row = "/a.kfx\tA\tx\t10\t1800000000\t0\t\t1780000000\t0" ++ columns ++
        "1800000000123\n";
    const ms_row = "/b.kfx\tB\tx\t10\t1800000000123\t0\t\t1780000000123\t0" ++ columns ++
        "1800000000123000\n";
    const rows = try parse(arena.allocator(), seconds_row ++ ms_row);
    try std.testing.expectEqual(@as(u64, 1_800_000_000), rows[0].last);
    try std.testing.expectEqual(@as(u64, 1_780_000_000), rows[0].added);
    try std.testing.expectEqual(@as(u64, 1_800_000_000), rows[0].outside.?.last);
    try std.testing.expectEqual(@as(u64, 0), rows[1].last);
    try std.testing.expectEqual(@as(u64, 0), rows[1].added);
    try std.testing.expectEqual(@as(u64, 0), rows[1].outside.?.last);
}

test "an EPUB in the catalog is left to the library's walk of the folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try parse(arena.allocator(), "/d/a.EPUB\tA\tx\n/d/b.kfx\tB\tx\n");
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("/d/b.kfx", rows[0].path);
}

test "a row whose title cleans away to nothing is named by its file, or its key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = "/d/Untitled.kfx\t\tx\n/d/Junk.kfx\t -- x\tx\n" ++
        "/d/Mark.kfx\t[x] \u{2022} _\tx\n/d/.kfx\t_\tx\n" ++
        "\t\tx\t0\t0\t0\t\t0\t1\tKEY\n\t\tx\t0\t0\t0\t\t0\t2\n";
    const rows = try parse(arena.allocator(), data);
    try std.testing.expectEqual(@as(usize, 5), rows.len); // The last names nothing
    try std.testing.expectEqualStrings("Untitled", rows[0].title);
    try std.testing.expectEqualStrings("Junk", rows[1].title);
    try std.testing.expectEqualStrings("Mark", rows[2].title);
    try std.testing.expectEqualStrings(".kfx", rows[3].title);
    try std.testing.expectEqualStrings("KEY", rows[4].title);
}

test "titles get their colons back and lose a series prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw = "[Bobiverse 01] \u{2022} We Are Legion _ We Are Bob_ Book_ ";
    const title = try fix_title(arena.allocator(), raw);
    try std.testing.expectEqualStrings("We Are Legion: We Are Bob: Book", title);
}
