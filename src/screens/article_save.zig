//! Saving a web page's article as a book (article_download.zig), from an address typed
//! in the library's search: a card over the library saying how far it's got, with
//! Cancel. It waits for Wi-Fi, fetches the page, reads its article, fetches its
//! pictures, and writes the book where the library's walk finds it. What it reads and
//! makes is held in the book's region, free while the library is in front and no book
//! is open, which the card keeps so: nothing opens under it. Ends with how it went.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.article_save);
const line_of = @import("../text/line.zig").of;
const app = @import("../app.zig");
const display = @import("../display.zig");
const card = @import("../ui/card.zig");
const input_modes = @import("../input/modes.zig");
const platform = @import("../platform.zig");
const memory = @import("../base/memory.zig");
const file = @import("../sys/file.zig");
const os = @import("../sys/os.zig");
const article_download = @import("../article_download.zig");
const article_mod = @import("../web/article.zig");
const url = @import("../web/url.zig");
const screen = @import("screen.zig");

const wifi_saver = platform.wifi_saver;

/// How long to wait for Wi-Fi to connect before giving up.
const connect_us_max = 30 * std.time.us_per_s;
/// The longest a whole saving may take: the page's fetch, then the pictures', each a
/// fetch's most, and a little to read and write them.
const save_us_max = 2 * @as(u64, article_download.fetch_s_max) * std.time.us_per_s;

comptime {
    // The card shows the wait at least once before giving up
    assert(Saving.tick_us < connect_us_max);
    assert(connect_us_max < save_us_max);
}

/// How saving ended.
pub const Saved = enum {
    saved,
    cancelled,
    /// The reader's own airplane mode is on: theirs to turn off.
    airplane,
    no_wifi,
    cant_start,
    /// The page couldn't be fetched, or had no article in it.
    no_page,
    no_article,
    too_long,
    not_saved,

    /// What the library says of it, once it's back.
    // Assertions: a table of what's said, every ending of which has a line.
    pub fn notice(s: Saved) []const u8 {
        return switch (s) {
            .saved => "Article saved.",
            .cancelled => "Not saved.",
            .airplane => "Airplane mode is on. Turn it off in the light panel, then try again.",
            .no_wifi => "No Wi-Fi. Connect to a network, then try again.",
            .cant_start => "The article couldn't be fetched.",
            .no_page => "The page couldn't be fetched.",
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
    step: Step = .starting,
    /// When waiting for Wi-Fi gives up, and when the whole saving does.
    connect_until: u64 = 0,
    deadline_us: u64 = 0,
    job: ?article_download.Job = null,
    article: ?article_mod.Article = null,
    /// Whether noface's own Wi-Fi pause was lifted for it, to pause again after.
    wifi_lifted: bool = false,

    const Step = enum { starting, connecting, page, pictures };

    fn address(s: *const Saving) []const u8 {
        assert(s.address_len > 0);
        return s.address_buffer[0..s.address_len];
    }

    pub fn draw(s: *Saving, _: screen.Part) !void {
        const a = s.a;
        assert(s.background.holds(&a.display));
        var subtitle_buffer: [url.typed_bytes_max + 32]u8 = undefined;
        const site = url.host(s.address());
        const doing = switch (s.step) {
            .starting, .connecting => "Connecting to Wi-Fi\u{2026}",
            .page => "Fetching the page from",
            .pictures => "Fetching its pictures from",
        };
        const subtitle = if (s.step == .page or s.step == .pictures)
            line_of(&subtitle_buffer, "{s} {s}", .{ doing, site })
        else
            doing;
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

    /// Every second: the next step once the one running is over, or the end.
    pub fn on_tick(s: *Saving) !screen.Step(Saved) {
        assert(s.address_len > 0);
        const now = os.now_us();
        assert(s.background.holds(&s.a.display)); // What its card is drawn over
        switch (s.step) {
            .starting => return s.start(now),
            .connecting => {
                if (platform.status.wifi_connected() orelse false) return s.fetch_page(now);
                if (now >= s.connect_until) return .{ .done = s.ended(.no_wifi) };
                return .stay;
            },
            .page, .pictures => {},
        }
        const job = s.job.?;
        if (now >= s.deadline_us) {
            if (s.step == .page) return .{ .done = s.ended(.too_long) };
            // Out of time for the pictures: the article saved with those fetched
            job.cancel();
            s.job = null;
            return .{ .done = s.ended(s.saved_book(now)) };
        }
        const ok = job.done() orelse return .stay;
        s.job = null;
        if (s.step == .page) {
            if (!ok) return .{ .done = s.ended(.no_page) };
            return s.read_page();
        }
        return .{ .done = s.ended(s.saved_book(now)) };
    }

    /// Wi-Fi asked for: the reader's airplane mode left to them, noface's pause lifted.
    fn start(s: *Saving, now: u64) screen.Step(Saved) {
        assert(s.step == .starting);
        assert(s.job == null);
        const a = s.a;
        switch (wifi_saver.airplane(&a.wifi_note)) {
            .reader => return .{ .done = s.ended(.airplane) },
            .noface, .off, .unknown => {},
        }
        s.wifi_lifted = wifi_saver.marked(&a.wifi_note);
        if (s.wifi_lifted) wifi_saver.restore(&a.wifi_note);
        // Held awake while it fetches, which can take longer than the device waits
        // untouched before it locks, and a lock would end it
        platform.power.hold_awake(true);
        s.step = .connecting;
        s.connect_until = now + connect_us_max;
        s.deadline_us = now + save_us_max;
        return .{ .redraw = .all };
    }

    fn fetch_page(s: *Saving, now: u64) screen.Step(Saved) {
        assert(s.step == .connecting);
        assert(now < s.deadline_us);
        s.job = article_download.fetch_page(s.a.state_dir, s.address()) orelse
            return .{ .done = s.ended(.cant_start) };
        s.step = .page;
        return .{ .redraw = .all };
    }

    /// The page fetched: its article read into the book's region, kept there till the
    /// book's written, and its pictures' fetch started.
    fn read_page(s: *Saving) screen.Step(Saved) {
        assert(s.step == .page);
        assert(s.article == null);
        const alloc = s.budget.allocator();
        const read = article_download.read_article(alloc, s.a.state_dir, s.address()) catch |err| {
            log.info("article not read: {s}", .{@errorName(err)});
            return .{ .done = s.ended(.not_saved) };
        };
        s.article = read orelse return .{ .done = s.ended(.no_article) };
        s.job = article_download.fetch_pictures(s.a.state_dir) orelse
            return .{ .done = s.ended(.cant_start) };
        s.step = .pictures;
        return .{ .redraw = .all };
    }

    /// The pictures fetched, or as many as could be: the book written.
    fn saved_book(s: *Saving, now_us: u64) Saved {
        assert(s.step == .pictures);
        const article = s.article.?;
        const a = s.a;
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const now_s = now_us / std.time.us_per_s;
        const alloc = s.budget.allocator();
        const path = article_download.save(
            alloc,
            a.state_dir,
            a.documents,
            "", // Saved by itself: in the Articles folder, no list's
            article,
            s.address(),
            now_s,
            &path_buffer,
        ) catch |err| {
            log.info("article not saved: {s}", .{@errorName(err)});
            return .not_saved;
        };
        const pictures = article.pictures.len;
        log.info("article saved: {d} bytes, {d} pictures", .{ article.body.len, pictures });
        assert(path.len > 0);
        return .saved;
    }

    /// The end, however it came: the fetch running stopped, its folder cleared, the
    /// book's region given back, Wi-Fi and the device as they were.
    fn ended(s: *Saving, how: Saved) Saved {
        assert(s.address_len > 0);
        if (how == .saved) assert(s.step == .pictures); // Saved only at the last step
        if (s.job) |job| job.cancel();
        s.job = null;
        if (how != .saved) article_download.clear(s.a.state_dir);
        s.article = null;
        s.budget.reset(.give_back);
        assert(s.a.regions.book.empty());
        if (s.step != .starting) platform.power.hold_awake(false); // Held as it started
        if (s.wifi_lifted) s.a.wifi_pause.resume_soon(os.now_us());
        log.info("article: {s}", .{@tagName(how)});
        return how;
    }
};
