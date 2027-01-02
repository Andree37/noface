//! Setting a book's series by hand, from its actions sheet: pick one of the library's
//! series, or type a new one, or none; then the book's number in it. Saved in the
//! data folder's "series" file, which wins over what file names say.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("../model/catalog.zig");
const overrides = @import("../model/series_override.zig");
const search = @import("../model/search.zig");
const Key = @import("../model/sort_key.zig").Key;
const text_bytes_max = @import("../model/sort_key.zig").text_bytes_max;
const goto_ui = @import("../ui/goto.zig");
const keyboard = @import("../ui/keyboard.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const style = @import("../ui/style.zig");
const file = @import("../sys/file.zig");
const test_paths = @import("../sys/test_paths.zig");
const files = @import("../library/files.zig");
const input_mod = @import("../input/action.zig");
const input_modes = @import("../input/modes.zig");
const app = @import("../app.zig");
const calls = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const screen = @import("screen.zig");
const LocalBooks = @import("books.zig").LocalBooks;
const sorter = @import("../library/sorter.zig");
const typing = @import("typing.zig");
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.series);

/// The places offered in a series, from 1.
const numbers = 30;
/// Naming a series covers the whole screen, so its sheet is drawn and hit-tested from
/// the top.
const sheet_top = 0;
/// The rows above the library's series in the first list: a new one, and none.
const rows_before_series = 2;
/// The longest label of a row: a title, or a series' name, after a number.
const label_bytes_max = text_bytes_max + 64;

comptime {
    assert(numbers > 0);
    assert(numbers <= catalog.max_index);
    assert(keyboard.top < style.screen_height);
}

const Choices = struct {
    pub const Result = u32;
    /// A row takes its tap as it lands, however long it's held, as on any sheet: not
    /// the library's way, which it would keep from what it opened over.
    pub const touches = input_modes.Modes.sheet;
    a: *app.App,
    heading: []const u8,
    /// The book it's for, under the heading.
    about: []const u8,
    /// Whose rows they are, each made as its page is drawn, and how many.
    of: *Series,
    count: u32,
    pages: goto_ui.Pages(goto_ui.lines) = .{},

    pub fn draw(c: *Choices, _: screen.Part) !void {
        assert(c.heading.len > 0);
        assert(c.count > 0);
        const a = c.a;
        const page = a.display.on_screen();
        try goto_ui.render_header(a.ui, page, "Library", c.heading, c.about);
        var labels: [goto_ui.lines.rows][label_bytes_max]u8 = undefined;
        var rows: [goto_ui.lines.rows]goto_ui.Row = undefined;
        const on = goto_ui.lines.range(c.count, c.pages.page);
        const shown = rows[0 .. on.end - on.first];
        for (shown, labels[0..shown.len], on.first..) |*row, *label, i| {
            row.* = try c.of.row(@intCast(i), label);
        }
        try goto_ui.render_list(a.ui, page, shown, c.count, null, c.pages.page, "");
        try a.display.show_band(0, a.display.screen.height);
    }

    pub fn on_tap(c: *Choices, t: screen.Tap) !screen.Step(u32) {
        assert(c.count > 0);
        return switch (c.pages.tap(t.x, t.y, c.count)) {
            .none, .tab => .stay,
            .close => .close,
            .turned => .{ .redraw = .all },
            .row => |i| {
                assert(i < c.count);
                return .{ .done = i };
            },
        };
    }
};

const NameEntry = struct {
    /// The name as typed, kept in `name`.
    pub const Result = []const u8;
    pub const touches = typing.touches;
    a: *app.App,
    /// The book it's for, under the field.
    about: []const u8,
    name: search.Query = .{},
    typist: typing.Typist = .{ .keys = .{ .enter = .done } },

    pub fn draw(e: *NameEntry, part: screen.Part) !void {
        assert(e.name.len <= e.name.buf.len);
        assert(e.about.len > 0);
        const a = e.a;
        const page = a.display.on_screen();
        if (part == .all) {
            page.fill_rect(0, 0, page.width, page.height, style.white);
            try search_sheet.render_hint(a.ui, page, e.about);
        }
        try search_sheet.render_bar(a.ui, page, sheet_top, e.name.slice(), "Series name", .none);
        const keys_due = e.typist.redraw_keys(part == .all);
        if (keys_due) try keyboard.render(a.ui, page, e.typist.keys);
        const bottom: u32 = if (keys_due) a.display.screen.height else keyboard.top;
        try a.display.show_band(sheet_top, bottom - sheet_top);
    }

    pub fn on_tap(e: *NameEntry, t: screen.Tap) !screen.Step([]const u8) {
        assert(e.name.len <= e.name.buf.len);
        if (t.y < keyboard.top and search_sheet.hit(sheet_top, t.x, t.y, 0) == .cancel) {
            return .close;
        }
        return e.edited(e.typist.tap(&e.name, t.x, t.y, typing.anything));
    }

    /// A key held shows its letter's accents; held anywhere else, it's a tap there.
    pub fn on_action(e: *NameEntry, action: input_mod.Action) !screen.Step([]const u8) {
        if (action != .hold) return .stay;
        const h = action.hold;
        if (h.y < keyboard.top) return e.on_tap(.{ .x = h.x, .y = h.y, .us = 0 });
        return e.edited(e.typist.hold(&e.name, h.x, h.y, typing.anything));
    }

    /// What a key did: the name for Enter, once something is typed; else redrawn.
    fn edited(e: *NameEntry, edit: typing.Edit) screen.Step([]const u8) {
        assert(e.name.len <= e.name.buf.len);
        if (edit.enter) return if (e.name.words().len > 0) .{ .done = e.name.slice() } else .stay;
        return if (edit.any()) .{ .redraw = .changing } else .stay;
    }
};

/// Starts setting `e`'s series by hand in `s`, where it stays while it's open, what it names in
/// `scratch`, the caller's to empty. What was on screen is the caller's to redraw.
pub fn begin(
    s: *Series,
    a: *app.App,
    books: LocalBooks,
    e: *const catalog.Entry,
    scratch: std.mem.Allocator,
) void {
    assert(e.is_local());
    s.* = .{ .a = a, .books = books, .e = e, .sorted = books.sorted(), .arena = .init(scratch) };
    assert(s.phase == .choosing);
    assert(!s.changed);
}

pub const Series = struct {
    /// Whether anything changed, in any book's series.
    pub const Result = bool;
    /// Never in front, nor drawn: what it opens is (screen.zig `host`).
    pub const host = true;
    a: *app.App,
    /// Every book on the device beside `e`, listed or hidden as it is, `e` among them:
    /// read from the library as needed.
    books: LocalBooks,
    e: *const catalog.Entry,
    /// The ids of the books the list open is of, by rank: for the first list, one of each
    /// series.
    sorted: sorter.Sorter,
    /// On the library's scratch, a bump region, which takes back only its last block:
    /// freeing here keeps nothing back, and the caller empties the scratch as it ends.
    arena: std.heap.ArenaAllocator,
    phase: Phase = .choosing,
    changed: bool = false,
    /// The books given another place here, over what the library says of them.
    set: std.ArrayList(Set) = .empty,
    /// The list or keyboard open over it, and how it ended.
    choices: Choices = undefined,
    choices_ending: ?screen.Ending(u32) = null,
    naming: NameEntry = undefined,
    naming_ending: ?screen.Ending([]const u8) = null,

    /// What's open over it: the first list (a series, a new one or none), the keyboard
    /// for a new one's name, the series' books, or the numbers for one of them.
    const Phase = union(enum) {
        choosing,
        naming,
        listing: Managing,
        numbering: Numbering,
    };

    /// The book being given a number, the number it has, and a book at each of those offered.
    const Numbering = struct {
        managing: Managing,
        book: u32,
        now: f32,
        taken: [numbers + 1]?u32 = @splat(null),
    };

    /// The series being put together, and its books as listed.
    const Managing = struct { name: []const u8, listed: Listed };
    /// Book `id`'s place as set here.
    const Set = struct { id: u32, place: Place };

    /// The first list: the library's series, a new one, or none.
    pub fn on_open(s: *Series) !screen.Step(bool) {
        assert(s.phase == .choosing);
        s.list_names() catch |err| return s.not_listed(err);
        return s.choose();
    }

    fn choose(s: *Series) screen.Step(bool) {
        assert(s.phase == .choosing);
        return s.pick("Series", s.e.title, s.sorted.pushed + rows_before_series);
    }

    /// Lists each series once, a book of it for its name, in order by name: a series' books are
    /// side by side in the library.
    fn list_names(s: *Series) sorter.Error!void {
        assert(s.sorted.pushed == 0);
        var before_buffer: [text_bytes_max]u8 = undefined;
        var before: []const u8 = "";
        const ids = s.books.ids();
        for (ids.first..ids.first + ids.len) |i| {
            const id: u32 = @intCast(i);
            const e = s.books.get(id) orelse continue;
            const series = e.series orelse continue;
            if (before.len > 0 and catalog.same_series(before, series.name)) continue;
            before = before_buffer[0..series.name.len];
            @memcpy(before_buffer[0..series.name.len], series.name);
            var key: Key = .{};
            key.add_text(series.name);
            try s.sorted.push(key.bytes(), std.mem.asBytes(&id));
        }
        try s.sorted.finish();
        try s.sorted.rank();
        assert(s.sorted.pushed <= ids.len);
    }

    /// Row `i` of the list open, its label in `label`.
    fn row(s: *Series, i: u32, label: *[label_bytes_max]u8) !goto_ui.Row {
        assert(i < s.choices.count);
        assert(s.choices.of == s);
        return switch (s.phase) {
            .choosing => s.name_row(i, label),
            .listing => |m| s.book_row(m, i, label),
            .numbering => |n| s.number_row(&n, i, label),
            .naming => @panic("a name is typed, not picked from rows"),
        };
    }

    fn name_row(s: *Series, i: u32, label: *[label_bytes_max]u8) !goto_ui.Row {
        assert(i < rows_before_series + s.sorted.pushed);
        if (i == 0) return .{ .label = "New series\u{2026}", .page = 0, .note = "" };
        const in_none = if (s.e.series == null) "Now" else "";
        if (i == 1) return .{ .label = "Not in a series", .page = 0, .note = in_none };
        const name = try std.fmt.bufPrint(label, "{s}", .{try s.name_at(i)});
        assert(name.len > 0);
        const note = if (is_in(s.e.series, name)) "Now" else "";
        return .{ .label = name, .page = 0, .note = note };
    }

    /// The name of the series at row `i` of the first list, good until another book is read.
    fn name_at(s: *Series, i: u32) ![]const u8 {
        assert(s.phase == .choosing);
        assert(i >= rows_before_series);
        const id = try s.sorted.at(u32, i - rows_before_series);
        return s.books.get(id).?.series.?.name;
    }

    fn book_row(s: *Series, m: Managing, i: u32, label: *[label_bytes_max]u8) !goto_ui.Row {
        assert(i < s.sorted.pushed);
        const id = try s.sorted.at(u32, i);
        const e = s.books.get(id).?;
        const in_series = i < m.listed.in_series;
        const text = if (in_series)
            try std.fmt.bufPrint(label, "#{d}  {s}", .{ s.place_of(id, &e).?.index, e.title })
        else
            try std.fmt.bufPrint(label, "{s}", .{e.title});
        assert(text.len > 0);
        return .{ .label = text, .page = 0, .note = if (in_series) "" else "Add" };
    }

    /// A number offered to the book being numbered, with the title of a book already there.
    fn number_row(
        s: *Series,
        n: *const Numbering,
        i: u32,
        label: *[label_bytes_max]u8,
    ) !goto_ui.Row {
        assert(i <= numbers);
        assert(n.managing.listed.in_series > 0);
        if (i == 0) return .{ .label = "Take out of this series", .page = 0, .note = "" };
        const taken = if (n.taken[i]) |id| s.books.get(id).?.title else "";
        const text = try std.fmt.bufPrint(label, "#{d}  {s}", .{ i, taken });
        const here = n.now == @as(f32, @floatFromInt(i));
        return .{ .label = text, .page = 0, .note = if (here) "Now" else "" };
    }

    /// Where book `id`, `e` in the library, stands: as set here, or as the library says.
    fn place_of(s: *const Series, id: u32, e: *const catalog.Entry) Place {
        assert(e.is_local());
        assert(s.set.items.len == 0 or s.changed);
        for (s.set.items) |set| {
            if (set.id == id) return set.place;
        }
        return e.series;
    }

    pub fn on_resume(s: *Series) !screen.Step(bool) {
        return switch (s.phase) {
            .choosing => s.chosen(),
            .naming => {
                const typed = switch (s.naming_ending.?) {
                    .done => |typed| typed,
                    .closed, .interrupted => return s.finish(),
                };
                assert(std.mem.trim(u8, typed, " ").len > 0);
                return s.list(try overrides.title_case(s.arena.allocator(), typed));
            },
            .listing => s.tapped(),
            .numbering => s.numbered(),
        };
    }

    /// A series picked in the first list, a new one or none.
    fn chosen(s: *Series) !screen.Step(bool) {
        assert(s.phase == .choosing);
        const picked = s.row_picked() orelse return s.finish();
        if (picked == 1) {
            if (try s.saved(s.e.path, null)) return s.finish();
            return s.choose();
        }
        if (picked == 0) {
            s.phase = .naming;
            s.naming = .{ .a = s.a, .about = s.e.title };
            return .{ .push = screen.open(&s.naming, &s.naming_ending) };
        }
        assert(picked >= rows_before_series);
        const name = s.name_at(picked) catch |err| return s.not_listed(err);
        return s.list(try s.arena.allocator().dupe(u8, name));
    }

    /// Lists the books of series `name`, by number, then the rest: one of the rest tapped is added
    /// as the next number, one in the series given another or taken out, each saved at once.
    fn list(s: *Series, name: []const u8) screen.Step(bool) {
        assert(name.len > 0);
        const listed = s.list_books(name) catch |err| return s.not_listed(err);
        s.phase = .{ .listing = .{ .name = name, .listed = listed } };
        const about = "Tap a book to add it, or to change its number";
        return s.pick(name, about, s.sorted.pushed);
    }

    /// Sorts the books on the device: those in the series named `name` by number, then `e`, then
    /// the rest as the library has them.
    fn list_books(s: *Series, name: []const u8) sorter.Error!Listed {
        s.sorted.reset();
        var listed: Listed = .{ .in_series = 0, .next = 1 };
        const ids = s.books.ids();
        for (ids.first..ids.first + ids.len) |i| {
            const id: u32 = @intCast(i);
            const e = s.books.get(id) orelse continue;
            const place = s.place_of(id, &e);
            var key: Key = .{};
            if (is_in(place, name)) {
                key.add_number(u8, 0);
                key.add_place(catalog.series_place(place.?));
                listed.in_series += 1;
                listed.next = after(place.?, listed.next);
            } else {
                const is_first = std.mem.eql(u8, e.path, s.e.path);
                key.add_number(u8, if (is_first) 1 else 2);
            }
            try s.sorted.push(key.bytes(), std.mem.asBytes(&id));
        }
        try s.sorted.finish();
        try s.sorted.rank();
        assert(s.sorted.pushed > 0);
        assert(listed.in_series <= s.sorted.pushed);
        return listed;
    }

    /// A book tapped in the series' list: one of the rest is added as the next number,
    /// one in the series is given a number to choose.
    fn tapped(s: *Series) !screen.Step(bool) {
        const m = s.phase.listing;
        assert(m.name.len > 0);
        const picked = s.row_picked() orelse return s.finish();
        assert(picked < s.sorted.pushed);
        const id = s.sorted.at(u32, picked) catch |err| return s.not_listed(err);
        if (picked < m.listed.in_series) return s.number_for(m, id);
        try s.put(id, .{ .name = m.name, .index = m.listed.next });
        return s.list(m.name);
    }

    /// A new number for the book being numbered, or out of the series; nothing
    /// changes when the list is left.
    fn numbered(s: *Series) !screen.Step(bool) {
        const numbering = s.phase.numbering;
        const name = numbering.managing.name;
        assert(name.len > 0);
        const n = s.row_picked() orelse return s.list(name);
        assert(n <= numbers);
        const place: Place = if (n == 0) null else .{ .name = name, .index = @floatFromInt(n) };
        try s.put(numbering.book, place);
        return s.list(name);
    }

    /// Saves book `id`'s place, which then stands here in place of the library's.
    fn put(s: *Series, id: u32, place: Place) !void {
        assert(s.phase != .choosing);
        try s.set.ensureUnusedCapacity(s.arena.allocator(), 1);
        if (!try s.saved(s.books.get(id).?.path, place)) return;
        for (s.set.items) |*set| {
            if (set.id != id) continue;
            set.place = place;
            return;
        }
        s.set.appendAssumeCapacity(.{ .id = id, .place = place });
        assert(s.changed);
    }

    /// Saves `book`'s place, and whether it was: when it couldn't be (the drive full, or
    /// on a computer), says so, and nothing has changed.
    fn saved(s: *Series, book: []const u8, place: Place) !bool {
        assert(book.len > 0);
        assert(s.a.state_dir.len > 0);
        var path_buffer: [files.path_bytes_max]u8 = undefined;
        if (save(try overrides.file_path(&path_buffer, s.a.state_dir), book, place)) {
            s.changed = true;
            return true;
        }
        app.show_notice(s.a, "This series couldn't be saved.");
        return false;
    }

    /// Opens a page of the `count` rows there are now (`row`) under a heading.
    fn pick(s: *Series, heading: []const u8, about: []const u8, count: u32) screen.Step(bool) {
        assert(count > 0);
        assert(heading.len > 0);
        s.choices = .{ .a = s.a, .heading = heading, .about = about, .of = s, .count = count };
        return .{ .push = screen.open(&s.choices, &s.choices_ending) };
    }

    /// The row picked in the list just closed, or null when "Library" along the top
    /// was tapped or the device locked.
    fn row_picked(s: *const Series) ?u32 {
        assert(s.phase != .naming);
        const index = switch (s.choices_ending.?) {
            .done => |index| index,
            .closed, .interrupted => return null,
        };
        assert(index < s.choices.count);
        return index;
    }

    /// The numbers offered for book `id` in the series, with the books already at each
    /// place beside them, or out of the series.
    fn number_for(s: *Series, m: Managing, id: u32) !screen.Step(bool) {
        assert(s.phase == .listing);
        var numbering: Numbering = .{ .managing = m, .book = id, .now = 0 };
        for (0..m.listed.in_series) |rank| {
            const other = s.sorted.at(u32, @intCast(rank)) catch |err| return s.not_listed(err);
            const e = s.books.get(other).?;
            const place = s.place_of(other, &e).?.index;
            if (other == id) {
                numbering.now = place;
                continue;
            }
            for (numbering.taken[1..], 1..) |*taken, n| {
                if (place == @as(f32, @floatFromInt(n))) taken.* = other;
            }
        }
        s.phase = .{ .numbering = numbering };
        const alloc = s.arena.allocator();
        const heading = try std.fmt.allocPrint(alloc, "Number in {s}", .{m.name});
        const title = try alloc.dupe(u8, s.books.get(id).?.title);
        assert(title.len > 0);
        return s.pick(heading, title, numbers + 1);
    }

    /// Ends as the drive fails what's listed: said, and what was saved till then kept.
    fn not_listed(s: *Series, err: sorter.Error) screen.Step(bool) {
        assert(s.phase != .naming);
        log.info("series: books not listed ({s})", .{@errorName(err)});
        app.show_notice(s.a, "The library's series couldn't be listed.");
        return s.finish();
    }

    /// Done: what it kept is let go of, and whether anything changed said.
    fn finish(s: *Series) screen.Step(bool) {
        const changed = s.changed;
        s.sorted.reset();
        assert(s.sorted.pushed == 0);
        s.arena.deinit();
        return .{ .done = changed };
    }
};

/// Where each book stands while a series is being put together: what the library
/// said, changed by what's been set here. Null outside any series.
const Place = ?catalog.Series;

/// Whether `place` is in the series named `name`.
fn is_in(place: Place, name: []const u8) bool {
    const p = place orelse return false;
    return catalog.same_series(p.name, name);
}

/// The books `manage` lists: how many of them are in the series, and the number the
/// next one added would take.
const Listed = struct { in_series: u32, next: f32 };

/// The number for the next book of a series with a book at `place`, no less than `next`.
fn after(place: catalog.Series, next: f32) f32 {
    assert(next >= 1);
    if (!std.math.isFinite(place.index)) return next;
    const result = @min(@max(next, @floor(place.index) + 1), catalog.max_index);
    assert(result >= 1);
    return result;
}

test "the next book of a series goes after its last, whatever its books' places" {
    const last: catalog.Series = .{ .name = "S", .index = 3.5 };
    try std.testing.expectEqual(4, after(last, 1));
    try std.testing.expectEqual(7, after(last, 7));
    const unnumbered: catalog.Series = .{ .name = "S", .index = std.math.nan(f32) };
    try std.testing.expectEqual(2, after(unnumbered, 2));
    const past_any: catalog.Series = .{ .name = "S", .index = std.math.floatMax(f32) };
    try std.testing.expectEqual(catalog.max_index, after(past_any, 1));
}

/// Saves one book's series and number in the overrides file at `target`, every other book's
/// line copied as it is. False when it couldn't be, and the file is as it was.
fn save(target: [:0]const u8, book: []const u8, place: Place) bool {
    save_file(target, book, place) catch |err| {
        log.info("series not saved: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

/// Replaces the file whole, as `save` says: a line no file could hold is refused before
/// anything is written.
fn save_file(target: [:0]const u8, book: []const u8, place: Place) !void {
    assert(book.len > 0);
    if (place) |p| assert(p.index >= 0);
    var line_buffer: [line_bytes_max]u8 = undefined;
    const line = try overrides.format_line(&line_buffer, book, place);
    var write_buffer: [4096]u8 = undefined;
    var out: file.Beside = undefined;
    try out.create(target, &write_buffer);
    defer out.abandon();
    try save_others(&out.writer, target, book);
    out.writer.write(line);
    _ = try out.finish();
    try out.replace();
    if (place) |p| {
        log.info("series set: {s} #{d}", .{ p.name, p.index });
    } else {
        log.info("series set: (none)", .{});
    }
}

/// The longest line the overrides file has: a path, a series name and a number.
const line_bytes_max = files.path_bytes_max + 512;

/// Copies every line of the overrides file at `target` but `book`'s into `out`. An error
/// when the file is there but can't be read: written over, every other book's would go.
fn save_others(out: *file.Writer, target: [*:0]const u8, book: []const u8) !void {
    assert(book.len > 0);
    var read_buffer: [line_bytes_max]u8 = undefined;
    const reader = files.Reader.open(target, &read_buffer) catch |err| switch (err) {
        error.NotFound => return,
        error.CantRead => return err,
    };
    var lines: files.Lines = .{ .reader = reader };
    defer lines.close();
    for (0..lines.left_max()) |_| {
        const text = (try lines.next()) orelse break;
        if (overrides.is_for(text, book)) continue;
        if (text.len == 0) continue;
        out.write(text);
        out.write("\n");
    }
}

test "a series saved keeps every other book's, one taken out of any among them" {
    var buffer: [64]u8 = undefined;
    const target = try test_paths.file_path(&buffer, "series-overrides");
    defer files.remove(target);
    const dune: Place = .{ .name = "Dune", .index = 1 };
    try std.testing.expect(save(target, "/mnt/us/documents/a.epub", dune));
    try std.testing.expect(save(target, "/mnt/us/documents/b.epub", dune));
    try std.testing.expect(save(target, "/mnt/us/documents/a.epub", null));
    var read_buffer: [line_bytes_max]u8 = undefined;
    var lines: files.Lines = .{ .reader = try files.Reader.open(target, &read_buffer) };
    defer lines.close();
    var count: u32 = 0;
    while (try lines.next()) |_| count += 1;
    try std.testing.expectEqual(2, count);
}

test "series set by hand that can't be read are never written over, nor anything left beside" {
    var buffer: [64]u8 = undefined;
    const target = try test_paths.file_path(&buffer, "series-unreadable");
    defer files.remove(target);
    const there_but_unreadable = calls.symlink(target, target);
    try std.testing.expect(!os.failed(there_but_unreadable));
    const dune: Place = .{ .name = "Dune", .index = 1 };
    try std.testing.expect(!save(target, "/mnt/us/documents/c.epub", dune));
    var read_buffer: [line_bytes_max]u8 = undefined;
    try std.testing.expectError(error.CantRead, files.Reader.open(target, &read_buffer));
    var fresh_buffer: [80]u8 = undefined;
    const fresh = try file.Beside.path_of(&fresh_buffer, target);
    try std.testing.expectError(error.NotFound, files.Reader.open(fresh, &read_buffer));
}
