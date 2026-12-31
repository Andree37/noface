//! Per-book reading state, kept in small text files beside the reader.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
const file = @import("file.zig");
const calls = @import("calls.zig");
const test_paths = @import("test_paths.zig");
const os = @import("os.zig");

pub const State = struct {
    para: u32 = 0,
    byte: u32 = 0,
    percent: ?u32 = null,
    opened: u64 = 0,
    /// Time spent reading this book.
    seconds: u64 = 0,
    /// Words from the place to the book's end, for the library to say how long is
    /// left: saved with the place, so null until a noface that counts them opens it.
    words_left: ?u64 = null,
    /// Marked read: kept here for books whose mark the device's store doesn't keep.
    finished: bool = false,
    /// How `finished` was kept when this was saved, `marks_by_percent` in a file that
    /// doesn't say.
    marks: u32 = marks_now,
    /// The Back button's place, when a jump left one, and the pages turned since: kept
    /// so it's still there when the book is opened again.
    back_para: ?u32 = null,
    back_byte: u32 = 0,
    back_turns: u32 = 0,
    /// How the book's paragraphs were numbered when this was saved, `numbering_0_2` in a
    /// file that doesn't say: some EPUBs map those (book.zig `text_index_from_0_2`).
    numbering: u32 = numbering_now,
    /// Where the book ends in the device's own numbering of places, null where it has none:
    /// how far in a place made outside noface is, is by it (library/builder.zig `merged`).
    outside_end: ?u32 = null,
    /// The book's own reading speed (model/stats.zig `BookSpeed`): the pages counted,
    /// their words, and the milliseconds spent on them.
    speed_pages: u32 = 0,
    speed_words: u64 = 0,
    speed_ms: u64 = 0,
    /// How the speeds of those pages spread (model/stats.zig `Spread`): the pages, and
    /// the sum and sum of squares of their whole words a minute.
    speed_spread_pages: u32 = 0,
    speed_spread_sum: u64 = 0,
    speed_spread_squares: u64 = 0,
    /// The spans of the book's words already read (model/stats.zig `ReadSpans`): each's first
    /// word and the word after its last, from the book's start; unused ones 0 0.
    read_spans: Spans = @splat(.{ 0, 0 }),
};

/// The most spans of words read a state keeps (`State.read_spans`).
pub const read_spans_max = 8;
pub const Spans = [read_spans_max][2]u64;

/// The paragraphs as 0.2.0 numbered them, and as noface does since.
pub const numbering_0_2 = 1;
pub const numbering_now = 2;

/// How a book was read, by state files: by its percent too (noface 0.5.9 and before,
/// whose files don't say), and by its mark alone (catalog.zig `Progress.finished`).
pub const marks_by_percent = 1;
pub const marks_now = 2;
/// What counted a book read by its percent alone, in files from `marks_by_percent`.
pub const read_percent_by_percent = 99;

/// A file from before the mark alone said read, at a percent that counted the book read
/// then: marked now, once (`parse`; screens/books.zig `mark_read_by_percent`).
pub fn read_by_percent(saved: State) bool {
    return saved.marks == marks_by_percent and
        (saved.percent orelse 0) >= read_percent_by_percent;
}

/// `<dir>/state-<16 hex>`, named by the book's whole path (`key_for`).
pub fn path_for(buf: []u8, dir: []const u8, book_path: []const u8) ![:0]u8 {
    assert(dir.len > 0);
    assert(book_path.len > 0);
    return file_path(buf, dir, .state, key_for(book_path));
}

/// The longest name of a book's file: the longest kind's word, a dash and a key's hex
/// digits, two to a byte.
const file_name_bytes_max = name: {
    var longest: u32 = 0;
    for (std.enums.values(Kind)) |kind| longest = @max(longest, kind.name().len);
    break :name longest + "-".len + 2 * @sizeOf(u64);
};

/// A book's file of `kind`: "<dir>/<kind>-<16 hex>", the one way every name is written.
pub fn file_path(buf: []u8, dir: []const u8, kind: Kind, key: u64) ![:0]u8 {
    assert(dir.len > 0);
    var name_buffer: [file_name_bytes_max]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "{s}-{x:0>16}", .{ kind.name(), key });
    const path = try path_in(buf, dir, name);
    assert(std.mem.startsWith(u8, path, dir));
    assert(key_of_name(std.fs.path.basename(path), kind) == key);
    return path;
}

/// What a book's files are named by: the first 16 hex of the md5 of its whole path, as a
/// number, so two books of one file name in two folders are kept apart.
pub fn key_for(book_path: []const u8) u64 {
    assert(book_path.len > 0);
    return md5_key(book_path, "");
}

/// What noface 0.2 and before named a book's files by, as `basename | md5sum` did, one for
/// two books of one file name: read only to move them (library/builder.zig `sync_states`).
pub fn key_by_name(book_path: []const u8) u64 {
    assert(book_path.len > 0);
    return md5_key(std.fs.path.basename(book_path), "\n");
}

/// Copies the reader's own files 0.2.0 named for a book opened before the library moved
/// them to its own names, where it has none. Which kinds are settled by that.
pub fn adopt_by_name(state_path: [:0]const u8, book_path: []const u8) Adopted {
    assert(book_path.len > 0);
    var adopted: Adopted = .{};
    const dir = std.fs.path.dirname(state_path) orelse return .none;
    const old_key = key_by_name(book_path);
    for (std.enums.values(Kind)) |kind| {
        if (kind.remade()) continue;
        var to_buffer: [file.own_path_bytes_max]u8 = undefined;
        var from_buffer: [file.own_path_bytes_max]u8 = undefined;
        const to = sibling(&to_buffer, state_path, kind) catch return .none;
        const from = file_path(&from_buffer, dir, kind, old_key) catch return .none;
        assert(!std.mem.eql(u8, from, to));
        const may_have_its_own = file.presence(to) != .absent;
        if (may_have_its_own) continue;
        switch (file.presence(from)) {
            .absent => {},
            .unknown => adopted.unsettled.insert(kind),
            .here => if (!file.copy_file(from, to)) adopted.unsettled.insert(kind),
        }
    }
    return adopted;
}

/// A book's own place: its file, never written while it's unreadable or 0.2.0's isn't
/// settled, and what it held, as a book opening it reads it.
pub const Own = struct { kept: file.Kept, saved: State };

/// Opens and reads a book's own place at `path`, `adopted` saying whether 0.2.0's is
/// settled: the one way a place is opened, by the reader and by a mark from the library.
pub fn open_own(path: [*:0]const u8, adopted: Adopted) Own {
    var kept = adopted.kept(.state, path);
    assert(kept.path == path);
    const saved = load(&kept);
    if (!adopted.settled(.state)) assert(!kept.known);
    return .{ .kept = kept, .saved = saved };
}

/// Which of a book's files 0.2.0 named are settled (`adopt_by_name`): none there, or
/// copied, so the library, which removes the old one once there's a new, loses nothing.
pub const Adopted = struct {
    unsettled: std.EnumSet(Kind) = .empty,

    /// None settled: the book's own paths couldn't even be named.
    pub const none: Adopted = .{ .unsettled = .full };

    pub fn settled(a: Adopted, kind: Kind) bool {
        assert(!kind.remade());
        return !a.unsettled.contains(kind);
    }

    /// The book's own file of `kind` at `path`, never written while 0.2.0's of that
    /// kind isn't settled.
    pub fn kept(a: Adopted, kind: Kind, path: [*:0]const u8) file.Kept {
        var k = file.Kept.at(path);
        if (!a.settled(kind)) k.known = false;
        assert(k.known == a.settled(kind));
        return k;
    }
};

fn md5_key(text: []const u8, ending: []const u8) u64 {
    var md5 = std.crypto.hash.Md5.init(.{});
    md5.update(text);
    md5.update(ending);
    var digest: [16]u8 = undefined;
    md5.final(&digest);
    return std.mem.readInt(u64, digest[0..8], .big);
}

/// The kinds of file kept about a book, in the order they're moved (library/builder.zig):
/// the place last, so a move cut short never leaves a place without its notes.
pub const Kind = enum {
    pages,
    cover,
    /// What a book laid out by its file (a PDF) was read to hold (reader/fixed_store.zig).
    fixed,
    /// The page such a book was left on, as shown (reader/shown_store.zig).
    shown,
    notes,
    state,

    /// The kind's word in its files' names: the drive's, so never a tag's name.
    pub fn name(k: Kind) []const u8 {
        const word = switch (k) {
            .pages => "pages",
            .cover => "cover",
            .fixed => "fixed",
            .shown => "shown",
            .notes => "notes",
            .state => "state",
        };
        assert(word.len > 0);
        assert(std.mem.indexOfScalar(u8, word, '/') == null);
        return word;
    }

    /// Made again from the book when it's missing: nothing of the reader's, so never
    /// adopted or copied to another book, only removed.
    pub fn remade(k: Kind) bool {
        return switch (k) {
            .pages, .cover, .fixed, .shown => true,
            .notes, .state => false,
        };
    }
};

comptime {
    const all = std.enums.values(Kind);
    for (all[1..], all[0 .. all.len - 1]) |kind, before| {
        const after_the_readers_own = kind.remade() and !before.remade();
        assert(!after_the_readers_own);
    }
    assert(all[all.len - 1] == .state);
}

/// The book's key in a file name "<kind>-<16 hex>", as `file_path` writes them; null
/// for any other name.
pub fn key_of_name(name: []const u8, kind: Kind) ?u64 {
    const hex_len = 16;
    const word = kind.name();
    if (name.len != word.len + 1 + hex_len) return null;
    if (!std.mem.startsWith(u8, name, word) or name[word.len] != '-') return null;
    const hex = name[word.len + 1 ..];
    for (hex) |c| {
        if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return null;
    }
    return std.fmt.parseInt(u64, hex, 16) catch null;
}

/// A place marked finished, or not: then it's the book's beginning, dated just after it was
/// last opened anywhere, so it wins over stock's but doesn't move up in recent order.
pub fn mark(saved: *State, done: bool, device_last: u64) void {
    saved.finished = done;
    if (done) return;
    saved.para = 0;
    saved.byte = 0;
    saved.percent = 0;
    saved.words_left = null;
    saved.back_para = null;
    saved.numbering = numbering_now;
    const last_opened = @max(saved.opened, device_last);
    saved.opened = last_opened +| 1;
    assert(!prefer_outside(saved.*, device_last));
}

/// Whether a place kept outside noface, made at `outside_last` (the device's own reader's,
/// or another device's), wins over ours: none is saved, or it's the newer.
pub fn prefer_outside(saved: State, outside_last: u64) bool {
    const undated = saved.opened == 0;
    const at_the_start = saved.para == 0 and saved.byte == 0;
    if (undated) return at_the_start;
    return outside_newer(outside_last, saved.opened);
}

/// Whether a book was read outside noface after noface last read it, by their two dates.
/// Equal ones are noface's: a place it kept outside reads back with its own save's time.
pub fn outside_newer(outside_last: u64, noface_last: u64) bool {
    return outside_last > noface_last;
}

/// Another file about the same book, beside its state file: "<dir>/<kind>-<book>" for
/// "<dir>/state-<book>".
pub fn sibling(buf: []u8, state_path: []const u8, kind: Kind) ![:0]u8 {
    const dir = std.fs.path.dirname(state_path) orelse ".";
    const name = std.fs.path.basename(state_path);
    const key = key_of_name(name, .state) orelse return error.NotAStateFile;
    const path = try file_path(buf, dir, kind, key);
    assert(std.mem.endsWith(u8, path, name[Kind.state.name().len..]));
    assert(std.mem.startsWith(u8, path, dir));
    return path;
}

/// Reads a state file. Each value is on a line of its own, by name ("percent 37"), so a
/// value added later is simply missing from older files and reads as its default.
pub fn parse(content: []const u8) State {
    const never_opened = content.len == 0;
    if (never_opened) return .{};
    const unsaid: State = .{ .numbering = numbering_0_2, .marks = marks_by_percent };
    var s = unsaid;
    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const name = words.next() orelse continue;
        const value = words.next() orelse continue;
        inline for (@typeInfo(State).@"struct".field_names) |field| {
            if (std.mem.eql(u8, name, field)) {
                const T = @TypeOf(@field(s, field));
                @field(s, field) = read_value(T, value) orelse @field(s, field);
            }
        }
    }
    if (s.marks < marks_now) s.marks = marks_by_percent;
    s.finished = s.finished or read_by_percent(s);
    assert(s.marks == marks_by_percent or s.marks >= marks_now);
    return s;
}

fn read_value(comptime T: type, text: []const u8) ?T {
    comptime assert(T == bool or T == ?u32 or T == ?u64 or T == Spans or @typeInfo(T) == .int);
    return switch (T) {
        bool => std.mem.eql(u8, text, "1"),
        Spans => read_spans(text),
        ?u32 => std.fmt.parseInt(u32, text, 10) catch null,
        ?u64 => std.fmt.parseInt(u64, text, 10) catch null,
        else => std.fmt.parseInt(T, text, 10) catch null,
    };
}

/// Spans as written, "from-to" apart by commas: null for any that can't be read, so
/// none of them are taken.
fn read_spans(text: []const u8) ?Spans {
    var spans: Spans = @splat(.{ 0, 0 });
    var each = std.mem.tokenizeScalar(u8, text, ',');
    var i: u32 = 0;
    while (each.next()) |span| : (i += 1) {
        if (i == read_spans_max) return null;
        const dash = std.mem.indexOfScalar(u8, span, '-') orelse return null;
        const from = std.fmt.parseInt(u64, span[0..dash], 10) catch return null;
        const to = std.fmt.parseInt(u64, span[dash + 1 ..], 10) catch return null;
        spans[i] = .{ from, to };
    }
    assert(i <= read_spans_max);
    return spans;
}

/// The longest a state file can be: every value at its longest, each "<name> <value>\n".
const file_bytes_max = longest: {
    var total: u32 = 0;
    for (@typeInfo(State).@"struct".field_names, @typeInfo(State).@"struct".field_types) |name, T| {
        const digits_max = switch (T) {
            bool => 1,
            ?u32, u32 => std.fmt.count("{d}", .{std.math.maxInt(u32)}),
            ?u64, u64 => std.fmt.count("{d}", .{std.math.maxInt(u64)}),
            Spans => read_spans_max *
                (2 * std.fmt.count("{d}", .{std.math.maxInt(u64)}) + "-".len + ",".len),
            else => @compileError("a kind of value state files don't hold: " ++ @typeName(T)),
        };
        total += name.len + " ".len + digits_max + "\n".len;
    }
    break :longest total;
};

/// The state in `kept`: a fresh one when none is saved yet, or when it's there but
/// unreadable, which leaves `kept` never to be saved over (`file.Kept`).
pub fn load(kept: *file.Kept) State {
    var buf: [file_bytes_max]u8 = undefined;
    return parse(kept.read(&buf));
}

/// The state saved at `path`, only looked at, never saved back from it.
pub fn look(path: [*:0]const u8) State {
    var kept = file.Kept.at(path);
    return load(&kept);
}

/// Writes every value of `given`, by name, one a line, if what `kept` holds is known,
/// marked as now or as a later noface left it. Whether it was written.
pub fn save(kept: *const file.Kept, given: State) bool {
    var s = given;
    s.marks = @max(given.marks, marks_now);
    var buf: [file_bytes_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    inline for (@typeInfo(State).@"struct".field_names) |field| {
        const value = @field(s, field);
        switch (@TypeOf(value)) {
            bool => w.print(field ++ " {d}\n", .{@intFromBool(value)}) catch return false,
            ?u32, ?u64 => if (value) |v| w.print(field ++ " {d}\n", .{v}) catch return false,
            Spans => if (!write_spans(&w, field, value)) return false,
            else => w.print(field ++ " {d}\n", .{value}) catch return false,
        }
    }
    assert(std.meta.eql(parse(w.buffered()), s));
    return kept.write(&.{w.buffered()});
}

/// Writes the spans used, "<field> from-to,from-to\n", nothing when none is. Whether
/// it fit.
fn write_spans(w: *std.Io.Writer, comptime field: []const u8, spans: Spans) bool {
    comptime assert(field.len > 0);
    var used: u32 = 0;
    for (spans) |s| {
        if (s[0] == 0 and s[1] == 0) continue;
        const lead: []const u8 = if (used == 0) field ++ " " else ",";
        w.print("{s}{d}-{d}", .{ lead, s[0], s[1] }) catch return false;
        used += 1;
    }
    if (used > 0) w.writeByte('\n') catch return false;
    assert(used <= read_spans_max);
    if (used > 0) assert(w.buffered().len > 0);
    return true;
}

test "the spans read are written in a line and read back" {
    var s: State = .{};
    s.read_spans[0] = .{ 0, 1200 };
    s.read_spans[1] = .{ 3000, 4500 };
    var buf: [file_bytes_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expect(write_spans(&w, "read_spans", s.read_spans));
    try std.testing.expectEqualStrings("read_spans 0-1200,3000-4500\n", w.buffered());
    try std.testing.expectEqual(s.read_spans, parse(w.buffered()).read_spans);
}

test "a span that can't be read leaves them all unread" {
    const none: Spans = @splat(.{ 0, 0 });
    try std.testing.expectEqual(none, parse("read_spans 0-12,x-4\n").read_spans);
}

test "a book's files are named by its whole path's md5, so two of one name are apart" {
    var buf: [128]u8 = undefined;
    const p = try path_for(&buf, "/d", "/books/abc");
    try std.testing.expectEqualStrings("/d/state-4396dc83c45ebceb", p);
    try std.testing.expect(key_for("/books/abc") != key_for("/old/abc"));
}

test "0.2 named a book's files by its file name's md5sum, one for two of one name" {
    try std.testing.expectEqual(key_by_name("/books/abc"), key_by_name("/old/abc"));
    try std.testing.expectEqual(@as(u64, 0x0bee89b07a248e27), key_by_name("/books/abc"));
}

test "a book's key is read back from a file's name of its kind, and from no other name" {
    const key = key_of_name("state-0bee89b07a248e27", .state);
    try std.testing.expectEqual(@as(?u64, 0x0bee89b07a248e27), key);
    try std.testing.expectEqual(@as(?u64, null), key_of_name("state-0bee89b07a248e2", .state));
    try std.testing.expectEqual(@as(?u64, null), key_of_name("cover-0bee89b07a248e27", .state));
    try std.testing.expectEqual(@as(?u64, null), key_of_name("state-0BEE89B07A248E27", .state));
}

test "a book's files keep the names every reader's drive has them by" {
    var buf: [128]u8 = undefined;
    const want = [_][]const u8{
        "/d/pages-0bee89b07a248e27",
        "/d/cover-0bee89b07a248e27",
        "/d/fixed-0bee89b07a248e27",
        "/d/shown-0bee89b07a248e27",
        "/d/notes-0bee89b07a248e27",
        "/d/state-0bee89b07a248e27",
    };
    for (std.enums.values(Kind), want) |kind, path| {
        const written = try file_path(&buf, "/d", kind, 0x0bee89b07a248e27);
        try std.testing.expectEqualStrings(path, written);
    }
}

test "a file from when 99% counted as read is marked read" {
    try std.testing.expect(parse("para 10\npercent 99\n").finished);
    try std.testing.expect(parse("para 10\npercent 100\n").finished);
    try std.testing.expect(!parse("para 10\npercent 98\n").finished);
    try std.testing.expect(!parse("para 10\n").finished);
}

test "a file saved since is read by its mark alone, so one marked unread at 100% stays so" {
    try std.testing.expectEqual(@as(u32, marks_by_percent), parse("percent 99\n").marks);
    try std.testing.expect(read_by_percent(parse("percent 99\n")));
    try std.testing.expect(!read_by_percent(parse("percent 99\nmarks 2\n")));
    try std.testing.expectEqual(@as(u32, marks_by_percent), parse("percent 9\nmarks 0\n").marks);
    try std.testing.expect(!parse("percent 100\nfinished 0\nmarks 2\n").finished);
}

test "the device's position wins until we have our own" {
    try std.testing.expect(prefer_outside(.{}, 100));
    try std.testing.expect(prefer_outside(.{ .para = 5, .opened = 100 }, 200));
    try std.testing.expect(!prefer_outside(.{ .para = 5, .opened = 300 }, 200));
    try std.testing.expect(!prefer_outside(.{ .para = 5 }, 200));
}

test "a value a file doesn't have reads as its default" {
    try std.testing.expectEqual(@as(u64, 4200), parse("para 1\nseconds 4200\n").seconds);
    try std.testing.expectEqual(@as(u32, numbering_0_2), parse("para 1\n").numbering);
    try std.testing.expectEqual(@as(u32, numbering_now), parse("para 1\nnumbering 2\n").numbering);
    try std.testing.expectEqual(@as(u32, numbering_now), parse("").numbering);
    try std.testing.expectEqual(@as(u64, 0), parse("para 1\n").seconds);
    try std.testing.expect(parse("para 10\nfinished 1\n").finished);
    try std.testing.expect(!parse("para 10\n").finished);
}

test "a book's other files sit beside its state file" {
    var buf: [128]u8 = undefined;
    const notes = try sibling(&buf, "/d/state-0bee89b07a248e27", .notes);
    try std.testing.expectEqualStrings("/d/notes-0bee89b07a248e27", notes);
    try std.testing.expectError(error.NotAStateFile, sibling(&buf, "/d/other", .notes));
    const not_state = "/d/notes-0bee89b07a248e27";
    try std.testing.expectError(error.NotAStateFile, sibling(&buf, not_state, .notes));
}

test "files are written by name and read back" {
    const want = State{
        .para = 12,
        .byte = 5,
        .percent = 37,
        .opened = 1793990000,
        .seconds = 4200,
        .words_left = 51000,
        .finished = true,
    };
    const text = "para 12\nbyte 5\npercent 37\nopened 1793990000\nseconds 4200\n" ++
        "words_left 51000\nfinished 1\nnumbering 2\nmarks 2\n";
    try std.testing.expectEqual(want, parse(text));
}

test "a file of another version is read: what it lacks by default, what's unknown passed over" {
    try std.testing.expectEqual(@as(u64, 0), parse("para 1\nbyte 2\n").seconds);
    try std.testing.expectEqual(@as(?u64, null), parse("para 1\nbyte 2\n").words_left);
    try std.testing.expectEqual(@as(u32, 1), parse("para 1\nshiny 9\n").para);
}

test "the longest state there can be is saved whole" {
    var buf: [file.own_path_bytes_max]u8 = undefined;
    const path = try test_paths.file_path(&buf, "state-test");
    defer _ = calls.unlink(path);
    var longest: State = .{};
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        @field(longest, name) = switch (T) {
            bool => true,
            ?u32, u32 => std.math.maxInt(u32),
            ?u64, u64 => std.math.maxInt(u64),
            Spans => @splat(.{ std.math.maxInt(u64) - 1, std.math.maxInt(u64) }),
            else => @compileError("a kind of value state files don't hold"),
        };
    }
    try std.testing.expect(save(&file.Kept.at(path), longest));
    try std.testing.expectEqual(longest, look(path));
}

/// The path of a book named for this run, so runs side by side don't meet in /tmp.
fn test_book(buffer: []u8, name: []const u8) ![]const u8 {
    const format = "/mnt/us/documents/{s}-{d}.epub";
    return std.fmt.bufPrint(buffer, format, .{ name, calls.getpid() });
}

test "a book opened before its files moved takes its notes and place, never over its own" {
    const dir = "/tmp";
    var book_buffer: [64]u8 = undefined;
    const book = try test_book(&book_buffer, "Dune");
    var own_buffer: [file.own_path_bytes_max]u8 = undefined;
    const own = try path_for(&own_buffer, dir, book);
    for (std.enums.values(Kind)) |kind| {
        if (kind.remade()) continue;
        var old_buffer: [file.own_path_bytes_max]u8 = undefined;
        const old = try file_path(&old_buffer, dir, kind, key_by_name(book));
        const content = kind.name();
        try std.testing.expect(file.write_small(old, content));
    }
    defer for (std.enums.values(Kind)) |kind| {
        var old_buffer: [file.own_path_bytes_max]u8 = undefined;
        var own_kind_buffer: [file.own_path_bytes_max]u8 = undefined;
        const old = file_path(&old_buffer, dir, kind, key_by_name(book)) catch continue;
        const own_kind = sibling(&own_kind_buffer, own, kind) catch continue;
        _ = calls.unlink(old);
        _ = calls.unlink(own_kind);
    };
    try std.testing.expect(adopt_by_name(own, book).unsettled.count() == 0);
    for (std.enums.values(Kind)) |kind| {
        var own_kind_buffer: [file.own_path_bytes_max]u8 = undefined;
        var old_buffer: [file.own_path_bytes_max]u8 = undefined;
        var read_buffer: [16]u8 = undefined;
        const own_kind = try sibling(&own_kind_buffer, own, kind);
        const old = try file_path(&old_buffer, dir, kind, key_by_name(book));
        if (kind.remade()) {
            try std.testing.expect(!file.exists(own_kind));
        } else {
            const adopted = try file.read_small(own_kind, &read_buffer);
            try std.testing.expectEqualStrings(kind.name(), adopted);
            const kept_for_its_twins = file.exists(old);
            try std.testing.expect(kept_for_its_twins);
        }
    }
    try std.testing.expect(save(&file.Kept.at(own), .{ .para = 9, .percent = 70 }));
    try std.testing.expect(adopt_by_name(own, book).unsettled.count() == 0);
    try std.testing.expectEqual(@as(?u32, 70), look(own).percent);
}

test "an old place there but unreadable leaves a book's place unsettled, and nothing written" {
    const dir = "/tmp";
    var book_buffer: [64]u8 = undefined;
    const book = try test_book(&book_buffer, "Unread");
    var own_buffer: [file.own_path_bytes_max]u8 = undefined;
    const own = try path_for(&own_buffer, dir, book);
    var old_buffer: [file.own_path_bytes_max]u8 = undefined;
    const old = try file_path(&old_buffer, dir, .state, key_by_name(book));
    const link_to_itself = calls.symlink(old, old);
    try std.testing.expect(!os.failed(link_to_itself));
    defer _ = calls.unlink(old);
    const adopted = adopt_by_name(own, book);
    try std.testing.expect(!adopted.settled(.state));
    try std.testing.expect(adopted.settled(.notes));
    try std.testing.expect(!file.exists(own));
}
