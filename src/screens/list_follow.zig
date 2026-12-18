//! Following a reading list (reading_lists.zig) from an address typed in the library's
//! search: a card over the library while the address is fetched, to see that it's a
//! list noface reads (an RSS or Atom feed, or a plain list of addresses), with Cancel.
//! A list is added to the lists followed; anything else is said not to be one. What
//! it reads is held in the book's region, free while the library is in front.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.list_follow);
const line_of = @import("../text/line.zig").of;
const app = @import("../app.zig");
const display = @import("../display.zig");
const card = @import("../ui/card.zig");
const input_modes = @import("../input/modes.zig");
const memory = @import("../base/memory.zig");
const os = @import("../sys/os.zig");
const reading_lists = @import("../reading_lists.zig");
const article_download = @import("../article_download.zig");
const url = @import("../web/url.zig");
const screen = @import("screen.zig");
const online = @import("online.zig");

/// The longest a list's fetch may take, from asking for Wi-Fi.
const follow_us_max = @as(u64, article_download.fetch_s_max) * std.time.us_per_s;

comptime {
    // The card shows the wait at least once before giving up
    assert(Following.tick_us < online.connect_us_max);
    assert(online.connect_us_max < follow_us_max);
}

/// How following ended.
pub const Followed = enum {
    followed,
    cancelled,
    /// The reader's own airplane mode is on: theirs to turn off.
    airplane,
    no_wifi,
    cant_start,
    no_list,
    not_saved,
    too_long,

    /// What the library says of it, once it's back.
    // Assertions: a table of what's said, every ending of which has a line.
    pub fn notice(f: Followed) []const u8 {
        return switch (f) {
            .followed => "Reading list followed. Its new links are saved while Wi-Fi is on.",
            .cancelled => "Not followed.",
            .airplane => "Airplane mode is on. Turn it off in the light panel, then try again.",
            .no_wifi => "No Wi-Fi. Connect to a network, then try again.",
            .cant_start => "The list couldn't be fetched.",
            .no_list => "That address isn't a reading list noface reads.",
            .not_saved => "The list couldn't be followed.",
            .too_long => "The list took too long to fetch.",
        };
    }
};

const cancel_rows = [_]card.Row{.{ .label = "Cancel" }};

/// Following the list at `address`, to open over `background` (`screen.open`).
pub fn make(a: *app.App, background: display.Backdrop, address: []const u8) Following {
    assert(url.fetchable(address));
    assert(address.len <= url.typed_bytes_max);
    assert(a.regions.book.empty()); // No book open beside the library
    var following: Following = .{
        .a = a,
        .background = background,
        .budget = .{ .name = "list", .region = &a.regions.book, .limit = a.regions.book.bytes.len },
    };
    @memcpy(following.address_buffer[0..address.len], address);
    following.address_len = @intCast(address.len);
    return following;
}

/// A following ended by a lock or noface leaving, which close its card without a word
/// to it: stopped as a cancel would, by the library it was over.
pub fn interrupted(f: *Following) Followed {
    assert(f.address_len > 0);
    const how = f.ended(.cancelled);
    assert(f.a.regions.book.empty());
    return how;
}

pub const Following = struct {
    pub const Result = Followed;
    pub const touches = input_modes.Modes.sheet;
    pub const tick_us = std.time.us_per_s;
    a: *app.App,
    background: display.Backdrop,
    address_buffer: [url.typed_bytes_max]u8 = undefined,
    address_len: u32 = 0,
    budget: memory.Budget,
    step: enum { starting, connecting, fetching } = .starting,
    connect_until: u64 = 0,
    deadline_us: u64 = 0,
    job: ?article_download.Job = null,
    online: ?online.Held = null,

    fn address(f: *const Following) []const u8 {
        assert(f.address_len > 0);
        return f.address_buffer[0..f.address_len];
    }

    pub fn draw(f: *Following, _: screen.Part) !void {
        const a = f.a;
        assert(f.background.holds(&a.display));
        var subtitle_buffer: [url.typed_bytes_max + 32]u8 = undefined;
        const subtitle = if (f.step == .fetching)
            line_of(&subtitle_buffer, "Fetching the list from {s}", .{url.host(f.address())})
        else
            "Connecting to Wi-Fi\u{2026}";
        assert(subtitle.len > 0);
        const page = a.display.compose(f.background);
        try card.render_with(a.ui, page, "Following reading list", subtitle, &cancel_rows, null);
        a.display.put_composed();
        try a.display.show_band(0, a.display.screen.height);
    }

    pub fn on_tap(f: *Following, t: screen.Tap) !screen.Step(Followed) {
        assert(cancel_rows.len == 1);
        assert(f.address_len > 0);
        if (card.hit_with(t.y, cancel_rows.len, null) != 0) return .stay;
        return .{ .done = f.ended(.cancelled) };
    }

    /// Every second: the next step once the one running is over, or the end.
    pub fn on_tick(f: *Following) !screen.Step(Followed) {
        assert(f.address_len > 0);
        const now = os.now_us();
        switch (f.step) {
            .starting => {
                f.online = online.take(f.a) orelse return .{ .done = f.ended(.airplane) };
                f.step = .connecting;
                f.connect_until = now + online.connect_us_max;
                f.deadline_us = now + follow_us_max;
                return .{ .redraw = .all };
            },
            .connecting => {
                if (!online.connected()) {
                    if (now >= f.connect_until) return .{ .done = f.ended(.no_wifi) };
                    return .stay;
                }
                f.job = reading_lists.fetch_list(f.a.state_dir, f.address()) orelse
                    return .{ .done = f.ended(.cant_start) };
                f.step = .fetching;
                return .{ .redraw = .all };
            },
            .fetching => {},
        }
        if (now >= f.deadline_us) return .{ .done = f.ended(.too_long) };
        const ok = f.job.?.done() orelse return .stay;
        f.job = null;
        if (!ok) return .{ .done = f.ended(.no_list) };
        return .{ .done = f.ended(f.read_list()) };
    }

    /// The list fetched read: followed when it's one.
    fn read_list(f: *Following) Followed {
        assert(f.step == .fetching);
        assert(f.job == null);
        const alloc = f.budget.allocator();
        const title = reading_lists.fetched_title(alloc, f.a.state_dir, f.address()) catch
            return .not_saved;
        if (title == null) return .no_list;
        const added = reading_lists.follow(alloc, f.a.state_dir, f.address()) catch false;
        log.info("list followed: {}", .{added});
        return if (added) .followed else .not_saved;
    }

    /// The end, however it came: the fetch stopped, the region given back, Wi-Fi and the
    /// device as they were.
    fn ended(f: *Following, how: Followed) Followed {
        assert(f.address_len > 0);
        if (f.job) |job| job.cancel();
        f.job = null;
        f.budget.reset(.give_back);
        if (f.online) |held| online.give(f.a, held);
        f.online = null;
        assert(f.a.regions.book.empty());
        log.info("follow: {s}", .{@tagName(how)});
        return how;
    }
};
