//! Browsing an OPDS catalog (OPDS 1.2), opened from the Sources page: one of the
//! catalog's pages at a time, fetched (article_download.zig `fetch`) and read
//! (web/feed.zig), its entries a list of rows Go To lays out (ui/goto.zig). An entry
//! leading to another page of the catalog opens it; the pages the server splits a list
//! into are rows of their own, Previous page and Next page; the back link goes back up
//! the pages opened, each fetched again, so only the page shown is ever in memory, in
//! the book's region, free while the library is in front (`budget`). A fetch that fails
//! leaves the page shown as it was, saying why on the line under the heading. Ends with
//! how many books were saved from it.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.opds_browse);
const line_of = @import("../text/line.zig").of;
const path_in = @import("../base/path.zig").path_in;
const app = @import("../app.zig");
const goto = @import("../ui/goto.zig");
const input_mod = @import("../input/action.zig");
const input_modes = @import("../input/modes.zig");
const memory = @import("../base/memory.zig");
const file = @import("../sys/file.zig");
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const article_download = @import("../article_download.zig");
const source_lines = @import("../source_lines.zig");
const feed = @import("../web/feed.zig");
const url = @import("../web/url.zig");
const fetched = @import("../model/fetched.zig");
const platform = @import("../platform.zig");
const unicode = @import("../text/unicode.zig");
const screen = @import("screen.zig");
const online = @import("online.zig");
const wifi_pause = @import("../model/wifi_pause.zig");

/// The folder in the data folder a page is fetched into, and the file the page shown
/// is kept as, read again should the next page fetched be no page.
const fetch_folder = "opds-new";
const shown_name = "opds-shown";
/// The longest a page's fetch may take, once Wi-Fi is on.
const page_us_max = @as(u64, article_download.fetch_s_max) * std.time.us_per_s;
/// How many pages the back link goes back through: a catalog's sections nest a few
/// deep (its root, a section, a subsection, a page of books, the next pages of it), and
/// deeper the oldest after the root are let go of, the root kept, as the way out.
pub const trail_max = 8;

comptime {
    // The screen says it's waiting at least once before a fetch is given up on
    assert(Browsing.tick_us < wifi_pause.connect_us_max);
    assert(Browsing.tick_us < page_us_max);
    assert(trail_max >= 2); // The root, and a page under it
}

/// Browsing the catalog at `address`, named `title`, from its first page.
pub fn make(a: *app.App, address: []const u8, title: []const u8) Browsing {
    assert(url.fetchable(address));
    assert(address.len <= url.address_bytes_max);
    assert(a.regions.book.empty()); // No book open beside the library
    var b: Browsing = .{
        .a = a,
        .budget = .{
            .name = "catalog",
            .region = &a.regions.book,
            .limit = a.regions.book.bytes.len,
        },
    };
    b.title_len = @intCast(unicode.copy_cut(&b.title_buffer, title).len);
    b.aim(address, .open);
    return b;
}

/// A browsing ended by a lock or noface leaving, which close it without a word to it:
/// stopped as the back link at its root would, by the library it was over. How many
/// books it saved.
pub fn interrupted(b: *Browsing) u32 {
    assert(b.title_len > 0);
    const saved = b.ended();
    assert(b.a.regions.book.empty());
    return saved;
}

/// The pages opened, the way back up them: each's address, and the page of its rows
/// it was left on. The first is always the catalog's root.
const Trail = struct {
    addresses: [trail_max][url.address_bytes_max]u8 = undefined,
    lens: [trail_max]u32 = @splat(0),
    left_on: [trail_max]u32 = @splat(0),
    count: u32 = 0,

    /// `address` opened from the page on top, left on its rows' page `rows_page`: the
    /// oldest after the root let go of, when it's full.
    fn push(t: *Trail, address: []const u8, rows_page: u32) void {
        assert(t.count <= trail_max);
        assert(address.len <= url.address_bytes_max);
        if (t.count > 0) t.left_on[t.count - 1] = rows_page;
        if (t.count == trail_max) {
            for (1..trail_max - 1) |at| {
                t.addresses[at] = t.addresses[at + 1];
                t.lens[at] = t.lens[at + 1];
                t.left_on[at] = t.left_on[at + 1];
            }
            t.count -= 1;
        }
        t.set(t.count, address);
        t.count += 1;
        assert(t.count <= trail_max);
    }

    /// The page on top given way to `address`: its next or previous.
    fn replace_top(t: *Trail, address: []const u8) void {
        assert(t.count > 0);
        assert(t.count <= trail_max);
        t.set(t.count - 1, address);
    }

    /// Back to the page under the top: the page of its rows it was left on.
    fn pop(t: *Trail) u32 {
        assert(t.count > 1); // Never the root
        assert(t.count <= trail_max);
        t.count -= 1;
        return t.left_on[t.count - 1];
    }

    fn top(t: *const Trail) []const u8 {
        assert(t.count > 0);
        return t.slot(t.count - 1);
    }

    /// The page the back link goes back to.
    fn parent(t: *const Trail) []const u8 {
        assert(t.count > 1);
        return t.slot(t.count - 2);
    }

    fn slot(t: *const Trail, index: u32) []const u8 {
        assert(index < t.count);
        assert(t.lens[index] > 0);
        return t.addresses[index][0..t.lens[index]];
    }

    fn set(t: *Trail, index: u32, address: []const u8) void {
        assert(index < trail_max);
        assert(url.fetchable(address));
        @memcpy(t.addresses[index][0..address.len], address);
        t.lens[index] = @intCast(address.len);
    }
};

/// What a page's rows are, in order: its search, when it has one, its previous page,
/// its entries, and its next page.
const Shape = struct { search: bool, previous: bool, entries: u32, next: bool };

/// What row `index` of a page of `shape` is.
const RowIs = union(enum) { search, previous, entry: u32, next };

fn row_count(shape: Shape) u32 {
    const links: u32 = @as(u32, @intFromBool(shape.search)) + @intFromBool(shape.previous) +
        @intFromBool(shape.next);
    const count = links + shape.entries;
    assert(count >= shape.entries);
    return count;
}

fn row_at(shape: Shape, index: u32) RowIs {
    assert(index < row_count(shape));
    var rest = index;
    if (shape.search) {
        if (rest == 0) return .search;
        rest -= 1;
    }
    if (shape.previous) {
        if (rest == 0) return .previous;
        rest -= 1;
    }
    if (rest < shape.entries) return .{ .entry = rest };
    assert(shape.next); // The one row left
    return .next;
}

/// What a fetch is for, once it's read: a page opened from the one shown, the one shown
/// given way to its next or previous, or the page under it gone back to.
const Wanted = enum { open, replace, back };

pub const Browsing = struct {
    pub const Result = u32;
    pub const touches = input_modes.Modes.held;
    pub const tick_us = std.time.us_per_s;
    a: *app.App,
    budget: memory.Budget,
    going: online.Going = .{},
    step: enum { connecting, fetching, shown } = .connecting,
    /// The page being fetched, and what for, its fetch while it runs, and when it's
    /// given up on.
    target_buffer: [url.address_bytes_max]u8 = undefined,
    target_len: u32 = 0,
    wanted: Wanted = .open,
    job: ?article_download.Job = null,
    deadline_us: u64 = 0,
    trail: Trail = .{},
    /// The page shown, read into `budget`: null till the first is.
    page: ?feed.Feed = null,
    rows: goto.Pages = .{},
    /// What the line under the heading says of the last thing done, when it says more
    /// than how many entries there are.
    about_buffer: [about_bytes_max]u8 = undefined,
    about_len: u32 = 0,
    /// The catalog's name, as Sources lists it.
    title_buffer: [source_lines.title_bytes_max]u8 = undefined,
    title_len: u32 = 0,
    /// How many books were saved from it.
    saved: u32 = 0,

    fn target(b: *const Browsing) []const u8 {
        assert(b.target_len > 0);
        return b.target_buffer[0..b.target_len];
    }

    /// The rows of the page shown: none before one is.
    fn shape(b: *const Browsing) Shape {
        const none: Shape = .{ .search = false, .previous = false, .entries = 0, .next = false };
        const page = b.page orelse return none;
        assert(page.items.len <= feed.items_max);
        const s: Shape = .{
            .search = page.search != null,
            .previous = page.previous != null,
            .entries = @intCast(page.items.len),
            .next = page.next != null,
        };
        assert(row_count(s) <= feed.items_max + 3); // Its search, previous and next besides
        return s;
    }

    pub fn draw(b: *Browsing, _: screen.Part) !void {
        assert(b.title_len > 0);
        const a = b.a;
        const page = a.display.on_screen();
        const name = b.title_buffer[0..b.title_len];
        const titled = if (b.page) |shown| shown.title.len > 0 else false;
        const heading = if (titled) b.page.?.title else name;
        const back_label = if (b.trail.count > 1) "Back" else "Library";
        var about_buffer: [about_bytes_max]u8 = undefined;
        try goto.render_header(a.ui, page, back_label, heading, b.about(&about_buffer));
        const s = b.shape();
        const count = row_count(s);
        const first = @min(b.rows.page * goto.rows, count);
        const end = @min(first + goto.rows, count);
        assert(end - first <= goto.rows); // Only the page of rows shown is made
        var rows: [goto.rows]goto.Row = undefined;
        for (first..end, rows[0 .. end - first]) |index, *row| {
            row.* = .{ .label = b.label_of(row_at(s, @intCast(index))), .page = 0, .note = "" };
        }
        const empty = "Nothing to show here.";
        try goto.render_list(a.ui, page, rows[0 .. end - first], count, null, b.rows.page, empty);
        try a.display.show_band(0, a.display.screen.height);
    }

    /// What row `row` says.
    fn label_of(b: *const Browsing, row: RowIs) []const u8 {
        assert(b.page != null); // Rows are a page's
        if (row == .entry) assert(row.entry < b.page.?.items.len);
        return switch (row) {
            .search => "Search",
            .previous => "Previous page",
            .next => "Next page",
            .entry => |index| entry: {
                const item = b.page.?.items[index];
                break :entry if (item.title.len > 0) item.title else url.host(item.address);
            },
        };
    }

    /// The line under the heading: what's under way, else what came of the last thing
    /// done, else how many entries the page has.
    fn about(b: *const Browsing, buffer: *[about_bytes_max]u8) []const u8 {
        const line = switch (b.step) {
            .connecting => "Connecting to Wi-Fi\u{2026}",
            .fetching => "Opening\u{2026}",
            .shown => if (b.about_len > 0) b.about_buffer[0..b.about_len] else counted: {
                const entries = b.shape().entries;
                const plural = if (entries == 1) "y" else "ies";
                break :counted line_of(buffer, "{d} entr{s}", .{ entries, plural });
            },
        };
        assert(line.len > 0);
        assert(b.about_len <= b.about_buffer.len);
        return line;
    }

    pub fn on_tap(b: *Browsing, t: screen.Tap) !screen.Step(u32) {
        assert(b.title_len > 0);
        const s = b.shape();
        assert(b.rows.page < goto.page_count(row_count(s))); // A page of rows there is
        return switch (b.rows.tap(t.x, t.y, row_count(s))) {
            .none, .tab => .stay,
            .close => b.back(),
            .turned => .{ .redraw = .all },
            // While another page comes, the one shown is only to look at
            .row => |index| if (b.step == .shown) b.chose(row_at(s, index)) else .stay,
        };
    }

    /// A row held is taken as tapped: nothing is held for.
    pub fn on_action(b: *Browsing, action: input_mod.Action) !screen.Step(u32) {
        assert(b.title_len > 0);
        if (action != .hold) return .stay; // A finger followed after a hold does nothing
        return b.on_tap(.{ .x = action.hold.x, .y = action.hold.y, .us = 0 });
    }

    /// The back link: a fetch under way stopped, the page shown kept; else the page
    /// under it opened again; else, at the root, the catalog left.
    fn back(b: *Browsing) screen.Step(u32) {
        assert(b.title_len > 0);
        assert(b.trail.count <= trail_max);
        if (b.step != .shown) {
            if (b.job) |*job| job.cancel();
            b.job = null;
            b.going.give_back(b.a);
            b.step = .shown;
            b.about_len = 0;
            if (b.page == null) return .{ .done = b.ended() }; // Nothing shown to go back to
            return .{ .redraw = .all };
        }
        if (b.trail.count > 1) return b.ask(b.trail.parent(), .back);
        return .{ .done = b.ended() };
    }

    /// Row `row` tapped: another page of the catalog opened.
    fn chose(b: *Browsing, row: RowIs) screen.Step(u32) {
        assert(b.page != null); // Rows are a page's
        assert(b.step == .shown); // A page's rows are tapped once it's read
        const page = b.page.?;
        switch (row) {
            .search => return .stay,
            .previous => return b.ask(page.previous.?, .replace),
            .next => return b.ask(page.next.?, .replace),
            .entry => |index| {
                const item = page.items[index];
                const leads = item.catalog orelse return .stay;
                if (item.file != null) return .stay;
                return b.ask(leads, .open);
            },
        }
    }

    /// The page at `address` fetched, for `wanted`, as soon as Wi-Fi is on.
    fn ask(b: *Browsing, address: []const u8, wanted: Wanted) screen.Step(u32) {
        assert(b.step == .shown);
        assert(url.fetchable(address));
        if (address.len > b.target_buffer.len) return b.not_opened(.other); // Past any fetched
        b.aim(address, wanted);
        return b.connect(os.now_us());
    }

    /// The page at `address`, for `wanted`, the next fetched.
    fn aim(b: *Browsing, address: []const u8, wanted: Wanted) void {
        assert(address.len <= b.target_buffer.len);
        assert(b.job == null);
        @memcpy(b.target_buffer[0..address.len], address); // May be in the budget, reset
        b.target_len = @intCast(address.len);
        b.wanted = wanted;
        b.step = .connecting;
        b.about_len = 0;
    }

    /// Every second: Wi-Fi waited for, then the page's fetch.
    pub fn on_tick(b: *Browsing) !screen.Step(u32) {
        assert(b.title_len > 0);
        if (b.step != .fetching) assert(b.job == null); // A page's fetch runs only then
        const now = os.now_us();
        return switch (b.step) {
            .shown => .stay,
            .connecting => b.connect(now),
            .fetching => b.fetch_ticked(now),
        };
    }

    /// Wi-Fi asked for, or waited for: once it's on, the page's fetch started.
    fn connect(b: *Browsing, now: u64) screen.Step(u32) {
        assert(b.step == .connecting);
        assert(b.job == null);
        switch (b.going.poll(b.a, now)) {
            .airplane => return b.said("Airplane mode is on. Turn it off in the light panel."),
            .no_wifi => return b.said("No Wi-Fi. Connect to a network, then try again."),
            .waiting => return .{ .redraw = .all },
            .connected => {},
        }
        var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = path_in(&folder_buffer, b.a.state_dir, fetch_folder) catch
            return b.not_opened(.other);
        b.job = article_download.fetch(folder, b.target(), feed.list_bytes_max) orelse
            return b.not_opened(.other);
        b.deadline_us = now + page_us_max;
        b.step = .fetching;
        return .{ .redraw = .all };
    }

    /// The page's fetch a tick on: once it's over, the page read, or why it couldn't be.
    fn fetch_ticked(b: *Browsing, now: u64) screen.Step(u32) {
        assert(b.step == .fetching);
        assert(b.job != null);
        if (now >= b.deadline_us) {
            b.job.?.cancel();
            b.job = null;
            return b.not_opened(.too_slow);
        }
        const code = b.job.?.done() orelse return .stay;
        b.job = null;
        if (code != 0) return b.not_opened(platform.downloads.failure_of(code));
        return b.arrived();
    }

    /// The page fetched read in place of the one shown, and kept as the page shown; one
    /// that's no catalog's page leaves the one shown, read again.
    fn arrived(b: *Browsing) screen.Step(u32) {
        assert(b.job == null);
        assert(b.step == .fetching);
        b.budget.reset(.give_back); // Only one page in memory
        b.page = null;
        var fetched_buffer: [file.own_path_bytes_max]u8 = undefined;
        var shown_buffer: [file.own_path_bytes_max]u8 = undefined;
        const paths = b.page_paths(&fetched_buffer, &shown_buffer) catch
            return b.not_opened(.other);
        b.page = b.read_page(paths.fetched, b.target());
        if (b.page == null) {
            log.info("catalog: no page", .{});
            if (b.trail.count > 0) b.page = b.read_page(paths.shown, b.trail.top());
            return b.said("There's no catalog page at that address.");
        }
        // Ignored: unkept, a page read badly next shows nothing in its place
        _ = linux.rename(paths.fetched, paths.shown);
        b.moved();
        log.info("catalog page: {d} entries", .{b.page.?.items.len});
        b.step = .shown;
        b.going.give_back(b.a);
        return .{ .redraw = .all };
    }

    /// The trail moved as the page read was wanted, and its rows shown from the page
    /// of them it was left on, or their first.
    fn moved(b: *Browsing) void {
        assert(b.page != null);
        switch (b.wanted) {
            .open => {
                b.trail.push(b.target(), b.rows.page);
                b.rows.page = 0;
            },
            .replace => {
                b.trail.replace_top(b.target());
                b.rows.page = 0;
            },
            .back => {
                const left_on = b.trail.pop();
                b.rows.page = @min(left_on, goto.page_count(row_count(b.shape())) - 1);
            },
        }
        assert(b.rows.page < goto.page_count(row_count(b.shape())));
    }

    /// The paths of a page fetched, and of the page shown.
    fn page_paths(
        b: *const Browsing,
        fetched_buffer: *[file.own_path_bytes_max]u8,
        shown_buffer: *[file.own_path_bytes_max]u8,
    ) !struct { fetched: [:0]const u8, shown: [:0]const u8 } {
        assert(b.a.state_dir.len > 0);
        var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = try path_in(&folder_buffer, b.a.state_dir, fetch_folder);
        const fetched_path = try path_in(fetched_buffer, folder, fetched.fetched_name);
        const shown_path = try path_in(shown_buffer, b.a.state_dir, shown_name);
        assert(fetched_path.len > folder.len);
        return .{ .fetched = fetched_path, .shown = shown_path };
    }

    /// The page in the file at `path`, fetched from `address`, read into the budget:
    /// null for one that's no list, past a list's most, or can't be read.
    fn read_page(b: *Browsing, path: [:0]const u8, address: []const u8) ?feed.Feed {
        assert(url.fetchable(address));
        if (file.size_of(path) > feed.list_bytes_max) return null;
        const alloc = b.budget.allocator();
        const data = file.read_whole(alloc, path) catch return null;
        const page = feed.read(alloc, data, address) catch return null;
        if (page) |read| assert(read.items.len <= feed.items_max);
        return page;
    }

    /// A fetch that failed with `failure`: the page shown kept, saying why.
    fn not_opened(b: *Browsing, failure: fetched.Failure) screen.Step(u32) {
        assert(b.job == null);
        log.info("catalog: {s}", .{@tagName(failure)});
        return b.said(failure.said());
    }

    /// `text` said under the heading, the page shown kept, what was asked for done
    /// with.
    fn said(b: *Browsing, text: []const u8) screen.Step(u32) {
        assert(text.len > 0);
        assert(b.job == null);
        b.about_len = @intCast(unicode.copy_cut(&b.about_buffer, text).len);
        b.step = .shown;
        b.going.give_back(b.a);
        return .{ .redraw = .all };
    }

    /// The end, however it came: a fetch stopped, the region given back, Wi-Fi and the
    /// device as they were, the pages' files taken out. How many books it saved.
    fn ended(b: *Browsing) u32 {
        assert(b.title_len > 0);
        if (b.job) |*job| job.cancel();
        b.job = null;
        b.budget.reset(.give_back);
        b.page = null;
        b.going.give_back(b.a);
        var fetched_buffer: [file.own_path_bytes_max]u8 = undefined;
        var shown_buffer: [file.own_path_bytes_max]u8 = undefined;
        if (b.page_paths(&fetched_buffer, &shown_buffer)) |paths| {
            _ = linux.unlink(paths.fetched); // Ignored: the next fetch empties its folder
            _ = linux.unlink(paths.shown); // Ignored: written over by the next page shown
        } else |_| {} // Ignored: never written, with paths too long to make
        assert(b.a.regions.book.empty());
        log.info("catalog: {d} saved", .{b.saved});
        return b.saved;
    }
};

/// The most the line under the heading takes: a failure's words, or a title saved.
const about_bytes_max = 160;

test "the trail keeps its root, drops the oldest after it when full, and goes back" {
    var trail: Trail = .{};
    trail.push("https://c.example/", 0);
    for (1..trail_max) |i| {
        var buffer: [32]u8 = undefined;
        trail.push(try std.fmt.bufPrint(&buffer, "https://c.example/{d}", .{i}), @intCast(i));
    }
    try std.testing.expectEqual(@as(u32, trail_max), trail.count);
    trail.push("https://c.example/deep", 9);
    try std.testing.expectEqual(@as(u32, trail_max), trail.count);
    try std.testing.expectEqualStrings("https://c.example/", trail.slot(0)); // The root kept
    try std.testing.expectEqualStrings("https://c.example/2", trail.slot(1)); // 1 let go of
    try std.testing.expectEqualStrings("https://c.example/deep", trail.top());
    trail.replace_top("https://c.example/deep?page=2");
    try std.testing.expectEqualStrings("https://c.example/deep?page=2", trail.top());
    try std.testing.expectEqualStrings("https://c.example/7", trail.parent());
    try std.testing.expectEqual(@as(u32, 9), trail.pop()); // The rows' page it was left on
    try std.testing.expectEqualStrings("https://c.example/7", trail.top());
}

test "a page's rows are its search, its previous page, its entries, then its next" {
    const all: Shape = .{ .search = true, .previous = true, .entries = 2, .next = true };
    try std.testing.expectEqual(@as(u32, 5), row_count(all));
    try std.testing.expectEqual(RowIs.search, row_at(all, 0));
    try std.testing.expectEqual(RowIs.previous, row_at(all, 1));
    try std.testing.expectEqual(RowIs{ .entry = 0 }, row_at(all, 2));
    try std.testing.expectEqual(RowIs{ .entry = 1 }, row_at(all, 3));
    try std.testing.expectEqual(RowIs.next, row_at(all, 4));
    const plain: Shape = .{ .search = false, .previous = false, .entries = 1, .next = false };
    try std.testing.expectEqual(@as(u32, 1), row_count(plain));
    try std.testing.expectEqual(RowIs{ .entry = 0 }, row_at(plain, 0));
}
