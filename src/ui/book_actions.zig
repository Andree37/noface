//! Actions for one book, opened by holding it in the library, or from the dots beside
//! the book to continue. Shown as a card. Only what the device family offers is
//! listed (model/offers.zig): a store's actions only where there's a store. An article
//! saved from the web, noface's own file, can be deleted; the reader's own books never
//! are.
const std = @import("std");
const assert = std.debug.assert;
const stats = @import("../model/stats.zig");
const catalog = @import("../model/catalog.zig");
const offers_model = @import("../model/offers.zig");
const Transfer = @import("../model/book_downloads.zig").Transfer;
const Reason = @import("../model/sync_health.zig").Reason;
const clock = @import("../base/clock.zig");
const card = @import("card.zig");
const covers = @import("covers.zig");
const style = @import("style.zig");

const Offers = offers_model.Offers;
const Feature = offers_model.Feature;

pub const Option = enum {
    download,
    remove,
    hide,
    unhide,
    mark_read,
    mark_unread,
    series,
    delete,
    confirm_remove,
    confirm_hide,
    confirm_delete,
    cancel,
};

/// What the card asks before doing it, in place of the book's actions.
pub const Question = enum {
    remove,
    hide,
    delete,

    /// The question's answer, then Cancel.
    fn answer(q: Question) Option {
        return switch (q) {
            .remove => .confirm_remove,
            .hide => .confirm_hide,
            .delete => .confirm_delete,
        };
    }
};

/// The feature an option of book `e` is offered with, or null for one every device has:
/// the store's own actions, a read mark among them for a book the device lists, as noface
/// keeps one only with the place of a book it found itself. Any book is hidden, and shown
/// again, on any device.
fn needs(o: Option, e: *const catalog.Entry) ?Feature {
    return switch (o) {
        .download, .remove, .confirm_remove => .store,
        .mark_read, .mark_unread => if (e.origin == .walked) null else .store,
        .hide, .unhide, .confirm_hide, .series, .cancel => null,
        .delete, .confirm_delete => null,
    };
}

/// Whether book `e` is offered `o`, of what the family `offers`: the one rule, for its
/// card here and the reader's menu (screens/reader/more.zig).
pub fn is_offered(o: Option, e: *const catalog.Entry, comptime offers: Offers) bool {
    const feature = needs(o, e) orelse return true;
    if (!offers.has.contains(feature)) return false;
    // The store acts on a book by its key: with none, it's asked nothing of it
    return feature != .store or e.in_store();
}

/// What hiding book `e` says it does: it shows only among the hidden books; and for a
/// book of the store, what it doesn't do: deleting it from the store's library is the
/// device's own screens'.
pub fn hide_note(e: *const catalog.Entry, comptime offers: Offers) []const u8 {
    const store_note = std.fmt.comptimePrint(
        "To delete it from your {s}, use the {s}'s own screens.",
        .{ offers.store_library, offers.device_word },
    );
    const result = if (offers.has.contains(.store) and e.in_store())
        store_note
    else
        "It shows only under Hidden, behind your PIN.";
    assert(result.len > 0);
    return result;
}

comptime {
    // Every option says what it does
    for (std.enums.values(Option)) |o| assert(label(o, every).len > 0);
}

/// The card's rows for a list of options.
pub fn rows(list: []const Option, comptime offers: Offers, out: []card.Row) []card.Row {
    assert(out.len >= list.len);
    for (list, out[0..list.len]) |o, *r| {
        r.* = .{ .label = label(o, offers), .danger = danger(o) };
    }
    const result = out[0..list.len];
    assert(result.len == list.len);
    return result;
}

/// Whether option `o` takes a book off the device, set bold so it isn't mistaken for
/// the others.
fn danger(o: Option) bool {
    return switch (o) {
        .remove, .confirm_remove, .delete, .confirm_delete => true,
        .download, .hide, .unhide, .mark_read, .mark_unread, .series => false,
        .confirm_hide, .cancel => false,
    };
}

/// The longest a download's note is, whatever the family names its device and store.
pub fn transfer_note_bytes_max(comptime offers: Offers) comptime_int {
    return longest_note.len + offers.device_word.len + offers.store_library.len;
}
const longest_note = "Asked for at 00:00. The 's downloads are waiting: next try 00:00.";

/// What a book in the store's cloud says of its download, under its title on its card:
/// the one wording for it, from a tap or a hold alike. Written in `buf` where it says a
/// time, as the status strip's clock does.
pub fn transfer_note(
    buf: []u8,
    t: Transfer,
    now: *const clock.Now,
    comptime offers: Offers,
) []const u8 {
    assert(offers.has.contains(.store)); // Only a store's book is brought down
    assert(buf.len >= transfer_note_bytes_max(offers));
    const device = "the " ++ offers.device_word;
    const store = "your " ++ offers.store_library;
    var w: std.Io.Writer = .fixed(buf);
    var next: ?u64 = null;
    switch (t) {
        .downloading => |just_asked| {
            add(&w, "Downloading\u{2026}");
            if (just_asked) |asked| {
                add(&w, " Asked for at ");
                add_time(&w, asked.at_s, now);
                add(&w, ".");
                // The others' wait isn't this one's, whose transfer isn't known
                if (asked.next_s) |next_s| {
                    add(&w, " Others are waiting: next try ");
                    add_time(&w, next_s, now);
                    add(&w, ".");
                }
            }
        },
        .here => add(&w, "Downloaded: it's listed in a moment."),
        .asked => |asked| {
            add(&w, "Asked for at ");
            add_time(&w, asked.at_s, now);
            // How it's doing isn't known: what is, of the device's downloads together
            if (asked.next_s) |next_s| {
                add(&w, ". The " ++ offers.device_word ++ "'s downloads are waiting: next try ");
                add_time(&w, next_s, now);
                add(&w, ".");
            } else {
                add(&w, ". How it's doing isn't known.");
            }
        },
        .waiting => |waiting| {
            add(&w, switch (waiting.why) {
                .behind_others => "Waiting for its turn, after other downloads.",
                .network => "Waiting: " ++ device ++ " couldn't reach " ++ store ++ ".",
                .server => "Waiting: " ++ store ++ " answered with an error.",
                .other => "Waiting to download.",
            });
            next = waiting.next_s;
        },
        .failed => |reason| {
            add(&w, "Couldn't download: ");
            add(&w, why_failed(reason, offers));
        },
    }
    if (next) |next_s| {
        add(&w, " Next try ");
        add_time(&w, next_s, now);
        add(&w, ".");
    }
    const note = w.buffered();
    assert(note.len > 0);
    assert(note.len <= transfer_note_bytes_max(offers));
    return note;
}

/// Why a download, or a sync, came to nothing, as a sentence ends with it: the one
/// wording for it.
pub fn why_failed(reason: Reason, comptime offers: Offers) []const u8 {
    assert(offers.has.contains(.store)); // What's reached is the store's
    const device = "the " ++ offers.device_word;
    const store = "your " ++ offers.store_library;
    const why = switch (reason) {
        .timed_out, .no_address, .no_connection => device ++ " couldn't reach " ++ store ++ ".",
        .refused => store ++ " refused it.",
        .given_up => device ++ " gave up waiting for its turn.",
        .unconnected => "Wi-Fi didn't connect.",
        .other => device ++ " doesn't say why.",
    };
    assert(why.len > 0);
    return why;
}

fn add(w: *std.Io.Writer, text: []const u8) void {
    assert(text.len > 0);
    w.writeAll(text) catch unreachable; // Ignored: its buffer holds any note
}

fn add_time(w: *std.Io.Writer, at_s: u64, now: *const clock.Now) void {
    var buf: ["HH:MM".len]u8 = undefined;
    const time = now.format(&buf, at_s);
    assert(time.len == buf.len);
    add(w, time);
}

/// What the card asking whether to download a book in the store's cloud says under its
/// title: where it comes from, and over what. Only a family with a store has such books.
pub fn download_note(comptime offers: Offers) []const u8 {
    assert(offers.has.contains(.store));
    const note = "It downloads from your {s} over Wi-Fi.";
    return std.fmt.comptimePrint(note, .{offers.store_library});
}

/// The line under the title: the author and time read, or what the question's answer
/// means. A book whose download there's something to say of says that (`transfer_note`).
pub fn subtitle(
    buf: []u8,
    e: *const catalog.Entry,
    asking: ?Question,
    comptime offers: Offers,
) []const u8 {
    if (asking) |q| {
        // Removing is asked only by an option offered with a store
        if (q == .remove) assert(offers.has.contains(.store));
        return switch (q) {
            .remove => std.fmt.comptimePrint("It stays in your {s}.", .{offers.store_library}),
            .hide => hide_note(e, offers),
            .delete => delete_note(offers),
        };
    }
    var series_buf: [160]u8 = undefined;
    var time_buf: stats.Minutes = undefined;
    // Room for the series and the time, so only a long author falls back to itself
    assert(buf.len >= series_buf.len + time_buf.len);
    const series = catalog.series_label(&series_buf, e.*);
    const time = stats.reading_time(&time_buf, e.seconds_read);
    // The author, then the series and time read here when known, dot between each
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll(e.author) catch return e.author;
    for ([_]?[]const u8{ series, time }, 0..) |known, i| {
        const part = known orelse continue;
        if (w.buffered().len > 0) w.writeAll("  \u{b7}  ") catch return e.author;
        if (i == 1) w.writeAll("read here for ") catch return e.author;
        w.writeAll(part) catch return e.author;
    }
    assert(w.buffered().len >= e.author.len); // The author leads, whole
    return w.buffered();
}

/// What deleting an article says it does: gone from the device, and never saved again
/// from its reading list, which noted it as tried.
fn delete_note(comptime offers: Offers) []const u8 {
    const note = std.fmt.comptimePrint(
        "It's deleted from this {s}, and not saved from its list again.",
        .{offers.device_word},
    );
    assert(note.len > 0);
    return note;
}

/// What a book offers, of what the family `offers`, with the articles in `documents`
/// (`catalog.is_article`), and how its download is getting on (`transfer`; null for one
/// here, or that nothing is bringing). `asking` swaps the list for that question.
pub fn options(
    e: *const catalog.Entry,
    transfer: ?Transfer,
    asking: ?Question,
    comptime offers: Offers,
    documents: []const u8,
    out: *[4]Option,
) []Option {
    assert(documents.len > 0);
    const all = every_option(e, transfer, asking, documents, out);
    var kept: u32 = 0;
    for (all) |o| {
        if (!is_offered(o, e, offers)) continue;
        out[kept] = o;
        kept += 1;
    }
    assert(kept <= all.len);
    return out[0..kept];
}

/// What a book offers on a device that offers everything.
// Assertions: a table by where the book is, which the switch keeps complete.
fn every_option(
    e: *const catalog.Entry,
    transfer: ?Transfer,
    asking: ?Question,
    documents: []const u8,
    out: *[4]Option,
) []Option {
    if (asking) |q| {
        out[0] = q.answer();
        out[1] = .cancel;
        return out[0..2];
    }
    const mark: Option = if (e.is_read()) .mark_unread else .mark_read;
    // Every book is hidden, or among the hidden books shown again, wherever it is
    const curtain: Option = if (e.hidden) .unhide else .hide;
    // No Cancel: tapping above the sheet closes it. The removal question keeps one.
    switch (e.availability) {
        // Asked for unless it's coming already, by the device's own account: one that
        // couldn't be downloaded, or not heard of since, can be asked for again
        .cloud, .downloading => {
            const known = transfer orelse {
                out[0..3].* = .{ .download, mark, curtain };
                return out[0..3];
            };
            switch (known) {
                .asked, .failed => {
                    out[0..3].* = .{ .download, mark, curtain };
                    return out[0..3];
                },
                // Tried again by the device itself
                .waiting => {
                    out[0..2].* = .{ mark, curtain };
                    return out[0..2];
                },
                // Nothing until it's here
                .downloading, .here => return out[0..0],
            }
        },
        // A series can be set for books on the device, which have a file to key it by
        .local => {
            // An article, noface's own file, is deleted here; it's in no series
            if (catalog.is_article(e.path, documents)) {
                out[0..3].* = .{ mark, curtain, .delete };
                return out[0..3];
            }
            out.* = .{ .remove, mark, .series, curtain };
            return out[0..4];
        },
    }
}

// Assertions: a table, which the switch keeps complete.
pub fn label(o: Option, comptime offers: Offers) []const u8 {
    return switch (o) {
        .download => "Download",
        .remove => "Remove download",
        .hide => "Hide from this library",
        .unhide => "Unhide",
        .mark_read => "Mark as read",
        .mark_unread => "Mark as unread",
        .series => "Series\u{2026}",
        .delete => "Delete article",
        .confirm_remove => "Remove from this " ++ offers.device_word,
        .confirm_hide => "Hide it",
        .confirm_delete => "Delete it",
        .cancel => "Cancel",
    };
}

/// A family that offers everything, with a store of its own, for the tests.
const every: Offers = .{
    .has = .full,
    .device_word = "Kindle",
    .store_library = "Amazon library",
    .home_name = "Kindle",
};

// Assertions: a book for the tests, made as they ask.
fn entry(availability: catalog.Availability, percent: u32) catalog.Entry {
    assert(percent <= 100);
    return .{
        .path = "/a",
        .title = "T",
        .author = "",
        .percent = percent,
        .last = 0,
        .availability = availability,
        .key = "B0TEST", // As the catalog names every book it has
        .kind = "PDOC",
    };
}

test "options follow where the book is" {
    var out: [4]Option = undefined;
    const local = entry(.local, 0);
    const local_options = options(&local, null, null, every, "/d", &out);
    const local_want = [_]Option{ .remove, .mark_read, .series, .hide };
    try std.testing.expectEqualSlices(Option, &local_want, local_options);
    const cloud = entry(.cloud, 0);
    const cloud_options = options(&cloud, null, null, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .download, .mark_read, .hide }, cloud_options);
    var read = entry(.local, 100);
    read.finished = true; // Read by its mark: at 100% alone it isn't
    const read_options = options(&read, null, null, every, "/d", &out);
    const read_want = [_]Option{ .remove, .mark_unread, .series, .hide };
    try std.testing.expectEqualSlices(Option, &read_want, read_options);
    const busy = entry(.downloading, 0);
    const busy_options = options(&busy, .{ .downloading = null }, null, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{}, busy_options);
    // An EPUB copied over the cable: no store to remove it, so it's never offered
    var copied = entry(.local, 0);
    copied.key = "";
    copied.kind = "";
    copied.origin = .{ .walked = .epub };
    const copied_options = options(&copied, null, null, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .mark_read, .series, .hide }, copied_options);
    // Hidden, in the cloud or on the device: shown again from the same place
    var hidden = entry(.cloud, 0);
    hidden.hidden = true;
    const hidden_options = options(&hidden, null, null, every, "/d", &out);
    const hidden_want = [_]Option{ .download, .mark_read, .unhide };
    try std.testing.expectEqualSlices(Option, &hidden_want, hidden_options);
    copied.hidden = true;
    const copied_hidden = options(&copied, null, null, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .mark_read, .series, .unhide }, copied_hidden);
}

test "a book coming down has a card with nothing to pick" {
    var out: [4]Option = undefined;
    const busy = entry(.downloading, 0);
    const busy_options = options(&busy, .{ .downloading = null }, null, every, "/d", &out);
    try std.testing.expectEqual(@as(usize, 0), busy_options.len);
    // The card the sheet shows for it: no rows, so only a tap above it closes it
    var row_buffer: [4]card.Row = undefined;
    try std.testing.expectEqual(@as(usize, 0), rows(busy_options, every, &row_buffer).len);
    const above: i32 = @as(i32, @intCast(card.top(0))) - 1;
    try std.testing.expectEqual(@as(?u32, null), card.hit(above, 0));
    try std.testing.expectEqual(@as(?u32, 0), card.hit(above + 1, 0)); // On it: no row
}

test "a book is asked for again unless the device is bringing it, wherever it's listed" {
    var out: [4]Option = undefined;
    const waiting: Transfer = .{ .waiting = .{ .why = .server, .next_s = null } };
    const again = [_]Transfer{
        .{ .asked = .{ .at_s = 0, .next_s = null } },
        .{ .failed = .refused },
    };
    for ([_]catalog.Availability{ .cloud, .downloading }) |availability| {
        const book = entry(availability, 0);
        for (again) |transfer| {
            const offered = options(&book, transfer, null, every, "/d", &out);
            const want = [_]Option{ .download, .mark_read, .hide };
            try std.testing.expectEqualSlices(Option, &want, offered);
        }
        const kept = options(&book, waiting, null, every, "/d", &out);
        try std.testing.expectEqualSlices(Option, &.{ .mark_read, .hide }, kept);
    }
}

/// Every note there is, and what each says at 23:50 an hour east of UTC, ten minutes
/// before the next midnight.
const test_now: clock.Now = .{
    .boot_s = test_at_s,
    .unix_s = 22 * std.time.s_per_hour + 50 * std.time.s_per_min,
    .utc_offset_s = std.time.s_per_hour,
};
const test_at_s = std.time.s_per_day;
const test_next_s = test_at_s + 15 * std.time.s_per_min;
const test_notes = [_]struct { Transfer, []const u8 }{
    .{ .{ .downloading = null }, "Downloading\u{2026}" },
    .{ .here, "Downloaded: it's listed in a moment." },
    .{
        .{ .downloading = .{ .at_s = test_at_s, .next_s = null } },
        "Downloading\u{2026} Asked for at 23:50.",
    },
    .{
        .{ .downloading = .{ .at_s = test_at_s, .next_s = test_next_s } },
        "Downloading\u{2026} Asked for at 23:50. Others are waiting: next try 00:05.",
    },
    .{
        .{ .asked = .{ .at_s = test_at_s, .next_s = null } },
        "Asked for at 23:50. How it's doing isn't known.",
    },
    .{
        .{ .asked = .{ .at_s = test_at_s, .next_s = test_next_s } },
        "Asked for at 23:50. The Kindle's downloads are waiting: next try 00:05.",
    },
    .{
        .{ .waiting = .{ .why = .{ .network = .timed_out }, .next_s = test_next_s } },
        "Waiting: the Kindle couldn't reach your Amazon library. Next try 00:05.",
    },
    .{
        .{ .waiting = .{ .why = .{ .network = .no_address }, .next_s = null } },
        "Waiting: the Kindle couldn't reach your Amazon library.",
    },
    .{
        .{ .waiting = .{ .why = .server, .next_s = test_next_s } },
        "Waiting: your Amazon library answered with an error. Next try 00:05.",
    },
    .{
        .{ .waiting = .{ .why = .behind_others, .next_s = null } },
        "Waiting for its turn, after other downloads.",
    },
    .{
        .{ .waiting = .{ .why = .other, .next_s = test_next_s } },
        "Waiting to download. Next try 00:05.",
    },
    .{
        .{ .failed = .timed_out },
        "Couldn't download: the Kindle couldn't reach your Amazon library.",
    },
    .{ .{ .failed = .unconnected }, "Couldn't download: Wi-Fi didn't connect." },
    .{ .{ .failed = .refused }, "Couldn't download: your Amazon library refused it." },
    .{
        .{ .failed = .given_up },
        "Couldn't download: the Kindle gave up waiting for its turn.",
    },
    .{ .{ .failed = .other }, "Couldn't download: the Kindle doesn't say why." },
};

test "a book's card says how its download is getting on, its times past midnight too" {
    var buf: [transfer_note_bytes_max(every)]u8 = undefined;
    for (test_notes) |case| {
        const note = transfer_note(&buf, case[0], &test_now, every);
        try std.testing.expectEqualStrings(case[1], note);
    }
}

test "every note of a download fits the line it's on, whole" {
    var test_fonts: covers.TestFonts = undefined;
    try test_fonts.init();
    var buf: [transfer_note_bytes_max(every)]u8 = undefined;
    const room: f32 = style.screen_width - 2 * style.margin;
    for (test_notes) |case| {
        const note = transfer_note(&buf, case[0], &test_now, every);
        try std.testing.expect(try test_fonts.fonts().caption.measure(note) <= room);
    }
}

test "nothing that goes to the store is offered for a book it has no key for, wherever" {
    var out: [4]Option = undefined;
    const failed: Transfer = .{ .failed = .refused };
    for ([_]catalog.Availability{ .cloud, .downloading, .local }) |availability| {
        var keyless = entry(availability, 0); // As the catalog may list one coming down
        keyless.key = "";
        const transfer = if (availability == .local) null else failed;
        for (options(&keyless, transfer, null, every, "/d", &out)) |o| {
            try std.testing.expect(o == .hide or o == .series);
        }
    }
}

test "removal asks first" {
    var out: [4]Option = undefined;
    const local = entry(.local, 0);
    const asked = options(&local, null, .remove, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .confirm_remove, .cancel }, asked);
}

test "hiding asks first, and says deleting a store's book is the device's own screens'" {
    var out: [4]Option = undefined;
    const cloud = entry(.cloud, 0);
    const asked = options(&cloud, null, .hide, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .confirm_hide, .cancel }, asked);
    var subtitle_buffer: [320]u8 = undefined;
    const note = subtitle(&subtitle_buffer, &cloud, .hide, every);
    try std.testing.expectEqualStrings(hide_note(&cloud, every), note);
    // A book the store doesn't know: only where it shows now
    var copied = entry(.local, 0);
    copied.key = "";
    const copied_note = subtitle(&subtitle_buffer, &copied, .hide, every);
    try std.testing.expect(!std.mem.eql(u8, note, copied_note));
}

test "without a store, a book offers only what noface does itself" {
    var out: [4]Option = undefined;
    const none: Offers = .{
        .has = .empty,
        .device_word = "reader",
        .store_library = "",
        .home_name = "",
    };
    var local = entry(.local, 0);
    local.origin = .{ .walked = .epub }; // As every book is there
    local.key = "";
    try std.testing.expectEqualSlices(Option, &.{ .mark_read, .series, .hide }, options(
        &local,
        null,
        null,
        none,
        "/d",
        &out,
    ));
    var subtitle_buffer: [320]u8 = undefined;
    const note = subtitle(&subtitle_buffer, &local, .hide, none);
    try std.testing.expectEqualStrings(hide_note(&local, none), note);
    const busy = entry(.downloading, 0);
    const busy_options = options(&busy, .{ .downloading = null }, null, none, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{}, busy_options);
}

test "the store's words are the family's" {
    try std.testing.expectEqualStrings(
        "To delete it from your Amazon library, use the Kindle's own screens.",
        hide_note(&entry(.cloud, 0), every),
    );
    try std.testing.expectEqualStrings("Remove from this Kindle", label(.confirm_remove, every));
}

test "an article saved from the web is deleted, after a question; a book of the reader's never" {
    var out: [4]Option = undefined;
    var article = entry(.local, 0);
    article.path = "/d/Articles/A list/A post.epub";
    article.key = "";
    const offered = options(&article, null, null, every, "/d", &out);
    try std.testing.expect(std.mem.indexOfScalar(Option, offered, .delete) != null);
    try std.testing.expect(std.mem.indexOfScalar(Option, offered, .series) == null);
    const asked = options(&article, null, .delete, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .confirm_delete, .cancel }, asked);
    var own = entry(.local, 0);
    own.key = "";
    const kept = options(&own, null, null, every, "/d", &out);
    try std.testing.expect(std.mem.indexOfScalar(Option, kept, .delete) == null);
}
