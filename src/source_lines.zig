//! Files of web addresses noface keeps in its data folder, one a line with its title
//! (`Store`): the reading lists followed (reading_lists.zig) and the catalogs browsed
//! (opds_catalogs.zig); and files of keyed lines (`Keyed`). Each is mapped and read through
//! a line at a time, so takes no memory. What they hold is in docs/SAVED_DATA.md.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("base/path.zig").path_in;
const file = @import("sys/file.zig");
const url = @import("web/url.zig");
const catalog = @import("model/catalog.zig");
const saved_name = @import("model/saved_name.zig");
const unicode = @import("text/unicode.zig");
const xml = @import("base/xml.zig");
const test_paths = @import("sys/test_paths.zig");

const log = std.log.scoped(.source_lines);

/// The most of a line's title kept, cut on a character: a card's line, the model's.
pub const title_bytes_max = catalog.source_title_bytes_max;
/// What a rewriting writes through.
const rewrite_buffer_bytes = 4096;
/// The seed of a line's key, by which the reading lists' waiting file names its lists: apart
/// from its links' keys, which are seeded 0 (reading_lists.zig).
const key_seed = 1;

/// The version of what the files hold.
pub const version = 1;
/// How a version's note line starts, and how the line is written: its mark, its number.
const version_mark = "# version ";
const version_format = "{s}{d}\n";
/// The line saying this noface's version, written under a file's header.
const version_line = std.fmt.comptimePrint(version_format, .{ version_mark, version });
/// The longest line saying a version: its mark, any number's digits, its newline.
const version_line_bytes_max = std.fmt.count(version_format, .{
    version_mark,
    std.math.maxInt(u32),
});

/// The version `data`, a file's bytes, says it holds, on the first line saying one of the
/// notes it starts with: the first for none, null for a version noface has never had.
fn version_of(data: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |text| {
        const past_the_notes = !std.mem.startsWith(u8, text, "#");
        if (past_the_notes) break;
        if (!std.mem.startsWith(u8, text, version_mark)) continue;
        const number = std.mem.trim(u8, text[version_mark.len..], " \r");
        const said = std.fmt.parseInt(u32, number, 10) catch return null;
        return if (said >= 1) said else null;
    }
    return 1;
}

/// A line, as the file gives it.
pub const Line = struct {
    address: []const u8,
    /// Empty on a line written before titles were kept, or by hand without one.
    title: []const u8,
    /// What follows the title's tab, a store's own fields, a catalog's search among them:
    /// empty for none.
    rest: []const u8,
};

/// The hex digits a key is written in, on a line of a file of keys.
pub const key_hex_bytes = 16;

/// `key_of` written in hex, as files of keys keep it, into `buffer`.
pub fn key_hex(buffer: *[key_hex_bytes]u8, key_of: u64) []const u8 {
    const bytes = std.mem.toBytes(std.mem.nativeToBig(u64, key_of));
    buffer.* = std.fmt.bytesToHex(bytes, .lower);
    return buffer;
}

/// A file of keyed lines in the data folder, only ever grown, a line at a time: each a key
/// (`key_hex`), a tab, and what the file keeps for it, its version said on its first line.
pub const Keyed = struct {
    name: []const u8,
    version: u32,
    older: Older,

    /// What a file of an older version becomes.
    pub const Older = enum {
        /// Its lines are read as its own version's, and kept: where every older version's
        /// lines read the same.
        read,
        /// Read as holding nothing, and made again as a line is next added: where losing
        /// its lines loses nothing a reader keeps.
        none,
    };

    /// What a pass read its file as.
    pub const From = enum {
        /// One whose lines are read as its own version's.
        file,
        /// None there, or an empty one.
        none,
        older,
        newer,
        /// There, and not read this time, or of a version that can't be told.
        unread,

        /// Whether a line may be added after what was read: never to a file not read,
        /// which may hold lines, or to a later noface's.
        pub fn growable(from: From) bool {
            return switch (from) {
                .file, .none, .older => true,
                .newer, .unread => false,
            };
        }
    };

    /// A pass over its file: its bytes, mapped, where they're of its own version, else
    /// nothing; and what they were read from.
    pub const Pass = struct {
        data: []const u8,
        from: From,

        /// Let go of, once the pass is over.
        pub fn done(p: Pass) void {
            if (p.from == .file) file.unmap(p.data) else assert(p.data.len == 0);
        }
    };

    /// Its file in `data_dir` mapped for a pass, for the caller to let go of (`done`).
    pub fn pass(k: Keyed, data_dir: []const u8) Pass {
        assert(data_dir.len > 0);
        assert(k.version > 0);
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const at = path_in(&path_buffer, data_dir, k.name) catch
            return .{ .data = "", .from = .unread };
        const data = file.map(at) catch |err| return .{ .data = "", .from = switch (err) {
            error.NotFound, error.EmptyFile => .none,
            error.OpenFailed, error.SeekFailed, error.MmapFailed => .unread,
        } };
        const said = version_of(data) orelse {
            file.unmap(data);
            return .{ .data = "", .from = .unread };
        };
        if (said == k.version) return .{ .data = data, .from = .file };
        if (said < k.version) {
            switch (k.older) {
                .read => return .{ .data = data, .from = .file },
                .none => {},
            }
        }
        file.unmap(data);
        return .{ .data = "", .from = if (said < k.version) .older else .newer };
    }

    /// What its file in `data_dir` is read as now, which says where a line goes (`add`).
    pub fn read_as(k: Keyed, data_dir: []const u8) From {
        const read = k.pass(data_dir);
        read.done();
        return read.from;
    }

    /// `line` added at the foot of its file in `data_dir`, read by a pass just made as `from`,
    /// the file made first where it held none of its own version. Whether it was.
    pub fn add(k: Keyed, data_dir: []const u8, from: From, line: []const u8) bool {
        assert(from.growable());
        assert(std.mem.indexOfScalar(u8, line, '\n') == null);
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const at = path_in(&path_buffer, data_dir, k.name) catch return false;
        if (from == .file) return file.append_line(at, line);
        var version_buffer: [version_line_bytes_max]u8 = undefined;
        const parts = .{ version_line_of(&version_buffer, k.version), line, "\n" };
        return file.write_parts(at, &parts);
    }
};

/// The line saying version `v`, into `buffer`, as `version_line` says this noface's.
fn version_line_of(buffer: *[version_line_bytes_max]u8, v: u32) []const u8 {
    assert(v > 0);
    const parts = .{ version_mark, v };
    const line = std.fmt.bufPrint(buffer, version_format, parts) catch "";
    assert(line.len > version_mark.len);
    assert(version_of(line) == v);
    return line;
}

/// The longest name of a line's folder: a saved book's file name's.
pub const folder_bytes_max = saved_name.bytes_max;
/// The longest line of a folders' file: a key's digits, a tab, a folder's name.
const folder_line_bytes_max = key_hex_bytes + "\t".len + folder_bytes_max;

/// A line's key, by which others name it: its address's hash.
pub fn key(address: []const u8) u64 {
    assert(address.len > 0);
    return std.hash.Wyhash.hash(key_seed, address);
}

/// `title` cut on a character to `title_bytes_max`, as a line keeps it.
pub fn title_kept(title: []const u8) []const u8 {
    const fits: u32 = @intCast(@min(title.len, title_bytes_max));
    const length = unicode.start_at_or_before(title, fits);
    const kept = title[0..length];
    assert(kept.len <= title_bytes_max);
    return kept;
}

/// The address a line follows: its first word, when that's one noface fetches; null for
/// a blank line, a note (`#`), or anything else.
fn address_in(text: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeAny(u8, text, " \t\r");
    const address = words.next() orelse return null;
    if (address[0] == '#') return null;
    if (!url.fetchable(address)) return null;
    assert(address.len <= text.len);
    return address;
}

/// The line `text` gives, its title and the rest trimmed; null for one that gives no address
/// (`address_in`).
pub fn line_in(text: []const u8) ?Line {
    const address = address_in(text) orelse return null;
    const address_end = @intFromPtr(address.ptr) - @intFromPtr(text.ptr) + address.len;
    assert(address_end <= text.len);
    const rest = text[address_end..];
    const tabbed = std.mem.startsWith(u8, rest, "\t");
    const after = if (tabbed) rest[1..] else "";
    const title_end = std.mem.indexOfScalar(u8, after, '\t');
    const field = after[0 .. title_end orelse after.len];
    const title = std.mem.trim(u8, field, " \r");
    const others = if (title_end) |end| std.mem.trim(u8, after[end + 1 ..], " \r") else "";
    assert(title.len < text.len);
    assert(others.len < text.len);
    return .{ .address = address, .title = title, .rest = others };
}

/// A line as a page shows it: its key, and its name: its line's title, else its site.
pub const Named = struct {
    key: u64,
    name_buffer: [title_bytes_max]u8 = undefined,
    name_len: u32 = 0,

    pub fn name(n: *const Named) []const u8 {
        assert(n.name_len > 0);
        assert(n.name_len <= n.name_buffer.len);
        return n.name_buffer[0..n.name_len];
    }

    /// Named `text`, a title, cut on a character to fit.
    fn titled_as(n: *Named, text: []const u8) void {
        assert(text.len > 0);
        n.name_len = @intCast(unicode.copy_cut(&n.name_buffer, text).len);
        assert(n.name_len > 0);
    }

    /// Named by the site of `address`, having no title.
    fn sited(n: *Named, address: []const u8) void {
        assert(url.fetchable(address));
        n.name_len = @intCast(unicode.copy_cut(&n.name_buffer, url.host(address)).len);
        assert(n.name_len > 0);
    }
};

/// A page of a file's lines: how many it holds, of how many in all.
pub const Shown = struct { filled: u32, count: u32 };

/// A file's bytes as a pass over it reads them, or the store's defaults while it has none.
pub const Mapped = struct {
    data: []const u8,
    from: enum { file, empty, newer, defaults },
    /// The file's whole mapping, `data` and any byte order mark before it, while `from` is
    /// `file`.
    mapping: []const u8 = "",

    /// Nothing: what a file that can't be read holds, for a pass that goes on without.
    pub const none: Mapped = .{ .data = "", .from = .empty };

    /// Let go of, once the pass is over.
    pub fn done(m: Mapped) void {
        if (m.from == .file) file.unmap(m.mapping) else assert(m.mapping.len == 0);
    }

    /// Its first line of key `wanted`, a slice of it: read through, a line at a time;
    /// null for none.
    pub fn line_of(m: Mapped, wanted: u64) ?Line {
        var lines = std.mem.splitScalar(u8, m.data, '\n');
        while (lines.next()) |text| {
            const line = line_in(text) orelse continue;
            if (key(line.address) != wanted) continue;
            assert(line.address.len <= text.len);
            return line;
        }
        return null;
    }
};

/// A file of lines in the data folder.
pub const Store = struct {
    name: []const u8,
    /// The notes it starts with when noface writes it first.
    header: []const u8,
    /// The lines read as its own while it has no file, each ended with a newline.
    defaults: []const u8,
    /// The file beside it of the folder each line's books are saved in.
    folders: Keyed,

    /// The name of the folder the line of key `line_key` in `data_dir` saves its books in, into
    /// `out`: the one kept for it, else one named after `title`, kept for it from now on.
    pub fn folder_of(
        s: Store,
        data_dir: []const u8,
        line_key: u64,
        title: []const u8,
        out: *[folder_bytes_max]u8,
    ) []const u8 {
        assert(data_dir.len > 0);
        assert(title.len > 0);
        const folders = s.folders.pass(data_dir);
        const kept = folder_in(folders.data, line_key, out);
        folders.done();
        if (kept) |folder| return folder;
        const named = saved_name.of(out, title);
        if (!folders.from.growable()) return named;
        var hex_buffer: [key_hex_bytes]u8 = undefined;
        var line_buffer: [folder_line_bytes_max]u8 = undefined;
        const parts = .{ key_hex(&hex_buffer, line_key), named };
        const line = std.fmt.bufPrint(&line_buffer, "{s}\t{s}", parts) catch "";
        assert(line.len == key_hex_bytes + "\t".len + named.len);
        if (!s.folders.add(data_dir, folders.from, line)) log.info("folder not kept", .{});
        assert(named.len > 0);
        return named;
    }

    /// Its path in `data_dir`, into `buffer`.
    fn path(
        s: Store,
        buffer: *[file.own_path_bytes_max]u8,
        data_dir: []const u8,
    ) ![:0]const u8 {
        assert(data_dir.len > 0);
        assert(s.name.len > 0);
        const at = try path_in(buffer, data_dir, s.name);
        assert(at.len > data_dir.len);
        return at;
    }

    /// Its file in `data_dir` mapped, however long, for the caller to let go of, one whose
    /// version can't be told read as a newer one's: null for one that can't be read.
    pub fn mapped(s: Store, data_dir: []const u8) ?Mapped {
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const at = s.path(&path_buffer, data_dir) catch return null;
        const mapping = file.map(at) catch |err| return switch (err) {
            error.NotFound => .{ .data = s.defaults, .from = .defaults },
            error.EmptyFile => .{ .data = "", .from = .empty },
            error.OpenFailed, error.SeekFailed, error.MmapFailed => null,
        };
        // Unicode 23.8
        const data = xml.without_mark(mapping);
        const readable = if (version_of(data)) |said| said <= version else false;
        if (!readable) {
            file.unmap(mapping);
            return .{ .data = "", .from = .newer };
        }
        assert(data.len <= mapping.len);
        return .{ .data = data, .from = .file, .mapping = mapping };
    }

    /// What a file made by noface starts with: its header, all notes, none saying a version,
    /// so the line saying its version after it is the one read; and its defaults.
    fn first_parts(s: Store) [3][]const u8 {
        assert(s.header.len > 0);
        assert(std.mem.endsWith(u8, s.header, "\n"));
        var lines = std.mem.splitScalar(u8, s.header[0 .. s.header.len - "\n".len], '\n');
        while (lines.next()) |line| {
            assert(std.mem.startsWith(u8, line, "#"));
            assert(!std.mem.startsWith(u8, line, version_mark));
        }
        return .{ s.header, version_line, s.defaults };
    }

    /// `address` added as `title`, at the file's foot, the file made first where there's none.
    /// Whether the file holds it now, one it held already kept as it was.
    pub fn add(
        s: Store,
        scratch: std.mem.Allocator,
        data_dir: []const u8,
        address: []const u8,
        title: []const u8,
    ) !bool {
        assert(url.fetchable(address));
        assert(url.is_one_word(address));
        assert(title.len > 0);
        assert(title.len <= title_bytes_max);
        assert(std.mem.indexOfAny(u8, title, "\t\n") == null);
        const m = s.mapped(data_dir) orelse return false;
        const held = m.line_of(key(address)) != null;
        const from = m.from;
        m.done();
        if (held) return true;
        if (from == .newer) return false;
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const at = try s.path(&path_buffer, data_dir);
        if (from == .defaults and !file.write_parts(at, &s.first_parts())) return false;
        const line = try std.fmt.allocPrint(scratch, "{s}\t{s}", .{ address, title });
        const added = file.append_line(at, line);
        if (added) assert(file.exists(at));
        return added;
    }

    /// The file in `data_dir` written again, each line of key `wanted` as `with`, or left out
    /// for null, every other line byte for byte. Whether it was: else it's as it was.
    pub fn rewrite(s: Store, data_dir: []const u8, wanted: u64, with: ?[]const u8) bool {
        assert(data_dir.len > 0);
        if (with) |text| assert(std.mem.indexOfScalar(u8, text, '\n') == null);
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const at = s.path(&path_buffer, data_dir) catch return false;
        const m = s.mapped(data_dir) orelse return false;
        defer m.done();
        if (m.from == .newer) return false;
        var write_buffer: [rewrite_buffer_bytes]u8 = undefined;
        var out: file.Beside = undefined;
        out.create(at, &write_buffer) catch return false;
        defer out.abandon();
        if (m.from == .defaults) {
            const header, const says_version, const defaults = s.first_parts();
            assert(defaults.ptr == m.data.ptr);
            out.writer.write(header);
            out.writer.write(says_version);
        }
        var lines = std.mem.splitScalar(u8, m.data, '\n');
        while (lines.next()) |text| {
            const after_the_last_newline = lines.peek() == null and text.len == 0;
            if (after_the_last_newline) break;
            const line = line_in(text);
            const its = if (line) |l| key(l.address) == wanted else false;
            const written = if (its) with orelse continue else text;
            out.writer.write(written);
            out.writer.write("\n");
        }
        _ = out.finish() catch return false;
        out.replace() catch return false;
        return true;
    }

    /// Its lines from the `first`th on, as many as `out` holds, each named by its title, else
    /// its site, and how many it holds in all.
    pub fn page(s: Store, data_dir: []const u8, first: u32, out: []Named) Shown {
        assert(data_dir.len > 0);
        const m = s.mapped(data_dir) orelse return .{ .filled = 0, .count = 0 };
        defer m.done();
        var count: u32 = 0;
        var filled: u32 = 0;
        var texts = std.mem.splitScalar(u8, m.data, '\n');
        while (texts.next()) |text| {
            const line = line_in(text) orelse continue;
            defer count += 1;
            if (count < first or filled == out.len) continue;
            const named = &out[filled];
            named.* = .{ .key = key(line.address) };
            if (line.title.len > 0) named.titled_as(line.title) else named.sited(line.address);
            filled += 1;
        }
        assert(filled <= count -| first);
        assert(filled <= out.len);
        return .{ .filled = filled, .count = count };
    }
};

/// The folder kept for the line of key `line_key` in `data`, a folders' file's bytes, copied
/// into `out`: null for none, or where its name is none a folder is given.
fn folder_in(data: []const u8, line_key: u64, out: *[folder_bytes_max]u8) ?[]const u8 {
    var hex_buffer: [key_hex_bytes]u8 = undefined;
    const hex = key_hex(&hex_buffer, line_key);
    assert(hex.len < folder_line_bytes_max);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, hex)) continue;
        const named = line[hex.len..];
        if (!std.mem.startsWith(u8, named, "\t")) continue;
        const name = named["\t".len..];
        if (name.len == 0 or name.len > out.len) continue;
        const is_named_as_a_title_is = std.mem.eql(u8, saved_name.of(out, name), name);
        if (!is_named_as_a_title_is) continue;
        assert(std.mem.indexOfScalar(u8, out[0..name.len], '/') == null);
        return out[0..name.len];
    }
    return null;
}

/// More than a store's file was once read to, for the tests.
const far_past_a_few_hundred_kilobytes = 256 << 10;

/// How many lines `store` holds in `dir`, for the tests: a page of none read through.
fn test_count(store: Store, dir: []const u8) u32 {
    var none: [0]Named = .{};
    return store.page(dir, 0, &none).count;
}

/// A store for the tests: a note, and one line by default.
const test_store: Store = .{
    .name = "lines.txt",
    .header = "# Lines\n",
    .defaults = "https://d.org/feed\tDefault\n",
    .folders = .{ .name = "lines-folders", .version = 1, .older = .read },
};

test "a line's key is the one every version's waiting file has kept lists by" {
    try std.testing.expectEqual(@as(u64, 0xfdb0abbc0820ceab), key("https://a.org/feed"));
}

test "lines are added once each, kept as first added, the file made with its defaults first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-lines");
    defer test_paths.remove_folder(dir);
    const only_the_default = test_count(test_store, dir);
    try std.testing.expectEqual(@as(u32, 1), only_the_default);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const at = try test_store.path(&path_buffer, dir);
    try std.testing.expect(!file.exists(at));
    try std.testing.expect(try test_store.add(alloc, dir, "https://a.org/feed", "A"));
    try std.testing.expect(try test_store.add(alloc, dir, "https://a.org/feed", "Again"));
    var both: [2]Named = undefined;
    try std.testing.expectEqual(Shown{ .filled = 2, .count = 2 }, test_store.page(dir, 0, &both));
    try std.testing.expectEqualStrings("A", both[1].name());
    const text = try file.read_whole(alloc, at);
    const want = "# Lines\n# version 1\nhttps://d.org/feed\tDefault\nhttps://a.org/feed\tA\n";
    try std.testing.expectEqualStrings(want, text);
}

test "a line rewritten or taken out, the rest kept; a default taken out stays out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-rewrite");
    defer test_paths.remove_folder(dir);
    try std.testing.expect(test_store.rewrite(dir, key("https://d.org/feed"), null));
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const at = try test_store.path(&path_buffer, dir);
    try std.testing.expectEqualStrings("# Lines\n# version 1\n", try file.read_whole(alloc, at));
    try std.testing.expectEqual(@as(u32, 0), test_count(test_store, dir));
    try std.testing.expect(file.write_small(at, "# Mine\nhttps://a.org/f\nhttps://b.org/f\tB\n"));
    try std.testing.expect(test_store.rewrite(dir, key("https://a.org/f"), "https://a.org/f\tA"));
    const named = "# Mine\nhttps://a.org/f\tA\nhttps://b.org/f\tB\n";
    try std.testing.expectEqualStrings(named, try file.read_whole(alloc, at));
}

test "a page of lines is named by title or site, and counts them all" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-page");
    defer test_paths.remove_folder(dir);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const at = try test_store.path(&path_buffer, dir);
    try std.testing.expect(file.write_small(at, "# N\nhttps://a.org/f\tA's\nhttps://c.org/x\n"));
    var out: [1]Named = undefined;
    try std.testing.expectEqual(Shown{ .filled = 1, .count = 2 }, test_store.page(dir, 0, &out));
    try std.testing.expectEqualStrings("A's", out[0].name());
    try std.testing.expectEqual(Shown{ .filled = 1, .count = 2 }, test_store.page(dir, 1, &out));
    try std.testing.expectEqualStrings("c.org", out[0].name());
}

test "a line's title ends at the next tab, the rest after it a store's own" {
    const hand = line_in("https://a.org/feed\tMy\tList\r").?;
    try std.testing.expectEqualStrings("My", hand.title);
    try std.testing.expectEqualStrings("List", hand.rest);
    const bare = line_in("https://a.org/feed").?;
    try std.testing.expectEqualStrings("", bare.title);
    try std.testing.expectEqualStrings("", bare.rest);
    try std.testing.expectEqualStrings("", line_in("https://a.org/feed\tTitled").?.rest);
    try std.testing.expectEqual(null, line_in("# https://a.org/feed"));
}

test "a file saved with a byte order mark keeps its first line, and loses only the mark" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-mark");
    defer test_paths.remove_folder(dir);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const at = try test_store.path(&path_buffer, dir);
    const marked = "\xef\xbb\xbfhttps://a.org/f\tA\nhttps://b.org/f\tB\n";
    try std.testing.expect(file.write_small(at, marked));
    var out: [2]Named = undefined;
    try std.testing.expectEqual(Shown{ .filled = 2, .count = 2 }, test_store.page(dir, 0, &out));
    try std.testing.expectEqualStrings("A", out[0].name());
    try std.testing.expect(test_store.rewrite(dir, key("https://b.org/f"), null));
    try std.testing.expectEqualStrings("https://a.org/f\tA\n", try file.read_whole(alloc, at));
}

test "an address a page gives with a space in it is added once, and read back whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-space");
    defer test_paths.remove_folder(dir);
    const address = (try url.resolve(alloc, "https://books.example/", "my catalog.xml")).?;
    try std.testing.expect(try test_store.add(alloc, dir, address, "Mine"));
    try std.testing.expect(try test_store.add(alloc, dir, address, "Mine"));
    const it_and_the_default = test_count(test_store, dir);
    try std.testing.expectEqual(@as(u32, 2), it_and_the_default);
    const m = test_store.mapped(dir).?;
    defer m.done();
    try std.testing.expectEqualStrings(address, m.line_of(key(address)).?.address);
}

test "a file far past a few hundred kilobytes is read through, its last line found" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-large");
    defer test_paths.remove_folder(dir);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const at = try test_store.path(&path_buffer, dir);
    var text: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    while (text.items.len <= far_past_a_few_hundred_kilobytes) : (count += 1) {
        try text.print(alloc, "https://site{d}.example.org/feed.xml\tA site's\n", .{count});
    }
    try std.testing.expect(file.write_small(at, text.items));
    var out: [1]Named = undefined;
    const shown = test_store.page(dir, count - 1, &out);
    try std.testing.expectEqual(Shown{ .filled = 1, .count = count }, shown);
    var last_buffer: [url.address_bytes_max]u8 = undefined;
    const last = try std.fmt.bufPrint(&last_buffer, "https://site{d}.example.org/feed.xml", .{
        count - 1,
    });
    const held = try test_store.add(alloc, dir, last, "Again");
    try std.testing.expect(held);
    try std.testing.expectEqual(text.items.len, file.size_of(at));
}

test "a reader's note starting as the version line does, among the lines, says no version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-version-note");
    defer test_paths.remove_folder(dir);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const at = try test_store.path(&path_buffer, dir);
    const noted = "# Lines\n# version 1\nhttps://a.org/f\tA\n# version 2 of my list\n" ++
        "https://b.org/f\tB\n";
    try std.testing.expectEqual(@as(?u32, 1), version_of(noted));
    try std.testing.expect(file.write_small(at, noted));
    try std.testing.expectEqual(@as(u32, 2), test_count(test_store, dir));
    try std.testing.expect(try test_store.add(alloc, dir, "https://c.org/f", "C"));
    const only_a_note_among_the_lines = "https://a.org/f\n# version 9\n";
    try std.testing.expectEqual(@as(?u32, 1), version_of(only_a_note_among_the_lines));
}

test "a file of a newer version, or one that can't be told, reads as nothing, never written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-version");
    defer test_paths.remove_folder(dir);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const at = try test_store.path(&path_buffer, dir);
    const newer = "# Lines\n# version 2\nhttps://a.org/f\tA\n";
    try std.testing.expect(file.write_small(at, newer));
    try std.testing.expectEqual(@as(u32, 0), test_count(test_store, dir));
    try std.testing.expect(!try test_store.add(alloc, dir, "https://b.org/f", "B"));
    try std.testing.expect(!test_store.rewrite(dir, key("https://a.org/f"), null));
    try std.testing.expectEqualStrings(newer, try file.read_whole(alloc, at));
    for ([_][]const u8{ "# version 0\n", "# version one\n" }) |said| {
        const text = try std.mem.concat(alloc, u8, &.{ said, "https://a.org/f\tA\n" });
        try std.testing.expect(file.write_small(at, text));
        try std.testing.expectEqual(@as(u32, 0), test_count(test_store, dir));
        try std.testing.expect(!test_store.rewrite(dir, key("https://a.org/f"), null));
        try std.testing.expectEqualStrings(text, try file.read_whole(alloc, at));
    }
}

test "a file saying its own version, or none, as before versions were, is read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-version-own");
    defer test_paths.remove_folder(dir);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const at = try test_store.path(&path_buffer, dir);
    for ([_][]const u8{ "# version 1\n", "" }) |said| {
        const text = try std.mem.concat(alloc, u8, &.{ said, "https://a.org/f\tA\n" });
        try std.testing.expect(file.write_small(at, text));
        try std.testing.expectEqual(@as(u32, 1), test_count(test_store, dir));
    }
    try std.testing.expectEqual(@as(?u32, 1), version_of("# Lines\n"));
}

test "a line's folder is kept once, and a damaged line of the folders' file passed over" {
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-folders");
    defer test_paths.remove_folder(dir);
    var folders_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folders_path = try path_in(&folders_buffer, dir, test_store.folders.name);
    var hex_buffer: [key_hex_bytes]u8 = undefined;
    const line_key = key("https://a.org/feed");
    var damaged_buffer: [folder_line_bytes_max]u8 = undefined;
    const a_path_then_nothing = try std.fmt.bufPrint(&damaged_buffer, "{s}\t../x\n{s}\t\n", .{
        key_hex(&hex_buffer, line_key),
        key_hex(&hex_buffer, line_key),
    });
    try std.testing.expect(file.write_small(folders_path, a_path_then_nothing));
    var name_buffer: [folder_bytes_max]u8 = undefined;
    const first = test_store.folder_of(dir, line_key, "A/B", &name_buffer);
    try std.testing.expectEqualStrings("A B", first);
    const retitled = test_store.folder_of(dir, line_key, "Other", &name_buffer);
    try std.testing.expectEqualStrings("A B", retitled);
    const other = key("https://b.org/feed");
    const nothing_a_name_keeps = "???";
    const untitled = test_store.folder_of(dir, other, nothing_a_name_keeps, &name_buffer);
    try std.testing.expectEqualStrings("Article", untitled);
}

test "a folders' file far past a few hundred kilobytes is read through, grown once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-folders-large");
    defer test_paths.remove_folder(dir);
    var folders_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folders_path = try path_in(&folders_buffer, dir, test_store.folders.name);
    var hex_buffer: [key_hex_bytes]u8 = undefined;
    var text: std.ArrayList(u8) = .empty;
    var number: u64 = 0;
    while (text.items.len <= far_past_a_few_hundred_kilobytes) : (number += 1) {
        const others = key_hex(&hex_buffer, number);
        try text.print(alloc, "{s}\tSome list {d}\n", .{ others, number });
    }
    const far = key("https://far.org/feed");
    try text.print(alloc, "{s}\tFar\n", .{key_hex(&hex_buffer, far)});
    try std.testing.expect(file.write_small(folders_path, text.items));
    var name_buffer: [folder_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("Far", test_store.folder_of(dir, far, "New", &name_buffer));
    const never_grown = file.size_of(folders_path) == text.items.len;
    try std.testing.expect(never_grown);
    const near = key("https://near.org/feed");
    const kept = test_store.folder_of(dir, near, "Near", &name_buffer);
    try std.testing.expectEqualStrings("Near", kept);
    const grown = file.size_of(folders_path);
    try std.testing.expect(grown > text.items.len);
    for (0..3) |_| {
        const again = test_store.folder_of(dir, near, "Retitled", &name_buffer);
        try std.testing.expectEqualStrings("Near", again);
    }
    try std.testing.expectEqual(grown, file.size_of(folders_path));
}

test "a folders' file is made with its version first; a later noface's is never grown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-folders-version");
    defer test_paths.remove_folder(dir);
    var folders_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folders_path = try path_in(&folders_buffer, dir, test_store.folders.name);
    var hex_buffer: [key_hex_bytes]u8 = undefined;
    const line_key = key("https://a.org/feed");
    const hex = key_hex(&hex_buffer, line_key);
    var name_buffer: [folder_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("A", test_store.folder_of(dir, line_key, "A", &name_buffer));
    const made = try std.mem.concat(alloc, u8, &.{ "# version 1\n", hex, "\tA\n" });
    try std.testing.expectEqualStrings(made, try file.read_whole(alloc, folders_path));
    const newer = try std.mem.concat(alloc, u8, &.{ "# version 2\n", hex, "\tKept\n" });
    try std.testing.expect(file.write_small(folders_path, newer));
    const named = test_store.folder_of(dir, line_key, "Titled", &name_buffer);
    try std.testing.expectEqualStrings("Titled", named);
    try std.testing.expectEqualStrings(newer, try file.read_whole(alloc, folders_path));
}

test "a folders' file whose version a hand made 0 keeps every folder, never written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-folders-zero");
    defer test_paths.remove_folder(dir);
    var folders_buffer: [file.own_path_bytes_max]u8 = undefined;
    const folders_path = try path_in(&folders_buffer, dir, test_store.folders.name);
    var hex_buffer: [key_hex_bytes]u8 = undefined;
    const line_key = key("https://a.org/feed");
    const hex = key_hex(&hex_buffer, line_key);
    const zero = try std.mem.concat(alloc, u8, &.{ "# version 0\n", hex, "\tKept\n" });
    try std.testing.expect(file.write_small(folders_path, zero));
    var name_buffer: [folder_bytes_max]u8 = undefined;
    const other = key("https://b.org/feed");
    try std.testing.expectEqualStrings("B", test_store.folder_of(dir, other, "B", &name_buffer));
    try std.testing.expectEqualStrings(zero, try file.read_whole(alloc, folders_path));
    const put_right = try std.mem.concat(alloc, u8, &.{ "# version 1\n", hex, "\tKept\n" });
    try std.testing.expect(file.write_small(folders_path, put_right));
    const kept = test_store.folder_of(dir, line_key, "Titled", &name_buffer);
    try std.testing.expectEqualStrings("Kept", kept);
}

test "a keyed file of an older version is read as its store says: its lines kept, or none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-keyed-older");
    defer test_paths.remove_folder(dir);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try path_in(&path_buffer, dir, "keyed");
    const first_versions_saying_none = "0000000000000001\tA\n";
    try std.testing.expect(file.write_small(path, first_versions_saying_none));
    const kept: Keyed = .{ .name = "keyed", .version = 2, .older = .read };
    const read = kept.pass(dir);
    try std.testing.expectEqualStrings(first_versions_saying_none, read.data);
    read.done();
    try std.testing.expect(kept.add(dir, read.from, "0000000000000002\tB"));
    const both = first_versions_saying_none ++ "0000000000000002\tB\n";
    try std.testing.expectEqualStrings(both, try file.read_whole(alloc, path));
    const lost: Keyed = .{ .name = "keyed", .version = 2, .older = .none };
    const none = lost.pass(dir);
    try std.testing.expectEqualStrings("", none.data);
    none.done();
    try std.testing.expect(lost.add(dir, none.from, "0000000000000003\tC"));
    const made = "# version 2\n0000000000000003\tC\n";
    try std.testing.expectEqualStrings(made, try file.read_whole(alloc, path));
}
