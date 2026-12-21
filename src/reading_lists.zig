//! The reading lists noface follows: web addresses of lists of links a reader saves
//! elsewhere (a read-later service's feed, a blog's, a plain list), kept one a line in
//! `reading-lists.txt` in the data folder, each with its title after a tab, written as
//! it's followed or at its first check, which names its folder; a reader may write it over USB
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
const os = @import("sys/os.zig");
const article_download = @import("article_download.zig");
const feed_mod = @import("web/feed.zig");
const fetched_model = @import("model/fetched.zig");
const url = @import("web/url.zig");
const unicode = @import("text/unicode.zig");
const test_paths = @import("sys/test_paths.zig");

/// The lists followed, one address a line with the list's title after a tab, in the data
/// folder: its name says what it is to a reader who opens it over USB.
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
/// The most of a list's title kept on its line, cut on a character: a card's line.
pub const title_bytes_max = 160;

/// What the file says to a reader who opens it, ahead of the addresses noface adds.
const header =
    \\# The reading lists noface follows: one web address a line (an RSS or Atom feed,
    \\# or a plain list of addresses), its name after a tab. Their new links wait under
    \\# Articles in the library until you get them. A line starting with # is a note.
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

/// A list followed, as its line gives it: its address, and its title, empty on a line
/// written before titles were kept or by hand without one.
pub const Line = struct { address: []const u8, title: []const u8 };

/// The lists followed, in the order the file lists them, read into `alloc`: none for no
/// file.
pub fn followed(alloc: std.mem.Allocator, data_dir: []const u8) ![]const Line {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try data_path(&path_buffer, data_dir, file_name);
    if (file.size_of(path) > lists_bytes_max) return error.TooLarge;
    const data = file.read_whole(alloc, path) catch return &.{};
    var lists: std.ArrayList(Line) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        try lists.append(alloc, followed_line(line) orelse continue);
    }
    assert(lists.items.len <= data.len);
    return lists.items;
}

/// The list a line of the lists' file follows: its address (`followed_address`), and
/// the title after the tab that follows it, trimmed, or empty for none.
fn followed_line(line: []const u8) ?Line {
    const address = followed_address(line) orelse return null;
    // The address is a slice of the line: what follows it is the rest
    const address_end = @intFromPtr(address.ptr) - @intFromPtr(line.ptr) + address.len;
    assert(address_end <= line.len);
    const rest = line[address_end..];
    const tabbed = std.mem.startsWith(u8, rest, "\t");
    // To the next tab, if there's one: the title is a field of the waiting lines too
    const after = if (tabbed) rest[1..] else "";
    const field = after[0 .. std.mem.indexOfScalar(u8, after, '\t') orelse after.len];
    const title = std.mem.trim(u8, field, " \r");
    assert(title.len < line.len);
    return .{ .address = address, .title = title };
}

/// `title` cut on a character to `title_bytes_max`, as a line keeps it.
pub fn title_kept(title: []const u8) []const u8 {
    const fits: u32 = @intCast(@min(title.len, title_bytes_max));
    const length = unicode.start_at_or_before(title, fits); // Never half a character
    const kept = title[0..length];
    assert(kept.len <= title_bytes_max);
    return kept;
}

/// The address a line of the lists' file follows: its first word, when that's one
/// noface fetches; null for a blank line, a note (`#`), or anything else.
fn followed_address(line: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeAny(u8, line, " \t\r");
    const address = words.next() orelse return null;
    if (address[0] == '#') return null;
    if (!url.fetchable(address)) return null;
    assert(address.len <= line.len);
    return address;
}

/// `address` followed, as `title`: added to the file, which is made with its note if it
/// isn't there. Whether it's followed now (it may have been already, kept as it was).
pub fn follow(
    scratch: std.mem.Allocator,
    data_dir: []const u8,
    address: []const u8,
    title: []const u8,
) !bool {
    assert(url.fetchable(address));
    assert(title.len > 0);
    assert(title.len <= title_bytes_max);
    // One line, its fields apart
    assert(std.mem.indexOfAny(u8, title, "\t\n") == null);
    for (try followed(scratch, data_dir)) |already| {
        if (std.mem.eql(u8, already.address, address)) return true;
    }
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try data_path(&path_buffer, data_dir, file_name);
    if (!file.exists(path) and !file.write_small(path, header)) return false;
    const line = try std.fmt.allocPrint(scratch, "{s}\t{s}", .{ address, title });
    const added = file.append_line(path, line);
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

/// The items found new and waiting for the reader to get them (`Get`), one a line, by
/// tabs: how many times its fetch failed in a way that may pass (a digit, `tries_max`
/// at most), what's fetched for it (its book file, else its link), its title, its
/// list's title, and its list's key (`key_of`, as hex). An item done with, saved or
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

/// The lists' file of `data_dir`, mapped, for the caller to unmap: null for none, or one
/// past `lists_bytes_max`, which noface reads as following nothing.
fn lists_mapped(data_dir: []const u8) ?[]const u8 {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, file_name) catch return null;
    if (file.size_of(path) > lists_bytes_max) return null;
    const data = file.map(path) catch return null;
    assert(data.len <= lists_bytes_max);
    return data;
}

/// Whether the list of key `list_key` is followed in `data_dir`: the lists' file read
/// through, a line at a time.
fn is_followed(data_dir: []const u8, list_key: u64) bool {
    assert(data_dir.len > 0);
    const lists = lists_mapped(data_dir) orelse return false;
    defer file.unmap(lists);
    return followed_in(lists, list_key);
}

/// Whether the lists' file `lists`, mapped, follows the list of key `list_key`: for a
/// pass over the waiting items, which maps the lists' file once for all of them.
fn followed_in(lists: []const u8, list_key: u64) bool {
    var lines = std.mem.splitScalar(u8, lists, '\n');
    while (lines.next()) |line| {
        const address = followed_address(line) orelse continue;
        if (key_of(.list, address) == list_key) return true;
    }
    assert(lists.len <= lists_bytes_max);
    return false;
}

/// Which lists' items a count or a getting takes: every list's, or one's, by its key.
pub const Of = union(enum) {
    every,
    one: u64,

    fn takes(of: Of, list_key: u64) bool {
        return switch (of) {
            .every => true,
            .one => |key| key == list_key,
        };
    }
};

/// How many items wait to be got in `data_dir` of the lists `of` takes, read through a
/// line at a time: those not done with, of lists still followed.
pub fn waiting_count(data_dir: []const u8, of: Of) u32 {
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, waiting_name) catch return 0;
    const data = file.map(path) catch return 0;
    defer file.unmap(data);
    const lists = lists_mapped(data_dir) orelse return 0; // Following none
    defer file.unmap(lists);
    // One list followed no more has nothing waiting, whatever its lines say
    if (of == .one and !followed_in(lists, of.one)) return 0;
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = waiting_of(line) orelse continue;
        if (!of.takes(item.list_key)) continue;
        if (of == .one or followed_in(lists, item.list_key)) count += 1;
    }
    assert(count <= data.len);
    return count;
}

/// Whether `target` is in the waiting file of `data_dir`, waiting or done with.
fn is_waiting(data_dir: []const u8, target: []const u8) bool {
    assert(url.fetchable(target));
    assert(data_dir.len > 0);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, waiting_name) catch return false;
    const data = file.map(path) catch return false;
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
    const data = file.map(path) catch return;
    defer file.unmap(data);
    var write_buffer: [prune_buffer_bytes]u8 = undefined;
    var out: file.Beside = undefined;
    out.create(path, &write_buffer) catch return;
    defer out.abandon(); // Left beside, unless put in place
    // Following none, every item is of a list followed no more
    const lists = lists_mapped(data_dir) orelse "";
    defer if (lists.len > 0) file.unmap(lists);
    var kept: u32 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = waiting_of(line) orelse continue;
        if (!followed_in(lists, item.list_key)) continue;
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

/// The lists' file of `data_dir` written again with each line following the list of
/// `list_key` written as `with` instead, or left out for none: every other line, a
/// reader's notes and the file's own among them, kept byte for byte. A line at a time
/// through a small buffer, beside it and renamed over it; left as it was if that fails.
/// Whether it was written.
fn rewrite_lists(data_dir: []const u8, list_key: u64, with: ?[]const u8) bool {
    assert(data_dir.len > 0);
    if (with) |line| assert(std.mem.indexOfScalar(u8, line, '\n') == null); // One line
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, file_name) catch return false;
    const data = lists_mapped(data_dir) orelse return false;
    defer file.unmap(data);
    var write_buffer: [prune_buffer_bytes]u8 = undefined;
    var out: file.Beside = undefined;
    out.create(path, &write_buffer) catch return false;
    defer out.abandon(); // Left beside, unless put in place
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        // The file's last line, after its last newline, is empty: none added after it
        if (lines.peek() == null and line.len == 0) break;
        const list = followed_line(line);
        const its = if (list) |l| key_of(.list, l.address) == list_key else false;
        const written = if (its) with orelse continue else line;
        out.writer.write(written);
        out.writer.write("\n");
    }
    _ = out.finish() catch return false;
    out.replace() catch return false;
    return true;
}

/// The line of the list of `list_key` in `data_dir` given `title` after its address,
/// where it has none: the title its articles' folder is named by, written as a check
/// notes its items or a getting saves one, so Sources finds them by it. Left as it is,
/// to be named the next time, if it can't be written.
fn name_list(data_dir: []const u8, list_key: u64, title: []const u8) void {
    assert(title.len > 0);
    assert(title.len <= title_bytes_max);
    var line_buffer: [address_bytes_max + "\t".len + title_bytes_max]u8 = undefined;
    const line = untitled: {
        const data = lists_mapped(data_dir) orelse return;
        defer file.unmap(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |text| {
            const list = followed_line(text) orelse continue;
            if (key_of(.list, list.address) != list_key) continue;
            if (list.title.len > 0) return; // Named already
            if (list.address.len > address_bytes_max) return; // Past any fetched
            const parts = .{ list.address, title };
            const written = std.fmt.bufPrint(&line_buffer, "{s}\t{s}", parts);
            break :untitled written catch return; // Ignored: sized for the longest of each
        }
        return; // Followed no more
    };
    if (!rewrite_lists(data_dir, list_key, line)) log.info("list not named", .{});
}

/// The list of `list_key` followed no more in `data_dir`: its line taken out of the
/// lists' file, and its items waiting with it; what was got of it stays. Whether it was.
pub fn unfollow(data_dir: []const u8, list_key: u64) bool {
    assert(data_dir.len > 0);
    const done = rewrite_lists(data_dir, list_key, null);
    // Those of a list followed no more are left out, as every other done with
    prune_waiting(data_dir);
    log.info("list unfollowed: {}", .{done});
    return done;
}

/// A list followed as the Sources page shows it: its key, its name, by what named it
/// (the title on its line, else the list its waiting items name, else its site), and
/// how many of its items wait to be got.
pub const Source = struct {
    key: u64,
    name_buffer: [title_bytes_max]u8 = undefined,
    name_len: u32 = 0,
    named_by: enum { line, list, site } = .site,
    waiting: u32 = 0,

    pub fn name(s: *const Source) []const u8 {
        assert(s.name_len > 0);
        assert(s.name_len <= s.name_buffer.len);
        return s.name_buffer[0..s.name_len];
    }

    fn named(s: *Source, text: []const u8) void {
        assert(text.len > 0);
        s.name_len = @intCast(unicode.copy_cut(&s.name_buffer, text).len);
        assert(s.name_len > 0); // A first character fits
    }
};

/// A page of the lists followed: how many it holds, of how many followed in all.
pub const Shown = struct { filled: u32, count: u32 };

/// The lists followed in `data_dir` from the `first`th on, as many as `out` holds, each
/// with how many of its items wait, and how many lists are followed in all: read from
/// disk a line at a time, so only what's shown is kept, however many are followed.
pub fn sources(data_dir: []const u8, first: u32, out: []Source) Shown {
    assert(data_dir.len > 0);
    const shown = sources_listed(data_dir, first, out);
    sources_counted(data_dir, out[0..shown.filled]);
    assert(shown.filled <= out.len);
    return shown;
}

/// The lists from the `first`th on, into `out`, named by their lines, and the count.
fn sources_listed(data_dir: []const u8, first: u32, out: []Source) Shown {
    const data = lists_mapped(data_dir) orelse return .{ .filled = 0, .count = 0 };
    defer file.unmap(data);
    var count: u32 = 0;
    var filled: u32 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const list = followed_line(line) orelse continue;
        defer count += 1;
        if (count < first or filled == out.len) continue;
        const source = &out[filled];
        source.* = .{ .key = key_of(.list, list.address) };
        const by_line = list.title.len > 0;
        source.named(if (by_line) list.title else url.host(list.address));
        if (by_line) source.named_by = .line;
        filled += 1;
    }
    assert(filled <= count -| first);
    return .{ .filled = filled, .count = count };
}

/// Each of `shown` given how many of its items wait, and, named by its site alone, the
/// name its items give their list: the waiting file read through a line at a time.
fn sources_counted(data_dir: []const u8, shown: []Source) void {
    assert(data_dir.len > 0);
    if (shown.len == 0) return;
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = data_path(&path_buffer, data_dir, waiting_name) catch return;
    const data = file.map(path) catch return;
    defer file.unmap(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const item = fields_of(line) orelse continue;
        for (shown) |*source| {
            if (source.key != item.list_key) continue;
            if (!item.done) source.waiting += 1;
            if (source.named_by == .site) {
                source.named(item.list);
                source.named_by = .list;
            }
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
    /// The list's fetch, while it runs, and when it's given up on.
    job: ?article_download.Job = null,
    deadline_us: u64 = 0,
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
        return now_us < c.deadline_us and c.job.?.done() == null;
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
    /// when there's none left.
    fn begin_list(c: *Check, places: Places) void {
        assert(c.job == null);
        c.step = .idle;
        const lists = followed(c.budget.allocator(), places.data_dir) catch &.{};
        while (c.list < lists.len) : (c.list += 1) {
            const list_address = lists[c.list].address;
            if (list_address.len > c.address_buffer.len) continue; // Past any to fetch
            @memcpy(c.address_buffer[0..list_address.len], list_address);
            c.address_len = @intCast(list_address.len);
            // Cut, if written by hand
            c.title_len = @intCast(unicode.copy_cut(&c.title_buffer, lists[c.list].title).len);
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
            c.unread += 1;
        } else {
            const code = c.job.?.done() orelse return null; // Still fetching
            if (code == 0) c.note_new(places) else c.unread += 1;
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
        const list_key = key_of(.list, c.address());
        // Named as it was followed, the folder its articles go to the one its filter
        // shows; a line without one named now by the list, for the next check too
        const list_title = if (c.title_len > 0) c.title_buffer[0..c.title_len] else named: {
            const title = title_kept(title_of(feed, c.address()));
            name_list(data_dir, list_key, title);
            break :named title;
        };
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
    of: Of = .every,
    /// The list whose line was last named as its items are got (`name_list`): items of
    /// one list run in a row, so its line is looked at once for them all.
    named_key: ?u64 = null,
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
    pub fn start(g: *Get, places: Places, of: Of) bool {
        assert(g.step == .idle);
        prune_waiting(places.data_dir); // What earlier gettings were done with
        g.of = of;
        g.named_key = null;
        g.total = waiting_count(places.data_dir, of);
        if (g.total == 0) return false;
        g.next_offset = 0;
        g.done = 0;
        g.saved = 0;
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
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const path = data_path(&path_buffer, places.data_dir, waiting_name) catch return;
        const data = file.map(path) catch return;
        defer file.unmap(data);
        if (data.len > std.math.maxInt(u32)) return; // Past any a drive's file mapped holds
        // Bounded: each line moves the offset on through the file
        while (g.next_offset < data.len) {
            const line_start = g.next_offset;
            const end = std.mem.indexOfScalarPos(u8, data, line_start, '\n') orelse data.len;
            g.next_offset = @intCast(end + 1);
            const item = waiting_of(data[line_start..end]) orelse continue;
            if (!g.of.takes(item.list_key)) continue;
            if (!is_followed(places.data_dir, item.list_key)) continue;
            var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
            const docs = places.documents;
            const folder = article_download.list_path(&folder_buffer, docs, item.list) catch
                continue;
            const data_dir = places.data_dir;
            // Named, if it isn't, as its folder is: Sources then finds its articles by it
            const list_title = title_kept(item.list);
            if (g.named_key != item.list_key) name_list(data_dir, item.list_key, list_title);
            g.named_key = item.list_key;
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
            .not_fetched, .no_article, .too_long, .not_saved => {},
        }
        const tries = g.line_tries + 1;
        const data_dir = places.data_dir;
        if (passing and tries < tries_max) {
            mark_waiting(data_dir, g.line_offset, @intCast('0' + tries)); // Waits on
        } else {
            note_tried(data_dir, key_of(.link, g.link.address()));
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
    try std.testing.expect(try follow(alloc, dir, "https://a.org/feed", "A"));
    try std.testing.expect(try follow(alloc, dir, "https://b.org/rss", "B's news"));
    try std.testing.expect(try follow(alloc, dir, "https://a.org/feed", "Again")); // Once
    const both = try followed(alloc, dir);
    try std.testing.expectEqual(@as(usize, 2), both.len);
    try std.testing.expectEqualStrings("https://b.org/rss", both[1].address);
    try std.testing.expectEqualStrings("B's news", both[1].title);
    try std.testing.expectEqualStrings("A", both[0].title); // Kept as first followed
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
    const fetched = try path_in(&list_buffer, folder, fetched_model.fetched_name);
    try std.testing.expect(file.write_small(fetched, list.items));
    var check: Check = .{ .budget = .{ .name = "test", .child = alloc, .limit = 16 << 20 } };
    const address = "https://a.org/feed";
    // Followed before titles were kept: a note, then its line, its address alone
    var lists_buffer: [file.own_path_bytes_max]u8 = undefined;
    const lists_path = try data_path(&lists_buffer, dir, file_name);
    try std.testing.expect(file.write_small(lists_path, "# Mine\nhttps://a.org/feed\n"));
    @memcpy(check.address_buffer[0..address.len], address);
    check.address_len = address.len;
    check.step = .list;
    const places: Places = .{ .data_dir = dir, .documents = dir, .now_us = 0, .now_s = 0 };
    try std.testing.expectEqual(@as(u32, first_items), try check.waiting_items(places));
    // Named now by the list, the note kept
    const named = try file.read_whole(alloc, lists_path);
    try std.testing.expectEqualStrings("# Mine\nhttps://a.org/feed\tMy List\n", named);
    try std.testing.expectEqual(@as(u32, first_items), waiting_count(dir, .every));
    // The book file in its item's place, with its list; the link listed twice once
    var waiting_buffer: [file.own_path_bytes_max]u8 = undefined;
    const waiting_path = try data_path(&waiting_buffer, dir, waiting_name);
    const waiting = try file.read_whole(alloc, waiting_path);
    const book_line = "0\thttps://a.org/0.epub\tA book\tMy List\t";
    try std.testing.expect(std.mem.startsWith(u8, waiting, book_line));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, waiting, "\thttps://a.org/1\t"));
    // The two past the newest noted as tried, and the list as checked once
    try std.testing.expect(was_tried(dir, key_of(.link, "https://a.org/11")));
    try std.testing.expect(was_tried(dir, key_of(.list, address)));
    // Checked again: nothing new, as the newest wait already
    try std.testing.expectEqual(@as(u32, 0), try check.waiting_items(places));
    // One tried once, waiting on; one done with: no longer waiting, and pruned
    mark_waiting(dir, 0, '1');
    try std.testing.expectEqual(@as(u32, first_items), waiting_count(dir, .every));
    mark_waiting(dir, 0, done_mark);
    try std.testing.expectEqual(@as(u32, first_items - 1), waiting_count(dir, .every));
    prune_waiting(dir);
    const pruned = try file.read_whole(alloc, waiting_path);
    try std.testing.expect(std.mem.indexOf(u8, pruned, "0.epub") == null);
    // Its list followed no more: nothing of it waits
    try std.testing.expect(file.write_small(lists_path, "\n"));
    try std.testing.expectEqual(@as(u32, 0), waiting_count(dir, .every));
}

test "a list checked names its items by the title it was followed as" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-titled");
    defer test_paths.remove_folder(dir);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try data_path(&folder_buffer, dir, working_folder);
    _ = linux.mkdir(folder, 0o755);
    var list_buffer: [file.own_path_bytes_max]u8 = undefined;
    const fetched = try path_in(&list_buffer, folder, fetched_model.fetched_name);
    const list = "<rss><channel><title>Renamed</title>" ++
        "<item><link>https://a.org/1</link></item></channel></rss>";
    try std.testing.expect(file.write_small(fetched, list));
    const address = "https://a.org/feed";
    try std.testing.expect(try follow(alloc, dir, address, "As followed"));
    var check: Check = .{ .budget = .{ .name = "test", .child = alloc, .limit = 16 << 20 } };
    const places: Places = .{ .data_dir = dir, .documents = dir, .now_us = 0, .now_s = 0 };
    // Its line read as a check begins it, its fetch stood in for by the file above
    const lines = try followed(alloc, dir);
    try std.testing.expectEqualStrings("As followed", lines[0].title);
    @memcpy(check.address_buffer[0..address.len], address);
    check.address_len = address.len;
    @memcpy(check.title_buffer[0..lines[0].title.len], lines[0].title);
    check.title_len = @intCast(lines[0].title.len);
    check.step = .list;
    try std.testing.expectEqual(@as(u32, 1), try check.waiting_items(places));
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
    const lists_path = try data_path(&lists_buffer, dir, file_name);
    // Titled; untitled with an item waiting named by its list; untitled alone
    const lists = "# Mine\nhttps://a.org/feed\tA's\nhttps://b.org/rss\nhttps://c.org/atom\n";
    try std.testing.expect(file.write_small(lists_path, lists));
    var waiting_buffer: [file.own_path_bytes_max]u8 = undefined;
    const waiting_path = try data_path(&waiting_buffer, dir, waiting_name);
    var waiting: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "0", "1", "#" }, 0..) |mark, i| {
        try waiting.print(alloc, "{s}\thttps://b.org/{d}\tPost\tB news\t{x:0>16}\n", .{
            mark, i, key_of(.list, "https://b.org/rss"),
        });
    }
    try std.testing.expect(file.write_small(waiting_path, waiting.items));
    var out: [2]Source = undefined;
    const first = sources(dir, 0, &out);
    try std.testing.expectEqual(Shown{ .filled = 2, .count = 3 }, first);
    try std.testing.expectEqualStrings("A's", out[0].name());
    try std.testing.expectEqualStrings("B news", out[1].name());
    try std.testing.expectEqual(@as(u32, 2), out[1].waiting); // Not the one done with
    // Counted for one list alone, or every list
    const b_key = key_of(.list, "https://b.org/rss");
    try std.testing.expectEqual(@as(u32, 2), waiting_count(dir, .{ .one = b_key }));
    const a_key = key_of(.list, "https://a.org/feed");
    try std.testing.expectEqual(@as(u32, 0), waiting_count(dir, .{ .one = a_key }));
    try std.testing.expectEqual(@as(u32, 2), waiting_count(dir, .every));
    const second = sources(dir, 2, &out);
    try std.testing.expectEqual(Shown{ .filled = 1, .count = 3 }, second);
    try std.testing.expectEqualStrings("c.org", out[0].name());
    // B followed no more: its line and its items go, the note and the rest stay
    try std.testing.expect(unfollow(dir, key_of(.list, "https://b.org/rss")));
    const left = try file.read_whole(alloc, lists_path);
    const kept = "# Mine\nhttps://a.org/feed\tA's\nhttps://c.org/atom\n";
    try std.testing.expectEqualStrings(kept, left);
    try std.testing.expectEqual(@as(u32, 0), waiting_count(dir, .every));
    try std.testing.expectEqual(@as(u32, 2), sources(dir, 0, &out).count);
}

test "a list's title ends at the next tab, and an untitled line is named once" {
    const hand = followed_line("https://a.org/feed\tMy\tList").?;
    try std.testing.expectEqualStrings("My", hand.title);
    try std.testing.expectEqualStrings("", followed_line("https://a.org/feed").?.title);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "reading-named");
    defer test_paths.remove_folder(dir);
    var lists_buffer: [file.own_path_bytes_max]u8 = undefined;
    const lists_path = try data_path(&lists_buffer, dir, file_name);
    try std.testing.expect(file.write_small(lists_path, "https://a.org/feed\n"));
    const key = key_of(.list, "https://a.org/feed");
    name_list(dir, key, "X Weekly");
    name_list(dir, key, "Renamed"); // Named already: kept
    const named = try file.read_whole(arena.allocator(), lists_path);
    try std.testing.expectEqualStrings("https://a.org/feed\tX Weekly\n", named);
}
