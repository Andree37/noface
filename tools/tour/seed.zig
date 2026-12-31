//! The tour's test folder, never a reader's own: demo books from Project Gutenberg, dated so
//! the library lists them in the order here, and a reading journal of the weeks before
//! today, both in its seed/, which tools/e2e.zig copies in as a run starts; and the script
//! (docs/DEVELOPING.md, "How the tour was recorded").
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const journal = core.journal;

const gutenberg = "https://www.gutenberg.org";

/// A demo book: its Project Gutenberg number, and the name it's saved under. A series is
/// named "Title -- Author -- Series #n" (model/catalog.zig `file_name`).
const Book = struct { number: u32, name: []const u8, pdf: bool = false };

/// Newest first, as the library lists them: its covers, then a series of four and one
/// of two, then the PDF, which search finds.
const books = [_]Book{
    .{ .number = 42671, .name = "Pride and Prejudice.epub" },
    .{ .number = 55, .name = "The Wonderful Wizard of Oz -- L. Frank Baum -- Oz #1.epub" },
    .{ .number = 54, .name = "The Marvelous Land of Oz -- L. Frank Baum -- Oz #2.epub" },
    .{ .number = 33361, .name = "Ozma of Oz -- L. Frank Baum -- Oz #3.epub" },
    .{ .number = 22566, .name = "Dorothy and the Wizard in Oz -- L. Frank Baum -- Oz #4.epub" },
    .{ .number = 11, .name = "Alice's Adventures in Wonderland -- Lewis Carroll -- Alice #1.epub" },
    .{ .number = 12, .name = "Through the Looking-Glass -- Lewis Carroll -- Alice #2.epub" },
    .{ .number = 84, .name = "Frankenstein.epub" },
    .{ .number = 1661, .name = "The Adventures of Sherlock Holmes.epub" },
    .{ .number = 345, .name = "Dracula.epub" },
    .{ .number = 35, .name = "The Time Machine.epub" },
    .{ .number = 16, .name = "Peter Pan.epub" },
    .{ .number = 2701, .name = "Moby Dick.epub" },
    .{ .number = 1260, .name = "Jane Eyre.epub" },
    .{ .number = 33283, .name = "Calculus Made Easy.pdf", .pdf = true },
};

/// How long one book's download may take: the largest is tens of megabytes.
const download_timeout_ms = 300_000;
/// The books are dated a minute apart, the first the newest.
const book_gap_s = 60;
/// The reading journal covers the weeks before today: enough to shade the calendar's
/// month and the one before, with a streak running to yesterday.
const history_days = 45;
/// Reading time on a day read, at most, and the share of days read.
const day_seconds_max = 75 * std.time.s_per_min;
const days_read_per_ten = 8;
/// A day's pages, from its time: a page about every minute and a half.
const seconds_per_page = 90;
/// The days just before today all read, so the stats' streak runs to yesterday.
const streak_days = 3;
/// A book finished every this many days of the history.
const days_per_finished_book = 15;
/// The history is the same at each seed: from a fixed start, not today's.
const history_seed = 2026;

comptime {
    for (books) |book| {
        assert(std.mem.endsWith(u8, book.name, if (book.pdf) ".pdf" else ".epub"));
    }
    assert(history_days < journal.kept);
}

pub fn run(gpa: std.mem.Allocator, io: std.Io, folder: []const u8) !void {
    assert(folder.len > 0);
    const its_shelf = "tour";
    if (!std.mem.eql(u8, std.fs.path.basename(folder), its_shelf)) return error.NotTourFolder;
    const cwd = std.Io.Dir.cwd();
    const documents = try std.fs.path.join(gpa, &.{ folder, "seed", "documents" });
    const data = try std.fs.path.join(gpa, &.{ folder, "seed", "data" });
    try cwd.createDirPath(io, documents);
    try cwd.createDirPath(io, data);
    const now = std.Io.Timestamp.now(io, .real);
    for (books, 0..) |book, i| {
        const path = try std.fs.path.join(gpa, &.{ documents, book.name });
        try download(gpa, io, book, path);
        const age_s: i64 = @intCast(i * book_gap_s);
        const dated: std.Io.File.SetTimestamp = .{ .new = now.addDuration(.fromSeconds(-age_s)) };
        const file = try cwd.openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .access_timestamp = dated, .modify_timestamp = dated });
    }
    const today = journal.day_of(@intCast(now.toSeconds()), 0);
    var buffer: [journal.max_format_bytes]u8 = undefined;
    const history = history_journal(today);
    const journal_path = try std.fs.path.join(gpa, &.{ data, core.own_paths.data.journal });
    const journal_text = journal.format(&buffer, &history);
    try cwd.writeFile(io, .{ .sub_path = journal_path, .data = journal_text });
    const script_path = try std.fs.path.join(gpa, &.{ folder, "tour.e2e" });
    try cwd.writeFile(io, .{ .sub_path = script_path, .data = @embedFile("../e2e/tour.e2e") });
    std.debug.print("seeded {s}: {d} books\n", .{ folder, books.len });
}

/// Downloads `book` to `path` if it isn't there already.
fn download(gpa: std.mem.Allocator, io: std.Io, book: Book, path: []const u8) !void {
    assert(book.number > 0);
    assert(path.len > 0);
    const cwd = std.Io.Dir.cwd();
    cwd.access(io, path, .{}) catch return download_new(gpa, io, book, path);
}

/// Downloads `book` to `path`, which isn't there yet, by way of a file beside it, renamed
/// into place once whole. A PDF is one of the files Gutenberg made the book from.
fn download_new(gpa: std.mem.Allocator, io: std.Io, book: Book, path: []const u8) !void {
    assert(book.number > 0);
    assert(path.len > 0);
    const cwd = std.Io.Dir.cwd();
    const n = book.number;
    const url = if (book.pdf)
        try std.fmt.allocPrint(gpa, "{s}/files/{d}/{d}-pdf.pdf", .{ gutenberg, n, n })
    else
        try std.fmt.allocPrint(gpa, "{s}/ebooks/{d}.epub3.images", .{ gutenberg, n });
    const partial = try std.fmt.allocPrint(gpa, "{s}.part", .{path});
    std.debug.print("downloading {s}\n", .{url});
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(download_timeout_ms), .clock = .awake },
    };
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ "curl", "-sSfL", "-o", partial, url },
        .timeout = timeout.toDeadline(io),
    });
    const ok = result.term == .exited and result.term.exited == 0;
    if (!ok) {
        std.debug.print("curl failed: {s}\n", .{result.stderr});
        return error.DownloadFailed;
    }
    try cwd.rename(partial, cwd, path, io);
}

/// A journal of `history_days` before `today`: most days read, each for its own time,
/// as made by a generator from a fixed seed, so each seed writes the same history.
fn history_journal(today: i32) journal.Journal {
    assert(today > history_days);
    var j: journal.Journal = .{};
    var prng = std.Random.DefaultPrng.init(history_seed);
    const random = prng.random();
    for (0..history_days) |back| {
        const day = today - history_days + @as(i32, @intCast(back));
        const lately = back + streak_days >= history_days;
        const read = lately or random.uintLessThan(u32, 10) < days_read_per_ten;
        if (!read) continue;
        const seconds = journal.streak_seconds + random.uintLessThan(u32, day_seconds_max);
        j.add(day, seconds, seconds / seconds_per_page);
        if (back % days_per_finished_book == days_per_finished_book - 1) j.finish(day);
    }
    assert(j.len > 0);
    assert(j.len <= history_days);
    return j;
}

test "the history reads back as noface reads its journal, with a streak to yesterday" {
    const today = 20_000;
    const history = history_journal(today);
    var buffer: [journal.max_format_bytes]u8 = undefined;
    const read = journal.parse(journal.format(&buffer, &history));
    try std.testing.expectEqual(history.len, read.len);
    try std.testing.expect(read.streak(today) >= streak_days);
    try std.testing.expect(read.seconds_over(today, history_days) > 0);
}
