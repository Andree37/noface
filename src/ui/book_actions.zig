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
const card = @import("card.zig");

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

/// The feature an option is offered with, or null for one every device has: the store's
/// own actions. Any book is hidden, and shown again, on any device.
fn needs(o: Option) ?Feature {
    return switch (o) {
        .download, .remove, .confirm_remove => .store,
        .hide, .unhide, .confirm_hide, .mark_read, .mark_unread, .series, .cancel => null,
        .delete, .confirm_delete => null,
    };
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

/// How a book coming from the store is getting on, as the device says: the catalog
/// says only that it's downloading (`catalog.Availability.downloading`).
pub const Transfer = enum { downloading };

/// What a book coming from the store says of its download, under its title on its
/// card, which has no actions: the one wording for it, from a tap or a hold alike.
pub fn transfer_note(t: Transfer) []const u8 {
    const note = switch (t) {
        .downloading => "Downloading\u{2026}",
    };
    assert(note.len > 0);
    return note;
}

/// What the card asking whether to download a book in the store's cloud says under its
/// title: where it comes from, and over what. Only a family with a store has such books.
pub fn download_note(comptime offers: Offers) []const u8 {
    assert(offers.has.contains(.store));
    const note = "It downloads from your {s} over Wi-Fi.";
    return std.fmt.comptimePrint(note, .{offers.store_library});
}

/// The line under the title: the author and time read, what the question's answer
/// means, or that the book is still on its way.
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
    if (e.availability == .downloading) return transfer_note(.downloading);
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
/// (`catalog.is_article`). `asking` swaps the list for that question.
pub fn options(
    e: *const catalog.Entry,
    asking: ?Question,
    comptime offers: Offers,
    documents: []const u8,
    out: *[4]Option,
) []Option {
    assert(documents.len > 0);
    const all = every_option(e, asking, documents, out);
    var kept: u32 = 0;
    for (all) |o| {
        const feature = needs(o) orelse {
            out[kept] = o;
            kept += 1;
            continue;
        };
        if (!offers.has.contains(feature)) continue;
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
        .cloud => {
            out[0..3].* = .{ .download, mark, curtain };
            return out[0..3];
        },
        // Nothing until it's here
        .downloading => return out[0..0],
        // A series can be set for books on the device, which have a file to key it by;
        // a download is removed only by the store, which knows only its own books
        .local => {
            // An article, noface's own file, is deleted here; it's in no series
            if (catalog.is_article(e.path, documents)) {
                out[0..3].* = .{ mark, curtain, .delete };
                return out[0..3];
            }
            if (!e.in_store()) {
                out[0..3].* = .{ mark, .series, curtain };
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
    const local_options = options(&local, null, every, "/d", &out);
    const local_want = [_]Option{ .remove, .mark_read, .series, .hide };
    try std.testing.expectEqualSlices(Option, &local_want, local_options);
    const cloud = entry(.cloud, 0);
    const cloud_options = options(&cloud, null, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .download, .mark_read, .hide }, cloud_options);
    var read = entry(.local, 100);
    read.finished = true; // Read by its mark: at 100% alone it isn't
    const read_options = options(&read, null, every, "/d", &out);
    const read_want = [_]Option{ .remove, .mark_unread, .series, .hide };
    try std.testing.expectEqualSlices(Option, &read_want, read_options);
    const busy = entry(.downloading, 0);
    try std.testing.expectEqualSlices(Option, &.{}, options(&busy, null, every, "/d", &out));
    // An EPUB copied over the cable: no store to remove it, so it's never offered
    var copied = entry(.local, 0);
    copied.key = "";
    copied.kind = "";
    copied.origin = .{ .walked = .epub };
    const copied_options = options(&copied, null, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .mark_read, .series, .hide }, copied_options);
    // Hidden, in the cloud or on the device: shown again from the same place
    var hidden = entry(.cloud, 0);
    hidden.hidden = true;
    const hidden_options = options(&hidden, null, every, "/d", &out);
    const hidden_want = [_]Option{ .download, .mark_read, .unhide };
    try std.testing.expectEqualSlices(Option, &hidden_want, hidden_options);
    copied.hidden = true;
    const copied_hidden = options(&copied, null, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .mark_read, .series, .unhide }, copied_hidden);
}

test "a book being downloaded shows a card that says so, with nothing to pick" {
    var out: [4]Option = undefined;
    var subtitle_buffer: [320]u8 = undefined;
    const busy = entry(.downloading, 0);
    const busy_options = options(&busy, null, every, "/d", &out);
    try std.testing.expectEqual(@as(usize, 0), busy_options.len);
    const busy_subtitle = subtitle(&subtitle_buffer, &busy, null, every);
    try std.testing.expectEqualStrings(transfer_note(.downloading), busy_subtitle);
    // The card the sheet shows for it: no rows, so only a tap above it closes it
    var row_buffer: [4]card.Row = undefined;
    try std.testing.expectEqual(@as(usize, 0), rows(busy_options, every, &row_buffer).len);
    const above: i32 = @as(i32, @intCast(card.top(0))) - 1;
    try std.testing.expectEqual(@as(?u32, null), card.hit(above, 0));
    try std.testing.expectEqual(@as(?u32, 0), card.hit(above + 1, 0)); // On it: no row
}

test "removal asks first" {
    var out: [4]Option = undefined;
    const local = entry(.local, 0);
    const asked = options(&local, .remove, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .confirm_remove, .cancel }, asked);
}

test "hiding asks first, and says deleting a store's book is the device's own screens'" {
    var out: [4]Option = undefined;
    const cloud = entry(.cloud, 0);
    const asked = options(&cloud, .hide, every, "/d", &out);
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
    const local = entry(.local, 0);
    try std.testing.expectEqualSlices(Option, &.{ .mark_read, .series, .hide }, options(
        &local,
        null,
        none,
        "/d",
        &out,
    ));
    var subtitle_buffer: [320]u8 = undefined;
    const note = subtitle(&subtitle_buffer, &local, .hide, none);
    try std.testing.expectEqualStrings(hide_note(&local, none), note);
    const busy = entry(.downloading, 0);
    try std.testing.expectEqualSlices(Option, &.{}, options(&busy, null, none, "/d", &out));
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
    const offered = options(&article, null, every, "/d", &out);
    try std.testing.expect(std.mem.indexOfScalar(Option, offered, .delete) != null);
    try std.testing.expect(std.mem.indexOfScalar(Option, offered, .series) == null);
    const asked = options(&article, .delete, every, "/d", &out);
    try std.testing.expectEqualSlices(Option, &.{ .confirm_delete, .cancel }, asked);
    var own = entry(.local, 0);
    own.key = "";
    const kept = options(&own, null, every, "/d", &out);
    try std.testing.expect(std.mem.indexOfScalar(Option, kept, .delete) == null);
}
