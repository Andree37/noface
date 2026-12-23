//! Saving a web link: fetched in the background into a folder of its own in the data
//! folder (`fetch`), then, by its bytes, kept as it is when it's a book noface opens
//! (EPUB or PDF), or else read as a page: its article read (web/article.zig), its
//! pictures fetched beside it (`fetch_pictures`), and the book (web/article_book.zig)
//! written into the folder asked for in the documents' Articles folder, where the
//! library's walk finds it (`Link`). How the device fetches is its family's
//! (`platform.downloads`); every fetch is cut at its most, so no link fills the drive.
//! What a link reads it reads in the allocator each step is given, and holds nothing
//! between steps. A book a catalog offers is got through the same folder (`Book`), and
//! kept only if its bytes are one.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("base/path.zig").path_in;
const process = @import("sys/process.zig");
const file = @import("sys/file.zig");
const linux = @import("sys/calls.zig");
const os = @import("sys/os.zig");
const platform = @import("platform.zig");
const article_mod = @import("web/article.zig");
const article_book = @import("web/article_book.zig");
const url = @import("web/url.zig");
const formats = @import("formats.zig");
const catalog = @import("model/catalog.zig");
const saved_name = @import("model/saved_name.zig");
const fetched_model = @import("model/fetched.zig");
const test_paths = @import("sys/test_paths.zig");

/// The folder in the data folder a link and its pictures are fetched into, emptied as
/// each fetch starts and cleared as its saving ends.
const working_folder = "article-new";
/// The folder in the documents folder saved articles are kept in: the model's, which
/// its filter knows them by.
const articles_folder = catalog.articles_folder;
/// The most one picture may take, fetched: past a phone camera's photograph.
const picture_bytes_max = 8 << 20;
/// The most an article's pictures take together, read into the book: with the page
/// and the book's own copy of them, well within the region saving is done in.
const pictures_bytes_max = 48 << 20;
/// The most a link may take, fetched: a book as large as a book opens, or a page.
const link_bytes_max = 128 << 20;
/// The longest title a link's book is named by, as its list gives it.
const title_bytes_max = 256;
/// The longest address fetched (url.zig).
pub const address_bytes_max = url.address_bytes_max;

comptime {
    assert(picture_bytes_max <= pictures_bytes_max);
    assert(saved_name.bytes_max < file.own_path_bytes_max);
    assert(article_mod.page_bytes_max < link_bytes_max);
}

/// The longest one fetch may take, connecting included: the family's.
pub const fetch_s_max = platform.downloads.fetch_s_max;
/// The longest a link's saving may take: its fetch, then its pictures', each a fetch's
/// most. Past it, a page's article is saved with the pictures fetched by then.
pub const save_us_max = 2 * @as(u64, fetch_s_max) * std.time.us_per_s;

/// A fetch's process running in the background: how it ended, read once, and kept.
const Job = struct {
    pid: i32,
    code: ?u32 = null,

    /// Null while it runs, then its exit code: 0 when it ended well, else what the
    /// family's `failure_of` reads.
    pub fn done(j: *Job) ?u32 {
        assert(j.pid > 0);
        if (j.code == null) j.code = process.exited(j.pid);
        return j.code;
    }

    /// Stopped, if it still runs: one that ended is never signalled, its number free.
    pub fn cancel(j: *Job) void {
        assert(j.pid > 0);
        if (j.code == null) process.stop(j.pid);
        j.code = process.lost_code;
    }
};

/// A fetch running in the background, given up on at a time (`deadline_us`): started by
/// `fetch`, then a tick at a time (`tick`) until it ends, or stopped (`cancel`). What
/// every fetch noface makes is run by, a link's, a book's, a list's, a catalog's page's
/// and a cover's.
pub const Fetch = struct {
    job: Job,
    deadline_us: u64,

    /// How a fetch ended: what it fetched there to read; failed, and why (the family's
    /// `failure_of`); or past its time, stopped.
    pub const Result = union(enum) { done, failure: fetched_model.Failure, too_long };

    /// Whether it still runs at `now_us`, within its time: nothing for a tick to read yet.
    pub fn waiting(f: *Fetch, now_us: u64) bool {
        assert(f.job.pid > 0);
        assert(f.deadline_us > 0);
        if (now_us >= f.deadline_us) return false;
        return f.job.done() == null;
    }

    /// Null while it runs at `now_us`, within its time; else how it ended: by its code
    /// once it has, however late it's ticked, what it fetched there to read; or, still
    /// running past its time, stopped.
    pub fn tick(f: *Fetch, now_us: u64) ?Result {
        assert(f.job.pid > 0);
        assert(f.deadline_us > 0);
        if (f.job.done()) |code| {
            if (code != 0) return .{ .failure = platform.downloads.failure_of(code) };
            return .done;
        }
        if (now_us < f.deadline_us) return null;
        f.job.cancel();
        return .too_long;
    }

    /// Stopped, if it still runs.
    pub fn cancel(f: *Fetch) void {
        assert(f.job.pid > 0);
        f.job.cancel();
        assert(f.job.code != null);
    }
};

/// The steps, each stopping the script if it fails, after the family's tools. The
/// folder, the address and the most come as the shell's own arguments ($1 to $3), so
/// nothing in them, a quote say, is ever read as part of the script.
const fetch_script = "set -e\n" ++ platform.downloads.tools ++
    \\rm -rf "$1"
    \\mkdir -p "$1/pictures"
    \\fetch_most "$1/fetched" "$2" "$3"
    \\test -s "$1/fetched"
;

/// What a fetch is written as in its folder.
const fetched_name = fetched_model.fetched_name;

/// Each address listed fetched in turn as its line's number, one that fails passed
/// over: an article saves without a picture it couldn't have. An empty list holds one
/// empty line, which is none to fetch.
const pictures_script = "set -e\n" ++ platform.downloads.tools ++
    \\cd "$1"
    \\i=0
    \\while IFS= read -r address; do
    \\  [ -n "$address" ] || continue
    \\  fetch_most "pictures/$i" "$address" "$2" || rm -f "pictures/$i"
    \\  i=$((i+1))
    \\done < pictures.txt
;

/// The working folder in `data_dir`, into `buffer`.
fn working(buffer: []u8, data_dir: []const u8) ![:0]const u8 {
    assert(data_dir.len > 0);
    const folder = try path_in(buffer, data_dir, working_folder);
    assert(std.mem.endsWith(u8, folder, working_folder));
    return folder;
}

/// Starts fetching `address` into `folder`, emptied first, as its `fetched_name`, cut at
/// `bytes_max`, given up on at `deadline_us`: a link (`Link`), or a reading list. Null
/// when it couldn't start.
pub fn fetch(
    folder: [:0]const u8,
    address: []const u8,
    bytes_max: u64,
    deadline_us: u64,
) ?Fetch {
    assert(url.fetchable(address));
    assert(folder.len > 0);
    assert(deadline_us > 0);
    var address_buffer: [address_bytes_max + 1]u8 = undefined;
    const address_z = std.fmt.bufPrintSentinel(&address_buffer, "{s}", .{address}, 0) catch
        return null; // Past any fetched
    var most_buffer: [number_bytes]u8 = undefined;
    const most = number_z(&most_buffer, bytes_max);
    // `sh -c script name $1 $2 $3`
    const script = fetch_script;
    const name = "fetch"; // The script's $0
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", script, name, folder, address_z, most };
    const job = started(&argv) orelse return null;
    return .{ .job = job, .deadline_us = deadline_us };
}

/// The longest count of bytes written out, with its zero.
const number_bytes = 21;

/// `bytes`, written out for a script's argument, ended with a zero.
fn number_z(buffer: *[number_bytes]u8, bytes: u64) [:0]const u8 {
    // Ignored: the buffer holds the largest number
    const written = std.fmt.bufPrintSentinel(buffer, "{d}", .{bytes}, 0) catch unreachable;
    assert(written.len > 0);
    assert(written.len < number_bytes);
    return written;
}

/// Starts fetching the pictures listed (`list_pictures`), in the working folder of
/// `data_dir`, given up on at `deadline_us`. Null when it couldn't start.
fn fetch_pictures(data_dir: []const u8, deadline_us: u64) ?Fetch {
    assert(data_dir.len > 0);
    assert(deadline_us > 0);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = working(&folder_buffer, data_dir) catch return null;
    var most_buffer: [number_bytes]u8 = undefined;
    const most = number_z(&most_buffer, picture_bytes_max);
    const script = pictures_script;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", script, "pictures", folder, most };
    const job = started(&argv) orelse return null;
    assert(job.pid > 0);
    return .{ .job = job, .deadline_us = deadline_us };
}

/// A fetch's shell started with `argv`, its output closed unread: null when it couldn't
/// start.
fn started(argv: [*:null]const ?[*:0]const u8) ?Job {
    assert(argv[0] != null);
    const child = process.spawn(argv) orelse return null;
    // Ignored: it prints nothing worth reading, so its output is closed unread.
    _ = linux.close(child.out);
    assert(child.pid > 0);
    return .{ .pid = child.pid };
}

/// How a link's saving ended.
pub const Outcome = union(enum) {
    /// Its page's article saved as a book.
    article,
    /// A book noface opens, kept as it is.
    book,
    /// It couldn't be fetched, and why.
    not_fetched: fetched_model.Failure,
    /// A page with no article in it, or too large to read.
    no_article,
    /// Its fetch ran past `save_us_max`.
    too_long,
    /// It couldn't be written, or a fetch couldn't start.
    not_saved,
};

/// What a saving fetches and where its book goes, copied as it starts: the data folder it
/// fetches through, the folder in the documents it saves into, the address, and the title
/// a book is named after.
const Target = struct {
    data_dir: []const u8 = "",
    folder_buffer: [file.own_path_bytes_max]u8 = undefined,
    folder_len: u32 = 0,
    address_buffer: [address_bytes_max]u8 = undefined,
    address_len: u32 = 0,
    title_buffer: [title_bytes_max]u8 = undefined,
    title_len: u32 = 0,

    /// `target` saved into folder `saved_in`, through `data_dir`, a book it is named
    /// after `named_by`, or its site for none.
    fn set(
        t: *Target,
        data_dir: []const u8,
        saved_in: []const u8,
        target: []const u8,
        named_by: []const u8,
    ) void {
        assert(url.fetchable(target));
        assert(target.len <= address_bytes_max);
        assert(saved_in.len <= t.folder_buffer.len);
        t.data_dir = data_dir;
        @memcpy(t.folder_buffer[0..saved_in.len], saved_in);
        t.folder_len = @intCast(saved_in.len);
        @memcpy(t.address_buffer[0..target.len], target);
        t.address_len = @intCast(target.len);
        const named = if (named_by.len > 0) named_by else url.host(target);
        const kept = @min(named.len, t.title_buffer.len);
        @memcpy(t.title_buffer[0..kept], named[0..kept]);
        t.title_len = @intCast(kept);
    }

    pub fn address(t: *const Target) []const u8 {
        assert(t.address_len > 0);
        return t.address_buffer[0..t.address_len];
    }

    fn folder(t: *const Target) []const u8 {
        assert(t.folder_len > 0);
        return t.folder_buffer[0..t.folder_len];
    }

    fn title(t: *const Target) []const u8 {
        return t.title_buffer[0..t.title_len];
    }
};

/// A link being saved, a step at a time (`tick`), from its fetch to its book: one at a
/// time, as they share the working folder.
pub const Link = struct {
    /// Its address, and where its book is saved: the Articles folder, or a reading
    /// list's in it, named after its list's title for it, or its site.
    to: Target = .{},
    /// Its fetch, then its pictures', each by the time its saving is given up at.
    step: enum { fetching, pictures } = .fetching,
    job: ?Fetch = null,

    /// Starts saving the link at `address` into folder `saved_in` (`articles_path`,
    /// `titled_folder`), a book it is named after `title`, or its site for none: false
    /// when its fetch couldn't start.
    pub fn start(
        l: *Link,
        data_dir: []const u8,
        saved_in: []const u8,
        target: []const u8,
        named_by: []const u8,
        now_us: u64,
    ) bool {
        assert(l.job == null);
        l.to.set(data_dir, saved_in, target, named_by);
        var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
        const working_dir = working(&folder_buffer, data_dir) catch return false;
        l.job = fetch(working_dir, target, link_bytes_max, now_us + save_us_max) orelse
            return false;
        l.step = .fetching;
        assert(l.to.address_len == target.len);
        return true;
    }

    /// Whether its fetch still runs at `now_us`, within its time: nothing for a step to
    /// read yet.
    pub fn waiting(l: *Link, now_us: u64) bool {
        assert(l.job != null);
        return l.job.?.waiting(now_us);
    }

    /// The next step at `now_us`, once its fetch is over or out of time, read in
    /// `alloc`, which the caller empties after: null while it goes on, else how it
    /// ended, dated `now_s` (seconds since 1970), its working folder cleared.
    pub fn tick(l: *Link, alloc: std.mem.Allocator, now_us: u64, now_s: u64) ?Outcome {
        assert(l.job != null);
        assert(l.to.address_len > 0);
        const deadline_us = l.job.?.deadline_us;
        const result = l.job.?.tick(now_us) orelse return null;
        l.job = null;
        switch (l.step) {
            .fetching => switch (result) {
                .done => return l.fetched(alloc, deadline_us),
                .failure => |failure| return l.ended(.{ .not_fetched = failure }),
                .too_long => return l.ended(.too_long),
            },
            // However they ended, out of time among them: the article saved with those
            // fetched
            .pictures => return l.ended(l.saved(alloc, now_s)),
        }
    }

    /// Stopped where it is, its working folder cleared.
    pub fn cancel(l: *Link) void {
        _ = l.ended(.not_saved);
        assert(l.job == null);
    }

    /// The link fetched: kept as it is when it's a book noface opens, else its page's
    /// article read and its pictures' fetch started, given up on at `deadline_us`, as its
    /// saving is.
    fn fetched(l: *Link, alloc: std.mem.Allocator, deadline_us: u64) ?Outcome {
        assert(l.step == .fetching);
        assert(l.job == null);
        var kept_buffer: [file.own_path_bytes_max]u8 = undefined;
        const kept = keep_fetched(l.to.data_dir, l.to.folder(), l.to.title(), &kept_buffer) catch
            return l.ended(.not_saved);
        if (kept != null) return l.ended(.book);
        const article = article_of(alloc, l.to.data_dir, l.to.address()) catch
            return l.ended(.not_saved);
        list_pictures(alloc, l.to.data_dir, article orelse return l.ended(.no_article)) catch
            return l.ended(.not_saved);
        l.job = fetch_pictures(l.to.data_dir, deadline_us) orelse return l.ended(.not_saved);
        l.step = .pictures;
        return null;
    }

    /// The pictures fetched, or as many as could be: the page's article read again and
    /// written as a book in its folder.
    fn saved(l: *Link, alloc: std.mem.Allocator, now_s: u64) Outcome {
        assert(l.step == .pictures);
        assert(l.job == null);
        const read = article_of(alloc, l.to.data_dir, l.to.address()) catch return .not_saved;
        const article = read orelse return .no_article;
        const book = book_of(alloc, l.to.data_dir, article, l.to.address(), now_s) catch |err| {
            log.info("article not made: {s}", .{@errorName(err)});
            return .not_saved;
        };
        var made_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder_z = made(&made_buffer, l.to.folder()) catch return .not_saved;
        var out: [file.own_path_bytes_max]u8 = undefined;
        const path = free_name(&out, folder_z, article.title, "epub") catch return .not_saved;
        if (!file.write_small(path, book)) return .not_saved;
        log.info("article saved: {d} bytes, {d} pictures", .{ book.len, article.pictures.len });
        return .article;
    }

    /// The end, however it came: the fetch running stopped, the working folder cleared.
    fn ended(l: *Link, how: Outcome) Outcome {
        if (l.job) |*job| job.cancel();
        l.job = null;
        clear(l.to.data_dir);
        switch (how) {
            .not_fetched => |failure| log.info("link: not_fetched, {s}", .{@tagName(failure)}),
            .article, .book, .no_article, .too_long, .not_saved => {
                log.info("link: {s}", .{@tagName(how)});
            },
        }
        return how;
    }
};

/// What was fetched into the working folder of `data_dir` kept as a book in `folder`,
/// named after `title`, when its bytes are one noface opens (EPUB or PDF): the path it's
/// kept at, in `out`, or null for none. The folder, and the one it's in, made where they
/// aren't there yet. Copied there, never renamed: the Kindle's documents are a device of
/// their own to noface's data (a rename across them fails, EXDEV), and the copy is whole
/// before it's named a book (`file.copy_file`); the working folder is cleared after, by
/// whoever fetched.
fn keep_fetched(
    data_dir: []const u8,
    folder: []const u8,
    title: []const u8,
    out: *[file.own_path_bytes_max]u8,
) !?[:0]const u8 {
    assert(data_dir.len > 0);
    assert(folder.len > 0);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const working_dir = try working(&folder_buffer, data_dir);
    var fetched_buffer: [file.own_path_bytes_max]u8 = undefined;
    const fetched_path = try path_in(&fetched_buffer, working_dir, fetched_name);
    const extension = book_extension(fetched_path) orelse return null;
    var made_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder_z = try made(&made_buffer, folder);
    const path = try free_name(out, folder_z, title, extension);
    if (!file.copy_file(fetched_path, path)) return error.NotCopied;
    assert(path.len > folder.len);
    return path;
}

/// The longest a book's fetch may take: one fetch's most.
const book_us_max = @as(u64, fetch_s_max) * std.time.us_per_s;

/// How a book's getting ended.
pub const BookOutcome = union(enum) {
    /// Kept in its folder.
    book,
    /// What came was no book noface opens: a page, say, which is never saved.
    not_book,
    /// It couldn't be fetched, and why.
    not_fetched: fetched_model.Failure,
    /// Its fetch ran past `book_us_max`.
    too_long,
    /// It couldn't be written, or its fetch couldn't start.
    not_saved,
};

/// A book being got from an address that should give one, as a catalog offers it: saved
/// only if its bytes are a book noface opens, anything else never. It fetches through
/// the working folder a link does, so never beside one: whoever starts it stops any
/// link first.
pub const Book = struct {
    to: Target = .{},
    job: ?Fetch = null,
    /// The name of the file its book was kept as in its folder, once it was.
    saved_buffer: [saved_name.file_bytes_max]u8 = undefined,
    saved_len: u32 = 0,

    /// Starts getting the book at `target` into folder `saved_in` (`titled_folder`),
    /// named after `title`, or its site for none: false when its fetch couldn't start.
    pub fn start(
        b: *Book,
        data_dir: []const u8,
        saved_in: []const u8,
        target: []const u8,
        title: []const u8,
        now_us: u64,
    ) bool {
        assert(b.job == null);
        b.to.set(data_dir, saved_in, target, title);
        b.saved_len = 0;
        var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
        const working_dir = working(&folder_buffer, data_dir) catch return false;
        b.job = fetch(working_dir, target, link_bytes_max, now_us + book_us_max) orelse
            return false;
        assert(b.job.?.deadline_us > now_us);
        return true;
    }

    /// Whether its fetch still runs at `now_us`, within its time.
    pub fn waiting(b: *Book, now_us: u64) bool {
        assert(b.job != null);
        return b.job.?.waiting(now_us);
    }

    /// Its fetch over or out of time at `now_us`: null while it runs, else how it ended,
    /// the working folder cleared.
    pub fn tick(b: *Book, now_us: u64) ?BookOutcome {
        assert(b.job != null);
        assert(b.to.address_len > 0);
        const result = b.job.?.tick(now_us) orelse return null;
        b.job = null;
        return switch (result) {
            .done => b.ended(b.kept()),
            .failure => |failure| b.ended(.{ .not_fetched = failure }),
            .too_long => b.ended(.too_long),
        };
    }

    /// The name of the file its book was kept as in its folder: once `tick` said `book`.
    pub fn saved_file(b: *const Book) []const u8 {
        assert(b.saved_len > 0);
        assert(b.saved_len <= b.saved_buffer.len);
        return b.saved_buffer[0..b.saved_len];
    }

    /// What was fetched kept, when it's a book, the name of its file kept with it.
    fn kept(b: *Book) BookOutcome {
        assert(b.job == null);
        assert(b.to.folder_len > 0);
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const folder = b.to.folder();
        const book = keep_fetched(b.to.data_dir, folder, b.to.title(), &path_buffer) catch |err| {
            log.warn("book: not kept, {s}", .{@errorName(err)});
            return .not_saved;
        };
        const path = book orelse return .not_book;
        const name = path[folder.len + "/".len ..]; // In its folder (`free_name`)
        assert(name.len <= b.saved_buffer.len);
        @memcpy(b.saved_buffer[0..name.len], name);
        b.saved_len = @intCast(name.len);
        return .book;
    }

    /// Stopped where it is, while it runs, its working folder cleared.
    pub fn cancel(b: *Book) void {
        assert(b.job != null);
        _ = b.ended(.not_saved);
        assert(b.job == null);
    }

    /// The end, however it came: the fetch running stopped, the working folder cleared.
    fn ended(b: *Book, how: BookOutcome) BookOutcome {
        if (b.job) |*job| job.cancel();
        b.job = null;
        clear(b.to.data_dir);
        log.info("book: {s}", .{@tagName(how)});
        return how;
    }
};

const log = std.log.scoped(.article_download);

/// The article of the page fetched into the working folder of `data_dir` from
/// `address`, read into `alloc`: null for a page with no article, or past the most a
/// page is read to.
fn article_of(
    alloc: std.mem.Allocator,
    data_dir: []const u8,
    address: []const u8,
) !?article_mod.Article {
    assert(url.fetchable(address));
    assert(data_dir.len > 0);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try working(&folder_buffer, data_dir);
    var page_buffer: [file.own_path_bytes_max]u8 = undefined;
    const page_path = try path_in(&page_buffer, folder, fetched_name);
    if (file.size_of(page_path) > article_mod.page_bytes_max) return null;
    const html = file.read_whole(alloc, page_path) catch return null;
    if (html.len > article_mod.page_bytes_max) return null; // Grown since
    return try article_mod.read(alloc, html, address);
}

/// The pictures of `article` listed for `fetch_pictures`, in the working folder of
/// `data_dir`.
fn list_pictures(
    alloc: std.mem.Allocator,
    data_dir: []const u8,
    article: article_mod.Article,
) !void {
    assert(article.pictures.len <= article_mod.pictures_max);
    var list: std.ArrayList(u8) = .empty;
    for (article.pictures) |picture| {
        try list.appendSlice(alloc, picture);
        try list.append(alloc, '\n');
    }
    // None to fetch: an empty list, read as none
    if (list.items.len == 0) try list.append(alloc, '\n');
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try working(&folder_buffer, data_dir);
    var list_buffer: [file.own_path_bytes_max]u8 = undefined;
    const pictures_path = try path_in(&list_buffer, folder, "pictures.txt");
    if (!file.write_small(pictures_path, list.items)) return error.NotSaved;
    assert(list.items.len > 0);
}

/// `article`, fetched from `address` at `now_s` (seconds since 1970) with the pictures
/// fetched beside it in the working folder of `data_dir`, made a book in `alloc`.
fn book_of(
    alloc: std.mem.Allocator,
    data_dir: []const u8,
    article: article_mod.Article,
    address: []const u8,
    now_s: u64,
) ![]const u8 {
    assert(url.fetchable(address));
    const pictures = try fetched_pictures(alloc, data_dir, @intCast(article.pictures.len));
    var date_buffer: [iso_bytes]u8 = undefined;
    const modified = iso_date(&date_buffer, now_s);
    const book = try article_book.made(alloc, article, pictures, address, modified);
    assert(book.len > 0);
    return book;
}

/// The folder in `documents` articles saved by themselves are kept in, into `buffer`.
pub fn articles_path(buffer: *[file.own_path_bytes_max]u8, documents: []const u8) ![]const u8 {
    assert(documents.len > 0);
    const path = try path_in(buffer, documents, articles_folder);
    assert(path.len > documents.len);
    return path;
}

/// The folder in `documents` the books of a source are kept in, into `buffer`: `title`,
/// its folder's name as its store keeps it (source_lines.zig `Store.folder_of`), named as
/// a file is (`saved_name.of`, the same name again for one), in folder `folder_name` of
/// the documents (a reading list's in the Articles folder, a catalog's in the Catalogs
/// folder).
pub fn titled_folder(
    buffer: *[file.own_path_bytes_max]u8,
    documents: []const u8,
    folder_name: []const u8,
    title: []const u8,
) ![]const u8 {
    assert(std.mem.indexOfScalar(u8, folder_name, '/') == null); // A folder of the documents
    var outer_buffer: [file.own_path_bytes_max]u8 = undefined;
    const outer = try path_in(&outer_buffer, documents, folder_name);
    var name_buffer: [saved_name.bytes_max]u8 = undefined;
    const name = saved_name.of(&name_buffer, title);
    assert(std.mem.indexOfScalar(u8, name, '/') == null); // One folder, never a path
    const path = try path_in(buffer, outer, name);
    assert(path.len > outer.len);
    return path;
}

/// `folder`, and the folder it's in (the Articles folder, for a list's), each made where
/// it isn't there yet: its path ended with a zero, in `buffer`.
fn made(buffer: *[file.own_path_bytes_max]u8, folder: []const u8) ![:0]const u8 {
    assert(folder.len > 0);
    if (folder.len >= buffer.len) return error.NameTooLong;
    const slash = std.mem.lastIndexOfScalar(u8, folder, '/') orelse return error.NotSaved;
    @memcpy(buffer[0..folder.len], folder);
    buffer[slash] = 0;
    _ = linux.mkdir(buffer[0..slash :0], 0o755); // Ignored: there already, or the write says
    buffer[slash] = '/';
    buffer[folder.len] = 0;
    _ = linux.mkdir(buffer[0..folder.len :0], 0o755); // Ignored: as above
    assert(buffer[folder.len] == 0);
    return buffer[0..folder.len :0];
}

/// The extensions of the books noface keeps: an EPUB's, then a PDF's.
const book_extensions = [_][]const u8{ "epub", "pdf" };

comptime {
    // A saved book's file name holds any of them (`free_name`)
    for (book_extensions) |extension| assert(extension.len <= saved_name.extension_bytes_max);
}

/// The extension of the book at `path`, by its bytes: null for none noface opens.
fn book_extension(path: [:0]const u8) ?[]const u8 {
    assert(path.len > 0);
    const data = file.map(path) catch return null;
    defer file.unmap(data);
    const kind = formats.kind(data) orelse return null;
    const extension: ?[]const u8 = switch (kind) {
        .epub => book_extensions[0],
        .pdf => book_extensions[1],
        .device => null, // A device's own format, which only its store sends
    };
    if (extension) |given| assert(given.len > 0);
    return extension;
}

/// The pictures fetched, `count` of them listed, each read into `alloc` by its number,
/// or null for one not fetched, or past the most they take together.
fn fetched_pictures(alloc: std.mem.Allocator, data_dir: []const u8, count: u32) ![]?[]const u8 {
    assert(count <= article_mod.pictures_max);
    const pictures = try alloc.alloc(?[]const u8, count);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try working(&folder_buffer, data_dir);
    var total: u64 = 0;
    for (pictures, 0..) |*picture, index| {
        picture.* = null;
        var name_buffer: [article_mod.picture_name_bytes_max]u8 = undefined;
        const name = article_mod.picture_name(&name_buffer, @intCast(index));
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const path = path_in(&path_buffer, folder, name) catch continue;
        const size = file.size_of(path);
        if (size == 0 or size > picture_bytes_max or total + size > pictures_bytes_max) continue;
        const bytes = file.read_whole(alloc, path) catch continue;
        total += bytes.len;
        picture.* = bytes;
    }
    assert(total <= pictures_bytes_max);
    return pictures;
}

/// The working folder of `data_dir` removed, waited for, so the next fetch into it
/// never races it: whether it goes is no matter, as each fetch empties it first.
fn clear(data_dir: []const u8) void {
    assert(data_dir.len > 0);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = working(&folder_buffer, data_dir) catch return;
    const argv = [_:null]?[*:0]const u8{ "/bin/rm", "-rf", folder };
    var printed: [1]u8 = undefined;
    // Ignored: what's left is emptied by the next fetch
    _ = process.run(&argv, &printed);
    assert(folder.len > data_dir.len);
}

/// A book's path in `folder` named after `title`, not yet taken: the title made a file's
/// name (`saved_name.of`), with a number after it where one is there already.
fn free_name(
    out: *[file.own_path_bytes_max]u8,
    folder: []const u8,
    title: []const u8,
    extension: []const u8,
) ![:0]const u8 {
    assert(folder.len > 0);
    var name_buffer: [saved_name.bytes_max]u8 = undefined;
    const name = saved_name.of(&name_buffer, title);
    assert(name.len > 0);
    assert(extension.len <= saved_name.extension_bytes_max);
    // A number for each article of the name saved before: as many as there are files
    for (1..saved_name.numbers_max) |number| {
        var full_buffer: [saved_name.file_bytes_max]u8 = undefined;
        const full = if (number == 1)
            try std.fmt.bufPrint(&full_buffer, "{s}.{s}", .{ name, extension })
        else
            try std.fmt.bufPrint(&full_buffer, "{s} {d}.{s}", .{ name, number, extension });
        const path = try path_in(out, folder, full);
        if (!file.exists(path)) return path;
    }
    return error.NoName;
}

/// An ISO 8601 date and time in UTC, as EPUB's `dcterms:modified` takes it.
const iso_bytes = "2026-12-18T00:00:00Z".len;

fn iso_date(buffer: *[iso_bytes]u8, now_s: u64) []const u8 {
    assert(now_s <= std.math.maxInt(u32) * 4); // A year of four digits
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = now_s };
    const day = seconds.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    const written = std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        day.year,               month.month.numeric(),     month.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    }) catch unreachable; // Ignored: sized for any year of four digits
    assert(written.len == iso_bytes);
    return written;
}

test "a date is written as EPUB's modified date wants it" {
    var buffer: [iso_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", iso_date(&buffer, 0));
    try std.testing.expectEqualStrings("2026-12-18T10:30:05Z", iso_date(&buffer, 1797589805));
}

test "a fetch ticked says how it ended: done, failed and why, past its time or stopped" {
    const poll_ms = 10;
    const polls_max = 500; // Five seconds: far past a shell's start and end
    const far_us = std.time.us_per_min; // A time no fetch here reaches
    const ticked = struct {
        /// The fetch running `command` in a shell, given up on at `deadline_us`.
        fn fetch_of(command: [*:0]const u8, deadline_us: u64) !Fetch {
            const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", command };
            const job = started(&argv) orelse return error.NotStarted;
            return .{ .job = job, .deadline_us = deadline_us };
        }

        /// `f` ticked, within its time, until it ends.
        fn ended(f: *Fetch) !Fetch.Result {
            for (0..polls_max) |_| {
                if (f.tick(os.now_us())) |result| return result;
                os.sleep_ms(poll_ms);
            }
            return error.NeverEnded;
        }

        /// `f`'s process looked at, without a tick, until it has ended.
        fn exited(f: *Fetch) !void {
            for (0..polls_max) |_| {
                if (f.job.done() != null) return;
                os.sleep_ms(poll_ms);
            }
            return error.NeverEnded;
        }
    };
    var done = try ticked.fetch_of("exit 0", os.now_us() + far_us);
    try std.testing.expectEqual(Fetch.Result.done, try ticked.ended(&done));
    // A code of the family's: the failure it reads it as
    var failed_fetch = try ticked.fetch_of("exit 1", os.now_us() + far_us);
    const failure: Fetch.Result = .{ .failure = platform.downloads.failure_of(1) };
    try std.testing.expectEqual(failure, try ticked.ended(&failed_fetch));
    // Ended before its time, but ticked only after it: what it fetched is there to read
    var late = try ticked.fetch_of("exit 0", os.now_us() + far_us);
    defer late.cancel(); // Ended already: never signalled
    try ticked.exited(&late);
    try std.testing.expectEqual(Fetch.Result.done, late.tick(late.deadline_us).?);
    // Still running at its time: stopped, and never read as done
    var slow = try ticked.fetch_of("sleep 10", os.now_us() + far_us);
    defer slow.cancel(); // Stopped, should a check fail first: nothing left running
    try std.testing.expect(slow.waiting(os.now_us()));
    try std.testing.expectEqual(@as(?Fetch.Result, null), slow.tick(os.now_us()));
    try std.testing.expectEqual(Fetch.Result.too_long, slow.tick(slow.deadline_us).?);
    try std.testing.expectEqual(@as(?u32, process.lost_code), slow.job.code);
    try std.testing.expect(!slow.waiting(os.now_us()));
    // Stopped by hand: ended, and read after as failed, never as done
    var stopped = try ticked.fetch_of("sleep 10", os.now_us() + far_us);
    defer stopped.cancel(); // As above
    stopped.cancel();
    try std.testing.expectEqual(@as(?u32, process.lost_code), stopped.job.code);
    const after = stopped.tick(os.now_us()).?;
    try std.testing.expect(after == .failure);
}

test "a book got from a catalog is kept in its folder, a second beside it; a page never" {
    // `bytes` as a fetch into the working folder of `data_dir` leaves them
    const test_fetched = struct {
        fn fetched(data_dir: []const u8, bytes: []const u8) !void {
            var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
            const folder = try working(&folder_buffer, data_dir);
            _ = linux.mkdir(folder, 0o755);
            var path_buffer: [file.own_path_bytes_max]u8 = undefined;
            const path = try path_in(&path_buffer, folder, fetched_name);
            try std.testing.expect(file.write_small(path, bytes));
        }
    }.fetched;
    // The least a zip holds, its first file's mark and its end with nothing listed:
    // what's read as an EPUB by its bytes
    const zeros: [18]u8 = @splat(0);
    const epub = std.zip.local_file_header_sig ++ std.zip.end_record_sig ++ zeros;
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "catalog-book");
    defer test_paths.remove_folder(dir);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try titled_folder(&folder_buffer, dir, "Catalogs", "A/Catalog");
    var book: Book = .{};
    // Its fetch over, as `tick` finds it: what came read by its bytes
    book.to.set(dir, folder, "https://lib.example/b.epub", "A Book");
    try test_fetched(dir, &epub);
    try std.testing.expectEqual(BookOutcome.book, book.ended(book.kept()));
    try test_fetched(dir, &epub);
    try std.testing.expectEqual(BookOutcome.book, book.ended(book.kept()));
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    for ([_][]const u8{ "A Book.epub", "A Book 2.epub" }) |name| {
        const at = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/Catalogs/A Catalog/{s}", .{
            dir, name,
        }, 0);
        try std.testing.expect(file.exists(at));
    }
    try test_fetched(dir, "<html><body>Sold here</body></html>");
    try std.testing.expectEqual(BookOutcome.not_book, book.ended(book.kept()));
    var working_buffer: [file.own_path_bytes_max]u8 = undefined;
    try std.testing.expect(!file.exists(try working(&working_buffer, dir))); // Cleared
}
