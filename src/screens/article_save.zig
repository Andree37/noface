//! Saving a web link, from an address typed in the library's search: a card over the
//! library saying how far it's got, with Cancel. It waits for Wi-Fi, then saves the
//! link in the Articles folder (article_download.zig `Link`), its page's article as a
//! book, or a book it is kept as it is. What a step reads is read in the book's region,
//! free while the library is in front and no book is open, and given back after each.
//! Ends with how it went.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.article_save);
const line_of = @import("../text/line.zig").of;
const app = @import("../app.zig");
const display = @import("../display.zig");
const card = @import("../ui/card.zig");
const input_modes = @import("../input/modes.zig");
const memory = @import("../base/memory.zig");
const file = @import("../sys/file.zig");
const os = @import("../sys/os.zig");
const article_download = @import("../article_download.zig");
const url = @import("../web/url.zig");
const fetched = @import("../model/fetched.zig");
const screen = @import("screen.zig");
const online = @import("online.zig");
const wifi_pause = @import("../model/wifi_pause.zig");

comptime {
    // The card shows the wait at least once before giving up
    assert(Saving.tick_us < wifi_pause.connect_us_max);
}

/// How saving ended.
pub const Saved = union(enum) {
    saved,
    /// A book noface opens, kept as it is.
    book,
    cancelled,
    /// The reader's own airplane mode is on: theirs to turn off.
    airplane,
    no_wifi,
    cant_start,
    /// The page couldn't be fetched, and why.
    not_fetched: fetched.Failure,
    no_article,
    too_long,
    not_saved,

    /// What the library says of it, once it's back.
    // Assertions: a table of what's said, every ending of which has a line.
    pub fn notice(s: Saved) []const u8 {
        return switch (s) {
            .saved => "Article saved.",
            .book => "Book saved.",
            .cancelled => "Not saved.",
            .airplane => "Airplane mode is on. Turn it off in the light panel, then try again.",
            .no_wifi => "No Wi-Fi. Connect to a network, then try again.",
            .cant_start => "The article couldn't be fetched.",
            .not_fetched => |failure| failure.said(),
            .no_article => "No article found on that page.",
            .too_long => "The page took too long to fetch.",
            .not_saved => "The article couldn't be saved.",
        };
    }
};

const cancel_rows = [_]card.Row{.{ .label = "Cancel" }};

/// Saving the article at `address`, to open over `background` (`screen.open`).
pub fn make(a: *app.App, background: display.Backdrop, address: []const u8) Saving {
    assert(url.fetchable(address));
    assert(address.len <= url.typed_bytes_max);
    assert(a.regions.book.empty()); // No book open beside the library
    var saving: Saving = .{
        .a = a,
        .background = background,
        .budget = .{
            .name = "article",
            .region = &a.regions.book,
            .limit = a.regions.book.bytes.len,
        },
    };
    @memcpy(saving.address_buffer[0..address.len], address);
    saving.address_len = @intCast(address.len);
    return saving;
}

/// A saving ended by a lock or noface leaving, which close its card without a word to
/// it: stopped as a cancel would, by the library it was over.
pub fn interrupted(s: *Saving) Saved {
    assert(s.address_len > 0);
    const how = s.ended(.cancelled);
    assert(s.a.regions.book.empty());
    return how;
}

pub const Saving = struct {
    pub const Result = Saved;
    pub const touches = input_modes.Modes.sheet;
    pub const tick_us = std.time.us_per_s;
    a: *app.App,
    background: display.Backdrop,
    address_buffer: [url.typed_bytes_max]u8 = undefined,
    address_len: u32 = 0,
    budget: memory.Budget,
    step: enum { connecting, saving } = .connecting,
    going: online.Going = .{},
    link: article_download.Link = .{},

    fn address(s: *const Saving) []const u8 {
        assert(s.address_len > 0);
        return s.address_buffer[0..s.address_len];
    }

    pub fn draw(s: *Saving, _: screen.Part) !void {
        const a = s.a;
        assert(s.background.holds(&a.display));
        var subtitle_buffer: [url.typed_bytes_max + 32]u8 = undefined;
        const site = url.host(s.address());
        const subtitle = switch (s.step) {
            .connecting => "Connecting to Wi-Fi\u{2026}",
            .saving => switch (s.link.step) {
                .fetching => line_of(&subtitle_buffer, "Fetching the page from {s}", .{site}),
                .pictures => line_of(&subtitle_buffer, "Fetching its pictures from {s}", .{site}),
            },
        };
        assert(subtitle.len > 0);
        const page = a.display.compose(s.background);
        try card.render_with(a.ui, page, "Saving article", subtitle, &cancel_rows, null);
        a.display.put_composed();
        try a.display.show_band(0, a.display.screen.height);
    }

    pub fn on_tap(s: *Saving, t: screen.Tap) !screen.Step(Saved) {
        assert(cancel_rows.len == 1);
        assert(s.address_len > 0);
        if (card.hit_with(t.y, cancel_rows.len, null) != 0) return .stay;
        return .{ .done = s.ended(.cancelled) };
    }

    /// Every second: Wi-Fi waited for, then the link's next step once its fetch is over,
    /// or the end.
    pub fn on_tick(s: *Saving) !screen.Step(Saved) {
        assert(s.address_len > 0);
        const now = os.now_us();
        assert(s.background.holds(&s.a.display)); // What its card is drawn over
        switch (s.step) {
            .connecting => switch (s.going.poll(s.a, now)) {
                .airplane => return .{ .done = s.ended(.airplane) },
                .no_wifi => return .{ .done = s.ended(.no_wifi) },
                .waiting => return .stay,
                .connected => return s.start(now),
            },
            .saving => {},
        }
        if (s.link.waiting(now)) return .stay;
        const outcome = s.link.tick(s.budget.allocator(), now, os.unix_time());
        s.budget.reset(.give_back);
        const how = outcome orelse return .{ .redraw = .all }; // On to its pictures
        return .{ .done = s.ended(saved_of(how)) };
    }

    /// Wi-Fi connected: the link's saving started, into the Articles folder.
    fn start(s: *Saving, now: u64) screen.Step(Saved) {
        assert(s.step == .connecting);
        const a = s.a;
        var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = article_download.articles_path(&folder_buffer, a.documents) catch
            return .{ .done = s.ended(.cant_start) };
        if (!s.link.start(a.state_dir, folder, s.address(), "", now)) {
            return .{ .done = s.ended(.cant_start) };
        }
        s.step = .saving;
        return .{ .redraw = .all };
    }

    /// The end, however it came: the link's saving stopped, the book's region given
    /// back, Wi-Fi and the device as they were.
    fn ended(s: *Saving, how: Saved) Saved {
        assert(s.address_len > 0);
        if (s.link.job != null) s.link.cancel();
        s.budget.reset(.give_back);
        assert(s.a.regions.book.empty());
        s.going.give_back(s.a);
        log.info("article: {s}", .{@tagName(how)});
        return how;
    }
};

/// What the card, and the library after a getting, say of how a link's saving ended.
// Assertions: a table, every outcome of which is a saving's ending.
pub fn saved_of(outcome: article_download.Outcome) Saved {
    return switch (outcome) {
        .article => .saved,
        .book => .book,
        .not_fetched => |failure| .{ .not_fetched = failure },
        .no_article => .no_article,
        .too_long => .too_long,
        .not_saved => .not_saved,
    };
}
