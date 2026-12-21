//! Following a reading list (reading_lists.zig) from an address typed in the library's
//! search: a card over the library while noface looks for a list at it, with Cancel.
//! The address itself is fetched first: a list noface reads (an RSS or Atom feed, or a
//! plain list of addresses) is shown; a page has the feed it names looked at
//! (`feed.linked`), or else the site's usual places for one (`feed.usual_paths`). A
//! list found is shown, its title and newest items, and followed only when the reader
//! taps Follow; an OPDS catalog's page found is added to the catalogs Sources lists
//! (opds_catalogs.zig) when the reader taps Add catalog. What each step reads is read
//! in the book's region, free while the library is in front, and given back after it.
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
const source_lines = @import("../source_lines.zig");
const opds_catalogs = @import("../opds_catalogs.zig");
const article_download = @import("../article_download.zig");
const url = @import("../web/url.zig");
const feed = @import("../web/feed.zig");
const fetched = @import("../model/fetched.zig");
const platform = @import("../platform.zig");
const unicode = @import("../text/unicode.zig");
const screen = @import("screen.zig");
const online = @import("online.zig");
const wifi_pause = @import("../model/wifi_pause.zig");

/// The longest a list's fetch may take, once Wi-Fi is on.
const follow_us_max = @as(u64, article_download.fetch_s_max) * std.time.us_per_s;

comptime {
    // The card shows the wait at least once before giving up
    assert(Following.tick_us < wifi_pause.connect_us_max);
    assert(Following.tick_us < follow_us_max);
}

/// How following ended.
pub const Followed = union(enum) {
    followed,
    /// What was found is an OPDS catalog's page: added to the catalogs Sources lists.
    catalog_added,
    cancelled,
    /// The reader's own airplane mode is on: theirs to turn off.
    airplane,
    no_wifi,
    /// The address couldn't be fetched, and why.
    not_fetched: fetched.Failure,
    /// Nothing at the address, or the site's usual places, is a list noface reads.
    no_list,
    not_saved,

    /// What the library says of it, once it's back.
    // Assertions: a table of what's said, every ending of which has a line.
    pub fn notice(f: Followed) []const u8 {
        return switch (f) {
            .followed => "Reading list followed. Its new links wait under Articles.",
            .catalog_added => "Catalog added. Browse it from Sources.",
            .cancelled => "Not followed.",
            .airplane => "Airplane mode is on. Turn it off in the light panel, then try again.",
            .no_wifi => "No Wi-Fi. Connect to a network, then try again.",
            .not_fetched => |failure| failure.said(),
            .no_list => "No feed found there. If the site has one, type its full address.",
            .not_saved => "The list couldn't be followed.",
        };
    }
};

/// Where the address looked at came from: the one typed, the feed its page named, or
/// the `index`th of the site's usual places.
const Attempt = union(enum) { typed, linked, usual: u32 };

/// The newest items of a list found shown, each a quiet row above Follow and Cancel.
const shown_items_max = card.rows_longest - 2;
/// The most of a list's title, and of each item's, kept to show: past a card's line, and
/// as much as the list's line keeps.
const shown_bytes_max = source_lines.title_bytes_max;

/// What `count` items of a list found are called: a catalog's entries, a list's posts.
fn counted_as(catalog: bool, count: u32) []const u8 {
    if (catalog) return if (count == 1) "entry" else "entries";
    return if (count == 1) "post" else "posts";
}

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
    /// The address typed.
    address_buffer: [url.typed_bytes_max]u8 = undefined,
    address_len: u32 = 0,
    budget: memory.Budget,
    step: enum { connecting, looking, found } = .connecting,
    going: online.Going = .{},
    /// The address being looked at, and where it came from.
    attempt: Attempt = .typed,
    looked_buffer: [article_download.address_bytes_max]u8 = undefined,
    looked_len: u32 = 0,
    /// Its fetch, while it runs, and when it's given up on.
    job: ?article_download.Job = null,
    deadline_us: u64 = 0,
    /// The list found: its title, how many items it has, and its newest items' titles.
    title_buffer: [shown_bytes_max]u8 = undefined,
    title_len: u32 = 0,
    items_count: u32 = 0,
    /// Whether the list found is an OPDS catalog's page (web/feed.zig `Kind.opds`): then
    /// it's added to the catalogs browsed, not followed.
    catalog: bool = false,
    shown_buffers: [shown_items_max][shown_bytes_max]u8 = undefined,
    shown_lens: [shown_items_max]u32 = @splat(0),
    shown_count: u32 = 0,

    fn address(f: *const Following) []const u8 {
        assert(f.address_len > 0);
        return f.address_buffer[0..f.address_len];
    }

    fn looked(f: *const Following) []const u8 {
        assert(f.looked_len > 0);
        return f.looked_buffer[0..f.looked_len];
    }

    /// The card's rows: Cancel while looking; once a list is found, its newest items,
    /// quiet, then Follow and Cancel.
    fn rows(f: *const Following, out: *[card.rows_longest]card.Row) []const card.Row {
        assert(f.shown_count <= shown_items_max);
        if (f.step != .found) {
            out[0] = .{ .label = "Cancel" };
            return out[0..1];
        }
        for (0..f.shown_count) |index| {
            const label = f.shown_buffers[index][0..f.shown_lens[index]];
            out[index] = .{ .label = label, .quiet = true };
        }
        out[f.shown_count] = .{ .label = if (f.catalog) "Add catalog" else "Follow" };
        out[f.shown_count + 1] = .{ .label = "Cancel" };
        assert(f.shown_count + 2 <= card.rows_longest);
        return out[0 .. f.shown_count + 2];
    }

    pub fn draw(f: *Following, _: screen.Part) !void {
        const a = f.a;
        assert(f.background.holds(&a.display));
        // Room for the longest host a feed's address holds, and the words about it
        var subtitle_buffer: [article_download.address_bytes_max + 64]u8 = undefined;
        const subtitle = switch (f.step) {
            .connecting => "Connecting to Wi-Fi\u{2026}",
            .looking => line_of(&subtitle_buffer, "Looking for a feed at {s}", .{
                url.host(f.address()),
            }),
            .found => line_of(&subtitle_buffer, "{d} {s} at {s}", .{
                f.items_count,
                counted_as(f.catalog, f.items_count),
                url.host(f.looked()),
            }),
        };
        const heading = "Following reading list";
        const title = if (f.step == .found) f.title_buffer[0..f.title_len] else heading;
        assert(subtitle.len > 0);
        var rows_buffer: [card.rows_longest]card.Row = undefined;
        const shown = f.rows(&rows_buffer);
        const page = a.display.compose(f.background);
        try card.render_with(a.ui, page, title, subtitle, shown, null);
        a.display.put_composed();
        try a.display.show_band(0, a.display.screen.height);
    }

    pub fn on_tap(f: *Following, t: screen.Tap) !screen.Step(Followed) {
        assert(f.address_len > 0);
        var rows_buffer: [card.rows_longest]card.Row = undefined;
        const shown = f.rows(&rows_buffer);
        // Above the card, its title, or an item shown: nothing
        const row = card.hit_with(t.y, @intCast(shown.len), null) orelse return .stay;
        if (row >= shown.len) return .stay;
        if (row == shown.len - 1) return .{ .done = f.ended(.cancelled) }; // Its last row
        if (shown[row].quiet) return .stay;
        assert(f.step == .found); // Follow is offered once a list is
        return .{ .done = f.ended(f.follow()) };
    }

    /// Every second: Wi-Fi waited for, then each look's fetch, until a list is found.
    pub fn on_tick(f: *Following) !screen.Step(Followed) {
        assert(f.address_len > 0);
        assert(f.a.regions.book.empty()); // Given back after each step
        const now = os.now_us();
        switch (f.step) {
            .connecting => switch (f.going.poll(f.a, now)) {
                .airplane => return .{ .done = f.ended(.airplane) },
                .no_wifi => return .{ .done = f.ended(.no_wifi) },
                .waiting => return .stay,
                .connected => {
                    f.step = .looking;
                    return f.look(now, f.address(), .typed);
                },
            },
            .looking => {},
            .found => return .stay,
        }
        if (now >= f.deadline_us) {
            f.job.?.cancel();
            f.job = null;
            return f.not_found(now, .too_slow);
        }
        const code = f.job.?.done() orelse return .stay;
        f.job = null;
        if (code != 0) return f.not_found(now, platform.downloads.failure_of(code));
        defer f.budget.reset(.give_back);
        return f.read_looked(now);
    }

    /// The list at `at`, which came from `attempt`, fetched.
    fn look(f: *Following, now: u64, at: []const u8, attempt: Attempt) screen.Step(Followed) {
        assert(f.step == .looking);
        assert(f.job == null);
        f.attempt = attempt; // So a look that can't be made goes on as one that failed
        if (at.len > f.looked_buffer.len) return f.not_found(now, .other);
        @memcpy(f.looked_buffer[0..at.len], at); // `at` may be in the budget, reset after
        f.looked_len = @intCast(at.len);
        f.attempt = attempt;
        f.job = reading_lists.fetch_list(f.a.state_dir, f.looked()) orelse
            return .{ .done = f.ended(.{ .not_fetched = .other }) };
        f.deadline_us = now + follow_us_max;
        return .{ .redraw = .all };
    }

    /// What was fetched read: a list shown; a page's named feed, or else the site's
    /// usual places, looked at next.
    fn read_looked(f: *Following, now: u64) screen.Step(Followed) {
        assert(f.job == null);
        assert(f.step == .looking);
        const alloc = f.budget.allocator();
        const data = reading_lists.fetched_bytes(alloc, f.a.state_dir) catch null;
        const bytes = data orelse return f.next_usual(now);
        const list = feed.read(alloc, bytes, f.looked()) catch null;
        if (list) |found| return f.show(found);
        if (f.attempt == .typed) {
            const named = feed.linked(alloc, bytes, f.looked()) catch null;
            if (named) |at| return f.look(now, at, .linked);
        }
        return f.next_usual(now);
    }

    /// The look under way failed with `failure`: one that says the site can't be
    /// reached ends it, as no other path of it would be either; the site's own answer
    /// (no such page, too large, nothing) goes on to its next usual place.
    fn not_found(f: *Following, now: u64, failure: fetched.Failure) screen.Step(Followed) {
        assert(f.job == null);
        const unreachable_site = switch (failure) {
            .no_host, .no_connection, .insecure, .too_slow => true,
            .refused, .too_large, .empty, .other => false,
        };
        if (unreachable_site) return .{ .done = f.ended(.{ .not_fetched = failure }) };
        return f.next_usual(now);
    }

    /// The site's next usual place for a feed looked at, or, past the last, none found.
    fn next_usual(f: *Following, now: u64) screen.Step(Followed) {
        assert(f.job == null);
        assert(f.step == .looking);
        const next: u32 = switch (f.attempt) {
            .typed, .linked => 0,
            .usual => |index| index + 1,
        };
        if (next == feed.usual_paths.len) return .{ .done = f.ended(.no_list) };
        var buffer: [article_download.address_bytes_max]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const at = url.resolve(fixed.allocator(), f.address(), feed.usual_paths[next]) catch
            null;
        return f.look(now, at orelse return f.next_usual_after(now, next), .{ .usual = next });
    }

    /// Usual place `index` past, as it made no address: the one after it.
    fn next_usual_after(f: *Following, now: u64, index: u32) screen.Step(Followed) {
        assert(index < feed.usual_paths.len);
        f.attempt = .{ .usual = index };
        return f.next_usual(now);
    }

    /// The list found kept to show: its title (its site's for none), how many items it
    /// has, and its newest items' titles (their addresses for none), cut to fit.
    fn show(f: *Following, found: feed.Feed) screen.Step(Followed) {
        assert(f.job == null);
        const title = reading_lists.title_of(found, f.looked());
        f.title_len = @intCast(unicode.copy_cut(&f.title_buffer, title).len);
        f.items_count = @intCast(found.items.len);
        f.catalog = found.kind == .opds;
        f.shown_count = @intCast(@min(found.items.len, shown_items_max));
        for (found.items[0..f.shown_count], 0..) |item, index| {
            const label = if (item.title.len > 0) item.title else item.address;
            f.shown_lens[index] = @intCast(unicode.copy_cut(&f.shown_buffers[index], label).len);
        }
        f.step = .found;
        log.info("follow found: {d} posts", .{f.items_count});
        // Nothing more is fetched: the device free to sleep, and noface's Wi-Fi pause
        // made again, while the reader decides
        f.going.give_back(f.a);
        assert(f.shown_count <= shown_items_max);
        return .{ .redraw = .all };
    }

    /// The list found followed: its own address, the one that was looked at.
    fn follow(f: *Following) Followed {
        assert(f.step == .found);
        assert(f.job == null);
        const alloc = f.budget.allocator();
        defer f.budget.reset(.give_back);
        const title = f.title_buffer[0..f.title_len];
        // A catalog is kept with the catalogs browsed, a list with the lists followed
        const store = if (f.catalog) opds_catalogs.store else reading_lists.lists;
        const added = store.add(alloc, f.a.state_dir, f.looked(), title) catch false;
        log.info("list followed: {}, a catalog: {}", .{ added, f.catalog });
        if (!added) return .not_saved;
        return if (f.catalog) .catalog_added else .followed;
    }

    /// The end, however it came: the fetch stopped, the region given back, Wi-Fi and the
    /// device as they were.
    fn ended(f: *Following, how: Followed) Followed {
        assert(f.address_len > 0);
        if (f.job) |*job| job.cancel();
        f.job = null;
        f.budget.reset(.give_back);
        f.going.give_back(f.a);
        assert(f.a.regions.book.empty());
        log.info("follow: {s}", .{@tagName(how)});
        return how;
    }
};
