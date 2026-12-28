//! The Sync & downloads page: how the device's last sync went, with Sync now on the
//! heading's line; its downloads retried, and its sync services restarted, each a row
//! with its button; the last restart, if one is known; then the books coming, or that
//! couldn't, each saying so in the words its card uses (book_actions.zig
//! `transfer_note`), and the files of books the library doesn't list, told together. In
//! rows of two lines, a page of them at a time, as a catalog's are (goto.zig
//! `two_lines`). Only what's known is said, and only what a tap would do is offered.
const std = @import("std");
const assert = std.debug.assert;
const Page = @import("../gfx/page.zig").Page;
const book_downloads = @import("../model/book_downloads.zig");
const sync_health = @import("../model/sync_health.zig");
const sync_repair = @import("../model/sync_repair.zig");
const Offers = @import("../model/offers.zig").Offers;
const clock = @import("../base/clock.zig");
const line_of = @import("../text/line.zig").of;
const book_actions = @import("book_actions.zig");
const card = @import("card.zig");
const covers = @import("covers.zig");
const goto = @import("goto.zig");
const style = @import("style.zig");
const Fonts = @import("fonts.zig").Fonts;

pub const list = goto.two_lines;
const heading = "Sync & downloads";

/// The page's buttons: on the heading's line, then each on its own row.
pub const Button = enum { sync, retry, restart };

/// The rows before the books', in order: the last one only when a restart is known.
const Fixed = enum { sync, retry, restart, last_restart };

comptime {
    assert(list.rows >= std.enums.values(Fixed).len); // All on the first page
}

/// Where the device's sync has got to.
pub const Syncing = union(enum) {
    after_restart, // Asked for once its services are back
    waiting, // For Wi-Fi to connect, to be asked for then
    last: book_downloads.Sync,

    /// Whether one is on its way, so another isn't asked for.
    fn under_way(s: Syncing) bool {
        return switch (s) {
            .after_restart, .waiting => true,
            .last => |last| last == .under_way,
        };
    }
};

/// Some of the books: from the first, up to the end.
pub const Range = struct { first: u32, end: u32 };

/// What the page says, but for its books: what's known now.
pub const State = struct {
    sync: Syncing,
    /// What's being restarted, if anything is.
    restarting: ?sync_repair.What,
    /// The last restart, once it has ended.
    restarted: ?sync_repair.Repairs.Last,
    problem: sync_health.Problem,
    /// Why what was last tapped wasn't done, if it wasn't.
    refused: ?sync_repair.Refusal,
    /// How many books are coming, or couldn't come, and how many of them couldn't; and the
    /// files of books not listed.
    books: u32 = 0,
    books_failed: u32 = 0,
    others: sync_health.Health.Unnamed = .{},
    now: clock.Now, // Every time here is shown by it

    fn fixed_rows(s: *const State) u32 {
        const all: u32 = std.enums.values(Fixed).len;
        const result = if (s.restarted == null) all - 1 else all;
        assert(result > @backingInt(Fixed.restart));
        return result;
    }

    fn others_rows(s: *const State) u32 {
        return @intFromBool(s.others.coming + s.others.failed > 0);
    }

    pub fn rows(s: *const State) u32 {
        const result = s.fixed_rows() + s.books + s.others_rows();
        assert(result >= s.books);
        assert(s.books_failed <= s.books);
        return result;
    }

    /// Which of the books are on page `list_page`: from the first, up to the end.
    pub fn books_on(s: *const State, list_page: u32) Range {
        const first = (list_page * list.rows) -| s.fixed_rows();
        const end = ((list_page + 1) * list.rows) -| s.fixed_rows();
        assert(end - first <= list.rows);
        return .{ .first = first, .end = end };
    }

    /// Which of the books row `row` is, of all the pages' rows; null for one of no book.
    pub fn book_at(s: *const State, row: u32) ?u32 {
        assert(row < s.rows());
        if (row < s.fixed_rows()) return null;
        const book = row - s.fixed_rows();
        return if (book < s.books) book else null;
    }

    /// The downloads known of, books' and other files': how many are still to come, and
    /// how many failed.
    fn tally(s: *const State) struct { coming: u32, failed: u32 } {
        assert(s.books_failed <= s.books);
        return .{
            .coming = s.books - s.books_failed + s.others.coming,
            .failed = s.books_failed + s.others.failed,
        };
    }

    /// What stands in `button`'s place: it, while a tap on it would do what it says; what's
    /// under way, in its place; or nothing.
    fn button_of(s: *const State, button: Button) goto.Button {
        if (s.restarting != null) assert(s.sync == .after_restart);
        return switch (button) {
            .sync => switch (s.sync) {
                .after_restart => .none, // Its row says it's next
                .waiting => .{ .done = "Syncing" },
                .last => |last| if (last == .under_way)
                    .{ .done = "Syncing" }
                else
                    .{ .offered = "Sync now" },
            },
            .retry => switch (s.restarting orelse return .{ .offered = "Retry" }) {
                .downloads => .{ .done = "Retrying" },
                .all => .none,
            },
            .restart => switch (s.restarting orelse return .{ .offered = "Restart" }) {
                .downloads => .none,
                .all => .{ .done = "Restarting" },
            },
        };
    }
};

/// A book coming, or that couldn't come: its title, and how its download is getting on.
pub const Coming = struct { title: []const u8, transfer: book_downloads.Transfer };

/// The button a tap at `x`, `y` is on, of those page `list_page` of what `s` says offers.
pub fn hit(s: *const State, x: i32, y: i32, list_page: u32) ?Button {
    assert(list_page < list.page_count(s.rows()));
    const button: Button = button: {
        if (goto.heading_buttons.hit(x, y, 1) != null) break :button .sync;
        if (!goto.row_button.hit(x)) return null;
        break :button switch (list.hit(x, y, list_page, s.rows())) {
            .row => |row| switch (row) {
                @backingInt(Fixed.retry) => .retry,
                @backingInt(Fixed.restart) => .restart,
                else => return null,
            },
            .none, .close, .tab, .prev, .next => return null,
        };
    };
    return if (s.button_of(button) == .offered) button else null;
}

/// The middle of `button`'s taps, on the first page.
pub fn place(button: Button) style.Point {
    const point = switch (button) {
        .sync => goto.heading_buttons.place(0),
        .retry => goto.row_button.place(@backingInt(Fixed.retry)),
        .restart => goto.row_button.place(@backingInt(Fixed.restart)),
    };
    assert(point.y < style.screen_height);
    assert(hit(&idle, point.x, point.y, 0) == button);
    return point;
}

/// Nothing known and nothing under way: every button offered.
pub const idle: State = .{
    .sync = .{ .last = .unknown },
    .restarting = null,
    .restarted = null,
    .problem = .none,
    .refused = null,
    .now = .{ .boot_s = 0, .unix_s = 0, .utc_offset_s = 0 },
};

/// The card that asks before anything is restarted, as either restart stops what's coming
/// down.
pub const Ask = struct {
    pub const note = "What's coming down now stops. A sync is asked for after.";
    pub const Choice = enum { agree, cancel };
    pub const choices = [_]Choice{ .agree, .cancel };

    title: []const u8,
    /// One for each of `choices`, the first named as the button that opened the card.
    rows: *const [choices.len]card.Row,

    /// What it asks before `what` is restarted.
    pub fn of(what: sync_repair.What) Ask {
        const result: Ask = switch (what) {
            .downloads => .{
                .title = "Retry downloads?",
                .rows = &.{ .{ .label = "Retry" }, .{ .label = "Cancel" } },
            },
            .all => .{
                .title = "Restart sync services?",
                .rows = &.{ .{ .label = "Restart" }, .{ .label = "Cancel" } },
            },
        };
        assert(result.title.len > 0);
        assert(result.rows.len == choices.len);
        return result;
    }
};

/// Room for any line of the page's own.
const line_bytes_max = 128;
const Line = [line_bytes_max]u8;

/// Page `list_page` of what's in `s`, `books` those of the books on it, under a way back
/// named `back`.
pub fn render(
    fonts: Fonts,
    page: Page,
    back: []const u8,
    s: *const State,
    books: []const Coming,
    list_page: u32,
    comptime offers: Offers,
) !void {
    assert(books.len <= list.rows);
    assert(list_page < list.page_count(s.rows()));
    var about_line: Line = undefined;
    try goto.render_header(fonts, page, back, heading, about(s, &about_line, offers));
    try goto.heading_buttons.render(fonts, page, heading, &.{s.button_of(.sync)});
    var shown: [list.rows]goto.Entry = undefined;
    var labels: [std.enums.values(Fixed).len + 1]Line = undefined;
    var fixed_about: Line = undefined;
    var others_about: Line = undefined;
    var notes: [list.rows][book_actions.transfer_note_bytes_max(offers)]u8 = undefined;
    var filled: u32 = 0;
    if (list_page == 0) {
        for (0..s.fixed_rows()) |i| {
            const row: Fixed = @fromBackingInt(@intCast(i));
            shown[filled] = fixed_entry(s, row, &labels[i], &fixed_about, offers);
            filled += 1;
        }
    }
    for (books, notes[0..books.len]) |book, *note| {
        shown[filled] = .{
            .label = book.title,
            .about = book_actions.transfer_note(note, book.transfer, &s.now, offers),
        };
        filled += 1;
    }
    const last_page = list_page == list.page_count(s.rows()) - 1;
    if (last_page and s.others_rows() > 0) {
        shown[filled] = others_entry(s, &labels[labels.len - 1], &others_about);
        filled += 1;
    }
    assert(filled > 0); // No page is empty
    try goto.render_entries(fonts, page, shown[0..filled], s.rows(), list_page, "");
}

/// The line under the heading: why what was tapped wasn't done, or what's being restarted;
/// else what no row says, how it all is: what's wrong, by noface's one rule for it, the
/// downloads counted, in `line`, or that all's well.
fn about(s: *const State, line: *Line, comptime offers: Offers) []const u8 {
    const device = "the " ++ offers.device_word;
    if (s.restarting != null) assert(s.restarted == null); // Told once it has ended
    if (s.refused) |refusal| return switch (refusal) {
        .airplane => "Not done: airplane mode is on. It's in the quick panel.",
        .under_way => "It's under way already.",
        .device_test => "Not done in a device test.",
    };
    if (s.restarting) |what| return switch (what) {
        .downloads => "Retrying " ++ device ++ "'s downloads\u{2026}",
        .all => "Restarting " ++ device ++ "'s sync services\u{2026}",
    };
    // What noface takes to be wrong is the one rule for that (`Health.problem`)
    switch (s.problem) {
        .downloads_stuck => return "Downloads aren't getting through.",
        .sync_failing => return "New books may be missing till a sync works.",
        .none => {},
    }
    const count = s.tally();
    if (count.coming + count.failed > 0) return counted(line, count.coming, count.failed);
    if (s.sync == .last) if (s.sync.last == .worked) return "All is well.";
    // With no sync known to have worked since, a restart that didn't take is one to say
    const incomplete = if (s.restarted) |last| last.ended.? == .incomplete else false;
    return if (incomplete) "Restarting again may help." else "No problems seen.";
}

/// "3 downloads still to come, 1 failed."
fn counted(line: *Line, coming: u32, failed: u32) []const u8 {
    assert(coming + failed > 0);
    const few = if (coming > 0) coming else failed;
    const noun = if (few == 1) "download" else "downloads";
    assert(few > 0);
    if (coming == 0) return line_of(line, "{d} {s} failed.", .{ failed, noun });
    if (failed == 0) return line_of(line, "{d} {s} still to come.", .{ coming, noun });
    return line_of(line, "{d} {s} still to come, {d} failed.", .{ coming, noun, failed });
}

/// The row `row`, its label written in `label` and its line in `line`, where they say a
/// time or a reason: one row alone writes its line.
fn fixed_entry(
    s: *const State,
    row: Fixed,
    label: *Line,
    line: *Line,
    comptime offers: Offers,
) goto.Entry {
    assert(@backingInt(row) < s.fixed_rows());
    const entry: goto.Entry = switch (row) {
        .sync => sync_entry(s, label, line, offers),
        .retry => .{
            .label = "Retry downloads",
            .about = "Starts them again, then syncs.",
            .button = s.button_of(.retry),
        },
        .restart => .{
            .label = "Restart sync services",
            .about = "For when retrying doesn't help.",
            .button = s.button_of(.restart),
        },
        .last_restart => restarted_entry(s, label),
    };
    assert(entry.label.len > 0);
    return entry;
}

fn sync_entry(s: *const State, label: *Line, line: *Line, comptime offers: Offers) goto.Entry {
    const last = switch (s.sync) {
        .after_restart => return .{
            .label = "Syncing next",
            .about = "Once the " ++ offers.device_word ++ "'s services are running again.",
        },
        .waiting => return .{ .label = "Syncing", .about = "Waiting for Wi-Fi to connect." },
        .last => |last| last,
    };
    var when_buffer: [clock.Now.when_bytes_max]u8 = undefined;
    const entry: goto.Entry = switch (last) {
        .unknown => .{ .label = "Last sync", .about = "No sync seen since noface started." },
        .unconnected => .{
            .label = "Last sync",
            .about = "It wasn't asked for: Wi-Fi didn't connect.",
        },
        .under_way => |at_s| .{
            .label = "Syncing",
            .about = line_of(line, "Asked for {s}.", .{s.now.format_when(&when_buffer, at_s)}),
        },
        .unheard => |at_s| .{
            .label = line_of(label, "Last sync, asked for {s}", .{
                s.now.format_when(&when_buffer, at_s),
            }),
            .about = "How it went isn't known.",
        },
        .worked => |at_s| .{ .label = ended_label(s, label, "worked", at_s) },
        .failed => |failed| .{
            .label = ended_label(s, label, "failed", failed.at_s),
            .about = as_sentence(line, book_actions.why_failed(failed.reason, offers)),
        },
    };
    assert(entry.button == .none); // Its button is on the heading's line
    assert(entry.label.len > 0);
    return entry;
}

/// Why something failed, worded to end a sentence, as one of its own in `line`.
fn as_sentence(line: *Line, why: []const u8) []const u8 {
    assert(why.len > 0);
    assert(std.ascii.isAlphabetic(why[0])); // Its first letter a byte
    return line_of(line, "{c}{s}", .{ std.ascii.toUpper(why[0]), why[1..] });
}

/// "Last sync worked at 15:31".
fn ended_label(s: *const State, label: *Line, how: []const u8, at_s: u64) []const u8 {
    assert(how.len > 0);
    assert(at_s <= s.now.boot_s);
    var when_buffer: [clock.Now.when_bytes_max]u8 = undefined;
    return line_of(label, "Last sync {s} {s}", .{ how, s.now.format_when(&when_buffer, at_s) });
}

fn restarted_entry(s: *const State, label: *Line) goto.Entry {
    const last = s.restarted.?; // Its row is there only with one
    assert(last.cause == .reader or last.what == .all); // As noface's own is
    assert(last.ended != null);
    assert(s.restarting == null); // Its row goes while another is under way
    var when_buffer: [clock.Now.when_bytes_max]u8 = undefined;
    const at = s.now.format_when(&when_buffer, last.at_s);
    const entry: goto.Entry = .{
        .label = switch (last.cause) {
            .reader => switch (last.what) {
                .downloads => line_of(label, "You retried downloads {s}", .{at}),
                .all => line_of(label, "You restarted the services {s}", .{at}),
            },
            .sync_failed,
            .downloads_stuck,
            => line_of(label, "noface restarted the services {s}", .{at}),
        },
        .about = switch (last.ended.?) { // `State.restarted` holds one that has
            .restarted => switch (last.cause) {
                .reader => "All running again.",
                .sync_failed => "A sync had failed. All running again.",
                .downloads_stuck => "Downloads were stuck. All running again.",
            },
            .incomplete => switch (last.cause) {
                .reader => "Not everything started again in time.",
                .sync_failed => "A sync had failed. Not everything started again in time.",
                .downloads_stuck => "Downloads were stuck. Not everything started again in time.",
            },
        },
    };
    return entry;
}

/// The files of books the library doesn't list: a book just sent, which the device's
/// catalog has yet to list, comes as two, and a hidden one is named nowhere but among
/// the hidden books.
fn others_entry(s: *const State, label: *Line, line: *Line) goto.Entry {
    const others = &s.others;
    const count = others.coming + others.failed;
    assert(count > 0);
    if (others.next_s != null) assert(others.coming > 0);
    const plural = if (count == 1) "" else "s";
    var failed_buffer: [" 4294967295 couldn't come.".len]u8 = undefined;
    const failed = if (others.failed > 0)
        line_of(&failed_buffer, " {d} couldn't come.", .{others.failed})
    else
        "";
    var time_buffer: ["HH:MM".len]u8 = undefined;
    var next_buffer: [" Next try HH:MM.".len]u8 = undefined;
    const next = if (others.next_s) |next_s| line_of(&next_buffer, " Next try {s}.", .{
        s.now.format(&time_buffer, next_s),
    }) else "";
    return .{
        .label = line_of(label, "{d} other file{s}", .{ count, plural }),
        .about = line_of(line, "Of books not listed here.{s}{s}", .{ failed, next }),
    };
}

const testing = std.testing;

/// A family that offers everything, for the tests.
const every: Offers = .{
    .has = .full,
    .device_word = "Kindle",
    .store_library = "Amazon library",
    .home_name = "Kindle",
};

/// Nothing known, at 15:31 on a day.
const test_now_s = 40 * std.time.s_per_day + 15 * std.time.s_per_hour + 31 * std.time.s_per_min;
const test_boot_s = 2 * std.time.s_per_day;
const quiet: State = quiet: {
    var s = idle;
    s.now = .{ .boot_s = test_boot_s, .unix_s = test_now_s, .utc_offset_s = 0 };
    break :quiet s;
};

fn with_sync(sync: Syncing) State {
    var s = quiet;
    s.sync = sync;
    return s;
}

fn with_restarted(
    what: sync_repair.What,
    cause: sync_repair.Cause,
    ended: sync_repair.Ended,
) State {
    assert(cause == .reader or what == .all); // As noface's own is
    var s = quiet;
    assert(s.restarting == null); // One ended isn't told while another is under way
    s.restarted = .{
        .at_s = test_boot_s - std.time.s_per_day,
        .what = what,
        .cause = cause,
        .ended = ended,
    };
    return s;
}

test "each button's place is a tap on it, only while it's offered, and no row's else" {
    for (std.enums.values(Button)) |b| {
        const p = place(b);
        try testing.expectEqual(b, hit(&quiet, p.x, p.y, 0).?);
        var restarting = quiet;
        restarting.sync = .after_restart;
        for (std.enums.values(sync_repair.What)) |what| {
            restarting.restarting = what;
            try testing.expectEqual(@as(?Button, null), hit(&restarting, p.x, p.y, 0));
        }
    }
    // On its row, but not on it; and the same place on a later page, a book's
    const retry = place(.retry);
    try testing.expectEqual(@as(?Button, null), hit(&quiet, style.margin, retry.y, 0));
    var many = quiet;
    many.books = 2 * list.rows;
    try testing.expectEqual(@as(?Button, null), hit(&many, retry.x, retry.y, 1));
}

test "every row is on one page: the page's own, each book, and the files of others" {
    var s = with_restarted(.all, .sync_failed, .restarted);
    s.others = .{ .coming = 2 };
    for (0..2 * list.rows) |books| {
        s.books = @intCast(books);
        var seen: u32 = 0;
        for (0..list.page_count(s.rows())) |list_page| {
            const on = s.books_on(@intCast(list_page));
            try testing.expectEqual(seen, @min(on.first, s.books));
            seen = @min(on.end, s.books);
        }
        try testing.expectEqual(s.books, seen);
    }
}

/// Every state a row or the line under the heading has words of its own for.
const test_states = states: {
    const at_s = test_boot_s - std.time.s_per_day;
    var all: []const State = &.{
        with_sync(.after_restart),
        with_sync(.waiting),
        with_sync(.{ .last = .unknown }),
        with_sync(.{ .last = .unconnected }),
        with_sync(.{ .last = .{ .under_way = at_s } }),
        with_sync(.{ .last = .{ .unheard = at_s } }),
        with_sync(.{ .last = .{ .worked = at_s } }),
    };
    for (std.enums.values(sync_health.Reason)) |reason| {
        const failed: book_downloads.Sync = .{ .failed = .{ .reason = reason, .at_s = at_s } };
        all = all ++ .{with_sync(.{ .last = failed })};
    }
    for (std.enums.values(sync_repair.Cause)) |cause| {
        for (std.enums.values(sync_repair.Ended)) |ended| {
            all = all ++ .{with_restarted(.all, cause, ended)};
        }
    }
    all = all ++ .{with_restarted(.downloads, .reader, .restarted)};
    for (std.enums.values(sync_repair.Refusal)) |refusal| {
        var s = quiet;
        s.refused = refusal;
        all = all ++ .{s};
    }
    for (std.enums.values(sync_repair.What)) |what| {
        var s = with_sync(.after_restart);
        s.restarting = what;
        all = all ++ .{s};
    }
    var stuck = quiet;
    stuck.problem = .downloads_stuck;
    stuck.others = .{ .coming = 111, .failed = 17, .next_s = test_boot_s };
    var one = quiet;
    one.others = .{ .coming = 1 };
    all = all ++ .{ stuck, one };
    const frozen = all[0..all.len].*;
    break :states frozen;
};

test "every line of the page fits where it's drawn, whole" {
    var test_fonts: covers.TestFonts = undefined;
    try test_fonts.init();
    const fonts = test_fonts.fonts();
    const whole: f32 = style.screen_width - 2 * style.margin;
    for (&test_states) |*s| {
        var label: Line = undefined;
        var line: Line = undefined;
        try testing.expect(try fonts.caption.measure(about(s, &line, every)) <= whole);
        for (0..s.fixed_rows()) |i| {
            const entry = fixed_entry(s, @fromBackingInt(@intCast(i)), &label, &line, every);
            const room = goto.entry_room(entry.button);
            try testing.expect(try fonts.small.measure(entry.label) <= room);
            try testing.expect(try fonts.caption.measure(entry.about) <= room);
        }
        if (s.others_rows() > 0) {
            const entry = others_entry(s, &label, &line);
            try testing.expect(try fonts.caption.measure(entry.about) <= whole);
        }
        for (std.enums.values(Button)) |b| switch (s.button_of(b)) {
            .none => {},
            .offered, .done => |word| {
                try testing.expect(try fonts.small.measure(word) < style.button_width);
            },
        };
    }
    try testing.expect(try fonts.caption.measure(Ask.note) <= whole);
}

test "all is well only when the last sync worked and nothing is left to come" {
    var line: Line = undefined;
    var s = with_sync(.{ .last = .{ .worked = 0 } });
    try testing.expectEqualStrings("All is well.", about(&s, &line, every));
    s.books = 1;
    try testing.expect(!std.mem.eql(u8, "All is well.", about(&s, &line, every)));
    s.books = 0;
    s.others.failed = 1;
    try testing.expect(!std.mem.eql(u8, "All is well.", about(&s, &line, every)));
    s.others.failed = 0;
    s.problem = .downloads_stuck;
    try testing.expect(!std.mem.eql(u8, "All is well.", about(&s, &line, every)));
    try testing.expect(!std.mem.eql(u8, "All is well.", about(&quiet, &line, every)));
}

test "the line under the heading counts what's to come and what failed, or says what's meant" {
    var line: Line = undefined;
    const cases = [_]struct { u32, u32, u32, []const u8 }{
        .{ 1, 0, 0, "1 download still to come." },
        .{ 1, 1, 0, "1 download failed." },
        .{ 3, 1, 2, "4 downloads still to come, 1 failed." },
    };
    for (cases) |case| {
        var s = with_sync(.{ .last = .{ .worked = 0 } });
        s.books = case[0];
        s.books_failed = case[1];
        s.others.coming = case[2];
        try testing.expectEqualStrings(case[3], about(&s, &line, every));
    }
    try testing.expectEqualStrings("No problems seen.", about(&quiet, &line, every));
    const incomplete = with_restarted(.all, .reader, .incomplete);
    try testing.expectEqualStrings("Restarting again may help.", about(&incomplete, &line, every));
    const failed: book_downloads.Sync = .{ .failed = .{ .reason = .other, .at_s = 0 } };
    const missing = "New books may be missing till a sync works.";
    var s = with_sync(.{ .last = failed });
    s.problem = .sync_failing;
    s.books = 2;
    try testing.expectEqualStrings(missing, about(&s, &line, every));
    // Failing still, the next asked with no end heard, or never asked
    for ([_]book_downloads.Sync{ .{ .unheard = 0 }, .unconnected }) |sync| {
        s.sync = .{ .last = sync };
        try testing.expectEqualStrings(missing, about(&s, &line, every));
    }
}

test "a row is a book's only between the page's own and the files of others" {
    var s = with_restarted(.all, .reader, .restarted);
    s.books = 2;
    s.others.coming = 1;
    for (0..s.rows()) |row| {
        const first = s.fixed_rows();
        const want: ?u32 = if (row < first or row >= first + 2) null else @intCast(row - first);
        try testing.expectEqual(want, s.book_at(@intCast(row)));
    }
}

test "the page's rows say when, why and how each thing went" {
    var label: Line = undefined;
    var line: Line = undefined;
    const failed: book_downloads.Sync = .{ .failed = .{
        .reason = .timed_out,
        .at_s = test_boot_s - std.time.s_per_hour,
    } };
    const sync = sync_entry(&with_sync(.{ .last = failed }), &label, &line, every);
    try testing.expectEqualStrings("Last sync failed at 14:31", sync.label);
    const why = "The Kindle couldn't reach your Amazon library.";
    try testing.expectEqualStrings(why, sync.about);
    const restarted = restarted_entry(&with_restarted(.all, .sync_failed, .restarted), &label);
    const by_noface = "noface restarted the services yesterday at 15:31";
    try testing.expectEqualStrings(by_noface, restarted.label);
    try testing.expectEqualStrings("A sync had failed. All running again.", restarted.about);
    var s = quiet;
    s.others = .{ .coming = 2, .failed = 1, .next_s = test_boot_s };
    const others = others_entry(&s, &label, &line);
    try testing.expectEqualStrings("3 other files", others.label);
    const about_others = "Of books not listed here. 1 couldn't come. Next try 15:31.";
    try testing.expectEqualStrings(about_others, others.about);
}
