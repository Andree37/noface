//! Saving a web page's article as a book: the page fetched in the background into a
//! folder of its own in the data folder (`fetch_page`), its article read
//! (web/article.zig) and its pictures fetched beside it (`fetch_pictures`), then the
//! book (web/article_book.zig) written into the documents' Articles folder, where the
//! library's walk finds it, written beside and renamed over, so a book cut short never
//! lies there (`save`). How the device fetches is its family's (`platform.downloads`);
//! every fetch is cut at its most, so no page fills the drive.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("base/path.zig").path_in;
const process = @import("sys/process.zig");
const file = @import("sys/file.zig");
const linux = @import("sys/calls.zig");
const platform = @import("platform.zig");
const article_mod = @import("web/article.zig");
const article_book = @import("web/article_book.zig");
const url = @import("web/url.zig");
const formats = @import("formats.zig");
const catalog = @import("model/catalog.zig");
const os = @import("sys/os.zig");

/// The folder in the data folder a page and its pictures are fetched into, cleared as
/// each saving starts and after.
const working_folder = "article-new";
/// The folder in the documents folder saved articles are kept in: the model's, which
/// its filter knows them by.
const articles_folder = catalog.articles_folder;
/// The most one picture may take, fetched: past a phone camera's photograph.
const picture_bytes_max = 8 << 20;
/// The most an article's pictures take together, read into the book: with the page
/// and the book's own copy of them, well within the region saving is done in.
pub const pictures_bytes_max = 48 << 20;
/// The longest a saved article's file name, its title's, is kept to.
pub const name_bytes_max = 96;

comptime {
    assert(picture_bytes_max <= pictures_bytes_max);
    assert(name_bytes_max < file.own_path_bytes_max);
}

/// The longest one fetch may take, connecting included: the family's. The page and the
/// pictures each take one, the pictures one each in turn.
pub const fetch_s_max = platform.downloads.fetch_s_max;

/// A fetch running in the background: the page, or the pictures.
pub const Job = struct {
    pid: i32,

    /// Null while it runs, then whether it ended well.
    pub fn done(j: *const Job) ?bool {
        assert(j.pid > 0);
        return process.exited(j.pid);
    }

    pub fn cancel(j: *const Job) void {
        assert(j.pid > 0);
        process.stop(j.pid);
    }
};

/// The steps, each stopping the script if it fails, after the family's tools. The
/// folder, the address and the most come as the shell's own arguments ($1 to $3), so
/// nothing in them, a quote say, is ever read as part of the script.
const page_script = "set -e\n" ++ platform.downloads.tools ++
    \\rm -rf "$1"
    \\mkdir -p "$1/pictures"
    \\fetch_most "$1/page.html" "$2" "$3"
    \\test -s "$1/page.html"
;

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

/// Starts fetching the page at `address` into the working folder of `data_dir`. Null
/// when it couldn't start.
pub fn fetch_page(data_dir: []const u8, address: []const u8) ?Job {
    assert(url.fetchable(address));
    assert(address.len <= feed_address_bytes_max); // Typed, or a list's
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = working(&folder_buffer, data_dir) catch return null;
    var address_buffer: [feed_address_bytes_max + 1]u8 = undefined;
    const address_z = std.fmt.bufPrintSentinel(&address_buffer, "{s}", .{address}, 0) catch
        return null;
    var most_buffer: [number_bytes]u8 = undefined;
    const most = number_z(&most_buffer, article_mod.page_bytes_max);
    // `sh -c script name $1 $2 $3`: the name is the script's $0
    const script = page_script;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", script, "page", folder, address_z, most };
    return started(&argv);
}

/// The longest count of bytes written out, with its zero.
pub const number_bytes = 21;

/// `bytes`, written out for a script's argument, ended with a zero.
pub fn number_z(buffer: *[number_bytes]u8, bytes: u64) [:0]const u8 {
    // Ignored: the buffer holds the largest number
    const written = std.fmt.bufPrintSentinel(buffer, "{d}", .{bytes}, 0) catch unreachable;
    assert(written.len > 0);
    assert(written.len < number_bytes);
    return written;
}

/// Starts fetching the pictures `read_article` listed, in the working folder of
/// `data_dir`. Null when it couldn't start.
pub fn fetch_pictures(data_dir: []const u8) ?Job {
    assert(data_dir.len > 0);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = working(&folder_buffer, data_dir) catch return null;
    var most_buffer: [number_bytes]u8 = undefined;
    const most = number_z(&most_buffer, picture_bytes_max);
    const script = pictures_script;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", script, "pictures", folder, most };
    const job = started(&argv) orelse return null;
    assert(job.pid > 0);
    return job;
}

/// A fetch's shell started with `argv`, its output closed unread: null when it couldn't
/// start. Every fetch here and a reading list's (reading_lists.zig) starts so.
pub fn started(argv: [*:null]const ?[*:0]const u8) ?Job {
    assert(argv[0] != null);
    const child = process.spawn(argv) orelse return null;
    // Ignored: it prints nothing worth reading, so its output is closed unread.
    _ = linux.close(child.out);
    assert(child.pid > 0);
    return .{ .pid = child.pid };
}

/// The article of the page fetched, read into `alloc`, its pictures' addresses listed
/// for `fetch_pictures`: null for a page with no article, or none fetched.
pub fn read_article(
    alloc: std.mem.Allocator,
    data_dir: []const u8,
    address: []const u8,
) !?article_mod.Article {
    assert(url.fetchable(address));
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try working(&folder_buffer, data_dir);
    var page_buffer: [file.own_path_bytes_max]u8 = undefined;
    const page_path = try path_in(&page_buffer, folder, "page.html");
    const html = file.read_whole(alloc, page_path) catch return null;
    if (html.len > article_mod.page_bytes_max) return null; // Past what was asked for
    const article = try article_mod.read(alloc, html, address) orelse return null;
    var list: std.ArrayList(u8) = .empty;
    for (article.pictures) |picture| {
        try list.appendSlice(alloc, picture);
        try list.append(alloc, '\n');
    }
    var list_buffer: [file.own_path_bytes_max]u8 = undefined;
    const list_path = try path_in(&list_buffer, folder, "pictures.txt");
    // None to fetch: an empty list, read as none
    if (list.items.len == 0) try list.append(alloc, '\n');
    if (!file.write_small(list_path, list.items)) return error.NotSaved;
    assert(article.pictures.len <= article_mod.pictures_max);
    return article;
}

/// `article`, fetched from `address` at `now_s` (seconds since 1970) with the pictures
/// fetched beside it, written as a book in the Articles folder of `documents`, in the
/// folder of reading list `list` there when it came from one (`list_folder`), made in
/// `alloc`: its path, in `out`. Then the working folder of `data_dir` cleared.
pub fn save(
    alloc: std.mem.Allocator,
    data_dir: []const u8,
    documents: []const u8,
    list: []const u8,
    article: article_mod.Article,
    address: []const u8,
    now_s: u64,
    out: *[file.own_path_bytes_max]u8,
) ![]const u8 {
    assert(url.fetchable(address));
    assert(documents.len > 0);
    const pictures = try fetched_pictures(alloc, data_dir, @intCast(article.pictures.len));
    var date_buffer: [iso_bytes]u8 = undefined;
    const modified = iso_date(&date_buffer, now_s);
    const book = try article_book.made(alloc, article, pictures, address, modified);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try made_folder(&folder_buffer, documents, list);
    const path = try free_name(out, folder, article.title, "epub");
    if (!file.write_small(path, book)) return error.NotSaved;
    clear(data_dir);
    assert(path.len > folder.len);
    return path;
}

/// The folder a list's books are kept in, by its title: its name as a file's
/// (`file_name`), in the Articles folder.
pub fn list_folder(buffer: *[name_bytes_max]u8, title: []const u8) []const u8 {
    const name = file_name(buffer, title);
    assert(name.len > 0);
    assert(std.mem.indexOfScalar(u8, name, '/') == null); // One folder, never a path
    return name;
}

/// The folder in `documents` articles are kept in, a list's in it when `list` names
/// one, made where it isn't there yet, into `buffer`.
fn made_folder(
    buffer: *[file.own_path_bytes_max]u8,
    documents: []const u8,
    list: []const u8,
) ![:0]const u8 {
    assert(documents.len > 0);
    const articles = try path_in(buffer, documents, articles_folder);
    _ = linux.mkdir(articles, 0o755); // Ignored: there already, or the write after says
    if (list.len == 0) return articles;
    var list_buffer: [file.own_path_bytes_max]u8 = undefined;
    const inside = try path_in(&list_buffer, articles, list);
    _ = linux.mkdir(inside, 0o755); // Ignored: there already, or the write after says
    @memcpy(buffer[0..inside.len], inside);
    buffer[inside.len] = 0;
    assert(inside.len > articles.len);
    return buffer[0..inside.len :0];
}

/// The most a book a list carries may take, fetched: as large as a book opens.
const file_bytes_max = 128 << 20;

const file_script = "set -e\n" ++ platform.downloads.tools ++
    \\rm -rf "$1"
    \\mkdir -p "$1"
    \\fetch_most "$1/file" "$2" "$3"
    \\test -s "$1/file"
;

/// Starts fetching the file at `address`, a book a reading list carries, into the
/// working folder of `data_dir`. Null when it couldn't start.
pub fn fetch_file(data_dir: []const u8, address: []const u8) ?Job {
    assert(url.fetchable(address));
    assert(address.len <= feed_address_bytes_max); // A list's address, read bounded
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = working(&folder_buffer, data_dir) catch return null;
    var address_buffer: [feed_address_bytes_max + 1]u8 = undefined;
    const address_z = std.fmt.bufPrintSentinel(&address_buffer, "{s}", .{address}, 0) catch
        return null;
    var most_buffer: [number_bytes]u8 = undefined;
    const most = number_z(&most_buffer, file_bytes_max);
    const script = file_script;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", script, "file", folder, address_z, most };
    return started(&argv);
}

/// The longest address a list's item has that's fetched: past any.
pub const feed_address_bytes_max = 4 * url.typed_bytes_max;

/// The file fetched (`fetch_file`) kept as a book in the folder of reading list `list`,
/// named after `title`, when its bytes are a book noface opens (EPUB or PDF): its path
/// in `out`. Null for anything else (another kind of book, a page, audio), which is
/// left, never kept. The working folder of `data_dir` cleared either way.
pub fn keep_file(
    data_dir: []const u8,
    documents: []const u8,
    list: []const u8,
    title: []const u8,
    out: *[file.own_path_bytes_max]u8,
) !?[]const u8 {
    assert(documents.len > 0);
    defer clear(data_dir);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const working_dir = try working(&folder_buffer, data_dir);
    var fetched_buffer: [file.own_path_bytes_max]u8 = undefined;
    const fetched = try path_in(&fetched_buffer, working_dir, "file");
    const extension = book_extension(fetched) orelse return null;
    var books_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = try made_folder(&books_buffer, documents, list);
    const path = try free_name(out, folder, title, extension);
    if (os.failed(linux.rename(fetched, path))) return error.NotSaved;
    assert(path.len > folder.len);
    return path;
}

/// The extension of the book at `path`, by its bytes: null for none noface opens.
fn book_extension(path: [:0]const u8) ?[]const u8 {
    const data = file.map(path) catch return null;
    defer file.unmap(data);
    const kind = formats.kind(data) orelse return null;
    return switch (kind) {
        .epub => "epub",
        .pdf => "pdf",
        .device => null, // A device's own format, which only its store sends
    };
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

/// The working folder of `data_dir` removed, in the background: whether it goes is no
/// matter, as the next saving clears it first.
pub fn clear(data_dir: []const u8) void {
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folder = working(&folder_buffer, data_dir) catch return;
    const argv = [_:null]?[*:0]const u8{ "/bin/rm", "-rf", folder };
    const job = started(&argv) orelse return;
    assert(job.pid > 0);
}

/// A book's path in `folder` named after `title`, not yet taken: the title made a file's
/// name (`file_name`), with a number after it where one is there already.
fn free_name(
    out: *[file.own_path_bytes_max]u8,
    folder: []const u8,
    title: []const u8,
    extension: []const u8,
) ![:0]const u8 {
    assert(folder.len > 0);
    var name_buffer: [name_bytes_max]u8 = undefined;
    const name = file_name(&name_buffer, title);
    assert(name.len > 0);
    // A number for each article of the name saved before: as many as there are files
    for (1..std.math.maxInt(u16)) |number| {
        var full_buffer: [name_bytes_max + 16]u8 = undefined;
        const full = if (number == 1)
            try std.fmt.bufPrint(&full_buffer, "{s}.{s}", .{ name, extension })
        else
            try std.fmt.bufPrint(&full_buffer, "{s} {d}.{s}", .{ name, number, extension });
        const path = try path_in(out, folder, full);
        if (!file.exists(path)) return path;
    }
    return error.NoName;
}

/// `title` as a file's name, into `buffer`: what a file system's name can't hold, or a
/// reader wouldn't want in one, made spaces, runs of them one, cut on a character to
/// fit; "Article" for a title with nothing left.
fn file_name(buffer: *[name_bytes_max]u8, title: []const u8) []const u8 {
    assert(buffer.len > "Article".len);
    var length: u32 = 0;
    var space = true; // None at the start
    for (title) |byte| {
        const kept = byte >= 0x80 or std.ascii.isAlphanumeric(byte) or
            std.mem.indexOfScalar(u8, " -_,.'()&!", byte) != null;
        const c: u8 = if (kept and byte != ' ') byte else ' ';
        if (c == ' ' and space) continue;
        if (length == buffer.len) break;
        buffer[length] = c;
        length += 1;
        space = c == ' ';
    }
    // Never ending on half a character, a space or a dot (a hidden file's)
    var lead = length; // Where the last character starts
    while (lead > 0 and (buffer[lead - 1] & 0xc0) == 0x80) lead -= 1;
    if (lead > 0) {
        const wanted = std.unicode.utf8ByteSequenceLength(buffer[lead - 1]) catch 1;
        if (length - (lead - 1) < wanted) length = lead - 1;
    }
    while (length > 0 and (buffer[length - 1] == ' ' or buffer[length - 1] == '.')) length -= 1;
    if (length == 0) return "Article";
    assert(length <= buffer.len);
    return buffer[0..length];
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

test "an article's title is made a file's name a file system holds" {
    var buffer: [name_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("Why async Rust", file_name(&buffer, "Why async Rust?"));
    try std.testing.expectEqualStrings("a b c", file_name(&buffer, "a/b:c"));
    try std.testing.expectEqualStrings("Article", file_name(&buffer, "...///"));
    try std.testing.expectEqualStrings("Caf\u{e9}", file_name(&buffer, "Caf\u{e9}"));
    var many: [name_bytes_max + 20]u8 = undefined;
    @memset(&many, 'y');
    try std.testing.expectEqual(@as(usize, name_bytes_max), file_name(&buffer, &many).len);
}

test "a date is written as EPUB's modified date wants it" {
    var buffer: [iso_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", iso_date(&buffer, 0));
    try std.testing.expectEqualStrings("2026-12-18T10:30:05Z", iso_date(&buffer, 1797589805));
}
