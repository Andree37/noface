//! Setting a book's series by hand, from its actions sheet: pick one of the library's
//! series, or type a new one, or none; then the book's number in it. Saved in the
//! data folder's "series" file, which wins over what file names say.
const std = @import("std");
const unicode = @import("../text/unicode.zig");
const assert = std.debug.assert;
const catalog = @import("../model/catalog.zig");
const overrides = @import("../model/series_override.zig");
const search = @import("../model/search.zig");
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
    rows: []const goto_ui.Row,
    pages: goto_ui.Pages(goto_ui.lines) = .{},

    pub fn draw(c: *Choices, _: screen.Part) !void {
        assert(c.heading.len > 0);
        assert(c.rows.len > 0);
        const a = c.a;
        const page = a.display.on_screen();
        try goto_ui.render_header(a.ui, page, "Library", c.heading, c.about);
        const count: u32 = @intCast(c.rows.len);
        const shown = goto_ui.lines.on_page(c.rows, c.pages.page);
        try goto_ui.render_list(a.ui, page, shown, count, null, c.pages.page, "");
        try a.display.show_band(0, a.display.screen.height);
    }

    pub fn on_tap(c: *Choices, t: screen.Tap) !screen.Step(u32) {
        assert(c.rows.len > 0);
        return switch (c.pages.tap(t.x, t.y, @intCast(c.rows.len))) {
            .none, .tab => .stay,
            .close => .close,
            .turned => .{ .redraw = .all },
            .row => |i| {
                assert(i < c.rows.len);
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

fn by_name(_: void, x: []const u8, y: []const u8) bool {
    assert(x.len > 0);
    assert(y.len > 0);
    return unicode.less_ignoring_case(x, y);
}

/// `names` each once, as `catalog.same_series` tells them apart, in order by name: the
/// start of `names`, sorted in place.
fn each_series_once(names: [][]const u8) [][]const u8 {
    std.mem.sort([]const u8, names, {}, by_series);
    assert(names.len <= std.math.maxInt(u32));
    var kept: u32 = 0;
    for (names) |n| {
        if (kept > 0 and catalog.same_series(names[kept - 1], n)) continue;
        names[kept] = n;
        kept += 1;
    }
    assert(kept <= names.len);
    std.mem.sort([]const u8, names[0..kept], {}, by_name);
    return names[0..kept];
}

test "each series is offered once, however its books write its name" {
    var names = [_][]const u8{ "The Expanse", "Dune", "expanse", "Discworld", "DUNE" };
    const once = each_series_once(&names);
    try std.testing.expectEqual(@as(usize, 3), once.len);
    try std.testing.expectEqualStrings("Discworld", once[0]);
    try std.testing.expect(catalog.same_series(once[1], "Dune"));
}

/// Series names in the order `catalog.same_series` matches them: ignoring case and a
/// leading "The", so names it calls one are side by side.
fn by_series(_: void, x: []const u8, y: []const u8) bool {
    assert(x.len > 0);
    assert(y.len > 0);
    return unicode.less_ignoring_case(catalog.without_the(x), catalog.without_the(y));
}

/// Starts setting `e`'s series by hand in `s`, where it stays while it's open, its lists in
/// `scratch`, the caller's to empty. What was on screen is the caller's to redraw.
pub fn begin(
    s: *Series,
    a: *app.App,
    books: LocalBooks,
    e: *const catalog.Entry,
    scratch: std.mem.Allocator,
) void {
    assert(e.is_local());
    s.* = .{ .a = a, .books = books, .e = e, .arena = .init(scratch) };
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
    /// On the library's scratch, a bump region, which takes back only its last block:
    /// freeing here keeps nothing back, and the caller empties the scratch as it ends.
    arena: std.heap.ArenaAllocator,
    phase: Phase = .choosing,
    /// The library's series, once each, by name, and the first list's rows.
    names: std.ArrayList([]const u8) = .empty,
    rows: std.ArrayList(goto_ui.Row) = .empty,
    changed: bool = false,
    /// The books listed.
    order: std.ArrayList(u32) = .empty,
    listed: Listed = .{ .in_series = 0, .next = 1 },
    number_rows: [numbers + 1]goto_ui.Row = undefined,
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
        numbering: struct { managing: Managing, book: u32 },
    };

    /// The series being put together, and where each book of the library stands in it.
    const Managing = struct { name: []const u8, places: []Place };

    /// The first list: the library's series, a new one, or none.
    pub fn on_open(s: *Series) !screen.Step(bool) {
        assert(s.phase == .choosing);
        const alloc = s.arena.allocator();
        for (0..s.books.count()) |i| {
            const series = s.books.get(@intCast(i)).series orelse continue;
            try s.names.append(alloc, series.name);
        }
        s.names.shrinkRetainingCapacity(each_series_once(s.names.items).len);
        try s.rows.append(alloc, .{ .label = "New series\u{2026}", .page = 0, .note = "" });
        const in_none = if (s.e.series == null) "Now" else "";
        try s.rows.append(alloc, .{ .label = "Not in a series", .page = 0, .note = in_none });
        for (s.names.items) |n| {
            const note = if (is_in(s.e.series, n)) "Now" else "";
            try s.rows.append(alloc, .{ .label = n, .page = 0, .note = note });
        }
        assert(s.rows.items.len == s.names.items.len + rows_before_series);
        return s.pick("Series", s.e.title, s.rows.items);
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
                return s.manage(try overrides.title_case(s.arena.allocator(), typed));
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
            return s.pick("Series", s.e.title, s.rows.items);
        }
        if (picked == 0) {
            s.phase = .naming;
            s.naming = .{ .a = s.a, .about = s.e.title };
            return .{ .push = screen.open(&s.naming, &s.naming_ending) };
        }
        assert(picked >= rows_before_series);
        return s.manage(s.names.items[picked - rows_before_series]);
    }

    /// Lists the books of series `name`, by number, then the rest: one of the rest tapped is added
    /// as the next number, one in the series given another or taken out, each saved at once.
    fn manage(s: *Series, name: []const u8) !screen.Step(bool) {
        assert(name.len > 0);
        assert(s.e.is_local());
        const places = try s.arena.allocator().alloc(Place, s.books.count());
        for (places, 0..) |*p, i| p.* = s.books.get(@intCast(i)).series;
        return s.list(.{ .name = name, .places = places });
    }

    fn list(s: *Series, m: Managing) !screen.Step(bool) {
        assert(m.name.len > 0);
        assert(m.places.len == s.books.count());
        s.phase = .{ .listing = m };
        s.listed = try manage_list(
            s.arena.allocator(),
            s.books,
            m.places,
            m.name,
            s.e,
            &s.order,
            &s.rows,
        );
        const about = "Tap a book to add it, or to change its number";
        return s.pick(m.name, about, s.rows.items);
    }

    /// A book tapped in the series' list: one of the rest is added as the next number,
    /// one in the series is given a number to choose.
    fn tapped(s: *Series) !screen.Step(bool) {
        const m = s.phase.listing;
        const tapped_index = s.row_picked() orelse return s.finish();
        assert(tapped_index < s.order.items.len);
        const i = s.order.items[tapped_index];
        if (tapped_index >= s.listed.in_series) {
            const place: Place = .{ .name = m.name, .index = s.listed.next };
            if (try s.saved(s.books.get(i).path, place)) m.places[i] = place;
            return s.list(m);
        }
        s.phase = .{ .numbering = .{ .managing = m, .book = i } };
        return s.number_for(m, i);
    }

    /// A new number for the book being numbered, or out of the series; nothing
    /// changes when the list is left.
    fn numbered(s: *Series) !screen.Step(bool) {
        const m = s.phase.numbering.managing;
        const i = s.phase.numbering.book;
        const n = s.row_picked() orelse return s.list(m);
        assert(n <= numbers);
        const place: Place = if (n == 0) null else .{ .name = m.name, .index = @floatFromInt(n) };
        if (try s.saved(s.books.get(i).path, place)) m.places[i] = place;
        return s.list(m);
    }

    /// Saves `book`'s place, and whether it was: when it couldn't be (the drive full, or
    /// on a computer), says so, and nothing has changed.
    fn saved(s: *Series, book: []const u8, place: Place) !bool {
        assert(book.len > 0);
        var path_buffer: [files.path_bytes_max]u8 = undefined;
        if (save(try overrides.file_path(&path_buffer, s.a.state_dir), book, place)) {
            s.changed = true;
            return true;
        }
        app.show_notice(s.a, "This series couldn't be saved.");
        return false;
    }

    /// Opens a page of `rows` under a heading.
    fn pick(
        s: *Series,
        heading: []const u8,
        about: []const u8,
        rows: []const goto_ui.Row,
    ) screen.Step(bool) {
        assert(rows.len > 0);
        assert(heading.len > 0);
        s.choices = .{ .a = s.a, .heading = heading, .about = about, .rows = rows };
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
        assert(index < s.choices.rows.len);
        return index;
    }

    /// The numbers offered for book `i` in the series, with the books already at each
    /// place beside them, or out of the series.
    fn number_for(s: *Series, m: Managing, i: u32) !screen.Step(bool) {
        assert(i < s.books.count());
        assert(m.places.len == s.books.count());
        const alloc = s.arena.allocator();
        assert(is_in(m.places[i], m.name));
        const now = m.places[i].?.index;
        s.number_rows[0] = .{ .label = "Take out of this series", .page = 0, .note = "" };
        for (s.number_rows[1..], 1..) |*r, n| {
            const number: f32 = @floatFromInt(n);
            var taken: []const u8 = "";
            for (m.places, 0..) |place, j| {
                if (j == i or !is_in(place, m.name)) continue;
                if (place.?.index != number) continue;
                taken = s.books.get(@intCast(j)).title;
            }
            const label = try std.fmt.allocPrint(alloc, "#{d}  {s}", .{ n, taken });
            r.* = .{ .label = label, .page = 0, .note = if (number == now) "Now" else "" };
        }
        const heading = try std.fmt.allocPrint(alloc, "Number in {s}", .{m.name});
        return s.pick(heading, s.books.get(i).title, &s.number_rows);
    }

    /// Done: what it kept is let go of, and whether anything changed said.
    fn finish(s: *Series) screen.Step(bool) {
        assert(s.choices_ending != null or s.naming_ending != null);
        const changed = s.changed;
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

/// Fills `order`, as indexes into `books`, and a row for each: the books in the series by
/// number, then the rest, `first` at the top of them.
fn manage_list(
    alloc: std.mem.Allocator,
    books: LocalBooks,
    places: []const Place,
    name: []const u8,
    first: *const catalog.Entry,
    order: *std.ArrayList(u32),
    rows: *std.ArrayList(goto_ui.Row),
) !Listed {
    assert(places.len == books.count());
    order.clearRetainingCapacity();
    rows.clearRetainingCapacity();
    for (places, 0..) |place, i| {
        if (is_in(place, name)) try order.append(alloc, @intCast(i));
    }
    std.mem.sort(u32, order.items, places, manage_list_less);
    const in_series: u32 = @intCast(order.items.len);
    for (places, 0..) |place, i| {
        if (is_in(place, name)) continue;
        const is_first = std.mem.eql(u8, books.get(@intCast(i)).path, first.path);
        if (is_first) try order.append(alloc, @intCast(i));
    }
    for (places, 0..) |place, i| {
        if (is_in(place, name)) continue;
        if (std.mem.eql(u8, books.get(@intCast(i)).path, first.path)) continue;
        try order.append(alloc, @intCast(i));
    }
    var next: f32 = 1;
    for (order.items[0..in_series]) |i| {
        const index = places[i].?.index;
        next = @min(@max(next, @floor(index) + 1), catalog.max_index);
        const label = try std.fmt.allocPrint(alloc, "#{d}  {s}", .{ index, books.get(i).title });
        try rows.append(alloc, .{ .label = label, .page = 0, .note = "" });
    }
    for (order.items[in_series..]) |i| {
        try rows.append(alloc, .{ .label = books.get(i).title, .page = 0, .note = "Add" });
    }
    assert(rows.items.len == order.items.len);
    assert(order.items.len > 0);
    assert(in_series <= order.items.len);
    assert(next >= 1);
    assert(next <= catalog.max_index);
    return .{ .in_series = in_series, .next = next };
}

/// Books in a series, by their number in it.
fn manage_list_less(places: []const Place, x: u32, y: u32) bool {
    assert(x < places.len);
    assert(y < places.len);
    return places[x].?.index < places[y].?.index;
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
