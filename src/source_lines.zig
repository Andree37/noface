//! A file of web addresses noface keeps in its data folder, one a line with its title
//! after a tab, and any fields of the store's own after another (`Line`), in a `Store`:
//! the reading lists followed (reading_lists.zig), and the
//! catalogs browsed (opds_catalogs.zig). A reader may write one over USB too: a line
//! starting with # is a note, kept as it is whenever noface writes the file again. A
//! store may name lines it holds before its file is ever written (`defaults`): read as
//! the file while there's none, and written with the file the first time noface
//! changes it, so one taken out stays out. Its file is mapped and read through a line
//! at a time, however long, so it takes no memory: only what a pass keeps of it is
//! copied (`Store.page`). A UTF-8 byte order mark, as an editor may write first, is
//! passed over. So is its folders' file (`Store.folders`), a line for every line ever
//! saved into.
//!
//! A file says the version of what it holds on a note line of its own, "# version N",
//! written under its header as noface makes it (`version_line`), among the notes it
//! starts with, before its first line (a reader's note further on never says one); a
//! file without one, written before versions were, is of the first. One of a version
//! newer than this noface's, written by a later noface, reads as holding nothing, and
//! is never written over, so going back to an older noface loses none of it; and so
//! does one whose version line says no version noface has had (`version_of`), as a
//! hand may leave it.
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

/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.source_lines);

/// The most of a line's title kept, cut on a character: a card's line, the model's.
pub const title_bytes_max = catalog.source_title_bytes_max;
/// What a rewriting writes through.
const rewrite_buffer_bytes = 4096;
/// The seed of a line's key: what the reading lists' waiting file has named its lists by
/// since it was first written (reading_lists.zig, whose links' keys are seeded 0).
const key_seed = 1;

/// The version of what the files hold: 1, the first, its lines as `line_in` reads them.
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

/// The version `data`, a file's bytes, says it holds: the first note line saying one
/// among the notes it starts with, else the first version, as files written before
/// versions were hold. Null when that line says no version noface has had: no number,
/// or one below the first, as a hand may leave it, which noface can't tell how to read.
// Assertions: it only reads outside data, a file's bytes, of any length
fn version_of(data: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |text| {
        if (!std.mem.startsWith(u8, text, "#")) break; // Past the notes it starts with
        if (!std.mem.startsWith(u8, text, version_mark)) continue;
        const number = std.mem.trim(u8, text[version_mark.len..], " \r");
        const said = std.fmt.parseInt(u32, number, 10) catch return null;
        return if (said >= 1) said else null;
    }
    return 1;
}

/// A line, as the file gives it: its address; its title, empty on a line written
/// before titles were kept or by hand without one; and what follows the title's tab,
/// a store's own fields (a catalog's search, opds_catalogs.zig), empty for none, which
/// a store without any passes over.
pub const Line = struct { address: []const u8, title: []const u8, rest: []const u8 };

/// The hex digits a key is written in, on a line of a file of keys.
pub const key_hex_bytes = 16;

/// `key_of` written in hex, as files of keys keep it, into `buffer`.
pub fn key_hex(buffer: *[key_hex_bytes]u8, key_of: u64) []const u8 {
    // Ignored: the buffer holds any 64-bit number's digits
    const hex = std.fmt.bufPrint(buffer, "{x:0>16}", .{key_of}) catch unreachable;
    assert(hex.len == key_hex_bytes);
    return hex;
}

/// A file of keyed lines in the data folder, only ever grown, a line at a time: each a
/// key (`key_hex`), a tab, and what the file keeps for it, its version said on its first
/// line as a store's file says its own (`version_of`), a file without one of the first.
/// Read through whole, mapped, a line at a time (`pass`), so it takes no memory however
/// long it grows. One of an older version than its own is read as the store says
/// (`older`); one of a newer, a later noface's, or whose version line says no version
/// (`version_of`), reads as nothing, and is never written.
pub const Keyed = struct {
    name: []const u8,
    version: u32,
    /// What a file of an older version becomes: its lines read as its own version's,
    /// and kept, lines added after them (`read`), where every older version's lines
    /// read the same; or read as holding nothing, and made again as a line is next
    /// added (`none`), where losing them loses nothing a reader keeps.
    older: enum { read, none },

    /// What a pass read its file as: of its own version; none there, or empty; of an
    /// older or a newer version; or there and not read this time.
    pub const From = enum {
        file,
        none,
        older,
        newer,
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
            return .{ .data = "", .from = .unread }; // Its version unknown: never written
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

    /// `line` added at the foot of its file in `data_dir`, read by a pass just made as
    /// `from`: the file made first, its version's line at its head, where it held none
    /// of its own version. Whether it was.
    pub fn add(k: Keyed, data_dir: []const u8, from: From, line: []const u8) bool {
        assert(from.growable());
        assert(std.mem.indexOfScalar(u8, line, '\n') == null); // One line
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
    // Ignored: sized for any version
    const line = std.fmt.bufPrint(buffer, version_format, parts) catch unreachable;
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
    const length = unicode.start_at_or_before(title, fits); // Never half a character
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

/// The line `text` gives: its address (`address_in`), the title after the tab that
/// follows it, trimmed, or empty for none, and the rest after the title's own tab,
/// trimmed; null for none.
pub fn line_in(text: []const u8) ?Line {
    const address = address_in(text) orelse return null;
    // The address is a slice of the text: what follows it is the rest
    const address_end = @intFromPtr(address.ptr) - @intFromPtr(text.ptr) + address.len;
    assert(address_end <= text.len);
    const rest = text[address_end..];
    const tabbed = std.mem.startsWith(u8, rest, "\t");
    // To the next tab, if there's one: a title may be a field among others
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
        assert(n.name_len > 0); // A first character fits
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

/// A file's bytes as a pass over it reads them: mapped from the file (`mapping`), past
/// any byte order mark it starts with, or nothing for an empty one or one of a newer
/// version, or the store's defaults while it has no file.
pub const Mapped = struct {
    data: []const u8,
    from: enum { file, empty, newer, defaults },
    /// The file's whole mapping, `data` and its mark, while `from` is `file`.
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

/// A file of lines in the data folder: its `name`, the note it starts with when noface
/// writes it first (`header`), and the lines read as its own while there's none
/// (`defaults`, each ended with a newline, or none); and its folders' file beside it
/// (`folders`, `Keyed`): the folder each line's books are saved in, one a line, the
/// line's key, a tab, the folder's name. A line's is written the first time its folder
/// is wanted (`folder_of`), the folder named after its title then, and never written
/// again: a line retitled after, by hand or by noface naming an untitled one, keeps
/// saving its books in the folder they're in. A line taken out and added again takes its
/// folder back.
pub const Store = struct {
    name: []const u8,
    header: []const u8,
    defaults: []const u8,
    folders: Keyed,

    /// The name of the folder the line of key `line_key` in `data_dir` saves its books in,
    /// into `out`: the one kept for it (`folders`), else, kept for it from now on, the one
    /// named after `title` (model/saved_name.zig `of`), where a line saved into
    /// before folders were kept has its books. Kept only once the folders' file is read
    /// through with none for it, so never a second for a line that has one: named so
    /// again the next time when it can't be kept, or the file can't be read or is a later
    /// noface's.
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
        if (!folders.from.growable()) return named; // Its lines unknown, or a later noface's
        var hex_buffer: [key_hex_bytes]u8 = undefined;
        var line_buffer: [folder_line_bytes_max]u8 = undefined;
        const parts = .{ key_hex(&hex_buffer, line_key), named };
        // Ignored: sized for a key and the longest name
        const line = std.fmt.bufPrint(&line_buffer, "{s}\t{s}", parts) catch unreachable;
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

    /// Its file in `data_dir` mapped (`Mapped`), however long, for the caller to let go
    /// of: null for one that can't be read.
    pub fn mapped(s: Store, data_dir: []const u8) ?Mapped {
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const at = s.path(&path_buffer, data_dir) catch return null;
        const mapping = file.map(at) catch |err| return switch (err) {
            error.NotFound => .{ .data = s.defaults, .from = .defaults },
            error.EmptyFile => .{ .data = "", .from = .empty },
            error.OpenFailed, error.SeekFailed, error.MmapFailed => null,
        };
        // Past a mark an editor writes first (Unicode 16.0, 23.8, "Byte Order Mark"), so
        // its first line is read as any other
        const data = xml.without_mark(mapping);
        // A later noface's, or one whose version line says none: read as nothing
        const readable = if (version_of(data)) |said| said <= version else false;
        if (!readable) {
            file.unmap(mapping);
            return .{ .data = "", .from = .newer };
        }
        assert(data.len <= mapping.len);
        return .{ .data = data, .from = .file, .mapping = mapping };
    }

    /// What a file made by noface starts with: its header, the line saying its version,
    /// and its defaults.
    fn first_parts(s: Store) [3][]const u8 {
        assert(s.header.len > 0);
        assert(std.mem.endsWith(u8, s.header, "\n")); // Its own lines, the version's after
        return .{ s.header, version_line, s.defaults };
    }

    /// Its lines, in the order its file gives them, read into `alloc`, the file copied
    /// whole: none for a file that can't be read. For the tests, which look at every
    /// line; noface reads a line at a time from the mapping (`mapped`).
    pub fn read(s: Store, alloc: std.mem.Allocator, data_dir: []const u8) ![]const Line {
        assert(data_dir.len > 0);
        const m = s.mapped(data_dir) orelse return &.{};
        defer m.done();
        const data = try alloc.dupe(u8, m.data); // Kept past the mapping
        var lines: std.ArrayList(Line) = .empty;
        var texts = std.mem.splitScalar(u8, data, '\n');
        while (texts.next()) |text| {
            try lines.append(alloc, line_in(text) orelse continue);
        }
        assert(lines.items.len <= data.len);
        return lines.items;
    }

    /// `address` added as `title`, at the file's foot: the file made first where there's
    /// none (`first_parts`). Whether the file holds it now (it may have already, kept as
    /// it was); never for a file of a newer version, kept as it is.
    pub fn add(
        s: Store,
        scratch: std.mem.Allocator,
        data_dir: []const u8,
        address: []const u8,
        title: []const u8,
    ) !bool {
        assert(url.fetchable(address));
        assert(url.is_one_word(address)); // Read back whole (`address_in`)
        assert(title.len > 0);
        assert(title.len <= title_bytes_max);
        // One line, its fields apart
        assert(std.mem.indexOfAny(u8, title, "\t\n") == null);
        const m = s.mapped(data_dir) orelse return false; // Past what's read: never grown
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

    /// The file in `data_dir` written again with each line of key `wanted` written as
    /// `with` instead, or left out for none: every other line, a reader's notes and the
    /// file's own among them, kept byte for byte, and a file there wasn't made first
    /// (`first_parts`). A line at a time through a small buffer, beside it and renamed
    /// over it; left as it was if that fails, or it's of a newer version. Whether it was
    /// written.
    pub fn rewrite(s: Store, data_dir: []const u8, wanted: u64, with: ?[]const u8) bool {
        assert(data_dir.len > 0);
        if (with) |text| assert(std.mem.indexOfScalar(u8, text, '\n') == null); // One line
        var path_buffer: [file.own_path_bytes_max]u8 = undefined;
        const at = s.path(&path_buffer, data_dir) catch return false;
        const m = s.mapped(data_dir) orelse return false;
        defer m.done();
        if (m.from == .newer) return false; // A later noface's, kept as it is
        var write_buffer: [rewrite_buffer_bytes]u8 = undefined;
        var out: file.Beside = undefined;
        out.create(at, &write_buffer) catch return false;
        defer out.abandon(); // Left beside, unless put in place
        if (m.from == .defaults) {
            // Made now (`first_parts`): its defaults are what `m` holds, written below
            out.writer.write(s.header);
            out.writer.write(version_line);
        }
        var lines = std.mem.splitScalar(u8, m.data, '\n');
        while (lines.next()) |text| {
            // The file's last line, after its last newline, is empty: none added after it
            if (lines.peek() == null and text.len == 0) break;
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

    /// Its lines from the `first`th on, as many as `out` holds, each named by its title,
    /// else its site, and how many it holds in all: read a line at a time, so only what's
    /// shown is kept, however many there are.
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

/// The folder kept for the line of key `line_key` in `data`, a folders' file's bytes
/// (`Store.folders`), copied into `out`: null for none, or a line damaged, its name one
/// `saved_name.of` wouldn't give. Read through whole, a line at a time, so a line far
/// into it is found.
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
        // Named as a title is, else not a folder of its own (a "..", a path)
        if (!std.mem.eql(u8, saved_name.of(out, name), name)) continue;
        assert(std.mem.indexOfScalar(u8, out[0..name.len], '/') == null);
        return out[0..name.len];
    }
    return null;
}

/// A store for the tests: a note, and one line by default.
const test_store: Store = .{
    .name = "lines.txt",
    .header = "# Lines\n",
    .defaults = "https://d.org/feed\tDefault\n",
    .folders = .{ .name = "lines-folders", .version = 1, .older = .read },
};

test "a line's key is the one the waiting file has kept lists by" {
    // Written by every version that kept a waiting file: never to change
    try std.testing.expectEqual(@as(u64, 0xfdb0abbc0820ceab), key("https://a.org/feed"));
}

test "lines are added once each, the file made with its note and defaults first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var dir_buffer: [file.own_path_bytes_max]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "source-lines");
    defer test_paths.remove_folder(dir);
    const none = (try test_store.read(alloc, dir));
    try std.testing.expectEqual(@as(usize, 1), none.len); // The default, unwritten
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const at = try test_store.path(&path_buffer, dir);
    try std.testing.expect(!file.exists(at));
    try std.testing.expect(try test_store.add(alloc, dir, "https://a.org/feed", "A"));
    try std.testing.expect(try test_store.add(alloc, dir, "https://a.org/feed", "Again"));
    const both = try test_store.read(alloc, dir);
    try std.testing.expectEqual(@as(usize, 2), both.len);
    try std.testing.expectEqualStrings("A", both[1].title); // Kept as first added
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
    try std.testing.expectEqual(@as(usize, 0), (try test_store.read(alloc, dir)).len);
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
    // Written by hand in an editor that marks UTF-8 first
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
    // As a page's head links its feed (list_follow.zig): made one word by `resolve`
    const address = (try url.resolve(alloc, "https://books.example/", "my catalog.xml")).?;
    try std.testing.expect(try test_store.add(alloc, dir, address, "Mine"));
    try std.testing.expect(try test_store.add(alloc, dir, address, "Mine"));
    const lines = try test_store.read(alloc, dir);
    try std.testing.expectEqual(@as(usize, 2), lines.len); // The default, and this once
    try std.testing.expectEqualStrings(address, lines[1].address);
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
    // Past the 256 KB a store's file was once read to, as a reader following many has
    const old_most = 256 << 10;
    var text: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    while (text.items.len <= old_most) : (count += 1) {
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
    try std.testing.expect(try test_store.add(alloc, dir, last, "Again")); // Held already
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
    try std.testing.expectEqual(@as(usize, 2), (try test_store.read(alloc, dir)).len);
    try std.testing.expect(try test_store.add(alloc, dir, "https://c.org/f", "C"));
    // Without its own: the first version's, whatever a note among the lines says
    try std.testing.expectEqual(@as(?u32, 1), version_of("https://a.org/f\n# version 9\n"));
}

test "a file of a newer version reads as nothing and is never written; one without says 1" {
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
    try std.testing.expectEqual(@as(usize, 0), (try test_store.read(alloc, dir)).len);
    try std.testing.expect(!try test_store.add(alloc, dir, "https://b.org/f", "B"));
    try std.testing.expect(!test_store.rewrite(dir, key("https://a.org/f"), null));
    try std.testing.expectEqualStrings(newer, try file.read_whole(alloc, at));
    // Its own version, or none: read as ever
    for ([_][]const u8{ "# version 1\n", "" }) |said| {
        const text = try std.mem.concat(alloc, u8, &.{ said, "https://a.org/f\tA\n" });
        try std.testing.expect(file.write_small(at, text));
        try std.testing.expectEqual(@as(usize, 1), (try test_store.read(alloc, dir)).len);
    }
    try std.testing.expectEqual(@as(?u32, 1), version_of("# Lines\n"));
    // A version line saying none noface has had, as a hand may leave it: as a newer one's
    for ([_][]const u8{ "# version 0\n", "# version one\n" }) |said| {
        const text = try std.mem.concat(alloc, u8, &.{ said, "https://a.org/f\tA\n" });
        try std.testing.expect(file.write_small(at, text));
        try std.testing.expectEqual(@as(usize, 0), (try test_store.read(alloc, dir)).len);
        try std.testing.expect(!test_store.rewrite(dir, key("https://a.org/f"), null));
        try std.testing.expectEqualStrings(text, try file.read_whole(alloc, at));
    }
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
    // A path, then nothing after the tab: neither is a folder of its own
    const damaged = try std.fmt.bufPrint(&damaged_buffer, "{s}\t../x\n{s}\t\n", .{
        key_hex(&hex_buffer, line_key),
        key_hex(&hex_buffer, line_key),
    });
    try std.testing.expect(file.write_small(folders_path, damaged));
    // Named after its title as a file is, then kept whatever it's titled
    var name_buffer: [folder_bytes_max]u8 = undefined;
    const first = test_store.folder_of(dir, line_key, "A/B", &name_buffer);
    try std.testing.expectEqualStrings("A B", first);
    const retitled = test_store.folder_of(dir, line_key, "Other", &name_buffer);
    try std.testing.expectEqualStrings("A B", retitled);
    // Titled by nothing a file's name keeps: the name any saved book has
    const other = key("https://b.org/feed");
    const untitled = test_store.folder_of(dir, other, "???", &name_buffer);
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
    // Other lines' folders, past the 256 KB a store's own file was once read to, then
    // this one's
    const old_most = 256 << 10;
    var hex_buffer: [key_hex_bytes]u8 = undefined;
    var text: std.ArrayList(u8) = .empty;
    var number: u64 = 0;
    while (text.items.len <= old_most) : (number += 1) {
        try text.print(alloc, "{s}\tSome list {d}\n", .{ key_hex(&hex_buffer, number), number });
    }
    const far = key("https://far.org/feed");
    try text.print(alloc, "{s}\tFar\n", .{key_hex(&hex_buffer, far)});
    try std.testing.expect(file.write_small(folders_path, text.items));
    var name_buffer: [folder_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("Far", test_store.folder_of(dir, far, "New", &name_buffer));
    try std.testing.expectEqual(text.items.len, file.size_of(folders_path)); // Never grown
    // One with none kept: kept once, then found, the file grown by its line alone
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
    // A later noface's: read as none kept, and kept as it is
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
    // Its version put right by hand: the folder it kept is there still
    const fixed = try std.mem.concat(alloc, u8, &.{ "# version 1\n", hex, "\tKept\n" });
    try std.testing.expect(file.write_small(folders_path, fixed));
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
    const first = "0000000000000001\tA\n"; // The first version's, which says none
    try std.testing.expect(file.write_small(path, first));
    const kept: Keyed = .{ .name = "keyed", .version = 2, .older = .read };
    const read = kept.pass(dir);
    try std.testing.expectEqualStrings(first, read.data);
    read.done();
    try std.testing.expect(kept.add(dir, read.from, "0000000000000002\tB"));
    const both = first ++ "0000000000000002\tB\n";
    try std.testing.expectEqualStrings(both, try file.read_whole(alloc, path));
    const lost: Keyed = .{ .name = "keyed", .version = 2, .older = .none };
    const none = lost.pass(dir);
    try std.testing.expectEqualStrings("", none.data);
    none.done();
    try std.testing.expect(lost.add(dir, none.from, "0000000000000003\tC"));
    const made = "# version 2\n0000000000000003\tC\n";
    try std.testing.expectEqualStrings(made, try file.read_whole(alloc, path));
}
