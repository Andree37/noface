//! The reading lists noface follows: web addresses of lists of links a reader saves
//! elsewhere (a read-later service's feed, a blog's, a plain list), kept one a line in
//! `reading-lists.txt` in the data folder, which a reader may write themselves over USB
//! too, and take a line out of to follow a list no more. Each list is checked now and
//! then while Wi-Fi is on (`Check`): each item not tried before, its book file when it
//! carries one, else its link, is saved in its list's folder in the Articles folder
//! (article_download.zig `Link`). Each item tried is noted (`reading-lists-tried`)
//! once its try is over, whatever came of it, so none is fetched again; a list followed
//! for the first time gives its newest items alone (`first_items`), the rest noted as
//! tried.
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
    \\# or a plain list of addresses). Each new link in them is saved as an article,
    \\# into Articles on the drive, while Wi-Fi is on. A line starting with # is a note.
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

/// Where a check is: between lists, fetching one, between its items, or saving one.
const Step = enum { idle, list, queued, link };

/// What a check reads and writes besides its own: the data folder, the books' folder,
/// and the time, on the monotonic clock its fetches are timed by, and in seconds since
/// 1970, which a book is dated by.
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

/// A check of every list followed, a step at a time, each on a tick of the library's
/// (`tick`): a list fetched, its new items queued in the working folder, then each
/// saved in turn (`article_download.Link`). What a step reads it reads in the book's
/// region, its `budget`, given back before the tick ends, so the region is free
/// between ticks; the library ticks it only while nothing else is in the region or the
/// covers' (`waiting` says when there's nothing to read). Stopped by `pause`, the item
/// under way left untried.
pub const Check = struct {
    budget: memory.Budget,
    step: Step = .idle,
    list: u32 = 0,
    item: u32 = 0,
    /// The list's fetch, while it runs, and when it's given up on.
    job: ?article_download.Job = null,
    deadline_us: u64 = 0,
    /// The item being saved.
    link: article_download.Link = .{},
    saved: u32 = 0,
    /// The folder the list being checked keeps its books in, in the Articles folder.
    folder_buffer: [file.own_path_bytes_max]u8 = undefined,
    folder_len: u32 = 0,
    /// The address of the list being checked.
    address_buffer: [address_bytes_max]u8 = undefined,
    address_len: u32 = 0,

    pub fn running(c: *const Check) bool {
        if (c.step != .list) assert(c.job == null);
        return c.step != .idle;
    }

    /// Whether the step under way waits on a fetch still running at `now_us`: a tick
    /// would read nothing.
    pub fn waiting(c: *Check, now_us: u64) bool {
        assert(c.running());
        if (c.step == .list) assert(c.job != null);
        return switch (c.step) {
            .idle, .queued => false,
            .list => now_us < c.deadline_us and c.job.?.done() == null,
            .link => c.link.waiting(now_us),
        };
    }

    /// Starts checking the lists followed in `places`, from the first: false when none
    /// is followed, or none's fetch could start.
    pub fn start(c: *Check, places: Places) bool {
        assert(c.step == .idle);
        assert(c.job == null);
        c.list = 0;
        c.saved = 0;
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

    fn next_list(c: *Check, places: Places) void {
        assert(c.job == null);
        c.list += 1;
        c.begin_list(places);
    }

    /// The check stopped where it is: the item under way left untried, for the next
    /// check. How many items it had saved, which the library reads in.
    pub fn pause(c: *Check) u32 {
        if (c.step == .list) assert(c.job != null);
        switch (c.step) {
            .idle, .queued => {},
            .list => c.job.?.cancel(),
            .link => c.link.cancel(),
        }
        c.job = null;
        c.step = .idle;
        c.budget.reset(.give_back);
        const saved = c.saved;
        c.saved = 0;
        assert(!c.running());
        return saved;
    }

    /// The next step, its fetch over or out of time: null while it goes on, else how
    /// many items it saved, once the last list is checked. Its region given back after.
    pub fn tick(c: *Check, places: Places) ?u32 {
        assert(c.running());
        defer c.budget.reset(.give_back);
        switch (c.step) {
            .idle => unreachable, // Running
            .list => c.list_fetched(places),
            .queued => c.next_item(places),
            .link => c.link_ticked(places),
        }
        if (c.running()) return null;
        assert(c.job == null);
        const saved = c.saved;
        c.saved = 0;
        return saved;
    }

    /// The list's fetch over, or out of time: its new items queued, else the next list.
    fn list_fetched(c: *Check, places: Places) void {
        assert(c.step == .list);
        assert(c.job != null);
        if (places.now_us >= c.deadline_us) {
            c.job.?.cancel();
            c.job = null;
            log.info("list not read: too long", .{});
            return c.next_list(places);
        }
        const ok = (c.job.?.done() orelse return) == 0; // Null: still fetching
        c.job = null;
        const queued = if (ok) c.queued_items(places) catch |err| failed: {
            log.info("list not read: {s}", .{@errorName(err)});
            break :failed null;
        } else null;
        if (queued == null) return c.next_list(places);
        log.info("list: {d} new", .{queued.?});
        c.item = 0;
        c.step = .queued;
    }

    fn address(c: *const Check) []const u8 {
        assert(c.address_len > 0);
        assert(c.address_len <= c.address_buffer.len);
        return c.address_buffer[0..c.address_len];
    }

    fn folder(c: *const Check) []const u8 {
        assert(c.folder_len > 0);
        assert(c.folder_len <= c.folder_buffer.len);
        return c.folder_buffer[0..c.folder_len];
    }

    /// The items of the list fetched not tried before, queued in the working folder,
    /// each by what's fetched for it, its book file or else its link, once: on a list's
    /// first check its newest alone, the rest noted as tried. How many it queued.
    fn queued_items(c: *Check, places: Places) !u32 {
        assert(c.step == .list);
        const alloc = c.budget.allocator();
        const feed = try fetched_list(alloc, places.data_dir, c.address()) orelse
            return error.NoList;
        const named = try article_download.list_path(
            &c.folder_buffer,
            places.documents,
            title_of(feed, c.address()),
        );
        c.folder_len = @intCast(named.len);
        const list_key = key_of(.list, c.address());
        const first = !was_tried(places.data_dir, list_key);
        var queued_keys: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var queue: std.ArrayList(u8) = .empty;
        var queued: u32 = 0;
        for (feed.items) |item| {
            const target = item.file orelse item.address;
            const key = key_of(.link, target);
            if (was_tried(places.data_dir, key)) continue;
            if ((try queued_keys.getOrPut(alloc, key)).found_existing) continue; // Twice
            if (first and queued == first_items) {
                note_tried(places.data_dir, key); // Past the newest: never fetched
                continue;
            }
            try queue.print(alloc, "{s}\t{s}\n", .{ target, item.title });
            queued += 1;
        }
        if (first) note_tried(places.data_dir, list_key);
        if (queue.items.len == 0) try queue.append(alloc, '\n'); // None: a file all the same
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        if (!file.write_small(try queue_path(&path_buffer, places.data_dir), queue.items)) {
            return error.NotSaved;
        }
        assert(queued <= feed.items.len);
        return queued;
    }

    /// The next item queued started, or, with none left, the next list.
    fn next_item(c: *Check, places: Places) void {
        assert(c.step == .queued);
        assert(c.job == null);
        switch (c.start_queued(places)) {
            .started => c.step = .link,
            .not_started => c.item += 1, // Left untried, for the next check
            .none => c.next_list(places),
        }
    }

    /// Queued item number `item` (or the first after it that fits the link's buffers)
    /// started saving, from the queue in the working folder: none past the last.
    fn start_queued(c: *Check, places: Places) enum { started, not_started, none } {
        assert(c.step == .queued);
        assert(c.folder_len > 0); // Its list's, queued
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const path = queue_path(&path_buffer, places.data_dir) catch return .none;
        const data = file.map(path) catch return .none;
        defer file.unmap(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        var at: u32 = 0;
        while (lines.next()) |line| : (at += 1) {
            if (at < c.item) continue;
            var fields = std.mem.splitScalar(u8, line, '\t');
            const target = fields.next() orelse return .none;
            if (!url.fetchable(target)) return .none; // The queue's end
            if (target.len > address_bytes_max) {
                c.item += 1; // Past what's fetched: passed over, never tried
                continue;
            }
            const title = fields.next() orelse "";
            const data_dir = places.data_dir;
            const now_us = places.now_us;
            if (!c.link.start(data_dir, c.folder(), target, title, now_us)) return .not_started;
            return .started;
        }
        return .none;
    }

    /// The item being saved a step on: once it's over, noted as tried, whatever came of
    /// it, and the next one queued.
    fn link_ticked(c: *Check, places: Places) void {
        assert(c.step == .link);
        const alloc = c.budget.allocator();
        const outcome = c.link.tick(alloc, places.now_us, places.now_s) orelse return;
        switch (outcome) {
            .article, .book => c.saved += 1,
            .no_page, .no_article, .too_long, .not_saved => {},
        }
        note_tried(places.data_dir, key_of(.link, c.link.address()));
        c.item += 1;
        c.step = .queued;
        assert(c.running());
    }
};

/// The queue of a list's new items, in the working folder of `data_dir`.
fn queue_path(buffer: *[file.own_path_bytes_max]u8, data_dir: []const u8) ![:0]const u8 {
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try data_path(&folder_buffer, data_dir, working_folder);
    const path = try path_in(buffer, folder, "queue");
    assert(path.len > folder.len);
    return path;
}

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

test "a list's new items are queued once each, its first check its newest alone" {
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
    try std.testing.expectEqual(@as(u32, first_items), try check.queued_items(places));
    try std.testing.expect(std.mem.endsWith(u8, check.folder(), "/Articles/My List"));
    // The book file in its item's place, the link listed twice once
    var queue_buffer: [file.own_path_bytes_max]u8 = undefined;
    const queue = try file.read_whole(alloc, try queue_path(&queue_buffer, dir));
    try std.testing.expect(std.mem.startsWith(u8, queue, "https://a.org/0.epub\tA book\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, queue, "https://a.org/1\t"));
    // The two past the newest noted as tried, and the list as checked once
    try std.testing.expect(was_tried(dir, key_of(.link, "https://a.org/11")));
    try std.testing.expect(was_tried(dir, key_of(.list, address)));
    // Checked again before any is saved: the same newest, the list not noted again
    var tried_buffer: [file.own_path_bytes_max]u8 = undefined;
    const tried_path = try data_path(&tried_buffer, dir, tried_name);
    const tried_before = file.size_of(tried_path);
    try std.testing.expectEqual(@as(u32, first_items), try check.queued_items(places));
    try std.testing.expectEqual(tried_before, file.size_of(tried_path));
}
