//! The library catalog: the books on the device and in the cloud, how they sort,
//! filter, and which one leads the home screen; and what the library is given to read
//! the device's own list of books by (`Source`). Plain data, no drawing.
const std = @import("std");
const assert = std.debug.assert;
const search = @import("search.zig");
const unicode = @import("../text/unicode.zig");
const stats = @import("stats.zig");
const saved_name = @import("saved_name.zig");

pub const Availability = enum { local, cloud, downloading };

/// The longest id the device's catalog gives a book (its key, its kind, its GUID): one
/// longer is never used, so whatever is built from them fits its buffer.
pub const id_bytes_max = 64;

/// One line of the device's own list of books read into a book, or null for a line that
/// names none. Its texts are taken from `alloc`, which the caller owns (the library
/// reads each line into a fixed buffer). The list is outside data: a line that can't
/// be read is null, never asserted. A book given always has a title: where the list
/// gives none, its file's name (`file_name`), as a book noface's walk finds is named.
pub const ParseRow = fn (std.mem.Allocator, []const u8) error{OutOfMemory}!?Entry;

/// Every line of the device's own list, `data`, read by `parse_row` into the books it
/// names, in `alloc`, which owns the slice and their texts: for what reads the list
/// whole (the self-test, the tools), where the library reads a line at a time.
pub fn parse_list(
    alloc: std.mem.Allocator,
    data: []const u8,
    parse_row: *const ParseRow,
) error{OutOfMemory}![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const entry = try parse_row(alloc, line) orelse continue;
        try out.append(alloc, entry);
    }
    assert(out.items.len <= data.len); // Each from a line of its own
    for (out.items) |entry| {
        if (entry.availability == .local) assert(entry.path.len > 0);
    }
    return out.toOwnedSlice(alloc);
}

/// Where the library reads the device's own books, and how: the list file the launcher
/// names (src/launch.zig), which a device with no catalog never writes, a line of it
/// read into a book, and whether a book's file being downloaded is whole now. The one
/// value the library (library/builder.zig) is given, as it can't ask the device itself;
/// the screens make it from the launcher's argument and the family's catalog.
pub const Source = struct {
    path: [:0]const u8,
    parse_row: *const ParseRow,
    downloaded: *const fn ([:0]const u8) bool,
};

/// Where a book in the library came from: the device's catalog, or noface's own walk of
/// the documents folder, which found it of `Format`. Set by the library's build.
pub const Origin = union(enum) {
    device,
    walked: Format,
};

/// What a book noface's walk found is, by its bytes (formats.zig `kind`), read whole: an
/// EPUB, or a PDF; or a PDF locked with a password (`locked_pdf`), which the empty one
/// doesn't open (pdf/info.zig `About.locked`): listed by its file's name, without a
/// cover, and asked its password as it's opened, never tried without one first. Or one
/// listed by its file's name alone (`by_name`), not read whole: too large to map or to
/// read in the build's memory, or damaged; the library's next build reads it again
/// (library/builder.zig `LastBuild.known_if`), till it reads whole.
pub const Format = enum { epub, pdf, locked_pdf, by_name };

/// What noface has of a book's cover picture. A book of the device's catalog has the
/// device's own (`saved`) or none; one noface's walk found has its picture made by
/// noface, saved beside its state at the library's size (screens/books.zig
/// `make_cover`), so it's `unmade` till the library first shows it.
pub const CoverState = enum(u2) {
    /// No picture: its title is set in type.
    none,
    /// Its picture is in the book (an EPUB's, a PDF's first page), not yet saved at
    /// `Entry.thumbnail`: its title is set in type till it is, never an older picture
    /// saved there shown. Made as the library first shows it; one that can't be made
    /// for now (no memory, a full drive) stays so, tried again later.
    unmade,
    /// Saved at `Entry.thumbnail`, and shown.
    saved,
    /// Its picture can't be made (one noface doesn't decode, a PDF whose first page
    /// won't draw): set in type, and not tried again until its file changes.
    failed,
};

/// How far the reader is in a book: what reading or marking it changes, kept by the
/// open book as it's read and saved into the library's record as it closes.
pub const Progress = struct {
    percent: u32,
    last: u64,
    finished: bool,
    seconds_read: u64,
    words_left: ?u64,
    /// The book's own words a minute, once learned (stats.zig `BookSpeed`).
    wpm: ?u32,

    /// None yet: a book new to noface.
    pub const none: Progress = .{
        .percent = 0,
        .last = 0,
        .finished = false,
        .seconds_read = 0,
        .words_left = null,
        .wpm = null,
    };

    pub fn of(e: Entry) Progress {
        return .{
            .percent = e.percent,
            .last = e.last,
            .finished = e.finished,
            .seconds_read = e.seconds_read,
            .words_left = e.words_left,
            .wpm = e.wpm,
        };
    }

    pub fn is_read(p: Progress) bool {
        return p.finished or p.percent >= finished_percent;
    }
};

/// A book's place outside noface, as the device keeps it: its position, in the device's
/// own numbering, and when it was made, in seconds.
pub const OutsidePlace = struct { short: u32, last: u64 };

/// A book's time left, as the library says it: nothing, still learning the book's
/// speed, or the minutes at it.
pub const TimeLeft = union(enum) { none, learning, minutes: u64 };

pub const Entry = struct {
    path: [:0]const u8,
    title: []const u8,
    author: []const u8,
    percent: u32,
    last: u64,
    finished: bool = false,
    seconds_read: u64 = 0, // Time spent reading it in noface
    /// Words from its place to its end, as noface last saved them with the place: null
    /// when not known, or when the place is now the stock reader's.
    words_left: ?u64 = null,
    /// The book's own words a minute, once learned (stats.zig `BookSpeed`): time left
    /// goes by it, and by the reader's speed until then.
    wpm: ?u32 = null,
    device_percent: u32 = 0,
    device_last: u64 = 0,
    /// Where its cover's picture is kept, or is to be (`cover`): null for a book with
    /// none to keep.
    thumbnail: ?[:0]const u8 = null,
    cover: CoverState = .none,
    /// A book noface's walk found: its file's size and change time as the library last
    /// read it, which its cover was made from, so a file replaced under the same name
    /// is told from the one before (ui/covers.zig `Source`). 0 for a book of the
    /// device's, which its catalog describes.
    file_size: u64 = 0,
    file_modified: i64 = 0,
    added: u64 = 0,
    availability: Availability = .local,
    key: []const u8 = "",
    kind: []const u8 = "",
    guid: []const u8 = "",
    /// Copied onto the device rather than bought or sent: the store doesn't own it for
    /// the reader, and its notes and place are named so.
    sideloaded: bool = false,
    /// The latest place the device's own software has for it from any device, in the
    /// device's own numbering: read by the library as how far in it is, once noface
    /// knows where the book ends in that numbering (`sys/state.zig` `outside_end`).
    outside: ?OutsidePlace = null,
    series: ?Series = null, // The series it belongs to, if known
    /// Listed by the device's catalog, or found by noface's own walk (`Origin`).
    origin: Origin = .device,
    /// Hidden from the library (model/hidden.zig): shown only among the hidden books,
    /// and offered to be shown again.
    hidden: bool = false,
    /// The name its author sorts under (`surname`), for sorting by author: found once
    /// a book, as a sort compares each book a few dozen times.
    surname: []const u8 = "",

    pub fn is_read(e: Entry) bool {
        return Progress.of(e).is_read();
    }

    /// Opened for reading at some point, here or in the stock reader: past the 1% stock
    /// gives a new book, or read in noface. Only then is its last-opened date a reading.
    pub fn was_opened(e: Entry) bool {
        return e.seconds_read > 0 or e.percent > untouched_percent;
    }

    /// Its cover's picture as saved for the library: none till it's made, and none for
    /// one that can't be.
    pub fn cover_picture(e: Entry) ?[:0]const u8 {
        e.cover_invariants();
        return switch (e.cover) {
            .saved => e.thumbnail.?,
            .none, .unmade, .failed => null,
        };
    }

    /// What holds of a book's cover: a picture has a place to be kept, and only noface's
    /// own books have one it makes; one locked with a password has none.
    pub fn cover_invariants(e: Entry) void {
        if (e.cover != .none) assert(e.thumbnail != null);
        if (e.origin == .device) assert(e.cover == .none or e.cover == .saved);
        if (e.needs_password()) assert(e.cover == .none);
    }

    /// Whether the library's build found it locked with a password (`Format.locked_pdf`):
    /// it's asked for as the book opens, never tried without one first.
    pub fn needs_password(e: Entry) bool {
        return switch (e.origin) {
            .device => false,
            .walked => |format| format == .locked_pdf,
        };
    }

    /// When it was last read: its last-opened date once it was opened, else none (0).
    /// The device dates a book as it downloads it too, which isn't reading: that date
    /// moves no book up (`Numbers.latest` goes by when it was added).
    pub fn last_read(e: Entry) u64 {
        return if (e.was_opened()) e.last else 0;
    }

    /// Started but not finished, which is what the hero leads with.
    pub fn in_progress(e: Entry) bool {
        const going = !e.is_read() and e.percent > untouched_percent;
        return going;
    }

    /// How long is left to read, at the book's own speed: nothing to say for a book
    /// read, or one whose words left aren't known, and still learning until its speed is.
    pub fn time_left(e: Entry) TimeLeft {
        if (e.is_read()) return .none;
        const words = e.words_left orelse return .none;
        if (words == 0) return .none; // At its end: nothing left to say
        const minutes = stats.minutes_left(e.wpm, words) orelse return .learning;
        return .{ .minutes = minutes };
    }

    /// Known to the device's store by a key, so the store can remove its download or
    /// hide it: an EPUB copied over the cable has none.
    pub fn in_store(e: Entry) bool {
        return e.key.len > 0;
    }

    /// On the device and complete, so it can be opened.
    pub fn is_local(e: Entry) bool {
        return e.availability == .local;
    }
};

/// Which of the library's books show: every one, those not read yet, those read, those
/// on the device, or those hidden from the library (model/hidden.zig), which no other
/// filter lets through.
pub const Filter = enum {
    all,
    unread,
    read,
    downloaded,
    /// The web articles saved, by hand or from a reading list: books in the Articles
    /// folder (`articles_folder`).
    articles,
    hidden,

    // Assertions: a table, which the switch keeps complete.
    pub fn label(f: Filter) []const u8 {
        const text = switch (f) {
            .all => "All",
            .unread => "Unread",
            .read => "Read",
            .downloaded => "Downloaded",
            .articles => "Articles",
            .hidden => "Hidden",
        };
        assert(text.len > 0);
        return text;
    }
};

const finished_percent = 99;

const untouched_percent = 1; // Stock gives new books 1% without them being opened

comptime {
    assert(untouched_percent < finished_percent);
    assert(finished_percent <= 100);
}

pub const Order = enum {
    recent,
    progress,
    title,
    author,
    added,
    series,

    /// Whether books sort in it by their numbers first (`before_by_numbers`), their
    /// texts read only for a tie, or by their texts alone.
    pub fn numbers_first(o: Order) bool {
        return switch (o) {
            .added, .recent, .progress => true,
            .title, .author, .series => false,
        };
    }

    pub fn label(o: Order) []const u8 {
        const text = switch (o) {
            .recent => "Recent",
            .progress => "Progress",
            .title => "A to Z",
            .author => "Author",
            .added => "Newest",
            .series => "Series",
        };
        assert(text.len > 0);
        return text;
    }
};

/// Whether `a` goes before `b` in `order`: by their numbers where those tell
/// (`before_by_numbers`), else by their texts. Whether a book is in the cloud, coming
/// down or here never orders it: a book asked for stays where it was, coming down and
/// once it's here, until it's read, and a cloud badge says which can't be opened yet.
// Assertions: a comparison, true or false for any two books; `sort_by` checks the order.
fn before(order: Order, a: Entry, b: Entry) bool {
    if (before_by_numbers(order, .of(a), .of(b))) |by_numbers| return by_numbers;
    return switch (order) {
        // Tied on their numbers: by title, as books never read have no date to go by
        .recent, .progress => by_title(a, b),
        .title => by_title(a, b),
        .author => by_author(a, b),
        .series => by_series(a, b),
        .added => unreachable, // Its numbers always tell (`before_by_numbers`)
    };
}

/// What a book is ordered by before its texts, in the orders that go by numbers first
/// (`Order.numbers_first`): when it was last read, when added, and how far through.
pub const Numbers = struct {
    last_read: u64,
    added: u64,
    stage: u2,
    percent: u32,

    pub fn of(e: Entry) Numbers {
        const numbers: Numbers = .{
            .last_read = e.last_read(),
            .added = e.added,
            .stage = stage(e),
            .percent = e.percent,
        };
        assert(numbers.last_read <= e.last);
        return numbers;
    }

    /// How lately the book came to the reader's hand: when it was last read, or when it
    /// was added, if that's later, so a book just got stands with the books just read.
    /// A book of the account's is added when the account had it, which coming down to
    /// the device doesn't change (kindle/catalog_export.zig `added_date`).
    pub fn latest(n: Numbers) u64 {
        const result = @max(n.last_read, n.added);
        assert(result >= n.last_read);
        assert(result >= n.added);
        return result;
    }
};

/// Whether `a` goes before `b` in `order` by their numbers alone, which reading a
/// book's texts isn't needed for: null when only their texts can tell, a tie on the
/// numbers or an order by texts. A sort of the library's index asks this first, and
/// reads a book's texts only when it's null (`sort_by`).
// Assertions: a comparison, true, false or neither for any two books; `sort_by` checks
// the order.
pub fn before_by_numbers(order: Order, a: Numbers, b: Numbers) ?bool {
    return switch (order) {
        .added => a.added > b.added,
        .recent => by_recent_numbers(a, b),
        .progress => by_progress_numbers(a, b),
        .title, .author, .series => null,
    };
}

/// The book read or added most lately first (`Numbers.latest`); null for two at once,
/// which go by title.
fn by_recent_numbers(a: Numbers, b: Numbers) ?bool {
    if (a.latest() != b.latest()) return a.latest() > b.latest();
    return null;
}

/// The book read or added most lately first (`Numbers.latest`); a tie by title.
fn by_recent(a: Entry, b: Entry) bool {
    if (by_recent_numbers(.of(a), .of(b))) |by_numbers| return by_numbers;
    return by_title(a, b);
}

/// Series first, the one read most lately at the top, each in its order; then the
/// books outside any series, most recent first.
// Assertions: a comparison, true or false for any two books; `sort_by` checks the order.
fn by_series(a: Entry, b: Entry) bool {
    const sa = a.series orelse {
        if (b.series != null) return false; // A series comes first
        return by_recent(a, b);
    };
    const sb = b.series orelse return true;
    const key_a = series_key(sa);
    const key_b = series_key(sb);
    if (!unicode.eql_ignoring_case(key_a, key_b)) {
        if (sa.last != sb.last) return sa.last > sb.last;
        return unicode.less_ignoring_case(key_a, key_b);
    }
    return by_title(a, b); // One series: in its order
}

/// A book's place in its series, for comparing: one that isn't a number (an EPUB can
/// say "nan") goes after every numbered place, so sorting is a strict weak order.
pub fn series_place(s: Series) f32 {
    const place = if (std.math.isNan(s.index)) std.math.inf(f32) else s.index;
    assert(!std.math.isNan(place));
    return place;
}

/// Books in a list, for the rules below that look through books: `at(i)` is the `i`th
/// of `count`. The library's index gives its books the same way.
pub const InList = struct {
    entries: []const Entry,

    pub fn count(l: InList) u32 {
        return @intCast(l.entries.len);
    }

    pub fn at(l: InList, i: u32) Entry {
        return l.entries[i];
    }
};

/// The next book of series `mine` after its place not yet read, by its place in the
/// series: its index among `books`.
pub fn next_in_series(books: anytype, mine: Series) ?u32 {
    assert(mine.name.len > 0); // A series always has a name
    var best: ?u32 = null;
    var best_place: f32 = 0;
    for (0..books.count()) |i| {
        const o = books.at(@intCast(i));
        const theirs = o.series orelse continue;
        if (!same_series(theirs.name, mine.name)) continue;
        if (series_place(theirs) <= series_place(mine) or o.is_read()) continue;
        if (best == null or series_place(theirs) < best_place) {
            best = @intCast(i);
            best_place = series_place(theirs);
        }
    }
    const found = best orelse return null;
    assert(found < books.count());
    assert(!books.at(found).is_read());
    return found;
}

/// Where a book stands, for sorting by progress: under way first, then not started,
/// then finished.
fn stage(e: Entry) u2 {
    if (e.in_progress()) {
        assert(!e.is_read()); // Under way and finished are told apart
        return 0;
    }
    if (e.is_read()) return 2;
    // Neither under way nor finished: at most stock's 1% of a new book
    assert(e.percent <= untouched_percent);
    return 1;
}

/// Books under way first, furthest along at the top; within the rest, most recent;
/// null for a tie, which goes by title.
fn by_progress_numbers(a: Numbers, b: Numbers) ?bool {
    if (a.stage != b.stage) return a.stage < b.stage;
    if (a.stage == 0 and a.percent != b.percent) return a.percent > b.percent;
    return by_recent_numbers(a, b);
}

/// What a book sorts under alphabetically: its series, so a series stays together,
/// or else its title.
fn title_key(e: Entry) []const u8 {
    const s = e.series orelse return e.title;
    return series_key(s);
}

/// Alphabetical by series or title. Within one key: the books outside a series, then
/// the series in its order, then by title. One key decides everything, so the order
/// holds together however the books are sorted (a comparator that disagrees with
/// itself can crash the sort).
// Assertions: a comparison, true or false for any two books; `sort_by` checks the order.
fn by_title(a: Entry, b: Entry) bool {
    const ka = title_key(a);
    const kb = title_key(b);
    if (!unicode.eql_ignoring_case(ka, kb)) return unicode.less_ignoring_case(ka, kb);
    // The books outside a series first, then the series in its order
    if (a.series) |x| {
        const y = b.series orelse return false;
        if (series_place(x) != series_place(y)) return series_place(x) < series_place(y);
    } else if (b.series != null) return true;
    return unicode.less_ignoring_case(a.title, b.title);
}

/// A book's series: its name, never empty, and the book's place in it, 2 for "#2".
/// `last` is when any book of the series was last read, set only while sorting by
/// series, at most `series_last_max`.
pub const Series = struct { name: []const u8, index: f32, last: u64 = 0 };

/// What a book's file name says of it: its title, and its series and place in it. A
/// name written as shared libraries write theirs, three fields or more apart by " -- "
/// ("Paper Boats _ A Field Guide -- Jo Writer -- Saga #2, 2019 -- Some Press -- 1a2b"),
/// gives its first field as the title (`title_into` puts back the colon such a name
/// can't hold, written " _ ") and its series from the third; any other name is the
/// title as it is. A series in brackets ahead of the title ("[Saga 01] Paper Boats") is
/// read either way. The library takes the title from here only for a book that gives
/// none of its own: a title a book gives is never cut or tidied.
pub const FileName = struct {
    /// The name without its folder or extension, or its first field when it's written
    /// as a shared library writes it (`shared`).
    title: []const u8,
    shared: bool,
    series: ?Series,

    /// The title written into `buf`, at least as long as it: a shared library's " _ "
    /// put back as the colon it stands for.
    pub fn title_into(name: FileName, buf: []u8) []const u8 {
        assert(buf.len >= name.title.len);
        if (!name.shared) return name.title;
        var len: u32 = 0;
        var i: u32 = 0;
        while (i < name.title.len) {
            if (std.mem.startsWith(u8, name.title[i..], " _ ")) {
                @memcpy(buf[len..][0..2], ": ");
                len += 2;
                i += 3;
            } else {
                buf[len] = name.title[i];
                len += 1;
                i += 1;
            }
        }
        assert(len <= name.title.len);
        assert((len > 0) == (name.title.len > 0)); // A colon for three bytes, never none
        return buf[0..len];
    }
};

/// What the file at `path` says of its book by its name (`FileName`).
pub fn file_name(path: []const u8) FileName {
    const base = std.fs.path.basename(path);
    // Without its extension, so a series named last ("... -- Saga #1.epub") reads as 1;
    // a dot followed by no letter ("Saga #1.5") is no extension
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len;
    assert(dot <= base.len);
    const extension_has_letters = for (base[@min(dot + 1, base.len)..]) |c| {
        if (std.ascii.isAlphabetic(c)) break true;
    } else false;
    // A name starting with its only dot (".kfx") has no extension, nothing ahead of it
    // to name the book: kept whole, so a file's name always gives a title
    const stem = if (extension_has_letters and dot > 0) base[0..dot] else base;
    var fields = std.mem.splitSequence(u8, stem, " -- ");
    const first = fields.first();
    _ = fields.next();
    const third = fields.next();
    // Three fields at least, the first a title: as a shared library writes its names
    const shared = third != null and first.len > 0;
    const name: FileName = .{
        .title = if (shared) first else stem,
        .shared = shared,
        .series = series_of_fields(first, third orelse ""),
    };
    assert(name.title.len <= stem.len);
    if (base.len > 0) assert(name.title.len > 0); // Every file's name gives a title
    return name;
}

/// A series and a book's place in it, from a shared library's name's first and third
/// fields. The third names it, written as "The Hitchhiker's Guide #2, 1980",
/// "Three-Body, 3, 2016" or "The hitchhiker's guide to the galaxy, bk_ 3"; or the
/// title starts "[Hitchhiker's Guide to the Galaxy 01] • ...".
fn series_of_fields(first: []const u8, third: []const u8) ?Series {
    // One field each, as a name splits them
    assert(std.mem.indexOf(u8, first, " -- ") == null);
    assert(std.mem.indexOf(u8, third, " -- ") == null);
    // "Name #2, 1980": said outright, so taken as it is (any name, any number)
    if (std.mem.lastIndexOf(u8, third, " #")) |hash| {
        var number = third[hash + 2 ..];
        if (std.mem.indexOfScalar(u8, number, ',')) |comma| number = number[0..comma];
        if (named(third[0..hash], number, .stated)) |found| return found;
    }
    if (bracketed(first)) |found| return found;
    // "Name, 3, 2016" or "Name, bk_ 3, ...": a guess, so held to more
    var fields = std.mem.splitSequence(u8, third, ", ");
    const name = fields.first();
    var number = fields.next() orelse return null;
    for ([_][]const u8{ "bk_", "bk.", "book", "Book", "vol.", "Vol." }) |word| {
        if (std.mem.startsWith(u8, number, word)) number = number[word.len..];
    }
    return named(name, number, .guessed);
}

test "a file's name gives its title: as shared libraries write theirs, its first field" {
    var buf: [256]u8 = undefined;
    const long = "/d/Paper Boats _ A Field Guide -- Jo Writer -- " ++
        "1st, First Edition, PS, 2019 -- Some Press Co_ LLC.epub";
    const boats = file_name(long).title_into(&buf);
    try std.testing.expectEqualStrings("Paper Boats: A Field Guide", boats);
    try std.testing.expectEqualStrings("Dune", file_name("/d/Dune.epub").title_into(&buf));
    // Fewer than three fields is no shared library's name: kept whole, its " _ " too
    try std.testing.expectEqualStrings("A -- B", file_name("/d/A -- B.pdf").title_into(&buf));
    try std.testing.expectEqualStrings("A _ B", file_name("/d/A _ B.pdf").title_into(&buf));
    // No first field: not a title written so
    try std.testing.expectEqualStrings(" -- x -- y", file_name("/d/ -- x -- y.pdf").title);
    // Nothing ahead of its dot: named by the whole of it
    try std.testing.expectEqualStrings(".kfx", file_name("/d/.kfx").title);
    // Several fields: the first, whatever follows
    const many = "/d/T -- A -- S #1 -- P -- 2020 -- f00d -- Shared.epub";
    const name = file_name(many);
    try std.testing.expectEqualStrings("T", name.title_into(&buf));
    try std.testing.expectEqualStrings("S", name.series.?.name);
}

/// Whether `text` reads back whole as a field of a line of noface's own files, apart by
/// tabs (model/hidden.zig, model/series_override.zig): none of the tab or line's end
/// that would end it early, or make another line of it.
pub fn fits_line(text: []const u8) bool {
    return std.mem.indexOfAny(u8, text, "\t\r\n") == null;
}

/// A book's whole `path` as such a field (`fits_line`), or null for one no line can
/// hold: one not from the root, or with a line's end or a tab in it.
pub fn line_path(path: []const u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    if (!fits_line(path)) return null;
    assert(path.len > 0);
    return path;
}

test "a path a line holds is one from the root, with no tab or line's end in it" {
    try std.testing.expectEqualStrings("/a b/c.pdf", line_path("/a b/c.pdf").?);
    try std.testing.expect(line_path("") == null);
    try std.testing.expect(line_path("relative.epub") == null);
    try std.testing.expect(line_path("/a\tb.epub") == null);
    try std.testing.expect(line_path("/a\nb.epub") == null);
    try std.testing.expect(line_path("/a\rb.epub") == null);
}

/// A series and a book's place in it, from a file name (`file_name`).
pub fn series_from_file_name(path: []const u8) ?Series {
    return file_name(path).series;
}

/// "[Hitchhiker's Guide to the Galaxy 01] • The Hitchhiker's...": the series and number
/// in brackets ahead of a title.
fn bracketed(first: []const u8) ?Series {
    if (!std.mem.startsWith(u8, first, "[")) return null;
    const close = std.mem.indexOfScalar(u8, first, ']') orelse return null;
    assert(close > 0); // The first byte is the opening bracket
    const inside = first[1..close];
    const space = std.mem.lastIndexOfScalar(u8, inside, ' ') orelse return null;
    assert(space < inside.len);
    return named(inside[0..space], inside[space + 1 ..], .guessed);
}

const Sureness = enum { stated, guessed };

/// The highest place in a series noface believes: the largest whole number an f32 holds
/// exactly, past any series (Perry Rhodan is past 3000), short of an ISBN or a date
/// written as one number. A stated place is any whole number up to it.
pub const max_index = (1 << 24) - 1;

/// Words that make a guessed name not a series when they end it ("Penguin Edition") or
/// a number follows them ("Volume 2", "Vol. 1", "Part 3"). Inside a name they're fine:
/// "Malazan Book of the Fallen", "Book of the New Sun".
const not_series = [_][]const u8{
    "edition",
    "reprint",
    "printing",
    "impression",
    "book",
    "part",
    "volume",
    "vol",
};

/// The highest place in a series believed when it's only guessed from a file name.
const guessed_index_max = 200;

comptime {
    assert(guessed_index_max < max_index);
    // Matched ignoring case, so written in lowercase.
    for (not_series) |word| {
        for (word) |c| assert(std.ascii.isLower(c) or c == '.');
    }
}

fn named(name_part: []const u8, number_part: []const u8, sureness: Sureness) ?Series {
    const name = std.mem.trim(u8, name_part, " ");
    const index = std.fmt.parseFloat(f32, std.mem.trim(u8, number_part, " _")) catch return null;
    // A place in a series, never an ISBN or a year: kept small enough to show as a number
    if (name.len == 0 or std.math.isNan(index) or std.math.isInf(index)) return null;
    if (index < 0 or index > max_index) return null;
    if (sureness == .guessed) {
        // A name has letters, in any script (not a year), and a place in a series is
        // a small number
        if (!unicode.has_letter(name) or index > guessed_index_max) return null;
        var words = std.mem.tokenizeScalar(u8, name, ' ');
        while (words.next()) |w| {
            const bare = std.mem.trimEnd(u8, w, ".,");
            const is_bad = for (not_series) |bad| {
                if (unicode.eql_ignoring_case(bare, bad)) break true;
            } else false;
            if (!is_bad) continue;
            const after = words.peek() orelse return null; // The last word
            if (std.ascii.isDigit(after[0])) return null; // "Volume 2"
        }
    }
    // What `series_label` and the overrides file rely on.
    assert(name.len > 0);
    assert(index >= 0);
    assert(index <= max_index);
    return .{ .name = name, .index = index };
}

/// Whether two series names are the same series: "The Hitchhiker's Guide to the
/// Galaxy" and "hitchhiker's guide to the galaxy" are.
pub fn same_series(a: []const u8, b: []const u8) bool {
    assert(a.len > 0); // A series always has a name
    assert(b.len > 0);
    return unicode.eql_ignoring_case(without_the(a), without_the(b));
}

pub fn without_the(name: []const u8) []const u8 {
    const has_the = name.len > 4 and unicode.eql_ignoring_case(name[0..4], "the ");
    const bare = if (has_the) name[4..] else name;
    assert(bare.len > 0 or name.len == 0);
    return bare;
}

/// "Dune #1" for a line under a title, or null outside a series.
pub fn series_label(buf: []u8, e: Entry) ?[]const u8 {
    const s = e.series orelse return null;
    if (@floor(s.index) == s.index) {
        const index: u32 = @intFromFloat(@min(@max(s.index, 0), max_index));
        assert(index <= max_index);
        return std.fmt.bufPrint(buf, "{s} #{d}", .{ s.name, index }) catch s.name;
    }
    return std.fmt.bufPrint(buf, "{s} #{d:.1}", .{ s.name, s.index }) catch s.name;
}

/// The name an author sorts under: the part before the comma in "Adams, Douglas",
/// else the last word of "Andy Weir".
pub fn surname(author: []const u8) []const u8 {
    const name = std.mem.trim(u8, author, " ");
    assert(name.len <= author.len);
    if (std.mem.indexOfScalar(u8, name, ',')) |comma| {
        return std.mem.trim(u8, name[0..comma], " ");
    }
    const space = std.mem.lastIndexOfScalar(u8, name, ' ') orelse return name;
    assert(space + 1 <= name.len);
    return name[space + 1 ..];
}

/// By surname, then the rest of the name, then title. Books with no author go last.
// Assertions: a comparison, true or false for any two books; `sort_by` checks the order.
fn by_author(a: Entry, b: Entry) bool {
    // An author's series in order, among their other books. First, as a sort compares
    // books of one author most: their surnames needn't be found
    if (unicode.eql_ignoring_case(a.author, b.author)) return by_title(a, b);
    const sa = a.surname;
    const sb = b.surname;
    if ((sa.len == 0) != (sb.len == 0)) return sb.len == 0;
    if (!unicode.eql_ignoring_case(sa, sb)) return unicode.less_ignoring_case(sa, sb);
    return unicode.less_ignoring_case(a.author, b.author);
}

pub fn sort(entries: []Entry, order: Order) void {
    sort_by(Entry, entries, order, Listed{});
}

/// A list of entries, for `sort_by`: each item is its own book.
const Listed = struct {
    pub fn entry(_: Listed, e: Entry) Entry {
        return e;
    }

    pub fn numbers(_: Listed, e: Entry) Numbers {
        return .of(e);
    }

    pub fn set_numbers(_: Listed, _: *Entry) void {}

    pub fn set_series_last(_: Listed, e: *Entry, last: u64) void {
        e.series.?.last = last; // Only a book in a series is given one
    }

    pub fn set_surname(_: Listed, e: *Entry) void {
        e.surname = surname(e.author);
    }
};

/// The latest `Series.last`, in seconds since 1970: 2106, which a u32 holds, so the
/// library can keep it in 4 bytes. A later time can only come from a broken file, and
/// sorts as this one.
pub const series_last_max: u64 = std.math.maxInt(u32);

/// Sorts `items`, each standing for a book, as `order` has the books: entries, or ids
/// of books kept elsewhere. `books.entry(item)` is an item's book, its series' `last`
/// as `books.set_series_last(&item, last)` last set it (only for a book in a series),
/// never past `series_last_max`, and its `surname` as `books.set_surname(&item)` set it.
/// `books.numbers(item)` is what the book is ordered by before its texts, quicker to
/// find than its entry (kept in the item, or its record alone read), only what `order`
/// compares by given: compared first (`before_by_numbers`), the whole entry found only
/// when that doesn't tell; `books.set_numbers(&item)` sets the item up for it first,
/// in an order that goes by numbers first.
pub fn sort_by(comptime T: type, items: []T, order: Order, books: anytype) void {
    assert(items.len <= std.math.maxInt(u32)); // A book's place in them is a u32
    if (order.numbers_first()) {
        for (items) |*item| books.set_numbers(item);
    }
    if (order == .series) series_last_set(T, items, books);
    if (order == .author) {
        for (items) |*item| books.set_surname(item);
    }
    const Books = @TypeOf(books);
    const by = struct {
        books: Books,
        order: Order,

        // Assertions: a comparison, true or false for any two books; checked below.
        fn less(c: @This(), a: T, b: T) bool {
            if (c.order.numbers_first()) {
                const numbers_a = c.books.numbers(a);
                const numbers_b = c.books.numbers(b);
                const by_numbers = before_by_numbers(c.order, numbers_a, numbers_b);
                if (by_numbers) |decided| return decided;
            }
            return before(c.order, c.books.entry(a), c.books.entry(b));
        }
    }{ .books = books, .order = order };
    std.mem.sort(T, items, by, @TypeOf(by).less);
    assert(std.sort.isSorted(T, items, by, @TypeOf(by).less));
}

/// Gives each book of a series when any book of it was last read, for `by_series`.
/// Sorted by series name first, so each series is one run of books, read in one pass:
/// N log N, where comparing every book with every other took N squared.
fn series_last_set(comptime T: type, items: []T, books: anytype) void {
    const Books = @TypeOf(books);
    const by_name = struct {
        fn less(b: Books, x: T, y: T) bool {
            return unicode.less_ignoring_case(group_key(b.entry(x)), group_key(b.entry(y)));
        }
    }.less;
    std.mem.sort(T, items, books, by_name);
    var run_first: u32 = 0;
    // A run ends where the next book's series differs, or the books do
    for (1..items.len + 1) |i| {
        const first = books.entry(items[run_first]);
        const ends = i == items.len or
            !unicode.eql_ignoring_case(group_key(books.entry(items[i])), group_key(first));
        if (!ends) continue;
        defer run_first = @intCast(i);
        // The books outside any series are one run, with nothing to set
        if (first.series == null) continue;
        var latest: u64 = 0;
        // Only books opened: a download's date isn't reading
        for (items[run_first..i]) |item| {
            const e = books.entry(item);
            if (e.was_opened()) latest = @max(latest, @min(e.last, series_last_max));
        }
        for (items[run_first..i]) |*item| books.set_series_last(item, latest);
    }
    assert(run_first == items.len);
}

/// What `series_last_set` groups a book under: its series' key, or nothing (sorting
/// first) for one outside any.
fn group_key(e: Entry) []const u8 {
    const s = e.series orelse return "";
    const key = series_key(s);
    assert(key.len > 0); // A series' run never mixes with the books outside any
    return key;
}

/// The name a series is grouped under: without its "The", ignoring case.
fn series_key(s: Series) []const u8 {
    assert(s.name.len > 0);
    const key = without_the(s.name);
    assert(key.len > 0);
    return key;
}

/// The book for the hero, as its index among `books`: the latest one in progress on
/// this device, or else the latest read (`last_read`), or the first here when none has
/// been: never one just downloaded, by the date the device gave it. One pass, either way.
pub fn pick_hero(books: anytype) ?u32 {
    var going: ?u32 = null;
    var going_last: u64 = 0;
    var latest: ?u32 = null;
    var latest_last: u64 = 0;
    for (0..books.count()) |i| {
        const e = books.at(@intCast(i));
        if (!e.is_local()) continue;
        if (e.in_progress() and (going == null or e.last > going_last)) {
            going = @intCast(i);
            going_last = e.last;
        }
        if (latest == null or e.last_read() > latest_last) {
            latest = @intCast(i);
            latest_last = e.last_read();
        }
    }
    const hero = going orelse latest orelse return null;
    assert(hero < books.count());
    assert(books.at(hero).is_local()); // A cloud book can't be opened from the hero
    return hero;
}

/// The folder in the books' folder web articles are saved in, each reading list's in
/// its own folder in it (article_download.zig).
pub const articles_folder = "Articles";

/// Whether the book at `path` is a web article: in the Articles folder of the
/// `documents` folder, or a reading list's folder in it.
pub fn is_article(path: []const u8, documents: []const u8) bool {
    assert(documents.len > 0);
    if (!std.mem.startsWith(u8, path, documents)) return false;
    const inside = "/" ++ articles_folder ++ "/";
    const result = std.mem.startsWith(u8, path[documents.len..], inside);
    if (result) assert(path.len > documents.len + inside.len - 1);
    return result;
}

/// The longest a source's title is kept, a reading list's or a catalog's, cut on a
/// character: a card's line, and a reading list's heading (`OneList`).
pub const source_title_bytes_max = 160;

/// One reading list whose articles a view shows alone: its key, which its line and its
/// items are known by (source_lines.zig `key`), its name, as its heading says it, and
/// the folder in the Articles folder its articles are saved in, as noface keeps it for
/// the list (source_lines.zig `Store.folder_of`), whatever its title is now.
pub const OneList = struct {
    key: u64,
    name_buffer: [source_title_bytes_max]u8 = undefined,
    name_len: u32 = 0,
    folder_buffer: [saved_name.bytes_max]u8 = undefined,
    folder_len: u32 = 0,

    /// The list of key `key` named `list_name`, its articles in folder `list_folder`,
    /// each cut on a character to what's kept.
    pub fn of(key: u64, list_name: []const u8, list_folder: []const u8) OneList {
        assert(list_name.len > 0);
        assert(list_folder.len > 0);
        assert(std.mem.indexOfScalar(u8, list_folder, '/') == null); // One folder
        var one: OneList = .{ .key = key };
        one.name_len = @intCast(unicode.copy_cut(&one.name_buffer, list_name).len);
        one.folder_len = @intCast(unicode.copy_cut(&one.folder_buffer, list_folder).len);
        assert(one.folder_len > 0); // A first character fits
        return one;
    }

    pub fn name(one: *const OneList) []const u8 {
        assert(one.name_len > 0);
        assert(one.name_len <= one.name_buffer.len);
        return one.name_buffer[0..one.name_len];
    }

    pub fn folder(one: *const OneList) []const u8 {
        assert(one.folder_len > 0);
        assert(one.folder_len <= one.folder_buffer.len);
        return one.folder_buffer[0..one.folder_len];
    }
};

/// Which reading lists a view's articles are of, and whose waiting items are counted
/// and got (reading_lists.zig): every list's, or one's alone.
pub const Lists = union(enum) {
    every,
    one: OneList,

    /// Whether the items of the list of key `list_key` are among them.
    pub fn takes(lists: *const Lists, list_key: u64) bool {
        return switch (lists.*) {
            .every => true,
            .one => |*one| one.key == list_key,
        };
    }

    /// Whether the book at `path` in `documents` is an article they're of: any article
    /// for every list, else one in the one list's folder in the Articles folder.
    pub fn have_article(lists: *const Lists, path: []const u8, documents: []const u8) bool {
        if (!is_article(path, documents)) return false;
        const one = switch (lists.*) {
            .every => return true,
            .one => |*one| one,
        };
        const list_folder = one.folder();
        const inside = path[documents.len + "/".len + articles_folder.len + "/".len ..];
        const result = std.mem.startsWith(u8, inside, list_folder) and
            inside.len > list_folder.len and inside[list_folder.len] == '/';
        if (result) assert(path.len > list_folder.len);
        return result;
    }
};

/// What a view of the library lets through: its filter, the words searched for (empty
/// for none), the documents folder, its articles' (`is_article`), and, for the
/// articles, the reading lists they're of (`Lists`), the look's.
pub const Through = struct {
    filter: Filter,
    words: []const u8,
    documents: []const u8,
    lists: *const Lists,
};

/// Whether view `through` lets book `e` through. A hidden book is let through by the
/// hidden filter alone, and that filter lets nothing else through: the one rule that
/// keeps hidden books out of every other view.
pub fn lets_through(e: Entry, through: Through) bool {
    const filter = through.filter;
    const query = through.words;
    assert(query.len <= search.query_bytes_max); // A search's words, as typed
    const in_view = e.hidden == (filter == .hidden);
    // Every filter decided here, by name: a new one won't build until it says its rule
    const by_filter = switch (filter) {
        .all, .hidden => true,
        .unread => !e.is_read(),
        .read => e.is_read(),
        .downloaded => e.is_local(),
        .articles => through.lists.have_article(e.path, through.documents),
    };
    const result = in_view and by_filter and (query.len == 0 or matches_query(e, query));
    if (result) assert(e.hidden == (filter == .hidden));
    return result;
}

/// Fills `out` with indexes of the entries view `through` lets through, leaving out the
/// hero, and returns how many, stopping when `out` is full.
pub fn select(
    entries: []const Entry,
    through: Through,
    hero: ?u32,
    out: []u32,
) u32 {
    if (hero) |h| assert(h < entries.len);
    assert(entries.len <= std.math.maxInt(u32));
    var n: u32 = 0;
    for (entries, 0..) |e, i| {
        if (hero) |h| {
            if (i == h) continue;
        }
        if (lets_through(e, through)) {
            if (n == out.len) break;
            out[n] = @intCast(i);
            n += 1;
        }
    }
    assert(n <= out.len);
    assert(n <= entries.len);
    return n;
}

/// Whether a book's title, author or series has `query` in it.
pub fn matches_query(e: Entry, query: []const u8) bool {
    assert(query.len > 0);
    const in_series = if (e.series) |s| search.contains(s.name, query) else false;
    return search.contains(e.title, query) or search.contains(e.author, query) or in_series;
}

test "sort orders by title and by date added" {
    // Each read a little since it was added: its last-opened date a reading
    var rows = [_]Entry{
        .{ .path = "/a", .title = "banana", .author = "", .percent = 5, .last = 11, .added = 5 },
        .{ .path = "/b", .title = "Apple", .author = "", .percent = 5, .last = 12, .added = 9 },
        .{ .path = "/c", .title = "cherry", .author = "", .percent = 5, .last = 13, .added = 1 },
    };
    sort(&rows, .title);
    try std.testing.expectEqualStrings("Apple", rows[0].title);
    try std.testing.expectEqualStrings("cherry", rows[2].title);
    sort(&rows, .added);
    try std.testing.expectEqualStrings("Apple", rows[0].title);
    try std.testing.expectEqualStrings("cherry", rows[2].title);
    sort(&rows, .recent);
    try std.testing.expectEqualStrings("cherry", rows[0].title);
}

test "authors sort by surname, whichever way the name is written" {
    try std.testing.expectEqualStrings("Adams", surname("Adams, Douglas"));
    try std.testing.expectEqualStrings("Weir", surname("Andy Weir"));
    try std.testing.expectEqualStrings("Plato", surname(" Plato "));
    try std.testing.expectEqualStrings("", surname(""));
    var rows = [_]Entry{
        .{ .path = "/a", .title = "Nameless", .author = "", .percent = 0, .last = 1 },
        .{
            .path = "/b",
            .title = "Project Hail Mary",
            .author = "Andy Weir",
            .percent = 0,
            .last = 1,
        },
        .{
            .path = "/c",
            .title = "Skeleton Crew",
            .author = "King, Stephen",
            .percent = 0,
            .last = 1,
        },
        .{ .path = "/d", .title = "Artemis", .author = "Andy Weir", .percent = 0, .last = 1 },
        .{
            .path = "/e",
            .title = "Restaurant",
            .author = "Adams, Douglas",
            .percent = 0,
            .last = 1,
        },
    };
    sort(&rows, .author);
    try std.testing.expectEqualStrings("Restaurant", rows[0].title);
    try std.testing.expectEqualStrings("Skeleton Crew", rows[1].title);
    try std.testing.expectEqualStrings("Artemis", rows[2].title);
    try std.testing.expectEqualStrings("Project Hail Mary", rows[3].title);
    try std.testing.expectEqualStrings("Nameless", rows[4].title);
}

test "progress puts books under way first, furthest along at the top" {
    var rows = [_]Entry{
        .{ .path = "/a", .title = "Done", .author = "", .percent = 100, .last = 9 },
        .{ .path = "/b", .title = "New", .author = "", .percent = 0, .last = 5 },
        .{ .path = "/c", .title = "Early", .author = "", .percent = 12, .last = 8 },
        .{ .path = "/d", .title = "Late", .author = "", .percent = 80, .last = 1 },
        .{ .path = "/e", .title = "Newer", .author = "", .percent = 1, .last = 7 },
    };
    sort(&rows, .progress);
    try std.testing.expectEqualStrings("Late", rows[0].title);
    try std.testing.expectEqualStrings("Early", rows[1].title);
    // Neither opened (1% is stock's "new"): by title, the device's dates not reading
    try std.testing.expectEqualStrings("New", rows[2].title);
    try std.testing.expectEqualStrings("Newer", rows[3].title);
    try std.testing.expectEqualStrings("Done", rows[4].title);
}

test "series come from file names" {
    const restaurant = "/mnt/us/documents/Restaurant -- Adams, Douglas -- " ++
        "The Hitchhiker's Guide To The Galaxy #2, 1980 -- Del Rey -- 2cf4.kfx";
    const s = series_from_file_name(restaurant).?;
    try std.testing.expectEqualStrings("The Hitchhiker's Guide To The Galaxy", s.name);
    try std.testing.expectEqual(@as(f32, 2), s.index);
    const half = series_from_file_name("/d/X -- Y -- Saga #1.5 -- Z.kfx").?;
    try std.testing.expectEqual(@as(f32, 1.5), half.index);
    const none = [_][]const u8{
        "/d/Snow Crash -- Stephenson, Neal -- 2010 -- Penguin.kfx",
        "/d/Plain title.kfx",
        // A publisher's name with a year isn't a series, nor is an edition
        "/d/X -- Y -- Penguin, 2010 -- Z.kfx",
        "/d/X -- Y -- Kindle Edition, 1 -- Z.kfx",
        "/d/X -- Y -- Revised edition, 2, 2009 -- Z.kfx",
        "/d/X -- Y -- Saga, nan -- Z.kfx",
        "/d/X -- Y -- MIT Electrical Engineering and -- Z.kfx",
    };
    for (none) |path| try std.testing.expect(series_from_file_name(path) == null);
    const death = "/d/Death's End (US) -- Liu Cixin -- Three-Body, 3, 2016 -- Tor.kfx";
    const comma = series_from_file_name(death).?;
    try std.testing.expectEqualStrings("Three-Body", comma.name);
    try std.testing.expectEqual(@as(f32, 3), comma.index);
    const life = "/d/Life -- Douglas Adams -- " ++
        "The hitchhiker's guide to the galaxy, bk_ 3, New -- x.kfx";
    const bk = series_from_file_name(life).?;
    try std.testing.expectEqual(@as(f32, 3), bk.index);
    try std.testing.expect(same_series(bk.name, s.name));
    const pan = "/d/[Hitchhiker's Guide to the Galaxy 01] \u{2022} The Hitchhiker's -- " ++
        "Adams -- 1992 -- Pan.kfx";
    const br = series_from_file_name(pan).?;
    try std.testing.expectEqualStrings("Hitchhiker's Guide to the Galaxy", br.name);
    try std.testing.expectEqual(@as(f32, 1), br.index);
    try std.testing.expect(same_series(br.name, s.name));
    // Said with "#", any name and number counts, and wins over brackets
    const chinese = series_from_file_name("/d/X -- Y -- \u{4e09}\u{4f53} #2 -- Z.kfx").?;
    try std.testing.expectEqualStrings("\u{4e09}\u{4f53}", chinese.name);
    const year = series_from_file_name("/d/X -- Y -- 1632 #2 -- Z.kfx").?;
    try std.testing.expectEqualStrings("1632", year.name);
    const perry = series_from_file_name("/d/X -- Y -- Perry Rhodan #2500 -- Z.kfx").?;
    try std.testing.expectEqual(@as(f32, 2500), perry.index);
    // Past the 9999 once believed
    const long = series_from_file_name("/d/X -- Y -- Long Saga #12000 -- Z.kfx").?;
    try std.testing.expectEqual(@as(f32, 12000), long.index);
    var label: [64]u8 = undefined;
    const e: Entry = .{
        .path = "/a",
        .title = "T",
        .author = "",
        .percent = 0,
        .last = 0,
        .series = .{ .name = "S", .index = max_index },
    };
    try std.testing.expectEqualStrings("S #16777215", series_label(&label, e).?);
    // The series named last, right before the extension
    const scarlet = "/d/A Study in Scarlet -- Arthur Conan Doyle -- Sherlock Holmes #1.epub";
    const last = series_from_file_name(scarlet).?;
    try std.testing.expectEqualStrings("Sherlock Holmes", last.name);
    try std.testing.expectEqual(@as(f32, 1), last.index);
    const epub_half = series_from_file_name("/d/X -- Y -- Saga #1.5.epub").?;
    try std.testing.expectEqual(@as(f32, 1.5), epub_half.index);
    const odyssey = "/d/[Book 2] Odyssey -- Homer -- Real Saga #5, 2003 -- Z.kfx";
    try std.testing.expectEqualStrings("Real Saga", series_from_file_name(odyssey).?.name);
}

test "a series stays together and in order when sorted" {
    var rows = [_]Entry{
        .{
            .path = "/a",
            .title = "Mostly Harmless",
            .author = "Adams, Douglas",
            .percent = 0,
            .last = 1,
            .series = .{ .name = "Hitchhiker's Guide", .index = 5 },
        },
        .{ .path = "/b", .title = "Artemis", .author = "Andy Weir", .percent = 0, .last = 1 },
        .{
            .path = "/c",
            .title = "The Restaurant",
            .author = "Adams, Douglas",
            .percent = 0,
            .last = 1,
            .series = .{ .name = "hitchhiker's guide", .index = 2 },
        },
        .{ .path = "/d", .title = "Zed", .author = "", .percent = 0, .last = 1 },
    };
    sort(&rows, .title);
    try std.testing.expectEqualStrings("Artemis", rows[0].title);
    try std.testing.expectEqualStrings("The Restaurant", rows[1].title);
    try std.testing.expectEqualStrings("Mostly Harmless", rows[2].title);
    sort(&rows, .author);
    try std.testing.expectEqualStrings("The Restaurant", rows[0].title);
    try std.testing.expectEqualStrings("Mostly Harmless", rows[1].title);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Hitchhiker's Guide #5", series_label(&buf, rows[1]).?);
}

test "a series place that isn't a number sorts last and keeps the sort whole" {
    var rows: [9]Entry = undefined;
    const titles = [_][]const u8{ "One", "Two", "Three", "Four", "Five", "Six", "Seven" };
    var prng = std.Random.DefaultPrng.init(42);
    for (0..200) |_| {
        for (&rows, 0..) |*row, i| {
            const in_series = i < titles.len;
            row.* = .{
                .path = "/b",
                .title = if (in_series) titles[i] else "Loose",
                .author = "Same Author",
                .percent = 0,
                .last = 1,
                .series = if (in_series) .{
                    .name = "Saga",
                    .index = if (i == 3) std.math.nan(f32) else @floatFromInt(i + 1),
                } else null,
            };
        }
        prng.random().shuffle(Entry, &rows);
        for ([_]Order{ .title, .author, .series }) |order| {
            sort(&rows, order);
            var places: [9]f32 = undefined;
            var count: u32 = 0;
            for (rows) |row| {
                const s = row.series orelse continue;
                places[count] = s.index;
                count += 1;
            }
            try std.testing.expectEqual(@as(u32, titles.len), count);
            try std.testing.expect(std.math.isNan(places[count - 1]));
            for (1..count - 1) |i| try std.testing.expect(places[i - 1] < places[i]);
        }
    }
}

test "hero is the latest book in progress, and leaves the grid" {
    const rows = [_]Entry{
        .{ .path = "/a", .title = "Done", .author = "", .percent = 99, .last = 3 },
        .{ .path = "/b", .title = "Fresh", .author = "", .percent = 0, .last = 2 },
        .{ .path = "/c", .title = "Now", .author = "", .percent = 34, .last = 1 },
    };
    const hero = pick_hero(InList{ .entries = &rows });
    try std.testing.expectEqual(@as(u32, 2), hero.?);
    var out: [3]u32 = undefined;
    try std.testing.expectEqual(@as(u32, 2), select(&rows, look(.all, ""), hero, &out));
    try std.testing.expectEqual(@as(u32, 1), select(&rows, look(.unread, ""), hero, &out));
    try std.testing.expectEqual(@as(u32, 1), out[0]);
    try std.testing.expectEqual(@as(u32, 1), select(&rows, look(.read, ""), hero, &out));
    try std.testing.expectEqual(@as(u32, 0), out[0]);
}

/// A view of the tests' books, in documents folder `/d`.
fn look(filter: Filter, words: []const u8) Through {
    return .{ .filter = filter, .words = words, .documents = "/d", .lists = &.every };
}

test "an article is a book in the documents' Articles folder, or a list's in it" {
    try std.testing.expect(is_article("/d/Articles/A post.epub", "/d"));
    try std.testing.expect(is_article("/d/Articles/My List/A post.epub", "/d"));
    try std.testing.expect(!is_article("/d/Notes/Articles/A post.epub", "/d"));
    try std.testing.expect(!is_article("/d/Articles.epub", "/d"));
    try std.testing.expect(!is_article("/elsewhere/Articles/x.epub", "/d"));
}

test "a reading list's articles are those in its own folder, and every article with none" {
    const own = "/d/Articles/My List/A post.epub";
    // Retitled since: its articles still those of the folder kept for it
    const one: Lists = .{ .one = .of(1, "Retitled", "My List") };
    const every: Lists = .every;
    try std.testing.expect(one.have_article(own, "/d"));
    try std.testing.expect(every.have_article(own, "/d"));
    try std.testing.expect(!one.have_article("/d/Articles/My Lists/x.epub", "/d"));
    try std.testing.expect(!one.have_article("/d/Articles/Retitled/x.epub", "/d"));
    // Saved alone, not from the list
    try std.testing.expect(!one.have_article("/d/Articles/A post.epub", "/d"));
    try std.testing.expect(!one.have_article("/d/Articles/My List", "/d")); // Its folder
    try std.testing.expect(!every.have_article("/d/Notes/x.epub", "/d"));
    // Its items alone counted and got, or every list's
    try std.testing.expect(one.takes(1));
    try std.testing.expect(!one.takes(2));
    try std.testing.expect(every.takes(2));
}

test "a hidden book shows under the hidden filter alone, and a downloaded one is here" {
    var here: Entry = .{ .path = "/a", .title = "Here", .author = "", .percent = 0, .last = 1 };
    var away = here;
    away.availability = .cloud;
    var hidden = away;
    hidden.hidden = true;
    for (std.enums.values(Filter)) |f| {
        try std.testing.expectEqual(f == .hidden, lets_through(hidden, look(f, "")));
        if (f == .hidden) try std.testing.expect(!lets_through(away, look(f, "")));
    }
    try std.testing.expect(lets_through(here, look(.downloaded, "")));
    try std.testing.expect(!lets_through(away, look(.downloaded, "")));
    try std.testing.expect(lets_through(away, look(.all, "")));
    here.availability = .downloading;
    try std.testing.expect(!lets_through(here, look(.downloaded, "")));
}

test "search keeps books whose title or author match" {
    const rows = [_]Entry{
        .{ .path = "/a", .title = "Artemis", .author = "Andy Weir", .percent = 0, .last = 1 },
        .{
            .path = "/b",
            .title = "Skeleton Crew",
            .author = "King, Stephen",
            .percent = 0,
            .last = 1,
        },
        .{
            .path = "/c",
            .title = "Project Hail Mary",
            .author = "Andy Weir",
            .percent = 100,
            .last = 1,
        },
    };
    var out: [3]u32 = undefined;
    try std.testing.expectEqual(@as(u32, 2), select(&rows, look(.all, "weir"), null, &out));
    try std.testing.expectEqual(@as(u32, 1), select(&rows, look(.all, "SKELETON"), null, &out));
    try std.testing.expectEqual(@as(u32, 1), out[0]);
    try std.testing.expectEqual(@as(u32, 1), select(&rows, look(.read, "weir"), null, &out));
    try std.testing.expectEqual(@as(u32, 0), select(&rows, look(.all, "tolkien"), null, &out));
    var one: [1]u32 = undefined;
    try std.testing.expectEqual(@as(u32, 1), select(&rows, look(.all, "weir"), null, &one));
}

test "with nothing in progress the hero is the latest opened, never one just downloaded" {
    var rows = [_]Entry{
        .{ .path = "/a", .title = "Old", .author = "", .percent = 100, .last = 1 },
        .{ .path = "/b", .title = "New", .author = "", .percent = 100, .last = 5 },
        // Downloaded since: dated by the device as it came, never opened
        .{ .path = "/c", .title = "Down", .author = "", .percent = 0, .last = 9 },
    };
    try std.testing.expectEqual(@as(u32, 1), pick_hero(InList{ .entries = &rows }).?);
    // None read: the first here
    for (&rows) |*e| e.percent = 0;
    try std.testing.expectEqual(@as(u32, 0), pick_hero(InList{ .entries = &rows }).?);
}

test "a book sorts in the same place in the cloud, coming down and here, until it's read" {
    // Added in the order they're listed, newest first: its date the account's, which
    // the device keeps as the book comes down (kindle/catalog_export.zig `added_date`)
    const read = Entry{
        .path = "/r",
        .title = "Alpha",
        .author = "",
        .percent = 40,
        .last = 35,
        .added = 30,
    };
    const before_download = Entry{
        .path = "",
        .title = "Middle",
        .author = "",
        .percent = 0,
        .last = 3,
        .added = 20,
        .availability = .cloud,
    };
    const unread = Entry{
        .path = "/u",
        .title = "Zulu",
        .author = "",
        .percent = 0,
        .last = 1,
        .added = 10,
    };
    // Coming down, then here: the device dates it each time, which isn't reading
    var coming = before_download;
    coming.availability = .downloading;
    coming.path = "/a";
    coming.last = 9;
    var here = coming;
    here.availability = .local;
    for ([_]Order{ .recent, .progress, .title, .author, .added, .series }) |order| {
        for ([_]Entry{ before_download, coming, here }) |asked| {
            var rows = [_]Entry{ unread, asked, read };
            sort(&rows, order);
            const place = for (rows, 0..) |e, i| {
                if (std.mem.eql(u8, e.title, asked.title)) break i;
            } else unreachable;
            try std.testing.expectEqual(@as(usize, 1), place);
        }
    }
    // Read, it's the latest
    var opened = here;
    opened.percent = 3;
    opened.last = 40;
    var rows = [_]Entry{ unread, opened, read };
    sort(&rows, .recent);
    try std.testing.expectEqualStrings("Middle", rows[0].title);
}

test "recently, a book just added stands before books read before it came" {
    const read = Entry{ .path = "/r", .title = "Read", .author = "", .percent = 40, .last = 20 };
    var got = Entry{ .path = "/g", .title = "Got", .author = "", .percent = 0, .last = 0 };
    got.added = 30; // Got after the other was last read
    var rows = [_]Entry{ read, got };
    sort(&rows, .recent);
    try std.testing.expectEqualStrings("Got", rows[0].title);
    got.added = 10; // Got before it
    rows = .{ read, got };
    sort(&rows, .recent);
    try std.testing.expectEqualStrings("Read", rows[0].title);
}

test "a book counts as opened once read past stock's 1% or read in noface" {
    const fresh = Entry{ .path = "/a", .title = "New", .author = "", .percent = 1, .last = 9 };
    try std.testing.expect(!fresh.was_opened());
    try std.testing.expect((Entry{
        .path = "/b",
        .title = "B",
        .author = "",
        .percent = 1,
        .last = 9,
        .seconds_read = 30,
    }).was_opened());
    try std.testing.expect((Entry{
        .path = "/c",
        .title = "C",
        .author = "",
        .percent = 5,
        .last = 9,
    }).was_opened());
}

test "a new book at one percent is not in progress" {
    const fresh = Entry{ .path = "/a", .title = "New", .author = "", .percent = 1, .last = 9 };
    const going = Entry{ .path = "/b", .title = "Going", .author = "", .percent = 2, .last = 1 };
    try std.testing.expect(!fresh.in_progress());
    try std.testing.expect(going.in_progress());
    const rows = [_]Entry{ fresh, going };
    try std.testing.expectEqual(@as(u32, 1), pick_hero(InList{ .entries = &rows }).?);
}

test "by series: the latest series first, each in order, then the rest" {
    var entries = [_]Entry{
        .{ .path = "/a", .title = "Loose", .author = "", .percent = 0, .last = 50 },
        .{
            .path = "/b",
            .title = "Dune 2",
            .author = "",
            .percent = 0,
            .last = 1,
            .series = .{ .name = "Dune", .index = 2 },
        },
        .{
            .path = "/c",
            .title = "TBP 1",
            .author = "",
            .percent = 100,
            .last = 30,
            .series = .{ .name = "Three-Body", .index = 1 },
        },
        .{
            .path = "/d",
            .title = "Dune 1",
            .author = "",
            .percent = 100,
            .last = 5,
            .series = .{ .name = "Dune", .index = 1 },
        },
        .{
            .path = "/e",
            .title = "TBP 2",
            .author = "",
            .percent = 40,
            .last = 40,
            .series = .{ .name = "Three-Body", .index = 2 },
            .availability = .cloud,
        },
    };
    sort(&entries, .series);
    const want = [_][]const u8{ "TBP 1", "TBP 2", "Dune 1", "Dune 2", "Loose" };
    for (want, entries) |w, e| try std.testing.expectEqualStrings(w, e.title);
}

test "next in a series skips what's read" {
    const entries = [_]Entry{
        .{
            .path = "/a",
            .title = "One",
            .author = "",
            .percent = 100,
            .last = 0,
            .series = .{ .name = "S", .index = 1 },
        },
        .{
            .path = "/b",
            .title = "Three",
            .author = "",
            .percent = 0,
            .last = 0,
            .series = .{ .name = "S", .index = 3 },
        },
        .{
            .path = "/c",
            .title = "Two",
            .author = "",
            .percent = 100,
            .last = 0,
            .series = .{ .name = "S", .index = 2 },
        },
        .{
            .path = "/d",
            .title = "Other",
            .author = "",
            .percent = 0,
            .last = 0,
            .series = .{ .name = "T", .index = 2 },
        },
    };
    const listed: InList = .{ .entries = &entries };
    try std.testing.expectEqual(@as(u32, 1), next_in_series(listed, entries[0].series.?).?);
    try std.testing.expect(next_in_series(listed, entries[1].series.?) == null);
}

test "sorting by title holds together when one series is named with and without The" {
    const rows = [_]Entry{
        .{
            .path = "/a",
            .title = "Hitchhiker",
            .author = "",
            .percent = 0,
            .last = 1,
            .series = .{ .name = "The Hitchhiker's Guide", .index = 1 },
        },
        .{
            .path = "/b",
            .title = "Restaurant",
            .author = "",
            .percent = 0,
            .last = 1,
            .series = .{ .name = "Hitchhiker's Guide", .index = 2 },
        },
        .{ .path = "/c", .title = "Last Chance to See", .author = "", .percent = 0, .last = 1 },
        .{ .path = "/d", .title = "Hitchhiker's Guide", .author = "", .percent = 0, .last = 1 },
    };
    // Every starting order gives the same result
    const want = [_][]const u8{
        "Hitchhiker's Guide",
        "Hitchhiker",
        "Restaurant",
        "Last Chance to See",
    };
    var seen: std.StaticBitSet(256) = .empty;
    for (0..24) |n| {
        // The nth order: Fisher-Yates, its choices the digits of n, base 4, 3, 2, 1
        var perm = [_]usize{ 0, 1, 2, 3 };
        var digits = n;
        for (0..perm.len) |i| {
            std.mem.swap(usize, &perm[i], &perm[i + digits % (perm.len - i)]);
            digits /= perm.len - i;
        }
        seen.set(perm[0] << 6 | perm[1] << 4 | perm[2] << 2 | perm[3]);
        var shuffled: [4]Entry = undefined;
        for (perm, &shuffled) |p, *e| e.* = rows[p];
        sort(&shuffled, .title);
        for (want, shuffled) |w, e| try std.testing.expectEqualStrings(w, e.title);
    }
    try std.testing.expectEqual(24, seen.count()); // Each order once
    for (0..rows.len) |i| for (0..rows.len) |j| {
        // Never both before the other
        try std.testing.expect(!(by_title(rows[i], rows[j]) and by_title(rows[j], rows[i])));
    };
}

test "volumes and parts aren't series" {
    const none = [_][]const u8{
        "/mnt/us/documents/Works -- Author -- Volume 2, 2, 1969 -- Pub.epub",
        "/mnt/us/documents/Works -- Author -- Vol. 1, 3, 1997 -- Pub.epub",
        "/mnt/us/documents/Works -- Author -- Part 2, 1, 2001 -- Pub.epub",
    };
    for (none) |path| try std.testing.expect(series_from_file_name(path) == null);
    const torturer = "/mnt/us/documents/[Book of the New Sun 01] The Shadow of the Torturer" ++
        " -- Gene Wolfe.kfx";
    const sun = series_from_file_name(torturer).?;
    try std.testing.expectEqualStrings("Book of the New Sun", sun.name);
}

test "series with Book inside the name are found, ISBNs after # aren't numbers" {
    const gardens = "/mnt/us/documents/Gardens of the Moon -- Steven Erikson -- " ++
        "Malazan Book of the Fallen, 1, 2004 -- Tor.kfx";
    const malazan = series_from_file_name(gardens).?;
    try std.testing.expectEqualStrings("Malazan Book of the Fallen", malazan.name);
    try std.testing.expectEqual(@as(f32, 1), malazan.index);
    const too_big = "/mnt/us/documents/Title -- Author -- Saga #5000000000.kfx";
    try std.testing.expect(series_from_file_name(too_big) == null);
    const isbn = "/mnt/us/documents/Title -- Author -- Saga #9780141439518.kfx";
    try std.testing.expect(series_from_file_name(isbn) == null);
}

test "series order gives each book its series' latest reading, as comparing all pairs did" {
    const names = [_]?[]const u8{ null, "Dune", "the dune", "Saga", "THE SAGA", "Other" };
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var rows: [300]Entry = undefined;
    for (&rows, 0..) |*row, i| {
        row.* = .{
            .path = "/b",
            .title = "T",
            .author = "",
            .percent = random.uintLessThan(u32, 101),
            .last = random.uintLessThan(u64, 1000),
            .seconds_read = if (i % 3 == 0) 10 else 0,
            .series = if (names[random.uintLessThan(u32, names.len)]) |name| .{
                .name = name,
                .index = @floatFromInt(random.uintLessThan(u32, 9)),
            } else null,
        };
    }
    sort(&rows, .series);
    for (rows) |e| {
        const s = e.series orelse continue;
        var latest: u64 = 0;
        for (rows) |o| {
            const theirs = o.series orelse continue;
            if (same_series(theirs.name, s.name) and o.was_opened()) latest = @max(latest, o.last);
        }
        try std.testing.expectEqual(latest, s.last);
    }
}

test "a series is the same whatever the case of its accented letters" {
    // "les âmes" typed is saved as "Les Âmes": the series the books' own say "Les âmes"
    try std.testing.expect(same_series("Les \u{e2}mes", "Les \u{c2}mes"));
    try std.testing.expect(same_series("The Hobbit", "the hobbit"));
    try std.testing.expect(!same_series("Les \u{e2}mes", "Les ames"));
}

test "time left is shown only for a book being read, its words and its own speed known" {
    var e: Entry = .{ .path = "/b.epub", .title = "B", .author = "", .percent = 40, .last = 1 };
    try std.testing.expectEqual(TimeLeft.none, e.time_left()); // Not counted yet
    e.words_left = 60000;
    try std.testing.expectEqual(TimeLeft.learning, e.time_left());
    e.wpm = 200; // The book's own, once learned
    try std.testing.expectEqual(TimeLeft{ .minutes = 300 }, e.time_left());
    e.words_left = 0;
    try std.testing.expectEqual(TimeLeft.none, e.time_left());
    e.words_left = 60000;
    e.finished = true;
    try std.testing.expectEqual(TimeLeft.none, e.time_left());
}
