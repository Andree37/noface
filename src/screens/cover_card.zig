//! A book's card whose cover comes while it's open (screens/opds_browse.zig): a card of
//! rows (card.zig `Card`) over a dimmed screen, its cover's picture fetched from the
//! web as it opens (article_download.zig `fetch`), at most `picture_bytes_max` and
//! within a fetch's time, then decoded by noface's own decoders (gfx/image.zig `load_into`)
//! and drawn beside its title at half the size the library's grid shows covers at, as
//! the up-next card's is (screens/book_actions.zig). It shows without one meanwhile, and
//! when it can't be had. The picture is fetched into a folder of its own in the data
//! folder, read once and taken out; its pixels are the card's own, a cover's worth.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
const app = @import("../app.zig");
const display = @import("../display.zig");
const card = @import("../ui/card.zig");
const style = @import("../ui/style.zig");
const image = @import("../gfx/image.zig");
const fetched = @import("../model/fetched.zig");
const input_modes = @import("../input/modes.zig");
const article_download = @import("../article_download.zig");
const file = @import("../sys/file.zig");
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const url = @import("../web/url.zig");
const card_screen = @import("card.zig");
const screen = @import("screen.zig");

/// The folder in the data folder a cover's picture is fetched into.
const fetch_folder = "opds-cover";
/// The most a cover's picture may take, fetched: past any catalog's cover, a large
/// photograph's worth.
const picture_bytes_max = 4 << 20;
/// The longest its fetch may take: one fetch's most.
const fetch_us_max = @as(u64, article_download.fetch_s_max) * std.time.us_per_s;
/// The cover's size: half the grid's, as the up-next card's.
const cover_width = style.cover.width / 2;
const cover_height = style.cover.height / 2;

comptime {
    // The card waits at least a tick for its cover before the fetch is given up on
    assert(CoverCard.tick_us < fetch_us_max);
    assert(cover_width < cover_height); // A book's shape
}

/// What a book's card shows of it besides its title and the line under it: its cover,
/// fetched from `picture` where it's given one, and `about`, what's said of it, under
/// them (card.zig `Head`).
pub const Shown = struct { picture: ?[]const u8 = null, about: []const u8 = "" };

/// A card of `rows` over `background`, titled `title` over `subtitle`, showing `shown`,
/// to open over a screen (`screen.open`). Once it's ended, whatever way, `ended` stops
/// its cover's fetch.
pub fn over(
    a: *app.App,
    background: display.Backdrop,
    title: []const u8,
    subtitle: []const u8,
    rows: []const card.Row,
    shown: Shown,
) CoverCard {
    assert(rows.len <= card.rows_under_about);
    const head: card.Head = .{ .about = shown.about };
    var c: CoverCard = .{ .card = card_screen.over(a, background, title, subtitle, rows, head) };
    const address = shown.picture orelse return c;
    assert(url.fetchable(address));
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    // A cover whose fetch can't start leaves the card as it is, without one
    const folder = path_in(&folder_buffer, a.state_dir, fetch_folder) catch return c;
    c.job = article_download.fetch(folder, address, picture_bytes_max);
    c.deadline_us = os.now_us() + fetch_us_max;
    return c;
}

/// The card's cover's fetch stopped, if it still runs, and what it fetched taken out:
/// as the card ends, however it ends.
pub fn ended(c: *CoverCard) void {
    assert(c.card.rows.len <= card.rows_longest);
    if (c.job) |*job| job.cancel();
    c.job = null;
    c.picture_taken_out();
}

pub const CoverCard = struct {
    pub const Result = u32;
    pub const touches = input_modes.Modes.sheet;
    pub const tick_us = std.time.us_per_s;
    card: card_screen.Card,
    /// The cover's fetch while it runs, and when it's given up on.
    job: ?article_download.Job = null,
    deadline_us: u64 = 0,
    /// The cover, once it's come, at its size.
    pixels: [cover_width * cover_height]u8 = undefined,

    pub fn draw(c: *CoverCard, part: screen.Part) !void {
        return c.card.draw(part);
    }

    pub fn on_tap(c: *CoverCard, t: screen.Tap) !screen.Step(u32) {
        return c.card.on_tap(t);
    }

    /// Every second while its cover's fetched: once it's come, decoded and drawn; past
    /// its time, given up on.
    pub fn on_tick(c: *CoverCard) !screen.Step(u32) {
        assert(c.card.rows.len <= card.rows_longest);
        const job = if (c.job) |*running| running else return .stay;
        if (os.now_us() >= c.deadline_us) {
            ended(c);
            return .stay;
        }
        const code = job.done() orelse return .stay;
        c.job = null;
        defer c.picture_taken_out();
        if (code != 0) return .stay; // None to show
        if (!c.decoded()) return .stay;
        assert(c.card.head.cover != null);
        return .{ .redraw = .all };
    }

    /// The picture fetched decoded at the cover's size, made the card's cover: whether
    /// it was a picture noface decodes.
    fn decoded(c: *CoverCard) bool {
        assert(c.job == null);
        assert(c.card.head.cover == null); // Fetched once
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const path = c.picture_path(&path_buffer) orelse return false;
        const size: image.Size = .{ .width = cover_width, .height = cover_height };
        if (!image.load_into(&c.pixels, path, size)) return false;
        c.card.head.cover = .{ .pixels = &c.pixels, .width = cover_width, .height = cover_height };
        return true;
    }

    /// The picture fetched, taken out: a cover's read once.
    fn picture_taken_out(c: *const CoverCard) void {
        assert(c.job == null);
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const path = c.picture_path(&path_buffer) orelse return;
        _ = linux.unlink(path); // Ignored: none fetched, or written over by the next
    }

    /// Where the picture is fetched to, into `buffer`: null for a path past it.
    fn picture_path(c: *const CoverCard, buffer: *[file.own_path_bytes_max]u8) ?[:0]const u8 {
        var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
        const dir = c.card.a.state_dir;
        const folder = path_in(&folder_buffer, dir, fetch_folder) catch return null;
        const path = path_in(buffer, folder, fetched.fetched_name) catch return null;
        assert(path.len > folder.len);
        return path;
    }
};
