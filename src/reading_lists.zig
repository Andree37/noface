//! The reading lists noface follows: web addresses of lists of links a reader saves
//! elsewhere (a read-later service's feed, a blog's, a plain list), kept one a line in
//! `reading-lists.txt` in the data folder, which a reader may write themselves over USB
//! too, and take a line out of to follow a list no more. Each list is checked now and
//! then while Wi-Fi is on (`Check`), and each item not seen before, its book file when
//! it carries one, else its link, is written down as waiting: nothing is fetched until
//! the reader asks. Then each waiting item is saved in its list's folder in the
//! Articles folder (`Get`, article_download.zig `Link`), and noted as tried once its
//! try is over (`reading-lists-tried`), whatever came of it, so none is fetched again.
//! A list followed for the first time gives its newest items alone (`first_items`),
//! the rest noted as tried.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.reading_lists);
const path_in = @import("base/path.zig").path_in;
const memory = @import("base/memory.zig");
const file = @import("sys/file.zig");
const linux = @import("sys/calls.zig");
const article_download = @import("article_download.zig");
const feed_mod = @import("web/feed.zig");
const url = @import("web/url.zig");
const test_paths = @import("sys/test_paths.zig");

/// The lists followed, one address a line, in the data folder: its name says what it is
/// to a reader who opens it over USB.
pub const file_name = "reading-lists.txt";
/// The links tried, one a line, each by `key_of`.
const tried_name = "reading-lists-tried";
/// Where a list is fetched into and its new links queued, in the data folder.
const working_folder = "reading-list-new";
/// The most a followed lists' file is read to: thousands of addresses.
const lists_bytes_max = 256 << 10;
/// The links a list followed for the first time gives: its newest, as a reader starting
/// to follow it wants the latest, never its whole past.
pub const first_items = 10;
/// How long after one check the next is due, while the library is open on Wi-Fi.
pub const check_gap_us = 30 * std.time.us_per_min;

/// What the file says to a reader who opens it, ahead of the addresses noface adds.
const header =
    \\# The reading lists noface follows: one web address a line (an RSS or Atom feed,
    \\# or a plain list of addresses). Their new links wait under Articles in the
    \\# library until you get them. A line starting with # is a note.
    \\
;

/// A link's or a list's key in the tried file: its address's hash, written as hex.
fn key_of(kind: enum { link, list }, address: []const u8) u64 {
    assert(address.len > 0);
    return std.hash.Wyhash.hash(@backingInt(kind), address);
}

/// The path of `name` in `data_dir`, into `buffer`.
fn data_path(
    buffer: *[file.own_path_bytes_max]u8,
    data_dir: []const u8,
    name: []const u8,
) ![:0]const u8 {
    assert(data_dir.len > 0);
    assert(name.len > 0);
    const path = try path_in(buffer, data_dir, name);
    assert(path.len > data_dir.len);
    return path;
}

/// The addresses followed, in the order the file lists them, read into `alloc`: none for
/// no file.
pub fn followed(alloc: std.mem.Allocator, data_dir: []const u8) ![]const []const u8 {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try data_path(&path_buffer, data_dir, file_name);
    if (file.size_of(path) > lists_bytes_max) return error.TooLarge;
    const data = file.read_whole(alloc, path) catch return &.{};
    var addresses: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const address = std.mem.trim(u8, line, " \t\r");
        if (address.len == 0 or address[0] == '#') continue;
        if (!url.fetchable(address)) continue;
        try addresses.append(alloc, address);
    }
    assert(addresses.items.len <= data.len);
    return addresses.items;
}

/// `address` followed: added to the file, which is made with its note if it isn't
/// there. Whether it's followed now (it may have been already).
pub fn follow(scratch: std.mem.Allocator, data_dir: []const u8, address: []const u8) !bool {
    assert(url.fetchable(address));
    for (try followed(scratch, data_dir)) |already| {
        if (std.mem.eql(u8, already, address)) return true;
    }
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try data_path(&path_buffer, data_dir, file_name);
    if (!file.exists(path) and !file.write_small(path, header)) return false;
    const added = file.append_line(path, address);
    if (added) assert(file.exists(path));
    return added;
}

/// Whether `key` is noted in the tried file of `data_dir`: read through, a line at a
/// time, so it takes no memory however many links were tried.
fn was_tried(data_dir: []const u8, key: u64) bool {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, tried_name) catch return false;
    const data = file.map(path) catch return false;
    defer file.unmap(data);
    var hex_buffer: [key_hex_bytes]u8 = undefined;
    const hex = key_hex(&hex_buffer, key);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, hex)) return true;
    }
    assert(hex.len == key_hex_bytes);
    return false;
}

/// The hex digits a key is written in, a line of the tried file.
const key_hex_bytes = 16;

fn key_hex(buffer: *[key_hex_bytes]u8, key: u64) []const u8 {
    // Ignored: the buffer holds any 64-bit number's digits
    const hex = std.fmt.bufPrint(buffer, "{x:0>16}", .{key}) catch unreachable;
    assert(hex.len == key_hex_bytes);
    return hex;
}

/// `key` noted in the tried file of `data_dir`.
fn note_tried(data_dir: []const u8, key: u64) void {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, tried_name) catch return;
    assert(path.len > data_dir.len);
    var hex_buffer: [key_hex_bytes]u8 = undefined;
    // Not noted when it can't be written: the link is tried once more, at the next check
    _ = file.append_line(path, key_hex(&hex_buffer, key));
}

/// What a check or a getting reads and writes besides its own: the data folder, the
/// books' folder, and the time, on the monotonic clock its fetches are timed by, and in
/// seconds since 1970, which a book is dated by.
pub const Places = struct {
    data_dir: []const u8,
    documents: []const u8,
    now_us: u64,
    now_s: u64,
};

/// The longest list address fetched.
const address_bytes_max = article_download.address_bytes_max;
/// The longest a list's fetch may take.
const list_us_max = @as(u64, article_download.fetch_s_max) * std.time.us_per_s;

/// The items found new and waiting for the reader to get them (`Get`), one a line:
/// what's fetched for it (its book file, else its link), its title, and its list's
/// title, by tabs. One that's been tried since is no longer waiting.
const waiting_name = "reading-lists-waiting";

/// A waiting item, as its line gives it.
const Waiting = struct { target: []const u8, title: []const u8, list: []const u8 };

/// The waiting item line `line` gives: null for one that isn't (a damaged line).
fn waiting_of(line: []const u8) ?Waiting {
    assert(std.mem.indexOfScalar(u8, line, '\n') == null); // One line
    var fields = std.mem.splitScalar(u8, line, '\t');
    const target = fields.next() orelse return null;
    if (!url.fetchable(target)) return null;
    if (target.len > address_bytes_max) return null; // Past what's fetched
    const title = fields.next() orelse return null;
    const list = fields.next() orelse return null;
    if (list.len == 0) return null;
    assert(target.len + title.len + list.len < line.len); // Its fields and two tabs
    return .{ .target = target, .title = title, .list = list };
}

/// How many items wait to be got in `data_dir`, read through a line at a time.
pub fn waiting_count(data_dir: []const u8) u32 {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, waiting_name) catch return 0;
    const data = file.map(path) catch return 0;
    defer file.unmap(data);
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = waiting_of(line) orelse continue;
        if (!was_tried(data_dir, key_of(.link, item.target))) count += 1;
    }
    assert(count <= data.len);
    return count;
}

/// Whether `target` is waiting in `data_dir` already.
fn is_waiting(data_dir: []const u8, target: []const u8) bool {
    assert(url.fetchable(target));
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, waiting_name) catch return false;
    const data = file.map(path) catch return false;
    defer file.unmap(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = waiting_of(line) orelse continue;
        if (std.mem.eql(u8, item.target, target)) return true;
    }
    return false;
}

/// The waiting file of `data_dir` written again with the items still waiting: those
/// tried since left out, so it never grows past what's waiting. Read and written in
/// `scratch`.
fn prune_waiting(scratch: std.mem.Allocator, data_dir: []const u8) void {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, waiting_name) catch return;
    const data = file.read_whole(scratch, path) catch return;
    var kept: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = waiting_of(line) orelse continue;
        if (was_tried(data_dir, key_of(.link, item.target))) continue;
        kept.appendSlice(scratch, line) catch return;
        kept.append(scratch, '\n') catch return;
    }
    assert(kept.items.len <= data.len + 1);
    // Ignored: unwritten, the tried lines are passed over all the same
    if (kept.items.len == 0) _ = linux.unlink(path) else _ = file.write_small(path, kept.items);
}

/// A check of every list followed, a step at a time, each on a tick of the library's
/// (`tick`): each list fetched in turn, and its items not seen before written down as
/// waiting, for the reader to get (`Get`): none is fetched here. What a step reads it
/// reads in the book's region, its `budget`, given back before the tick ends; the
/// library ticks it only while nothing else is in the region or the covers' (`waiting`
/// says when there's nothing to read). Stopped by `pause`.
pub const Check = struct {
    budget: memory.Budget,
    step: enum { idle, list } = .idle,
    list: u32 = 0,
    /// The list's fetch, while it runs, and when it's given up on.
    job: ?article_download.Job = null,
    deadline_us: u64 = 0,
    /// How many items it found new, in every list.
    found: u32 = 0,
    /// The address of the list being checked.
    address_buffer: [address_bytes_max]u8 = undefined,
    address_len: u32 = 0,

    pub fn running(c: *const Check) bool {
        assert((c.step == .list) == (c.job != null));
        return c.step != .idle;
    }

    /// Whether the list's fetch still runs at `now_us`, within its time: a tick would
    /// read nothing.
    pub fn waiting(c: *Check, now_us: u64) bool {
        assert(c.running());
        assert(c.job != null);
        return now_us < c.deadline_us and c.job.?.done() == null;
    }

    /// Starts checking the lists followed in `places`, from the first: false when none
    /// is followed, or none's fetch could start.
    pub fn start(c: *Check, places: Places) bool {
        assert(c.step == .idle);
        assert(c.job == null);
        c.list = 0;
        c.found = 0;
        c.begin_list(places);
        c.budget.reset(.give_back);
        return c.running();
    }

    /// The first list from number `c.list` on whose fetch starts, fetched: the check over
    /// when there's none left.
    fn begin_list(c: *Check, places: Places) void {
        assert(c.job == null);
        c.step = .idle;
        const lists = followed(c.budget.allocator(), places.data_dir) catch &.{};
        while (c.list < lists.len) : (c.list += 1) {
            const list_address = lists[c.list];
            if (list_address.len > c.address_buffer.len) continue; // Past any to fetch
            @memcpy(c.address_buffer[0..list_address.len], list_address);
            c.address_len = @intCast(list_address.len);
            c.job = fetch_list(places.data_dir, list_address) orelse continue;
            c.deadline_us = places.now_us + list_us_max;
            c.step = .list;
            return;
        }
        assert(!c.running());
    }

    /// The check stopped where it is: the list under way checked again next time.
    pub fn pause(c: *Check) void {
        if (c.job) |*job| job.cancel();
        c.job = null;
        c.step = .idle;
        c.budget.reset(.give_back);
        assert(!c.running());
    }

    /// The list's fetch over, or out of time: its new items written down, and the next
    /// list fetched. Null while lists are left, else how many items it found new. Its
    /// region given back after.
    pub fn tick(c: *Check, places: Places) ?u32 {
        assert(c.running());
        assert(c.job != null);
        defer c.budget.reset(.give_back);
        if (places.now_us >= c.deadline_us) {
            c.job.?.cancel();
            log.info("list not read: too long", .{});
        } else {
            const code = c.job.?.done() orelse return null; // Still fetching
            if (code == 0) c.note_new(places);
        }
        c.job = null;
        c.list += 1;
        c.begin_list(places);
        if (c.running()) return null;
        return c.found;
    }

    /// The list fetched read, and its new items written down as waiting.
    fn note_new(c: *Check, places: Places) void {
        assert(c.job != null);
        assert(c.step == .list);
        const found = c.waiting_items(places) catch |err| {
            log.info("list not read: {s}", .{@errorName(err)});
            return;
        };
        log.info("list: {d} new", .{found});
        c.found += found;
    }

    fn address(c: *const Check) []const u8 {
        assert(c.address_len > 0);
        assert(c.address_len <= c.address_buffer.len);
        return c.address_buffer[0..c.address_len];
    }

    /// The items of the list fetched neither tried nor waiting, each by what's fetched
    /// for it, its book file or else its link, once, written down as waiting: on a
    /// list's first check its newest alone, the rest noted as tried. How many.
    fn waiting_items(c: *Check, places: Places) !u32 {
        assert(c.step == .list);
        const alloc = c.budget.allocator();
        const data_dir = places.data_dir;
        const feed = try fetched_list(alloc, data_dir, c.address()) orelse
            return error.NoList;
        const list_title = title_of(feed, c.address());
        const list_key = key_of(.list, c.address());
        const first = !was_tried(data_dir, list_key);
        // The new items chosen first, and those past a first check's newest noted as
        // tried with the list itself, so a write cut short below leaves only the chosen
        // to be written down at the next check, never an older one in their place
        var lines: std.ArrayList([]const u8) = .empty;
        var queued_keys: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for (feed.items) |item| {
            const target = item.file orelse item.address;
            if (target.len > address_bytes_max) continue; // Past what's fetched
            const key = key_of(.link, target);
            if (was_tried(data_dir, key) or is_waiting(data_dir, target)) continue;
            if ((try queued_keys.getOrPut(alloc, key)).found_existing) continue; // Twice
            if (first and lines.items.len == first_items) {
                note_tried(data_dir, key); // Past the newest: never fetched
                continue;
            }
            const line = try std.fmt.allocPrint(alloc, "{s}\t{s}\t{s}", .{
                target,
                item.title,
                list_title,
            });
            try lines.append(alloc, line);
        }
        if (first) note_tried(data_dir, list_key);
        var waiting_buffer: [file.own_path_bytes_max]u8 = undefined;
        const path = try data_path(&waiting_buffer, data_dir, waiting_name);
        for (lines.items) |line| {
            if (!file.append_line(path, line)) return error.NotSaved;
        }
        assert(lines.items.len <= feed.items.len);
        return @intCast(lines.items.len);
    }
};

/// Getting the items waiting (`waiting_count`), the reader having asked: each saved in
/// turn into its list's folder in the Articles folder (`article_download.Link`), a step
/// at a time on the library's ticks, and noted as tried once its try is over, but for
/// a fetch that failed in a way that may pass (`Failure.lasting`), left waiting. What a
/// step reads it reads in the book's region, its `budget`, given back before the tick
/// ends; the library ticks it as it does a check, never beside one.
pub const Get = struct {
    budget: memory.Budget,
    step: enum { idle, between, link } = .idle,
    /// The waiting file's line being got, and how many were got so far, of `total`.
    line: u32 = 0,
    done: u32 = 0,
    total: u32 = 0,
    saved: u32 = 0,
    link: article_download.Link = .{},

    pub fn running(g: *const Get) bool {
        if (g.step == .link) assert(g.link.job != null);
        return g.step != .idle;
    }

    /// Whether the item being got still waits on its fetch at `now_us`.
    pub fn waiting(g: *Get, now_us: u64) bool {
        assert(g.running());
        if (g.step != .link) return false;
        return g.link.waiting(now_us);
    }

    /// Starts getting what's waiting in `places`: false when nothing is.
    pub fn start(g: *Get, places: Places) bool {
        assert(g.step == .idle);
        prune_waiting(g.budget.allocator(), places.data_dir); // What a pause left tried
        g.budget.reset(.give_back);
        g.total = waiting_count(places.data_dir);
        if (g.total == 0) return false;
        g.line = 0;
        g.done = 0;
        g.saved = 0;
        g.step = .between;
        assert(g.running());
        return true;
    }

    /// The getting stopped where it is: the item under way left waiting. How many it
    /// had saved, which the library reads in.
    pub fn pause(g: *Get, data_dir: []const u8) u32 {
        assert(data_dir.len > 0);
        if (g.step == .link) g.link.cancel();
        g.step = .idle;
        g.budget.reset(.give_back); // Nothing read: the waiting file is pruned as one starts
        const saved = g.saved;
        g.saved = 0;
        assert(!g.running());
        return saved;
    }

    /// The next step: null while items are left, else how many it saved. Its region
    /// given back after.
    pub fn tick(g: *Get, places: Places) ?u32 {
        assert(g.running());
        assert(g.done <= g.total);
        defer g.budget.reset(.give_back);
        switch (g.step) {
            .idle => unreachable, // Running
            .between => g.next_item(places),
            .link => g.link_ticked(places),
        }
        if (g.running()) return null;
        prune_waiting(g.budget.allocator(), places.data_dir);
        const saved = g.saved;
        g.saved = 0;
        return saved;
    }

    /// The next waiting item started, or, with none left, the getting over.
    fn next_item(g: *Get, places: Places) void {
        assert(g.step == .between);
        g.step = .idle; // Unless an item starts
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const path = data_path(&path_buffer, places.data_dir, waiting_name) catch return;
        const data = file.map(path) catch return;
        defer file.unmap(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        var at: u32 = 0;
        while (lines.next()) |line| : (at += 1) {
            if (at < g.line) continue;
            g.line = at + 1;
            const item = waiting_of(line) orelse continue;
            if (was_tried(places.data_dir, key_of(.link, item.target))) continue;
            var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
            const docs = places.documents;
            const folder = article_download.list_path(&folder_buffer, docs, item.list) catch
                continue;
            const data_dir = places.data_dir;
            const now_us = places.now_us;
            if (!g.link.start(data_dir, folder, item.target, item.title, now_us)) continue;
            g.step = .link;
            return;
        }
        assert(!g.running());
    }

    /// The item being got a step on: once it's over, noted as tried, whatever came of
    /// it, and the next one started.
    fn link_ticked(g: *Get, places: Places) void {
        assert(g.step == .link);
        const alloc = g.budget.allocator();
        const outcome = g.link.tick(alloc, places.now_us, places.now_s) orelse return;
        // Tried for good unless its fetch failed in a way that may pass: no connection,
        // or a site slow for now, which leaves it waiting for the next getting
        const tried = switch (outcome) {
            .article, .book, .no_article, .not_saved => true,
            .not_fetched => |failure| failure.lasting(),
            .too_long => false,
        };
        switch (outcome) {
            .article, .book => g.saved += 1,
            .not_fetched, .no_article, .too_long, .not_saved => {},
        }
        if (tried) note_tried(places.data_dir, key_of(.link, g.link.address()));
        g.done += 1;
        g.step = .between;
        assert(g.running());
    }
};

/// What the last fetch of a list (`fetch_list`) brought, read into `alloc`: null for
/// nothing, or more than a list's most.
pub fn fetched_bytes(alloc: std.mem.Allocator, data_dir: []const u8) !?[]const u8 {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try data_path(&path_buffer, data_dir, working_folder);
    var list_buffer: [file.own_path_bytes_max]u8 = undefined;
    const list_path = try path_in(&list_buffer, folder, article_download.fetched_name);
    if (file.size_of(list_path) > feed_mod.list_bytes_max) return null;
    const data = file.read_whole(alloc, list_path) catch return null;
    assert(data.len <= feed_mod.list_bytes_max);
    return data;
}

/// The list fetched from `address`, read in `alloc`: null when it's no list noface
/// reads.
fn fetched_list(
    alloc: std.mem.Allocator,
    data_dir: []const u8,
    address: []const u8,
) !?feed_mod.Feed {
    assert(url.fetchable(address));
    assert(data_dir.len > 0);
    const data = try fetched_bytes(alloc, data_dir) orelse return null;
    return try feed_mod.read(alloc, data, address);
}

/// What list `feed`, at `address`, is called: its title, or its site where it gives none.
fn title_of(feed: feed_mod.Feed, address: []const u8) []const u8 {
    const title = if (feed.title.len > 0) feed.title else url.host(address);
    assert(title.len > 0);
    return title;
}

/// Starts fetching the list at `address` into the working folder of `data_dir`: by a
/// check, or to see that an address is a list before it's followed (`fetched_list`).
pub fn fetch_list(data_dir: []const u8, address: []const u8) ?article_download.Job {
    assert(url.fetchable(address));
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = data_path(&folder_buffer, data_dir, working_folder) catch return null;
    const job = article_download.fetch(folder, address, feed_mod.list_bytes_max) orelse
        return null;
    assert(job.pid > 0);
    return job;
}

test "lists are followed in their file, once each, a reader's notes kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-lists");
    defer test_paths.remove_folder(dir);
    try std.testing.expectEqual(@as(usize, 0), (try followed(alloc, dir)).len);
    try std.testing.expect(try follow(alloc, dir, "https://a.org/feed"));
    try std.testing.expect(try follow(alloc, dir, "https://b.org/rss"));
    try std.testing.expect(try follow(alloc, dir, "https://a.org/feed")); // Once
    const both = try followed(alloc, dir);
    try std.testing.expectEqual(@as(usize, 2), both.len);
    try std.testing.expectEqualStrings("https://b.org/rss", both[1]);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const text = try file.read_whole(alloc, try data_path(&path_buffer, dir, file_name));
    try std.testing.expect(std.mem.startsWith(u8, text, header)); // Its note first
}

test "a link is noted as tried once, and found so after" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-tried");
    defer test_paths.remove_folder(dir);
    const one = key_of(.link, "https://a.org/1");
    const two = key_of(.link, "https://a.org/2");
    try std.testing.expect(!was_tried(dir, one));
    note_tried(dir, one);
    try std.testing.expect(was_tried(dir, one));
    try std.testing.expect(!was_tried(dir, two));
    try std.testing.expect(key_of(.list, "https://a.org/1") != one); // A list's apart
}

test "a list's new items wait once each, its first check its newest alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-queue");
    defer test_paths.remove_folder(dir);
    // A list as fetched into the working folder: a book file, a link twice, then more
    // links than a first check takes
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(alloc, "<rss><channel><title>My List</title>");
    try list.appendSlice(alloc, "<item><title>A book</title><link>https://a.org/0</link>" ++
        "<enclosure url=\"https://a.org/0.epub\"/></item>");
    try list.appendSlice(alloc, "<item><link>https://a.org/1</link></item>");
    for (1..first_items + 2) |i| {
        try list.print(alloc, "<item><link>https://a.org/{d}</link></item>", .{i});
    }
    try list.appendSlice(alloc, "</channel></rss>");
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try data_path(&folder_buffer, dir, working_folder);
    _ = linux.mkdir(folder, 0o755);
    var list_buffer: [file.own_path_bytes_max]u8 = undefined;
    const fetched = try path_in(&list_buffer, folder, article_download.fetched_name);
    try std.testing.expect(file.write_small(fetched, list.items));
    var check: Check = .{ .budget = .{ .name = "test", .child = alloc, .limit = 16 << 20 } };
    const address = "https://a.org/feed";
    @memcpy(check.address_buffer[0..address.len], address);
    check.address_len = address.len;
    check.step = .list;
    const places: Places = .{ .data_dir = dir, .documents = dir, .now_us = 0, .now_s = 0 };
    try std.testing.expectEqual(@as(u32, first_items), try check.waiting_items(places));
    try std.testing.expectEqual(@as(u32, first_items), waiting_count(dir));
    // The book file in its item's place, with its list; the link listed twice once
    var waiting_buffer: [file.own_path_bytes_max]u8 = undefined;
    const waiting_path = try data_path(&waiting_buffer, dir, waiting_name);
    const waiting = try file.read_whole(alloc, waiting_path);
    const book_line = "https://a.org/0.epub\tA book\tMy List\n";
    try std.testing.expect(std.mem.startsWith(u8, waiting, book_line));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, waiting, "https://a.org/1\t"));
    // The two past the newest noted as tried, and the list as checked once
    try std.testing.expect(was_tried(dir, key_of(.link, "https://a.org/11")));
    try std.testing.expect(was_tried(dir, key_of(.list, address)));
    // Checked again: nothing new, as the newest wait already
    try std.testing.expectEqual(@as(u32, 0), try check.waiting_items(places));
    // One tried since: no longer waiting, and pruned from the file
    note_tried(dir, key_of(.link, "https://a.org/0.epub"));
    try std.testing.expectEqual(@as(u32, first_items - 1), waiting_count(dir));
    prune_waiting(alloc, dir);
    const pruned = try file.read_whole(alloc, waiting_path);
    try std.testing.expect(std.mem.indexOf(u8, pruned, "0.epub") == null);
}
