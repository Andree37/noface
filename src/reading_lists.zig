//! The reading lists noface follows: web addresses of lists of links a reader saves
//! elsewhere (a read-later service's feed, a blog's, a plain list), kept one a line in
//! `reading-lists.txt` in the data folder, which a reader may write themselves over USB
//! too. Each list is checked now and then while Wi-Fi is on (`Check`): each link not
//! tried before is saved as an article (article_download.zig), or, for a book file the
//! list carries, kept when its bytes are a book noface opens, in its list's folder in
//! the Articles folder. Links tried are noted (`reading-lists-tried`), whatever came of
//! them, so none is fetched again; a list followed for the first time gives its newest
//! links alone (`first_items`), the rest noted as tried.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.reading_lists);
const path_in = @import("base/path.zig").path_in;
const memory = @import("base/memory.zig");
const file = @import("sys/file.zig");
const linux = @import("sys/calls.zig");
const platform = @import("platform.zig");
const article_download = @import("article_download.zig");
const feed_mod = @import("web/feed.zig");
const article_mod = @import("web/article.zig");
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

/// `address` no longer followed: its lines taken out of the file, the rest kept as
/// written. What it saved stays where it is.
pub fn unfollow(scratch: std.mem.Allocator, data_dir: []const u8, address: []const u8) !bool {
    assert(address.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try data_path(&path_buffer, data_dir, file_name);
    const data = file.read_whole(scratch, path) catch return false;
    var kept: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), address)) continue;
        if (line.len == 0 and lines.peek() == null) continue; // The file's last line break
        try kept.appendSlice(scratch, line);
        try kept.append(scratch, '\n');
    }
    if (kept.items.len == 0) try kept.appendSlice(scratch, header);
    assert(kept.items.len <= data.len + header.len);
    return file.write_small(path, kept.items);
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

/// Where a check is: between steps, or waiting on a fetch.
const Step = enum { idle, list, queued, page, pictures, file };

/// What a check reads and writes besides its own: the data folder, the books' folder,
/// and the time, in seconds since 1970, an article is dated by.
pub const Places = struct { data_dir: []const u8, documents: []const u8, now_s: u64 };

/// The longest name a list's folder takes (article_download.zig `list_folder`).
const list_name_bytes_max = article_download.name_bytes_max;
/// The longest title a link's book file is named by, kept from its list.
const title_bytes_max = 256;
const address_bytes_max = article_download.feed_address_bytes_max;

/// A check of every list followed, a step at a time, each on a tick of the library's
/// (`tick`): a list fetched, its new links queued in the working folder, then each link
/// fetched and saved in turn. What it reads in is held in the book's region, its
/// `budget`, only from a page's reading till its article is saved; a book opening then
/// stops it first (`pause`), the link left to try again.
pub const Check = struct {
    budget: memory.Budget,
    step: Step = .idle,
    list: u32 = 0,
    item: u32 = 0,
    job: ?article_download.Job = null,
    article: ?article_mod.Article = null,
    saved: u32 = 0,
    /// The folder of the list being checked, in the Articles folder.
    name_buffer: [list_name_bytes_max]u8 = undefined,
    name_len: u32 = 0,
    /// The address of the list being fetched, then of each link being saved.
    address_buffer: [address_bytes_max]u8 = undefined,
    address_len: u32 = 0,
    /// The book file the link carries, when it carries one.
    file_buffer: [address_bytes_max]u8 = undefined,
    file_len: u32 = 0,
    /// The title a list gives the link being saved: a book file's name.
    title_buffer: [title_bytes_max]u8 = undefined,
    title_len: u32 = 0,

    pub fn running(c: *const Check) bool {
        if (c.step == .idle) assert(c.job == null);
        return c.step != .idle;
    }

    /// Starts checking the lists followed in `places`, from the first: false when none
    /// is followed, or none's fetch could start.
    pub fn start(c: *Check, places: Places) bool {
        assert(c.step == .idle);
        assert(c.job == null);
        c.list = 0;
        c.saved = 0;
        c.begin_list(places);
        return c.running();
    }

    /// The first list from number `c.list` on whose fetch starts, fetched: the check over
    /// when there's none left.
    fn begin_list(c: *Check, places: Places) void {
        assert(c.job == null);
        defer c.budget.reset(.give_back);
        c.step = .idle;
        const lists = followed(c.budget.allocator(), places.data_dir) catch &.{};
        while (c.list < lists.len) : (c.list += 1) {
            const list_address = lists[c.list];
            if (list_address.len > c.address_buffer.len) continue; // Past any to fetch
            @memcpy(c.address_buffer[0..list_address.len], list_address);
            c.address_len = @intCast(list_address.len);
            c.job = fetch_list(places.data_dir, list_address) orelse continue;
            c.step = .list;
            return;
        }
        assert(!c.running());
    }

    /// The check stopped where it is, what it holds let go of: the link under way left
    /// untried, for the next check.
    pub fn pause(c: *Check) void {
        if (c.job) |job| job.cancel();
        c.job = null;
        c.article = null;
        c.budget.reset(.give_back);
        c.step = .idle;
        assert(!c.running());
        assert(c.article == null);
    }

    /// The next step, once the one under way is done: null while it runs, else the
    /// articles and books saved, once the last list is checked.
    pub fn tick(c: *Check, places: Places) ?u32 {
        assert(c.running());
        if (c.job) |job| {
            const ok = job.done() orelse return null; // Still fetching
            c.job = null;
            c.fetched(places, ok);
        } else {
            c.next_item(places);
        }
        if (c.running()) return null;
        assert(c.job == null);
        return c.saved;
    }

    /// The fetch of the step under way over, well or not: what follows from it.
    fn fetched(c: *Check, places: Places, ok: bool) void {
        assert(c.job == null);
        assert(c.address_len > 0);
        switch (c.step) {
            .idle, .queued => unreachable, // Only a fetch's step waits on one
            .list => if (ok and c.queue_list(places)) {
                c.step = .queued;
            } else {
                log.info("list not read", .{});
                c.list += 1;
                c.begin_list(places);
            },
            .page => if (ok) c.read_page(places) else c.done_item(places, false),
            .pictures => c.save_article(places),
            .file => if (ok) c.keep_file(places) else c.done_item(places, false),
        }
    }

    fn address(c: *const Check) []const u8 {
        assert(c.address_len > 0);
        assert(c.address_len <= c.address_buffer.len);
        return c.address_buffer[0..c.address_len];
    }

    fn name(c: *const Check) []const u8 {
        assert(c.name_len > 0);
        assert(c.name_len <= c.name_buffer.len);
        return c.name_buffer[0..c.name_len];
    }

    /// The list fetched read, and its links not tried before queued in the working
    /// folder (`queued_links`): whether it could be.
    fn queue_list(c: *Check, places: Places) bool {
        assert(c.step == .list);
        assert(c.job == null);
        defer c.budget.reset(.give_back);
        const queued = c.queued_links(places) catch |err| {
            log.info("list not read: {s}", .{@errorName(err)});
            return false;
        };
        log.info("list {s}: {d} new", .{ c.name(), queued });
        c.item = 0;
        return true;
    }

    /// The links of the list fetched not tried before, queued: on a list's first check
    /// its newest alone, the rest noted as tried. How many it queued.
    fn queued_links(c: *Check, places: Places) !u32 {
        assert(c.step == .list);
        const alloc = c.budget.allocator();
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = try data_path(&path_buffer, places.data_dir, working_folder);
        var list_buffer: [file.own_path_bytes_max]u8 = undefined;
        const data = try file.read_whole(alloc, try path_in(&list_buffer, folder, "list"));
        const feed = try feed_mod.read(alloc, data, c.address()) orelse return error.NoList;
        c.name_from(if (feed.title.len > 0) feed.title else url.host(c.address()));
        const first = !was_tried(places.data_dir, key_of(.list, c.address()));
        var queue: std.ArrayList(u8) = .empty;
        var queued: u32 = 0;
        for (feed.items) |item| {
            const key = key_of(.link, item.address);
            if (was_tried(places.data_dir, key)) continue;
            if (first and queued == first_items) {
                note_tried(places.data_dir, key); // Past the newest: never fetched
                continue;
            }
            const fields = .{ item.address, item.file orelse "", item.title };
            try queue.print(alloc, "{s}\t{s}\t{s}\n", fields);
            queued += 1;
        }
        note_tried(places.data_dir, key_of(.list, c.address()));
        if (queue.items.len == 0) try queue.append(alloc, '\n'); // None: a file all the same
        var queue_buffer: [file.own_path_bytes_max]u8 = undefined;
        const queue_path = try path_in(&queue_buffer, folder, "queue");
        if (!file.write_small(queue_path, queue.items)) return error.NotSaved;
        assert(queued <= feed.items.len);
        return queued;
    }

    /// The list's folder named after its `title`.
    fn name_from(c: *Check, title: []const u8) void {
        var folder_name: [list_name_bytes_max]u8 = undefined;
        const named = article_download.list_folder(&folder_name, title);
        assert(named.len <= c.name_buffer.len);
        @memcpy(c.name_buffer[0..named.len], named);
        c.name_len = @intCast(named.len);
        assert(c.name_len > 0);
    }

    /// The next link queued fetched, or, with none left, the next list.
    fn next_item(c: *Check, places: Places) void {
        assert(c.step == .queued);
        assert(c.job == null);
        if (!c.read_queued(places.data_dir)) {
            c.list += 1;
            return c.begin_list(places);
        }
        if (c.file_len > 0) {
            const carried = c.file_buffer[0..c.file_len];
            c.job = article_download.fetch_file(places.data_dir, carried);
            c.step = .file;
        } else {
            c.job = article_download.fetch_page(places.data_dir, c.address());
            c.step = .page;
        }
        if (c.job == null) c.done_item(places, false);
    }

    /// Queued link number `item`, read from the queue in the working folder of
    /// `data_dir` into the check's own buffers: false past the last. A link too long for
    /// them is passed over, as none reaches that.
    fn read_queued(c: *Check, data_dir: []const u8) bool {
        assert(c.step == .queued);
        assert(data_dir.len > 0);
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = data_path(&path_buffer, data_dir, working_folder) catch return false;
        var queue_buffer: [file.own_path_bytes_max]u8 = undefined;
        const queue_path = path_in(&queue_buffer, folder, "queue") catch return false;
        const data = file.map(queue_path) catch return false;
        defer file.unmap(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        var at: u32 = 0;
        while (lines.next()) |line| : (at += 1) {
            if (at < c.item) continue;
            var fields = std.mem.splitScalar(u8, line, '\t');
            const link = fields.next() orelse return false;
            if (!url.fetchable(link)) return false; // The queue's end
            const carried = fields.next() orelse "";
            const title = fields.next() orelse "";
            if (link.len > c.address_buffer.len or carried.len > c.file_buffer.len) {
                c.item += 1; // Past what's fetched: passed over, never tried
                continue;
            }
            @memcpy(c.address_buffer[0..link.len], link);
            c.address_len = @intCast(link.len);
            @memcpy(c.file_buffer[0..carried.len], carried);
            c.file_len = @intCast(carried.len);
            const kept = @min(title.len, c.title_buffer.len);
            @memcpy(c.title_buffer[0..kept], title[0..kept]);
            c.title_len = @intCast(kept);
            return true;
        }
        return false;
    }

    /// The page fetched: its article read, kept in the budget till it's saved, and its
    /// pictures' fetch started; a page with none noted as tried.
    fn read_page(c: *Check, places: Places) void {
        assert(c.step == .page);
        assert(c.article == null);
        const alloc = c.budget.allocator();
        const read = article_download.read_article(alloc, places.data_dir, c.address()) catch {
            return c.done_item(places, false);
        };
        c.article = read orelse return c.done_item(places, true);
        c.job = article_download.fetch_pictures(places.data_dir) orelse
            return c.done_item(places, false);
        c.step = .pictures;
    }

    /// The pictures fetched: the article saved in its list's folder.
    fn save_article(c: *Check, places: Places) void {
        assert(c.step == .pictures);
        const article = c.article.?;
        var out: [file.own_path_bytes_max]u8 = undefined;
        assert(c.job == null);
        const alloc = c.budget.allocator();
        const saved = article_download.save(
            alloc,
            places.data_dir,
            places.documents,
            c.name(),
            article,
            c.address(),
            places.now_s,
            &out,
        );
        _ = saved catch |err| {
            log.info("article not saved: {s}", .{@errorName(err)});
            return c.done_item(places, false);
        };
        c.saved += 1;
        c.done_item(places, true);
    }

    /// The file fetched kept when it's a book noface opens; anything else left, and
    /// noted as tried all the same.
    fn keep_file(c: *Check, places: Places) void {
        assert(c.step == .file);
        var out: [file.own_path_bytes_max]u8 = undefined;
        const titled = c.title_len > 0;
        const title = if (titled) c.title_buffer[0..c.title_len] else url.host(c.address());
        assert(c.job == null);
        const documents = places.documents;
        const data_dir = places.data_dir;
        const kept = article_download.keep_file(data_dir, documents, c.name(), title, &out) catch
            null;
        if (kept != null) {
            c.saved += 1;
        } else {
            log.info("a list's file not kept: no book noface opens", .{});
        }
        c.done_item(places, true);
    }

    /// The link under way done with: noted as tried when its fate is known (saved, or
    /// nothing in it to save), else left for the next check; the next one queued.
    fn done_item(c: *Check, places: Places, tried: bool) void {
        assert(c.job == null);
        if (tried) note_tried(places.data_dir, key_of(.link, c.address()));
        c.article = null;
        c.budget.reset(.give_back);
        c.item += 1;
        c.step = .queued;
        assert(c.running());
    }
};

/// The list fetched (`fetch_list`) read in `alloc`: its title (its site's name where it
/// gives none), or null when what was fetched is no list noface reads.
pub fn fetched_title(
    alloc: std.mem.Allocator,
    data_dir: []const u8,
    address: []const u8,
) !?[]const u8 {
    assert(url.fetchable(address));
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try data_path(&path_buffer, data_dir, working_folder);
    var list_buffer: [file.own_path_bytes_max]u8 = undefined;
    const list_path = try path_in(&list_buffer, folder, "list");
    const data = file.read_whole(alloc, list_path) catch return null;
    const feed = try feed_mod.read(alloc, data, address) orelse return null;
    const title = if (feed.title.len > 0) feed.title else url.host(address);
    assert(title.len > 0);
    return title;
}

const list_script = "set -e\n" ++ platform.downloads.tools ++
    \\rm -rf "$1"
    \\mkdir -p "$1"
    \\fetch_most "$1/list" "$2" "$3"
    \\test -s "$1/list"
;

/// Starts fetching the list at `address` into the working folder of `data_dir`: by a
/// check, or to see that an address is a list before it's followed (`fetched_title`).
pub fn fetch_list(data_dir: []const u8, address: []const u8) ?article_download.Job {
    assert(url.fetchable(address));
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = data_path(&folder_buffer, data_dir, working_folder) catch return null;
    var address_buffer: [address_bytes_max + 1]u8 = undefined;
    const address_z = std.fmt.bufPrintSentinel(&address_buffer, "{s}", .{address}, 0) catch
        return null;
    var most_buffer: [article_download.number_bytes]u8 = undefined;
    const most = article_download.number_z(&most_buffer, feed_mod.list_bytes_max);
    const script = list_script;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", script, "list", folder, address_z, most };
    const job = article_download.started(&argv) orelse return null;
    assert(job.pid > 0);
    return job;
}

test "lists are followed and unfollowed in their file, a reader's notes kept" {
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
    try std.testing.expect(try unfollow(alloc, dir, "https://a.org/feed"));
    const left = try followed(alloc, dir);
    try std.testing.expectEqual(@as(usize, 1), left.len);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const text = try file.read_whole(alloc, try data_path(&path_buffer, dir, file_name));
    try std.testing.expect(std.mem.startsWith(u8, text, header)); // Its note stays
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

test "a list followed for the first time queues its newest links, the rest tried" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-queue");
    defer test_paths.remove_folder(dir);
    // A list as fetched into the working folder: twelve links, the first a book file
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(alloc, "<rss><channel><title>My List</title>");
    try list.appendSlice(alloc, "<item><title>A book</title><link>https://a.org/0</link>" ++
        "<enclosure url=\"https://a.org/0.epub\"/></item>");
    for (1..first_items + 2) |i| {
        try list.print(alloc, "<item><link>https://a.org/{d}</link></item>", .{i});
    }
    try list.appendSlice(alloc, "</channel></rss>");
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try data_path(&folder_buffer, dir, working_folder);
    _ = linux.mkdir(folder, 0o755);
    var list_buffer: [file.own_path_bytes_max]u8 = undefined;
    try std.testing.expect(file.write_small(try path_in(&list_buffer, folder, "list"), list.items));
    var check: Check = .{ .budget = .{ .name = "test", .child = alloc, .limit = 16 << 20 } };
    const address = "https://a.org/feed";
    @memcpy(check.address_buffer[0..address.len], address);
    check.address_len = address.len;
    check.step = .list;
    const places: Places = .{ .data_dir = dir, .documents = dir, .now_s = 0 };
    try std.testing.expectEqual(@as(u32, first_items), try check.queued_links(places));
    try std.testing.expectEqualStrings("My List", check.name());
    // The newest first, its book file with it; the two past the newest noted as tried
    check.step = .queued;
    check.item = 0;
    try std.testing.expect(check.read_queued(dir));
    const carried = check.file_buffer[0..check.file_len];
    try std.testing.expectEqualStrings("https://a.org/0.epub", carried);
    try std.testing.expectEqualStrings("A book", check.title_buffer[0..check.title_len]);
    check.item = first_items;
    try std.testing.expect(!check.read_queued(dir));
    try std.testing.expect(was_tried(dir, key_of(.link, "https://a.org/11")));
    // Checked again before any is saved: the same newest, never the two past them
    check.step = .list;
    try std.testing.expectEqual(@as(u32, first_items), try check.queued_links(places));
}
