//! The library catalog: the books on the device and in the cloud, how they sort,
//! filter, and which one leads the home screen; and what the library is given to read
//! the device's own list of books by (`Source`). Plain data, no drawing.
const std = @import("std");
const assert = std.debug.assert;
const search = @import("search.zig");
const unicode = @import("../text/unicode.zig");
const stats = @import("stats.zig");
const Key = @import("sort_key.zig").Key;
const saved_name = @import("saved_name.zig");

pub const Availability = enum { local, cloud, downloading };

/// The longest id the device's catalog gives a book (its key, its kind, its GUID): one
/// longer is never used, so whatever is built from them fits its buffer.
pub const id_bytes_max = 64;

/// One of a book's ids, copied, so nothing of the library's is borrowed: empty when it's
/// longer than any used.
pub const Id = struct {
    bytes: [id_bytes_max]u8 = undefined,
    len: u8 = 0,

    pub fn of(text: []const u8) Id {
        var id: Id = .{};
        if (text.len > id.bytes.len) return id;
        @memcpy(id.bytes[0..text.len], text);
        id.len = @intCast(text.len);
        return id;
    }

    pub fn slice(id: *const Id) []const u8 {
        assert(id.len <= id.bytes.len);
        return id.bytes[0..id.len];
    }
};

/// One line of the device's own list of books read into a book, its texts from the caller's
/// allocator, or null for a line that names none or can't be read. A book always has a title.
pub const ParseRow = fn (std.mem.Allocator, []const u8) error{OutOfMemory}!?Entry;

/// Every line of the device's own list, `data`, read by `parse_row` into the books it names,
/// in `alloc`, which owns the slice and their texts.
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
    const each_from_a_line_of_its_own = out.items.len <= data.len;
    assert(each_from_a_line_of_its_own);
    for (out.items) |entry| {
        if (entry.availability == .local) assert(entry.path.len > 0);
    }
    return out.toOwnedSlice(alloc);
}

/// Where the library reads the device's own books, and how: given to it, as it can't ask the
/// device itself.
pub const Source = struct {
    /// The list file the launcher names (src/launch.zig): one a device with no catalog never
    /// writes.
    path: [:0]const u8,
    parse_row: *const ParseRow,
    /// Whether a book's file being downloaded is whole now.
    downloaded: *const fn ([:0]const u8) bool,
};

/// Where a book in the library came from: the device's catalog, or noface's own walk of
/// the documents folder, which found it of `Format`. Set by the library's build.
pub const Origin = union(enum) {
    device,
    walked: Format,
};

/// What a book noface's walk found is, by its bytes (formats.zig `kind`).
pub const Format = enum {
    epub,
    pdf,
    /// A PDF the empty password doesn't open (pdf/info.zig `About.locked`): listed by its
    /// file's name, without a cover, and asked its password as it's opened.
    locked_pdf,
    /// Listed by its file's name alone, as it was too large to read whole, or damaged: read
    /// again by each build till it reads whole (library/builder.zig `LastBuild.known_if`).
    by_name,
};

/// What noface has of a book's cover picture: the device's own, for a book of its catalog, or
/// one noface makes (screens/books.zig `make_cover`), for one its walk found.
pub const CoverState = enum(u2) {
    /// No picture: its title is set in type.
    none,
    /// Its picture is in the book, not yet saved at `Entry.thumbnail`: made as the library
    /// first shows it, its title set in type till then, and tried again when it can't be yet.
    unmade,
    /// Saved at `Entry.thumbnail`, and shown.
    saved,
    /// Its picture can't be made (one noface doesn't decode, a PDF whose first page
    /// won't draw): set in type, and not tried again until its file changes.
    failed,

    /// Whether a book of `origin` may have it: the device's own covers aren't noface's to
    /// make, and a PDF locked with a password shows none.
    pub fn fits(cover: CoverState, origin: Origin) bool {
        return switch (origin) {
            .device => cover == .none or cover == .saved,
            .walked => |format| format != .locked_pdf or cover == .none,
        };
    }
};

/// How far the reader is in a book: what reading or marking it changes, kept by the
/// open book as it's read and saved into the library's record as it closes.
pub const Progress = struct {
    percent: u32,
    last: u64,
    /// Read: the one mark of it (`is_read`), set by a turn past the book's last page or by
    /// marking it read, and cleared only by marking it unread, wherever the place is.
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

    /// Read, by its mark alone (`finished`): how far in it is says nothing of it.
    pub fn is_read(p: Progress) bool {
        return p.finished;
    }
};

/// A book's place outside noface, as the device keeps it: its position, in the device's
/// own numbering, and when it was made, in seconds.
pub const OutsidePlace = struct { short: u32, last: u64 };

/// A book's time left, as the library says it: nothing, still learning its speed, or minutes.
pub const TimeLeft = union(enum) { none, learning, minutes: u64 };

pub const Entry = struct {
    path: [:0]const u8,
    title: []const u8,
    author: []const u8,
    percent: u32,
    last: u64,
    /// Read: as `Progress.finished`.
    finished: bool = false,
    /// Time spent reading it in noface.
    seconds_read: u64 = 0,
    /// Words from its place to its end, as noface last saved them with the place: null
    /// when not known, or when the place is now the stock reader's.
    words_left: ?u64 = null,
    /// The book's own words a minute, once learned (stats.zig `BookSpeed`): its time left goes
    /// by it.
    wpm: ?u32 = null,
    device_percent: u32 = 0,
    device_last: u64 = 0,
    /// Where its cover's picture is kept, or is to be (`cover`): null for a book with
    /// none to keep.
    thumbnail: ?[:0]const u8 = null,
    cover: CoverState = .none,
    /// Its file's size and change time as the library last read it, for a book noface's walk
    /// found, so a file replaced under the same name is told from it (ui/covers.zig `Source`).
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
    /// The latest place the device's own software has for it from any device: how far in it is,
    /// once noface knows where the book ends in that numbering (sys/state.zig `outside_end`).
    outside: ?OutsidePlace = null,
    /// The series it belongs to, when known.
    series: ?Series = null,
    /// Listed by the device's catalog, or found by noface's own walk (`Origin`).
    origin: Origin = .device,
    /// Hidden from the library (model/hidden.zig): shown only among the hidden books,
    /// and offered to be shown again.
    hidden: bool = false,
    /// The name its author sorts under (`surname`), found once a book, for sorting by author.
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

    /// A picture has a place to be kept, and only some books may have one (`CoverState.fits`).
    pub fn cover_invariants(e: Entry) void {
        if (e.cover != .none) assert(e.thumbnail != null);
        assert(e.cover.fits(e.origin));
    }

    /// Whether the library's build found it locked with a password (`Format.locked_pdf`):
    /// it's asked for as the book opens, never tried without one first.
    pub fn needs_password(e: Entry) bool {
        return switch (e.origin) {
            .device => false,
            .walked => |format| format == .locked_pdf,
        };
    }

    /// When it was last read: its last-opened date once it was opened, else none (0), as the
    /// device dates a book as it downloads it too.
    pub fn last_read(e: Entry) u64 {
        return if (e.was_opened()) e.last else 0;
    }

    /// Started but not finished, which is what the hero leads with: opened, on any
    /// page, the first too, and not read.
    pub fn in_progress(e: Entry) bool {
        return !e.is_read() and e.was_opened();
    }

    /// How long is left to read, at the book's own speed: nothing to say for a book
    /// read, or one whose words left aren't known, and still learning until its speed is.
    pub fn time_left(e: Entry) TimeLeft {
        if (e.is_read()) return .none;
        const words = e.words_left orelse return .none;
        const at_its_end = words == 0;
        if (at_its_end) return .none;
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

/// Which of the library's books show. Those hidden from it (model/hidden.zig) show under
/// `hidden` alone.
pub const Filter = enum {
    all,
    unread,
    read,
    downloaded,
    /// The web articles saved, by hand or from a reading list: books in the Articles
    /// folder (`articles_folder`).
    articles,
    hidden,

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

/// The device's own reader gives new books 1% before they're opened.
const untouched_percent = 1;

comptime {
    assert(untouched_percent < 100);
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

/// Whether `a` goes before `b` in `order`: by their numbers where those tell, else by their
/// texts. A book in the cloud, coming down or here is ordered alike, so it stays in its place.
fn before(order: Order, a: Entry, b: Entry) bool {
    if (before_by_numbers(order, .of(a), .of(b))) |by_numbers| return by_numbers;
    return switch (order) {
        .recent, .progress => by_title(a, b),
        .title => by_title(a, b),
        .author => by_author(a, b),
        .series => by_series(a, b),
        .added => @panic("when they were added always tells one book from another"),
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

    /// How lately the book came to the reader's hand: when it was last read, or added, if that's
    /// later. Coming down to the device doesn't change when a book of the account's was added.
    pub fn latest(n: Numbers) u64 {
        const result = @max(n.last_read, n.added);
        assert(result >= n.last_read);
        assert(result >= n.added);
        return result;
    }
};

/// Whether `a` goes before `b` in `order` by their numbers alone, asked first as it reads no
/// texts: null when only their texts can tell, a tie or an order by texts.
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
fn by_series(a: Entry, b: Entry) bool {
    const sa = a.series orelse {
        const series_come_first = b.series != null;
        if (series_come_first) return false;
        return by_recent(a, b);
    };
    const sb = b.series orelse return true;
    const key_a = series_key(sa);
    const key_b = series_key(sb);
    if (!unicode.eql_ignoring_case(key_a, key_b)) {
        if (sa.last != sb.last) return sa.last > sb.last;
        return unicode.less_ignoring_case(key_a, key_b);
    }
    const in_the_series_order = by_title(a, b);
    return in_the_series_order;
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
    assert(mine.name.len > 0);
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

/// Where a book stands, for sorting by progress: under way first, then never opened, then
/// read.
fn stage(e: Entry) u2 {
    if (e.is_read()) return 2;
    return if (e.was_opened()) 0 else 1;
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

/// Alphabetical by series or title; within one, the books outside a series, then the series in
/// its order, then by title. One key decides: a comparison at odds with itself crashes a sort.
fn by_title(a: Entry, b: Entry) bool {
    const ka = title_key(a);
    const kb = title_key(b);
    if (!unicode.eql_ignoring_case(ka, kb)) return unicode.less_ignoring_case(ka, kb);
    if (a.series) |x| {
        const y = b.series orelse return false;
        if (series_place(x) != series_place(y)) return series_place(x) < series_place(y);
    } else if (b.series != null) return true;
    return unicode.less_ignoring_case(a.title, b.title);
}

/// Adds to `key` what puts book `e` in order by title, as `by_title` does.
pub fn add_title(key: *Key, e: *const Entry) void {
    key.add_text(title_key(e.*));
    key.add_number(u8, @intFromBool(e.series != null));
    if (e.series) |s| key.add_place(series_place(s));
    key.add_text(e.title);
}

/// A book's series: its name, never empty, and the book's place in it, 2 for "#2". `last`,
/// when any book of it was last read, is set only by a sort by series (`series_last_max`).
pub const Series = struct { name: []const u8, index: f32, last: u64 = 0 };

/// What a book's file name says of it, for a book that gives no title of its own. A shared
/// library writes three fields or more, apart by " -- ": title, author, series and number.
pub const FileName = struct {
    /// The name without its folder or extension, or a shared library's first field.
    title: []const u8,
    /// Whether it's written as a shared library writes its names.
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
        const empty_only_if_it_was = (len > 0) == (name.title.len > 0);
        assert(empty_only_if_it_was);
        return buf[0..len];
    }
};

/// What the file at `path` says of its book by its name (`FileName`).
pub fn file_name(path: []const u8) FileName {
    const base = std.fs.path.basename(path);
    const stem = without_extension(base);
    var fields = std.mem.splitSequence(u8, stem, " -- ");
    const first = fields.first();
    _ = fields.next();
    const third = fields.next();
    const shared = third != null and first.len > 0;
    const name: FileName = .{
        .title = if (shared) first else stem,
        .shared = shared,
        .series = series_of_fields(first, third orelse ""),
    };
    assert(name.title.len <= stem.len);
    const every_name_gives_a_title = base.len == 0 or name.title.len > 0;
    assert(every_name_gives_a_title);
    return name;
}

/// A file's name without its extension: a dot with something before it and a letter after, so
/// "Saga #1.epub" ends in a 1, and "Saga #1.5" and ".kfx" have none.
fn without_extension(base: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return base;
    const has_letters = for (base[dot + 1 ..]) |c| {
        if (std.ascii.isAlphabetic(c)) break true;
    } else false;
    return if (has_letters and dot > 0) base[0..dot] else base;
}

/// A series and a book's place in it, from a shared library's first and third fields: stated
/// as "Saga #2, 1980", else guessed from "[Saga 01] ..." or "Saga, 3, 2016" ("Saga, bk_ 3").
fn series_of_fields(first: []const u8, third: []const u8) ?Series {
    const one_field_each = std.mem.indexOf(u8, first, " -- ") == null and
        std.mem.indexOf(u8, third, " -- ") == null;
    assert(one_field_each);
    if (std.mem.lastIndexOf(u8, third, " #")) |hash| {
        var number = third[hash + 2 ..];
        if (std.mem.indexOfScalar(u8, number, ',')) |comma| number = number[0..comma];
        if (named(third[0..hash], number, .stated)) |found| return found;
    }
    if (bracketed(first)) |found| return found;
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
    const seven_fields = "/d/T -- A -- S #1 -- P -- 2020 -- f00d -- Shared.epub";
    const name = file_name(seven_fields);
    try std.testing.expectEqualStrings("T", name.title_into(&buf));
    try std.testing.expectEqualStrings("S", name.series.?.name);
}

test "a file's name not as shared libraries write theirs is the title whole" {
    var buf: [256]u8 = undefined;
    const two_fields = file_name("/d/A -- B.pdf");
    try std.testing.expectEqualStrings("A -- B", two_fields.title_into(&buf));
    const no_colon_put_back = file_name("/d/A _ B.pdf");
    try std.testing.expectEqualStrings("A _ B", no_colon_put_back.title_into(&buf));
    const first_field_empty = file_name("/d/ -- x -- y.pdf");
    try std.testing.expectEqualStrings(" -- x -- y", first_field_empty.title);
}

test "a file's name loses its extension, one with nothing before it kept whole" {
    try std.testing.expectEqualStrings("Dune", file_name("/d/Dune.epub").title);
    try std.testing.expectEqualStrings("Dune 1.5", file_name("/d/Dune 1.5").title);
    try std.testing.expectEqualStrings(".kfx", file_name("/d/.kfx").title);
}

/// Whether `text` reads back whole as a field of a line of noface's own files, apart by tabs
/// (model/hidden.zig, model/series_override.zig).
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
    assert(first[0] == '[');
    const inside = first[1..close];
    const space = std.mem.lastIndexOfScalar(u8, inside, ' ') orelse return null;
    assert(space < inside.len);
    return named(inside[0..space], inside[space + 1 ..], .guessed);
}

/// Whether a file's name says a series outright ("#2"), so any name and number is taken, or
/// it's guessed from how names are often written, so held to more (`believed_guess`).
const Sureness = enum { stated, guessed };

/// The highest place in a series noface believes, which an f32 holds exactly: past any series
/// (Perry Rhodan is past 3000), short of an ISBN or a date written as one number.
pub const max_index = (1 << 24) - 1;

/// Words that make a guessed name not a series when they end it ("Penguin Edition") or a number
/// follows them ("Volume 2"), and are fine inside one ("Malazan Book of the Fallen").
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
    for (not_series) |word| {
        for (word) |c| {
            const matched_ignoring_case = std.ascii.isLower(c);
            assert(matched_ignoring_case);
        }
    }
}

/// A series named `name_part`, a book's place in it `number_part`: null for no place in one.
fn named(name_part: []const u8, number_part: []const u8, sureness: Sureness) ?Series {
    const name = std.mem.trim(u8, name_part, " ");
    const index = std.fmt.parseFloat(f32, std.mem.trim(u8, number_part, " _")) catch return null;
    const could_be_a_place = index >= 0 and index <= max_index;
    if (name.len == 0 or !could_be_a_place) return null;
    if (sureness == .guessed and !believed_guess(name, index)) return null;
    assert(name.len > 0);
    assert(index <= max_index);
    return .{ .name = name, .index = index };
}

/// Whether a series only guessed from a file's name is one: its name has letters, in any
/// script, so isn't a year, its place is a small number, and it's no edition or volume.
fn believed_guess(name: []const u8, index: f32) bool {
    if (!unicode.has_letter(name) or index > guessed_index_max) return false;
    var words = std.mem.tokenizeScalar(u8, name, ' ');
    while (words.next()) |w| {
        const bare = std.mem.trimEnd(u8, w, ".,");
        const is_bad = for (not_series) |bad| {
            if (unicode.eql_ignoring_case(bare, bad)) break true;
        } else false;
        if (!is_bad) continue;
        const after = words.peek() orelse return false;
        const numbered = std.ascii.isDigit(after[0]);
        if (numbered) return false;
    }
    return true;
}

/// Whether two series names are the same series: "The Hitchhiker's Guide to the
/// Galaxy" and "hitchhiker's guide to the galaxy" are.
pub fn same_series(a: []const u8, b: []const u8) bool {
    assert(a.len > 0);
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

/// By surname, then the rest of the name, then title, an author's series in order among their
/// other books. Books with no author go last.
fn by_author(a: Entry, b: Entry) bool {
    const same_author = unicode.eql_ignoring_case(a.author, b.author);
    if (same_author) return by_title(a, b);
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
    /// An item's book, its series' `last` and its surname as last set.
    pub fn entry(_: Listed, e: Entry) Entry {
        return e;
    }

    /// What the book is ordered by before its texts: only what the order compares by need be
    /// right, and it should be quicker to find than the entry.
    pub fn numbers(_: Listed, e: Entry) Numbers {
        return .of(e);
    }

    /// Readies an item for `numbers`, before a sort that goes by them first.
    pub fn set_numbers(_: Listed, _: *Entry) void {}

    /// Sets when any book of the item's series was last read, never past `series_last_max`:
    /// only for a book in a series.
    pub fn set_series_last(_: Listed, e: *Entry, last: u64) void {
        assert(last <= series_last_max);
        e.series.?.last = last;
    }

    /// Readies an item for a sort by author.
    pub fn set_surname(_: Listed, e: *Entry) void {
        e.surname = surname(e.author);
    }
};

/// The latest `Series.last`, in seconds since 1970: 2106, which the library keeps in 4 bytes.
/// A later time can only come from a broken file, and sorts as this one.
pub const series_last_max: u64 = std.math.maxInt(u32);

/// Sorts `items`, each standing for a book, as `order` has the books: entries, or ids of books
/// kept elsewhere. `books` finds an item's book and readies items as `Listed` does.
pub fn sort_by(comptime T: type, items: []T, order: Order, books: anytype) void {
    assert(items.len <= std.math.maxInt(u32));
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

/// Gives each book of a series when any book of it was last read, for `by_series`. Sorted by
/// series name first, so each series is one run of books, read in one pass.
fn series_last_set(comptime T: type, items: []T, books: anytype) void {
    const Books = @TypeOf(books);
    const by_name = struct {
        fn less(b: Books, x: T, y: T) bool {
            return unicode.less_ignoring_case(group_key(b.entry(x)), group_key(b.entry(y)));
        }
    }.less;
    std.mem.sort(T, items, books, by_name);
    var run_first: u32 = 0;
    for (1..items.len + 1) |i| {
        const first = books.entry(items[run_first]);
        const ends = i == items.len or
            !unicode.eql_ignoring_case(group_key(books.entry(items[i])), group_key(first));
        if (!ends) continue;
        defer run_first = @intCast(i);
        const outside_any_series = first.series == null;
        if (outside_any_series) continue;
        var latest: u64 = 0;
        for (items[run_first..i]) |item| {
            latest = @max(latest, @min(books.entry(item).last_read(), series_last_max));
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
    const apart_from_those_outside_any = key.len > 0;
    assert(apart_from_those_outside_any);
    return key;
}

/// The name a series is grouped under: without its "The", ignoring case.
fn series_key(s: Series) []const u8 {
    assert(s.name.len > 0);
    const key = without_the(s.name);
    assert(key.len > 0);
    return key;
}

/// The book for the hero, as its index among `books`: the latest in progress on this device,
/// or else the latest read, or the first here when none has been.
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
    const can_be_opened = books.at(hero).is_local();
    assert(can_be_opened);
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

/// One reading list whose articles a view shows alone: its key (source_lines.zig `key`), its
/// name, and the folder its articles are in, kept when it's renamed (`Store.folder_of`).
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
        const one_folder = std.mem.indexOfScalar(u8, list_folder, '/') == null;
        assert(one_folder);
        var one: OneList = .{ .key = key };
        one.name_len = @intCast(unicode.copy_cut(&one.name_buffer, list_name).len);
        one.folder_len = @intCast(unicode.copy_cut(&one.folder_buffer, list_folder).len);
        const first_character_fits = one.folder_len > 0;
        assert(first_character_fits);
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

/// What a view of the library lets through: its filter, the words searched for (empty for
/// none), the documents folder, and the reading lists its articles are of, the look's.
pub const Through = struct {
    filter: Filter,
    words: []const u8,
    documents: []const u8,
    lists: *const Lists,
};

/// Whether view `through` lets book `e` through. A hidden book is let through by the hidden
/// filter alone, which lets nothing else through: the one rule that hides it everywhere else.
pub fn lets_through(e: Entry, through: Through) bool {
    const filter = through.filter;
    const query = through.words;
    assert(query.len <= search.query_bytes_max);
    const in_view = e.hidden == (filter == .hidden);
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

/// Whether a book's title, author or series has `query` in it.
pub fn matches_query(e: Entry, query: []const u8) bool {
    assert(query.len > 0);
    const in_series = if (e.series) |s| search.contains(s.name, query) else false;
    return search.contains(e.title, query) or search.contains(e.author, query) or in_series;
}

test "sort orders by title and by date added" {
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

test "progress puts books under way first, furthest along at the top, never opened by title" {
    var rows = [_]Entry{
        .{
            .path = "/a",
            .title = "Done",
            .author = "",
            .percent = 100,
            .last = 9,
            .finished = true,
        },
        .{ .path = "/b", .title = "New", .author = "", .percent = 0, .last = 5 },
        .{ .path = "/c", .title = "Early", .author = "", .percent = 12, .last = 8 },
        .{ .path = "/d", .title = "Late", .author = "", .percent = 80, .last = 1 },
        .{ .path = "/e", .title = "Newer", .author = "", .percent = 1, .last = 7 },
    };
    sort(&rows, .progress);
    try std.testing.expectEqualStrings("Late", rows[0].title);
    try std.testing.expectEqualStrings("Early", rows[1].title);
    try std.testing.expectEqualStrings("New", rows[2].title);
    try std.testing.expectEqualStrings("Newer", rows[3].title);
    try std.testing.expectEqualStrings("Done", rows[4].title);
}

fn expect_series(name: []const u8, index: f32, path: []const u8) !void {
    const found = series_from_file_name(path) orelse return error.NoSeries;
    try std.testing.expectEqualStrings(name, found.name);
    try std.testing.expectEqual(index, found.index);
}

test "a series said with \"#\" is read from a file's name, whatever its name and number" {
    const restaurant = "/mnt/us/documents/Restaurant -- Adams, Douglas -- " ++
        "The Hitchhiker's Guide To The Galaxy #2, 1980 -- Del Rey -- 2cf4.kfx";
    try expect_series("The Hitchhiker's Guide To The Galaxy", 2, restaurant);
    try expect_series("Saga", 1.5, "/d/X -- Y -- Saga #1.5 -- Z.kfx");
    try expect_series("三体", 2, "/d/X -- Y -- 三体 #2 -- Z.kfx");
    try expect_series("1632", 2, "/d/X -- Y -- 1632 #2 -- Z.kfx");
    try expect_series("Perry Rhodan", 2500, "/d/X -- Y -- Perry Rhodan #2500 -- Z.kfx");
    try expect_series("Long Saga", 12000, "/d/X -- Y -- Long Saga #12000 -- Z.kfx");
}

test "a series named last in a file's name ends before the extension" {
    const scarlet = "/d/A Study in Scarlet -- Arthur Conan Doyle -- Sherlock Holmes #1.epub";
    try expect_series("Sherlock Holmes", 1, scarlet);
    try expect_series("Saga", 1.5, "/d/X -- Y -- Saga #1.5.epub");
}

test "a series is guessed from a number after its name, or from brackets before the title" {
    const death = "/d/Death's End (US) -- Liu Cixin -- Three-Body, 3, 2016 -- Tor.kfx";
    try expect_series("Three-Body", 3, death);
    const life = "/d/Life -- Douglas Adams -- " ++
        "The hitchhiker's guide to the galaxy, bk_ 3, New -- x.kfx";
    try expect_series("The hitchhiker's guide to the galaxy", 3, life);
    const pan = "/d/[Hitchhiker's Guide to the Galaxy 01] \u{2022} The Hitchhiker's -- " ++
        "Adams -- 1992 -- Pan.kfx";
    try expect_series("Hitchhiker's Guide to the Galaxy", 1, pan);
}

test "a series said with \"#\" wins over one in brackets" {
    const odyssey = "/d/[Book 2] Odyssey -- Homer -- Real Saga #5, 2003 -- Z.kfx";
    try expect_series("Real Saga", 5, odyssey);
}

test "years, publishers and editions in a file's name aren't series" {
    const none = [_][]const u8{
        "/d/Snow Crash -- Stephenson, Neal -- 2010 -- Penguin.kfx",
        "/d/Plain title.kfx",
        "/d/X -- Y -- Penguin, 2010 -- Z.kfx",
        "/d/X -- Y -- Kindle Edition, 1 -- Z.kfx",
        "/d/X -- Y -- Revised edition, 2, 2009 -- Z.kfx",
        "/d/X -- Y -- Saga, nan -- Z.kfx",
        "/d/X -- Y -- MIT Electrical Engineering and -- Z.kfx",
    };
    for (none) |path| try std.testing.expect(series_from_file_name(path) == null);
}

test "one series is the same with and without its The, in either case" {
    const with_the = "The Hitchhiker's Guide To The Galaxy";
    try std.testing.expect(same_series("The hitchhiker's guide to the galaxy", with_the));
    try std.testing.expect(same_series("Hitchhiker's Guide to the Galaxy", with_the));
}

test "the highest place in a series is said whole" {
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

test "hero is the latest book in progress" {
    const rows = [_]Entry{
        .{
            .path = "/a",
            .title = "Done",
            .author = "",
            .percent = 99,
            .last = 3,
            .finished = true,
        },
        .{ .path = "/b", .title = "Fresh", .author = "", .percent = 0, .last = 2 },
        .{ .path = "/c", .title = "Now", .author = "", .percent = 34, .last = 1 },
    };
    try std.testing.expectEqual(@as(u32, 2), pick_hero(InList{ .entries = &rows }).?);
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

test "a reading list's articles are those in the folder kept for it, whatever its title now" {
    const retitled: Lists = .{ .one = .of(1, "Retitled", "My List") };
    try std.testing.expect(retitled.have_article("/d/Articles/My List/A post.epub", "/d"));
    try std.testing.expect(!retitled.have_article("/d/Articles/Retitled/x.epub", "/d"));
    try std.testing.expect(!retitled.have_article("/d/Articles/My Lists/x.epub", "/d"));
    const saved_alone = "/d/Articles/A post.epub";
    try std.testing.expect(!retitled.have_article(saved_alone, "/d"));
    const the_folder_itself = "/d/Articles/My List";
    try std.testing.expect(!retitled.have_article(the_folder_itself, "/d"));
}

test "every list's articles are all the articles, and no other book" {
    const every: Lists = .every;
    try std.testing.expect(every.have_article("/d/Articles/My List/A post.epub", "/d"));
    try std.testing.expect(!every.have_article("/d/Notes/x.epub", "/d"));
}

test "one list takes its own items, and every list anyone's" {
    const one: Lists = .{ .one = .of(1, "My List", "My List") };
    const every: Lists = .every;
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

test "with nothing in progress the hero is the latest opened, or the first when none was" {
    const downloaded_at = 9;
    var rows = [_]Entry{
        .{ .path = "/a", .title = "Old", .author = "", .percent = 100, .last = 1 },
        .{ .path = "/b", .title = "New", .author = "", .percent = 100, .last = 5 },
        .{ .path = "/c", .title = "Down", .author = "", .percent = 0, .last = downloaded_at },
    };
    try std.testing.expectEqual(@as(u32, 1), pick_hero(InList{ .entries = &rows }).?);
    for (&rows) |*e| e.percent = 0;
    try std.testing.expectEqual(@as(u32, 0), pick_hero(InList{ .entries = &rows }).?);
}

test "a book sorts in the same place in the cloud, coming down and here, until it's read" {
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
    const dated_by_the_device_as_it_came = 9;
    var coming = before_download;
    coming.availability = .downloading;
    coming.path = "/a";
    coming.last = dated_by_the_device_as_it_came;
    var here = coming;
    here.availability = .local;
    for ([_]Order{ .recent, .progress, .title, .author, .added, .series }) |order| {
        for ([_]Entry{ before_download, coming, here }) |asked| {
            var rows = [_]Entry{ unread, asked, read };
            sort(&rows, order);
            const between_the_others = rows[1].title;
            try std.testing.expectEqualStrings(asked.title, between_the_others);
        }
    }
    var opened = here;
    opened.percent = 3;
    opened.last = 40;
    var rows = [_]Entry{ unread, opened, read };
    sort(&rows, .recent);
    try std.testing.expectEqualStrings("Middle", rows[0].title);
}

test "recently, a book just added stands before books read before it came" {
    const read_at = 20;
    const read: Entry = .{
        .path = "/r",
        .title = "Read",
        .author = "",
        .percent = 40,
        .last = read_at,
    };
    var got = Entry{ .path = "/g", .title = "Got", .author = "", .percent = 0, .last = 0 };
    got.added = read_at + 10;
    var rows = [_]Entry{ read, got };
    sort(&rows, .recent);
    try std.testing.expectEqualStrings("Got", rows[0].title);
    got.added = read_at - 10;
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
            .finished = true,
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
            .finished = true,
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

test "sorting by title is the same from any order, one series named with and without The" {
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
    const want = [_][]const u8{
        "Hitchhiker's Guide",
        "Hitchhiker",
        "Restaurant",
        "Last Chance to See",
    };
    var seen: std.StaticBitSet(256) = .empty;
    const orders = 4 * 3 * 2 * 1;
    for (0..orders) |n| {
        const perm = nth_order(@intCast(n));
        seen.set(perm[0] << 6 | perm[1] << 4 | perm[2] << 2 | perm[3]);
        var shuffled: [4]Entry = undefined;
        for (perm, &shuffled) |p, *e| e.* = rows[p];
        sort(&shuffled, .title);
        for (want, shuffled) |w, e| try std.testing.expectEqualStrings(w, e.title);
    }
    const each_order_once = seen.count() == orders;
    try std.testing.expect(each_order_once);
    for (0..rows.len) |i| for (0..rows.len) |j| {
        const each_before_the_other = by_title(rows[i], rows[j]) and by_title(rows[j], rows[i]);
        try std.testing.expect(!each_before_the_other);
    };
}

test "books sort by their titles' keys as they do by title" {
    const names = [_][]const u8{ "", "The Saga", "saga", "Élan", "élan", "a", "the", "\xc3b" };
    const places = [_]f32{ std.math.nan(f32), -1, 0, -0.0, 1, 1.5, std.math.inf(f32) };
    var prng = std.Random.DefaultPrng.init(5);
    const random = prng.random();
    for (0..4000) |_| {
        var books: [2]Entry = undefined;
        var keys: [2]Key = @splat(.{});
        for (&books, &keys) |*e, *key| {
            const series = names[random.uintLessThan(u32, names.len)];
            e.* = .{
                .path = "/b",
                .title = names[random.uintLessThan(u32, names.len)],
                .author = "",
                .percent = 0,
                .last = 0,
                .series = if (series.len == 0) null else .{
                    .name = series,
                    .index = places[random.uintLessThan(u32, places.len)],
                },
            };
            add_title(key, e);
        }
        const by_keys = std.mem.lessThan(u8, keys[0].bytes(), keys[1].bytes());
        try std.testing.expectEqual(by_title(books[0], books[1]), by_keys);
    }
}

/// The `n`th order of four things, by a Fisher-Yates shuffle whose choices are the digits of
/// `n` in bases 4, 3, 2 and 1.
fn nth_order(n: u32) [4]u32 {
    var order = [_]u32{ 0, 1, 2, 3 };
    var digits = n;
    for (0..order.len) |i| {
        const base: u32 = @intCast(order.len - i);
        std.mem.swap(u32, &order[i], &order[i + digits % base]);
        digits /= base;
    }
    return order;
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

test "series order gives each book its series' latest reading" {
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
    const typed = "Les \u{e2}mes";
    const as_saved = "Les \u{c2}mes";
    try std.testing.expect(same_series(typed, as_saved));
    try std.testing.expect(same_series("The Hobbit", "the hobbit"));
    try std.testing.expect(!same_series("Les \u{e2}mes", "Les ames"));
}

test "time left is shown only for a book being read, its words and its own speed known" {
    var e: Entry = .{ .path = "/b.epub", .title = "B", .author = "", .percent = 40, .last = 1 };
    const words_not_counted_yet = e.time_left();
    try std.testing.expectEqual(TimeLeft.none, words_not_counted_yet);
    e.words_left = 60000;
    try std.testing.expectEqual(TimeLeft.learning, e.time_left());
    const once_learned = 200;
    e.wpm = once_learned;
    try std.testing.expectEqual(TimeLeft{ .minutes = 300 }, e.time_left());
    e.words_left = 0;
    try std.testing.expectEqual(TimeLeft.none, e.time_left());
    e.words_left = 60000;
    e.finished = true;
    try std.testing.expectEqual(TimeLeft.none, e.time_left());
}
