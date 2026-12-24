//! The reading lists noface follows: web addresses of lists of links a reader saves
//! elsewhere (a read-later service's feed, a blog's, a plain list), kept one a line in
//! `reading-lists.txt` in the data folder, each with its title after a tab, written as
//! it's followed or at its first check; a reader may write it over USB too, retitle a
//! list there, and take a line out of it to follow a list no more. A list is known by
//! its key (source_lines.zig `key`), its title only shown. Each list is checked now and
//! then while Wi-Fi is on (`Check`), and each item not seen before, its book file when
//! it carries one, else its link, is written down as waiting: nothing is fetched until
//! the reader asks. Then each waiting item is saved in its list's folder in the
//! Articles folder (`Get`, article_download.zig `Link`), named after its title once and
//! kept for it by its key (source_lines.zig `Store.folder_of`), and noted as tried once
//! its try is over (`reading-lists-tried`), whatever came of it, so none is fetched
//! again.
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
const os = @import("sys/os.zig");
const article_download = @import("article_download.zig");
const feed_mod = @import("web/feed.zig");
const fetched_model = @import("model/fetched.zig");
const catalog = @import("model/catalog.zig");
const url = @import("web/url.zig");
const source_lines = @import("source_lines.zig");
const unicode = @import("text/unicode.zig");
const test_paths = @import("sys/test_paths.zig");

/// The lists followed, one address a line with the list's title after a tab, in the data
/// folder: its name says what it is to a reader who opens it over USB.
pub const lists: source_lines.Store = .{
    .name = "reading-lists.txt",
    .header = header,
    .defaults = "", // None followed until the reader follows one
    // Version 1, the first: a list's key, a tab, its folder's name
    .folders = .{ .name = "reading-lists-folders", .version = 1, .older = .read },
};
/// The links tried, one a line, each by `link_key`, and the lists checked, by theirs.
const tried_name = "reading-lists-tried";
/// Where a list is fetched into and its new links queued, in the data folder.
const working_folder = "reading-list-new";
/// The links a list followed for the first time gives: its newest, as a reader starting
/// to follow it wants the latest, never its whole past.
pub const first_items = 10;
/// How long after one check the next is due, while the library is open on Wi-Fi.
pub const check_gap_us = 30 * std.time.us_per_min;
const title_bytes_max = source_lines.title_bytes_max;
const title_kept = source_lines.title_kept;

/// What the file says to a reader who opens it, ahead of the addresses noface adds.
const header =
    \\# The reading lists noface follows: one web address a line (an RSS or Atom feed,
    \\# or a plain list of addresses), its name after a tab. Their new links wait under
    \\# Articles in the library until you get them. A line starting with # is a note.
    \\
;

/// The seed of a link's key: apart from a list's (source_lines.zig `key`), as both are
/// noted in the tried file.
const link_seed = 0;

/// A link's key in the tried file: its address's hash, written as hex.
fn link_key(address: []const u8) u64 {
    assert(address.len > 0);
    return std.hash.Wyhash.hash(link_seed, address);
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

/// Whether `key` is noted in the tried file of `data_dir`: read through, a line at a
/// time, so it takes no memory however many links were tried.
fn was_tried(data_dir: []const u8, key: u64) bool {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, tried_name) catch return false;
    const data = file.map(path) catch return false;
    defer file.unmap(data);
    var hex_buffer: [source_lines.key_hex_bytes]u8 = undefined;
    const hex = source_lines.key_hex(&hex_buffer, key);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, hex)) return true;
    }
    assert(hex.len == source_lines.key_hex_bytes);
    return false;
}

/// `key` noted in the tried file of `data_dir`.
fn note_tried(data_dir: []const u8, key: u64) void {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, tried_name) catch return;
    assert(path.len > data_dir.len);
    var hex_buffer: [source_lines.key_hex_bytes]u8 = undefined;
    // Not noted when it can't be written: the link is tried once more, at the next check
    _ = file.append_line(path, source_lines.key_hex(&hex_buffer, key));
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

/// The items found new and waiting for the reader to get them (`Get`), one a line, by
/// tabs: how many times its fetch failed in a way that may pass (a digit, `tries_max`
/// at most), what's fetched for it (its book file, else its link), its title, its
/// list's title as it was written down (which names the list's folder only where none
/// is kept for it yet, source_lines.zig `Store.folder_of`), and its list's key
/// (source_lines.zig `key`, as hex), which it's known by. An item done with, saved or
/// given up on, has its line's first byte written over with `done_mark` where it lies;
/// a line whose list is followed no more waits no more either. Pruned now and then
/// (`prune_waiting`).
const waiting_name = "reading-lists-waiting";

/// What marks a waiting line done with, written over its tries' digit.
const done_mark = '#';
/// How many times a waiting item's fetch may fail in a way that may pass before it's
/// given up on: a connection that comes back within a few gettings, never a site gone
/// for good holding the list forever.
const tries_max = 3;

comptime {
    assert(tries_max < 10); // One digit
    assert(done_mark < '0' or done_mark > '9');
}

/// A waiting item, as its line gives it: done with, or how many times tried.
const Waiting = struct {
    done: bool,
    tries: u32,
    target: []const u8,
    title: []const u8,
    list: []const u8,
    list_key: u64,
};

/// The waiting item line `line` gives: null for one done with, or that isn't one (a
/// damaged line).
fn waiting_of(line: []const u8) ?Waiting {
    const item = fields_of(line) orelse return null;
    if (item.done) return null;
    assert(item.tries <= 9); // Its one digit
    return item;
}

/// The item line `line` gives, done with or not: null for a line that isn't one (a
/// damaged line).
fn fields_of(line: []const u8) ?Waiting {
    assert(std.mem.indexOfScalar(u8, line, '\n') == null); // One line
    var fields = std.mem.splitScalar(u8, line, '\t');
    const tries_text = fields.next() orelse return null;
    if (tries_text.len != 1) return null;
    const done = tries_text[0] == done_mark;
    if (!done and !std.ascii.isDigit(tries_text[0])) return null;
    const target = fields.next() orelse return null;
    if (!url.fetchable(target)) return null;
    if (target.len > address_bytes_max) return null; // Past what's fetched
    const title = fields.next() orelse return null;
    const list = fields.next() orelse return null;
    if (list.len == 0) return null;
    const list_hex = fields.next() orelse return null;
    const list_key = std.fmt.parseInt(u64, list_hex, 16) catch return null;
    assert(target.len + title.len + list.len < line.len); // Its fields and their tabs
    return .{
        .done = done,
        .tries = if (done) 0 else tries_text[0] - '0',
        .target = target,
        .title = title,
        .list = list,
        .list_key = list_key,
    };
}

/// The most of the waiting file read: what a getting's place in it reaches (`Get`, its
/// offsets u32s).
const waiting_bytes_max: u64 = std.math.maxInt(u32);

/// The waiting file of `data_dir` mapped, for the caller to unmap: null for none, or
/// one that can't be read or is past `waiting_bytes_max`, which reads as none waiting.
fn waiting_mapped(data_dir: []const u8) ?[]const u8 {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, waiting_name) catch return null;
    if (file.size_of(path) > waiting_bytes_max) return null;
    const data = file.map(path) catch return null;
    if (data.len > waiting_bytes_max) { // Grown since its size was read
        file.unmap(data);
        return null;
    }
    assert(data.len > 0); // An empty file is never mapped
    return data;
}

/// Whether the list of key `list_key` is followed in `data_dir`: the lists' file read
/// through, a line at a time.
fn is_followed(data_dir: []const u8, list_key: u64) bool {
    assert(data_dir.len > 0);
    const followed = lists.mapped(data_dir) orelse return false;
    defer followed.done();
    return followed.line_of(list_key) != null;
}

/// How many items wait to be got in `data_dir` of the lists `of` takes, read through a
/// line at a time: those not done with, of lists still followed.
pub fn waiting_count(data_dir: []const u8, of: *const catalog.Lists) u32 {
    assert(data_dir.len > 0);
    const data = waiting_mapped(data_dir) orelse return 0;
    defer file.unmap(data);
    const followed = lists.mapped(data_dir) orelse return 0; // Following none
    defer followed.done();
    // One list followed no more has nothing waiting, whatever its lines say
    const one = of.* == .one;
    if (one and followed.line_of(of.one.key) == null) return 0;
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = waiting_of(line) orelse continue;
        if (!of.takes(item.list_key)) continue;
        if (one or followed.line_of(item.list_key) != null) count += 1;
    }
    assert(count <= data.len);
    return count;
}

/// Whether `target` is in the waiting file of `data_dir`, waiting or done with.
fn is_waiting(data_dir: []const u8, target: []const u8) bool {
    assert(url.fetchable(target));
    assert(data_dir.len > 0);
    const data = waiting_mapped(data_dir) orelse return false;
    defer file.unmap(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        _ = fields.next(); // Its tries, or its done mark
        const named = fields.next() orelse continue;
        if (std.mem.eql(u8, named, target)) return true;
    }
    return false;
}

/// Waiting line at byte `offset` of the waiting file of `data_dir` written over where
/// it lies: its tries' digit made `byte` (another try, or `done_mark`).
fn mark_waiting(data_dir: []const u8, offset: u32, byte: u8) void {
    assert(byte == done_mark or std.ascii.isDigit(byte));
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, waiting_name) catch return;
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (os.failed(rc)) return; // Left as it was: tried again at the next getting
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd); // Ignored: nothing buffered to lose
    const one = [1]u8{byte};
    // Ignored: unwritten, the item is tried again, and noted tried after its try
    _ = linux.pwrite(fd, &one, 1, @intCast(offset));
    assert(fd >= 0);
}

/// The waiting file of `data_dir` written again with the items still waiting: those
/// done with, and those of lists followed no more, left out, a line at a time through
/// a small buffer, beside it and renamed over it, or removed once none is left.
fn prune_waiting(data_dir: []const u8) void {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, waiting_name) catch return;
    const data = waiting_mapped(data_dir) orelse return;
    defer file.unmap(data);
    var write_buffer: [prune_buffer_bytes]u8 = undefined;
    var out: file.Beside = undefined;
    out.create(path, &write_buffer) catch return;
    defer out.abandon(); // Left beside, unless put in place
    // Following none, every item is of a list followed no more
    const followed = lists.mapped(data_dir) orelse source_lines.Mapped.none;
    defer followed.done();
    var kept: u32 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = waiting_of(line) orelse continue;
        if (followed.line_of(item.list_key) == null) continue;
        out.writer.write(line);
        out.writer.write("\n");
        kept += 1;
    }
    _ = out.finish() catch return;
    // Ignored: unwritten, done lines are passed over all the same
    if (kept == 0) _ = linux.unlink(path) else out.replace() catch return;
    assert(kept <= data.len);
}

/// What a pruning writes through.
const prune_buffer_bytes = 4096;

/// The line of the list of `list_key` in `data_dir` given `title` after its address,
/// where it has none (one written by hand): the list's own title, written as a check
/// notes its items, so Sources and the Articles' heading show it by the name its list
/// gives. Left as it is, to be named the next time, if it can't be written.
fn name_list(data_dir: []const u8, list_key: u64, title: []const u8) void {
    assert(title.len > 0);
    assert(title.len <= title_bytes_max);
    var line_buffer: [address_bytes_max + "\t".len + title_bytes_max]u8 = undefined;
    const line = untitled: {
        const followed = lists.mapped(data_dir) orelse return;
        defer followed.done();
        const list = followed.line_of(list_key) orelse return; // Followed no more
        if (list.title.len > 0) return; // Named already
        if (list.address.len > address_bytes_max) return; // Past any fetched
        const parts = .{ list.address, title };
        const written = std.fmt.bufPrint(&line_buffer, "{s}\t{s}", parts);
        break :untitled written catch return; // Ignored: sized for the longest of each
    };
    if (!lists.rewrite(data_dir, list_key, line)) log.info("list not named", .{});
}

/// The list of `list_key` followed no more in `data_dir`: its line taken out of the
/// lists' file, and its items waiting with it; what was got of it stays. Whether it was.
pub fn unfollow(data_dir: []const u8, list_key: u64) bool {
    assert(data_dir.len > 0);
    const done = lists.rewrite(data_dir, list_key, null);
    // Those of a list followed no more are left out, as every other done with
    prune_waiting(data_dir);
    log.info("list unfollowed: {}", .{done});
    return done;
}

/// The lists followed in `data_dir` from the `first`th on, as many as `out` holds, each
/// named by its line's title, else its site, and how many of its items wait to be got,
/// into `waiting`, and how many lists are followed
/// in all: read from disk a line at a time, so only what's shown is kept, however many
/// are followed.
pub fn sources(
    data_dir: []const u8,
    first: u32,
    out: []source_lines.Named,
    waiting: []u32,
) source_lines.Shown {
    assert(data_dir.len > 0);
    assert(waiting.len == out.len); // A count a list
    const shown = lists.page(data_dir, first, out);
    @memset(waiting, 0);
    sources_counted(data_dir, out[0..shown.filled], waiting[0..shown.filled]);
    assert(shown.filled <= out.len);
    return shown;
}

/// Each of `shown` given how many of its items wait, into `waiting`: the waiting file
/// read through a line at a time.
fn sources_counted(data_dir: []const u8, shown: []const source_lines.Named, waiting: []u32) void {
    assert(data_dir.len > 0);
    assert(waiting.len == shown.len);
    if (shown.len == 0) return;
    const data = waiting_mapped(data_dir) orelse return;
    defer file.unmap(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = waiting_of(line) orelse continue;
        for (shown, waiting) |*source, *count| {
            if (source.key == item.list_key) count.* += 1;
        }
    }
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
    /// The list's fetch, while it runs.
    job: ?article_download.Fetch = null,
    /// How many items it found new, in every list, and how many lists couldn't be read.
    found: u32 = 0,
    unread: u32 = 0,
    /// The address of the list being checked, and its title as its line keeps it.
    address_buffer: [address_bytes_max]u8 = undefined,
    address_len: u32 = 0,
    title_buffer: [title_bytes_max]u8 = undefined,
    title_len: u32 = 0,

    pub fn running(c: *const Check) bool {
        assert((c.step == .list) == (c.job != null));
        return c.step != .idle;
    }

    /// Whether the list's fetch still runs at `now_us`, within its time: a tick would
    /// read nothing.
    pub fn waiting(c: *Check, now_us: u64) bool {
        assert(c.running());
        assert(c.job != null);
        return c.job.?.waiting(now_us);
    }

    /// Starts checking the lists followed in `places`, from the first: false when none
    /// is followed, or none's fetch could start.
    pub fn start(c: *Check, places: Places) bool {
        assert(c.step == .idle);
        assert(c.job == null);
        c.list = 0;
        c.found = 0;
        c.unread = 0;
        c.begin_list(places);
        c.budget.reset(.give_back);
        return c.running();
    }

    /// The first list from number `c.list` on whose fetch starts, fetched: the check over
    /// when there's none left. The lists' file read through, mapped, a line at a time, so
    /// only the list fetched is copied, however many are followed.
    fn begin_list(c: *Check, places: Places) void {
        assert(c.job == null);
        c.step = .idle;
        const followed = lists.mapped(places.data_dir) orelse source_lines.Mapped.none;
        defer followed.done();
        var number: u32 = 0;
        var texts = std.mem.splitScalar(u8, followed.data, '\n');
        while (texts.next()) |text| {
            const list = source_lines.line_in(text) orelse continue;
            defer number += 1;
            if (number < c.list) continue; // Checked already
            c.list = number;
            if (list.address.len > c.address_buffer.len) continue; // Past any to fetch
            @memcpy(c.address_buffer[0..list.address.len], list.address);
            c.address_len = @intCast(list.address.len);
            // Cut, if written by hand
            c.title_len = @intCast(unicode.copy_cut(&c.title_buffer, list.title).len);
            const deadline_us = places.now_us + list_us_max;
            c.job = fetch_list(places.data_dir, c.address(), deadline_us) orelse continue;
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
        const result = c.job.?.tick(places.now_us) orelse return null; // Still fetching
        switch (result) {
            .done => c.note_new(places),
            .failure => c.unread += 1,
            .too_long => {
                log.info("list not read: too long", .{});
                c.unread += 1;
            },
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
            c.unread += 1;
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
        const list_key = source_lines.key(c.address());
        // Named as its line names it; a line without a title named now by the list
        const list_title = if (c.title_len > 0) c.title_buffer[0..c.title_len] else named: {
            const title = title_kept(title_of(feed, c.address()));
            name_list(data_dir, list_key, title);
            break :named title;
        };
        // Its folder kept from its first check, so its items are got into it however
        // the list is retitled before they are
        var folder_buffer: [source_lines.folder_bytes_max]u8 = undefined;
        _ = lists.folder_of(data_dir, list_key, list_title, &folder_buffer);
        const first = !was_tried(data_dir, list_key);
        // The new items chosen first, and those past a first check's newest noted as
        // tried with the list itself, so a write cut short below leaves only the chosen
        // to be written down at the next check, never an older one in their place
        var lines: std.ArrayList([]const u8) = .empty;
        var queued_keys: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for (feed.items) |item| {
            const target = item.file orelse item.address;
            if (target.len > address_bytes_max) continue; // Past what's fetched
            const key = link_key(target);
            if (was_tried(data_dir, key) or is_waiting(data_dir, target)) continue;
            if ((try queued_keys.getOrPut(alloc, key)).found_existing) continue; // Twice
            if (first and lines.items.len == first_items) {
                note_tried(data_dir, key); // Past the newest: never fetched
                continue;
            }
            const line = try std.fmt.allocPrint(alloc, "0\t{s}\t{s}\t{s}\t{x:0>16}", .{
                target,
                item.title,
                list_title,
                list_key,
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
/// at a time on the library's ticks. Once its try is over an item is done with, noted
/// as tried and marked so in the waiting file; but one whose fetch failed in a way that
/// may pass (`Failure.lasting`) waits on, its tries counted, till `tries_max`. What a
/// step reads it reads in the book's region, its `budget`, given back before the tick
/// ends; the library ticks it as it does a check, never beside one.
pub const Get = struct {
    budget: memory.Budget,
    step: enum { idle, between, link } = .idle,
    /// Where in the waiting file the next line to look at starts, and the line of the
    /// item being got, with its tries so far.
    next_offset: u32 = 0,
    line_offset: u32 = 0,
    line_tries: u32 = 0,
    /// How many were got so far, of `total`, and how many saved.
    done: u32 = 0,
    total: u32 = 0,
    /// Which lists' items it gets.
    of: catalog.Lists = .every,
    saved: u32 = 0,
    /// How the last item got that wasn't saved ended, kept from its start till the next
    /// getting's: what the library says of a getting that saved none of them.
    unsaved: ?article_download.Outcome = null,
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
    pub fn start(g: *Get, places: Places, of: *const catalog.Lists) bool {
        assert(g.step == .idle);
        prune_waiting(places.data_dir); // What earlier gettings were done with
        g.of = of.*;
        g.total = waiting_count(places.data_dir, &g.of);
        if (g.total == 0) return false;
        g.next_offset = 0;
        g.done = 0;
        g.saved = 0;
        g.unsaved = null;
        g.step = .between;
        assert(g.running());
        return true;
    }

    /// The getting stopped where it is: the item under way left waiting. How many it
    /// had saved, which the library reads in once it's in front again.
    pub fn pause(g: *Get, data_dir: []const u8) u32 {
        assert(data_dir.len > 0);
        if (g.step == .link) g.link.cancel();
        g.step = .idle;
        g.budget.reset(.give_back);
        prune_waiting(data_dir); // Through a buffer of its own: nothing in the region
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
        prune_waiting(places.data_dir);
        const saved = g.saved;
        g.saved = 0;
        return saved;
    }

    /// The next waiting item, of a list still followed, started, or, with none left,
    /// the getting over.
    fn next_item(g: *Get, places: Places) void {
        assert(g.step == .between);
        g.step = .idle; // Unless an item starts
        const data_dir = places.data_dir;
        const data = waiting_mapped(data_dir) orelse return;
        defer file.unmap(data);
        // Bounded: each line moves the offset on through the file
        while (g.next_offset < data.len) {
            const line_start = g.next_offset;
            const end = std.mem.indexOfScalarPos(u8, data, line_start, '\n') orelse data.len;
            g.next_offset = @intCast(end + 1);
            const item = waiting_of(data[line_start..end]) orelse continue;
            if (!g.of.takes(item.list_key)) continue;
            if (!is_followed(data_dir, item.list_key)) continue;
            // The list's own folder, else, for an item written down before folders were
            // kept, the one its title then names, where the list's articles are
            var name_buffer: [source_lines.folder_bytes_max]u8 = undefined;
            const name = lists.folder_of(data_dir, item.list_key, item.list, &name_buffer);
            var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
            const docs = places.documents;
            const articles = catalog.articles_folder;
            // A folder's name named again as a title is the same name
            // (source_lines.zig `kept_folder`)
            const titled = article_download.titled_folder(&folder_buffer, docs, articles, name);
            const folder = titled catch continue;
            const now_us = places.now_us;
            if (!g.link.start(data_dir, folder, item.target, item.title, now_us)) continue;
            g.line_offset = line_start;
            g.line_tries = item.tries;
            g.step = .link;
            return;
        }
        assert(!g.running());
    }

    /// The item being got a step on: once it's over, done with, or, for a failure that
    /// may pass, its try counted, and the next one started.
    fn link_ticked(g: *Get, places: Places) void {
        assert(g.step == .link);
        const alloc = g.budget.allocator();
        const outcome = g.link.tick(alloc, places.now_us, places.now_s) orelse return;
        const passing = switch (outcome) {
            .article, .book, .no_article => false,
            .not_fetched => |failure| !failure.lasting(),
            .too_long, .not_saved => true, // A site slow for now, or a drive full for now
        };
        switch (outcome) {
            .article, .book => g.saved += 1,
            .not_fetched, .no_article, .too_long, .not_saved => g.unsaved = outcome,
        }
        const tries = g.line_tries + 1;
        const data_dir = places.data_dir;
        if (passing and tries < tries_max) {
            mark_waiting(data_dir, g.line_offset, @intCast('0' + tries)); // Waits on
        } else {
            note_tried(data_dir, link_key(g.link.to.address()));
            mark_waiting(data_dir, g.line_offset, done_mark);
        }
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
    const list_path = try path_in(&list_buffer, folder, fetched_model.fetched_name);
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
pub fn title_of(feed: feed_mod.Feed, address: []const u8) []const u8 {
    const title = if (feed.title.len > 0) feed.title else url.host(address);
    assert(title.len > 0);
    return title;
}

/// Starts fetching the list at `address` into the working folder of `data_dir`, given up
/// on at `deadline_us`: by a check, or to see that an address is a list before it's
/// followed (`fetched_list`).
pub fn fetch_list(
    data_dir: []const u8,
    address: []const u8,
    deadline_us: u64,
) ?article_download.Fetch {
    assert(url.fetchable(address));
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = data_path(&folder_buffer, data_dir, working_folder) catch return null;
    const most = feed_mod.list_bytes_max;
    const started = article_download.fetch(folder, address, most, deadline_us) orelse
        return null;
    assert(started.deadline_us == deadline_us);
    return started;
}

test "lists are followed in their file, once each, a reader's notes kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-lists");
    defer test_paths.remove_folder(dir);
    var both: [2]source_lines.Named = undefined;
    try std.testing.expectEqual(@as(u32, 0), lists.page(dir, 0, &both).count);
    try std.testing.expect(try lists.add(alloc, dir, "https://a.org/feed", "A"));
    try std.testing.expect(try lists.add(alloc, dir, "https://b.org/rss", "B's news"));
    try std.testing.expect(try lists.add(alloc, dir, "https://a.org/feed", "Again")); // Once
    const shown = lists.page(dir, 0, &both);
    try std.testing.expectEqual(source_lines.Shown{ .filled = 2, .count = 2 }, shown);
    try std.testing.expectEqual(source_lines.key("https://b.org/rss"), both[1].key);
    try std.testing.expectEqualStrings("B's news", both[1].name());
    try std.testing.expectEqualStrings("A", both[0].name()); // Kept as first followed
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const text = try file.read_whole(alloc, try data_path(&path_buffer, dir, lists.name));
    try std.testing.expect(std.mem.startsWith(u8, text, header)); // Its note first
}

test "a link is noted as tried once, and found so after" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-tried");
    defer test_paths.remove_folder(dir);
    const one = link_key("https://a.org/1");
    const two = link_key("https://a.org/2");
    try std.testing.expect(!was_tried(dir, one));
    note_tried(dir, one);
    try std.testing.expect(was_tried(dir, one));
    try std.testing.expect(!was_tried(dir, two));
    try std.testing.expect(source_lines.key("https://a.org/1") != one); // A list's apart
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
    try test_fetched(dir, list.items);
    var check: Check = .{ .budget = .{ .name = "test", .child = alloc, .limit = 16 << 20 } };
    const address = "https://a.org/feed";
    // Followed before titles were kept: a note, then its line, its address alone
    var lists_buffer: [file.own_path_bytes_max]u8 = undefined;
    const lists_path = try data_path(&lists_buffer, dir, lists.name);
    try std.testing.expect(file.write_small(lists_path, "# Mine\nhttps://a.org/feed\n"));
    test_checking(&check, address, "");
    const places: Places = .{ .data_dir = dir, .documents = dir, .now_us = 0, .now_s = 0 };
    try std.testing.expectEqual(@as(u32, first_items), try check.waiting_items(places));
    // Named now by the list, the note kept
    const named = try file.read_whole(alloc, lists_path);
    try std.testing.expectEqualStrings("# Mine\nhttps://a.org/feed\tMy List\n", named);
    try std.testing.expectEqual(@as(u32, first_items), waiting_count(dir, &.every));
    // The book file in its item's place, with its list; the link listed twice once
    var waiting_buffer: [file.own_path_bytes_max]u8 = undefined;
    const waiting_path = try data_path(&waiting_buffer, dir, waiting_name);
    const waiting = try file.read_whole(alloc, waiting_path);
    const book_line = "0\thttps://a.org/0.epub\tA book\tMy List\t";
    try std.testing.expect(std.mem.startsWith(u8, waiting, book_line));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, waiting, "\thttps://a.org/1\t"));
    // The two past the newest noted as tried, and the list as checked once
    try std.testing.expect(was_tried(dir, link_key("https://a.org/11")));
    try std.testing.expect(was_tried(dir, source_lines.key(address)));
    // Checked again: nothing new, as the newest wait already
    try std.testing.expectEqual(@as(u32, 0), try check.waiting_items(places));
    // One tried once, waiting on; one done with: no longer waiting, and pruned
    mark_waiting(dir, 0, '1');
    try std.testing.expectEqual(@as(u32, first_items), waiting_count(dir, &.every));
    mark_waiting(dir, 0, done_mark);
    try std.testing.expectEqual(@as(u32, first_items - 1), waiting_count(dir, &.every));
    prune_waiting(dir);
    const pruned = try file.read_whole(alloc, waiting_path);
    try std.testing.expect(std.mem.indexOf(u8, pruned, "0.epub") == null);
    // Its list followed no more: nothing of it waits
    try std.testing.expect(file.write_small(lists_path, "\n"));
    try std.testing.expectEqual(@as(u32, 0), waiting_count(dir, &.every));
}

test "a list checked names its items by the title it was followed as" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-titled");
    defer test_paths.remove_folder(dir);
    try test_fetched(dir, "<rss><channel><title>Renamed</title>" ++
        "<item><link>https://a.org/1</link></item></channel></rss>");
    const address = "https://a.org/feed";
    try std.testing.expect(try lists.add(alloc, dir, address, "As followed"));
    var check: Check = .{ .budget = .{ .name = "test", .child = alloc, .limit = 16 << 20 } };
    const places: Places = .{ .data_dir = dir, .documents = dir, .now_us = 0, .now_s = 0 };
    // Its line read as a check begins it, its fetch stood in for by the file above
    const followed = lists.mapped(dir).?;
    defer followed.done();
    const line = followed.line_of(source_lines.key(address)).?;
    try std.testing.expectEqualStrings("As followed", line.title);
    test_checking(&check, address, line.title);
    try std.testing.expectEqual(@as(u32, 1), try check.waiting_items(places));
    // Its folder named after its line's title, not its list's own
    var name_buffer: [source_lines.folder_bytes_max]u8 = undefined;
    const key = source_lines.key(address);
    const folder = lists.folder_of(dir, key, "Other", &name_buffer);
    try std.testing.expectEqualStrings("As followed", folder);
    var waiting_buffer: [file.own_path_bytes_max]u8 = undefined;
    const waiting = try file.read_whole(alloc, try data_path(&waiting_buffer, dir, waiting_name));
    try std.testing.expect(std.mem.indexOf(u8, waiting, "\tAs followed\t") != null);
    try std.testing.expect(std.mem.indexOf(u8, waiting, "Renamed") == null);
}

test "Sources reads a page of the lists followed, each named and counted, and one stops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-sources");
    defer test_paths.remove_folder(dir);
    var lists_buffer: [file.own_path_bytes_max]u8 = undefined;
    const lists_path = try data_path(&lists_buffer, dir, lists.name);
    // Titled; untitled with items waiting; untitled alone: each untitled named by its site
    const written = "# Mine\nhttps://a.org/feed\tA's\nhttps://b.org/rss\nhttps://c.org/atom\n";
    try std.testing.expect(file.write_small(lists_path, written));
    var waiting_buffer: [file.own_path_bytes_max]u8 = undefined;
    const waiting_path = try data_path(&waiting_buffer, dir, waiting_name);
    var waiting: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "0", "1", "#" }, 0..) |mark, i| {
        try waiting.print(alloc, "{s}\thttps://b.org/{d}\tPost\tB news\t{x:0>16}\n", .{
            mark, i, source_lines.key("https://b.org/rss"),
        });
    }
    try std.testing.expect(file.write_small(waiting_path, waiting.items));
    var out: [2]source_lines.Named = undefined;
    var counts: [2]u32 = undefined;
    const Shown = source_lines.Shown;
    const first = sources(dir, 0, &out, &counts);
    try std.testing.expectEqual(Shown{ .filled = 2, .count = 3 }, first);
    try std.testing.expectEqualStrings("A's", out[0].name());
    try std.testing.expectEqualStrings("b.org", out[1].name());
    try std.testing.expectEqual(@as(u32, 2), counts[1]); // Not the one done with
    // Counted for one list alone, or every list
    const b_key = source_lines.key("https://b.org/rss");
    const b_alone: catalog.Lists = .{ .one = .of(b_key, "b.org", "b.org") };
    try std.testing.expectEqual(@as(u32, 2), waiting_count(dir, &b_alone));
    const a_key = source_lines.key("https://a.org/feed");
    const a_alone: catalog.Lists = .{ .one = .of(a_key, "A's", "A's") };
    try std.testing.expectEqual(@as(u32, 0), waiting_count(dir, &a_alone));
    try std.testing.expectEqual(@as(u32, 2), waiting_count(dir, &.every));
    const second = sources(dir, 2, &out, &counts);
    try std.testing.expectEqual(Shown{ .filled = 1, .count = 3 }, second);
    try std.testing.expectEqualStrings("c.org", out[0].name());
    // B followed no more: its line and its items go, the note and the rest stay
    try std.testing.expect(unfollow(dir, source_lines.key("https://b.org/rss")));
    const left = try file.read_whole(alloc, lists_path);
    const kept = "# Mine\nhttps://a.org/feed\tA's\nhttps://c.org/atom\n";
    try std.testing.expectEqualStrings(kept, left);
    try std.testing.expectEqual(@as(u32, 0), waiting_count(dir, &.every));
    try std.testing.expectEqual(@as(u32, 2), sources(dir, 0, &out, &counts).count);
}

test "an untitled line is named once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-named");
    defer test_paths.remove_folder(dir);
    var lists_buffer: [file.own_path_bytes_max]u8 = undefined;
    const lists_path = try data_path(&lists_buffer, dir, lists.name);
    try std.testing.expect(file.write_small(lists_path, "https://a.org/feed\n"));
    const key = source_lines.key("https://a.org/feed");
    name_list(dir, key, "X Weekly");
    name_list(dir, key, "Renamed"); // Named already: kept
    const named = try file.read_whole(arena.allocator(), lists_path);
    try std.testing.expectEqualStrings("https://a.org/feed\tX Weekly\n", named);
}

test "a list titled in Latin-1 keeps one folder, its one-list view showing its articles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-latin1");
    defer test_paths.remove_folder(dir);
    // An ISO-8859-1 feed, its title "Café?": whether read as its bytes or as the text
    // its encoding says, its folder is named once (saved_name.zig `of`)
    try test_fetched(dir, "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?>" ++
        "<rss><channel><title>Caf\xe9?</title>" ++
        "<item><link>https://a.org/1</link></item></channel></rss>");
    const address = "https://a.org/feed";
    const key = source_lines.key(address);
    var lists_buffer: [file.own_path_bytes_max]u8 = undefined;
    const lists_path = try data_path(&lists_buffer, dir, lists.name);
    try std.testing.expect(file.write_small(lists_path, "https://a.org/feed\n"));
    var check: Check = .{ .budget = .{ .name = "test", .child = alloc, .limit = 16 << 20 } };
    const places: Places = .{ .data_dir = dir, .documents = dir, .now_us = 0, .now_s = 0 };
    test_checking(&check, address, "");
    try std.testing.expectEqual(@as(u32, 1), try check.waiting_items(places));
    // Its folder asked for again, as each getting and each tap on Sources asks
    var name_buffer: [source_lines.folder_bytes_max]u8 = undefined;
    const followed = lists.mapped(dir).?;
    defer followed.done();
    const title = followed.line_of(key).?.title;
    const kept = lists.folder_of(dir, key, title, &name_buffer);
    // Its articles got into the folder a getting makes of it (`Get.next_item`), and
    // its one-list view, as Sources makes it, shows them
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const articles = catalog.articles_folder;
    const got_in = try article_download.titled_folder(&folder_buffer, "/d", articles, kept);
    var article_buffer: [file.own_path_bytes_max]u8 = undefined;
    const article = try std.fmt.bufPrint(&article_buffer, "{s}/1.epub", .{got_in});
    const shown: catalog.Lists = .{ .one = .of(key, title, kept) };
    const seen = shown.have_article(article, "/d");
    _ = lists.folder_of(dir, key, title, &name_buffer);
    var folders_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folders_path = try data_path(&folders_buffer, dir, lists.folders.name);
    const folders = try file.read_whole(alloc, folders_path);
    var hex_buffer: [source_lines.key_hex_bytes]u8 = undefined;
    const hex = source_lines.key_hex(&hex_buffer, key);
    const times_kept = std.mem.count(u8, folders, hex);
    try std.testing.expect(seen);
    try std.testing.expectEqual(@as(usize, 1), times_kept); // Kept once
}

test "a feed a page names with a space in its address is followed at that address" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-spaced");
    defer test_paths.remove_folder(dir);
    // As list_follow.zig finds it: the page's head names its feed (`feed.linked`)
    const page = "<html><head><link rel=\"alternate\" type=\"application/rss+xml\" " ++
        "href=\"/my feed.xml\"></head><body></body></html>";
    const found = (try feed_mod.linked(alloc, page, "https://a.org/")).?;
    try std.testing.expect(try lists.add(alloc, dir, found, "Mine"));
    // Followed twice, as the reader may: still one line
    try std.testing.expect(try lists.add(alloc, dir, found, "Mine"));
    var out: [1]source_lines.Named = undefined;
    try std.testing.expectEqual(@as(u32, 1), lists.page(dir, 0, &out).count);
    const followed = lists.mapped(dir).?;
    defer followed.done();
    const line = followed.line_of(source_lines.key(found)).?;
    try std.testing.expectEqualStrings(found, line.address);
    try std.testing.expectEqualStrings("Mine", line.title);
}

test "lists far past a few hundred kilobytes are all followed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-many");
    defer test_paths.remove_folder(dir);
    // A reader following many lists: past the 256 KB the lists' file was once read to
    const old_most = 256 << 10;
    var text: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    while (text.items.len <= old_most) : (count += 1) {
        try text.print(alloc, "https://site{d}.example.org/feed.xml\tA site's list\n", .{count});
    }
    var lists_buffer: [file.own_path_bytes_max]u8 = undefined;
    const lists_path = try data_path(&lists_buffer, dir, lists.name);
    try std.testing.expect(file.write_small(lists_path, text.items));
    var out: [1]source_lines.Named = undefined;
    var counts: [1]u32 = undefined;
    try std.testing.expectEqual(count, sources(dir, 0, &out, &counts).count);
    const first = source_lines.key("https://site0.example.org/feed.xml");
    try std.testing.expect(is_followed(dir, first));
}

test "a list's line written by a Windows editor, a byte order mark first, is followed" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-bom");
    defer test_paths.remove_folder(dir);
    var lists_buffer: [file.own_path_bytes_max]u8 = undefined;
    const lists_path = try data_path(&lists_buffer, dir, lists.name);
    try std.testing.expect(file.write_small(lists_path, "\xef\xbb\xbfhttps://a.org/feed\tA\r\n"));
    var out: [1]source_lines.Named = undefined;
    try std.testing.expectEqual(@as(u32, 1), lists.page(dir, 0, &out).count);
    try std.testing.expect(is_followed(dir, source_lines.key("https://a.org/feed")));
}

/// `list` written as a check's fetch of it would leave it, in the working folder of `dir`.
fn test_fetched(dir: []const u8, list: []const u8) !void {
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try data_path(&folder_buffer, dir, working_folder);
    _ = linux.mkdir(folder, 0o755); // Ignored: there already from the last
    var list_buffer: [file.own_path_bytes_max]u8 = undefined;
    const fetched = try path_in(&list_buffer, folder, fetched_model.fetched_name);
    try std.testing.expect(file.write_small(fetched, list));
}

/// `check` checking the list at `address`, titled `title` as a check begins it.
fn test_checking(check: *Check, address: []const u8, title: []const u8) void {
    @memcpy(check.address_buffer[0..address.len], address);
    check.address_len = @intCast(address.len);
    @memcpy(check.title_buffer[0..title.len], title);
    check.title_len = @intCast(title.len);
    check.step = .list;
}

test "a list retitled by hand keeps its first folder, its filter showing all its articles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-retitled");
    defer test_paths.remove_folder(dir);
    var lists_buffer: [file.own_path_bytes_max]u8 = undefined;
    const lists_path = try data_path(&lists_buffer, dir, lists.name);
    const address = "https://a.org/feed";
    const key = source_lines.key(address);
    var check: Check = .{ .budget = .{ .name = "test", .child = alloc, .limit = 16 << 20 } };
    const places: Places = .{ .data_dir = dir, .documents = dir, .now_us = 0, .now_s = 0 };
    // Checked as first titled: its folder named after that title
    try std.testing.expect(file.write_small(lists_path, "https://a.org/feed\tFirst\n"));
    try test_fetched(dir, "<rss><channel><item><link>https://a.org/1</link></item>" ++
        "</channel></rss>");
    test_checking(&check, address, "First");
    try std.testing.expectEqual(@as(u32, 1), try check.waiting_items(places));
    // Retitled over USB, then checked again with a post new since
    try std.testing.expect(file.write_small(lists_path, "https://a.org/feed\tRetitled\n"));
    try test_fetched(dir, "<rss><channel><item><link>https://a.org/1</link></item>" ++
        "<item><link>https://a.org/2</link></item></channel></rss>");
    test_checking(&check, address, "Retitled");
    try std.testing.expectEqual(@as(u32, 1), try check.waiting_items(places));
    // Each post got into the first folder, whichever title it was written down with
    const data = waiting_mapped(dir).?;
    defer file.unmap(data);
    var got: u32 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = waiting_of(line) orelse continue;
        var name_buffer: [source_lines.folder_bytes_max]u8 = undefined;
        const name = lists.folder_of(dir, item.list_key, item.list, &name_buffer);
        try std.testing.expectEqualStrings("First", name);
        got += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), got);
    // Chosen on Sources by its title now: its filter shows the articles of both checks
    var name_buffer: [source_lines.folder_bytes_max]u8 = undefined;
    const folder = lists.folder_of(dir, key, "Retitled", &name_buffer);
    const shown: catalog.Lists = .{ .one = .of(key, "Retitled", folder) };
    const docs = "/d";
    try std.testing.expect(shown.have_article("/d/Articles/First/1.epub", docs));
    try std.testing.expect(shown.have_article("/d/Articles/First/2.epub", docs));
    try std.testing.expect(!shown.have_article("/d/Articles/Retitled/2.epub", docs));
    try std.testing.expectEqual(@as(u32, 2), waiting_count(dir, &shown));
}
