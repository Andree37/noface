//! The library's index: every book as a record of fixed size and its texts, kept on the
//! user drive and read through windows. It's a cache, never the truth: builder.zig builds it from
//! the device's catalog, the books found and what was set by hand, and builds it again when
//! they change or a file of it is damaged. docs/ARCHITECTURE.md, "The library's index".
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
const unicode = @import("../text/unicode.zig");
const catalog = @import("../model/catalog.zig");
const sort_key = @import("../model/sort_key.zig");
const file = @import("../sys/file.zig");
const calls = @import("../sys/calls.zig");
const heartbeat = @import("../sys/heartbeat.zig");
const files = @import("files.zig");
const saved_file = @import("../base/saved_file.zig");
const test_paths = @import("../sys/test_paths.zig");

/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.library);

/// The files a build writes: the records, the texts, and the ids of the books coming down.
pub const Data = enum { records, text, coming };

/// The path in `dir` of the file of `data` that build `generation` wrote, a name no other has.
pub fn data_path(
    buffer: []u8,
    dir: []const u8,
    data: Data,
    generation: u64,
) error{NoSpaceLeft}![:0]const u8 {
    assert(dir.len > 0);
    assert(generation != 0);
    return std.fmt.bufPrintSentinel(buffer, "{s}/{t}-{x:0>16}", .{ dir, data, generation }, 0);
}

/// A text field kept: a title, author or series is cut to this, at a whole character.
pub const text_bytes_max: u32 = sort_key.text_bytes_max;
/// The texts of a book: two paths, six other texts, their lengths, and a 0 after each.
pub const blob_bytes_max: u32 = 8 * 2 + 2 * (files.path_bytes_max + 1) + 6 * (text_bytes_max + 1);

pub const Record = extern struct {
    last: u64,
    added: u64,
    device_last: u64,
    seconds_read: u64,
    /// The words left from its place, 0 with `words_known` unset when they aren't known.
    words_left: u32,
    /// The book's own words a minute (`catalog.Entry.wpm`), 0 while still learning.
    wpm: u32,
    /// Where its texts start in the text file.
    text_offset: u64,
    /// A walked book's file as it was read, for the next build to tell whether it changed;
    /// 0 for a book of the device's.
    file_size: u64,
    file_modified: i64,
    text_len: u32,
    series_index: f32,
    /// The device's own latest place for it from any device (`catalog.Entry.outside`): its
    /// position, and when, in seconds since 1970, 0 for none.
    outside_short: u32,
    outside_last: u32,
    percent: u8,
    device_percent: u8,
    flags: Flags,
    /// Of every byte before it, by which a record torn by a crash is told.
    checksum: u32 = 0,

    /// What a record says of its book in a bit or two each, in the two bytes they have.
    pub const Flags = packed struct(u16) {
        finished: bool = false,
        /// `words_left` is known.
        words_known: bool = false,
        /// Its series was set by hand: what the book itself says is no longer kept.
        series_by_hand: bool = false,
        /// Copied onto the device rather than bought or sent (`catalog.Entry.sideloaded`).
        sideloaded: bool = false,
        /// Listed by the device's catalog or found by noface's walk (`catalog.Origin`).
        origin: Found = .device,
        cover: catalog.CoverState = .none,
        /// A `catalog.Availability`, as its number.
        availability: u2 = 0,
        /// Zeros.
        unused: u5 = 0,

        /// The book's origin, as `Found.of` kept it: its exact inverse.
        pub fn book_origin(flags: Flags) catalog.Origin {
            assert(flags.origin.named());
            const book_origin_found: catalog.Origin = switch (flags.origin) {
                .device => .device,
                .epub => .{ .walked = .epub },
                .pdf => .{ .walked = .pdf },
                .locked_pdf => .{ .walked = .locked_pdf },
                .by_name => .{ .walked = .by_name },
                _ => @panic("a record's origin is checked as it's read"),
            };
            assert(Found.of(book_origin_found) == flags.origin);
            return book_origin_found;
        }

        /// Whether a book of its origin may have its cover.
        fn cover_fits(flags: Flags) bool {
            return flags.cover.fits(flags.book_origin());
        }
    };

    /// `catalog.Origin` in three bits: the device's, or found by noface's walk and of
    /// which `catalog.Format`. Bits that name none of these are a damaged record's.
    pub const Found = enum(u3) {
        device,
        epub,
        pdf,
        locked_pdf,
        by_name,
        _,

        /// Whether it's one of the values named, as `of` gives.
        pub fn named(found: Found) bool {
            return switch (found) {
                .device, .epub, .pdf, .locked_pdf, .by_name => true,
                _ => false,
            };
        }

        pub fn of(book_origin: catalog.Origin) Found {
            const found: Found = switch (book_origin) {
                .device => .device,
                .walked => |walked_as| switch (walked_as) {
                    .epub => .epub,
                    .pdf => .pdf,
                    .locked_pdf => .locked_pdf,
                    .by_name => .by_name,
                },
            };
            assert(found.named());
            assert((found == .device) == (book_origin == .device));
            return found;
        }
    };

    /// The book's own speed, or that it isn't learned yet.
    pub fn set_wpm(r: *Record, wpm: ?u32) void {
        r.wpm = wpm orelse 0;
        assert((r.wpm != 0) == (wpm != null and wpm.? > 0));
    }

    /// The book's own speed, when learned.
    pub fn wpm_known(r: *const Record) ?u32 {
        return if (r.wpm == 0) null else r.wpm;
    }

    /// The words left from the book's place, or that they aren't known.
    pub fn set_words_left(r: *Record, words: ?u64) void {
        r.words_left = @intCast(@min(words orelse 0, std.math.maxInt(u32)));
        r.flags.words_known = words != null;
        if (!r.flags.words_known) assert(r.words_left == 0);
    }

    /// Sets the checksum, as the record is now: last, before it's written.
    pub fn seal(r: *Record) void {
        r.invariants();
        r.checksum = r.checksum_now();
    }

    /// Whether the checksum matches what the record holds.
    pub fn sound(r: *const Record) bool {
        comptime assert(@offsetOf(Record, "checksum") == @sizeOf(Record) - 4);
        return r.checksum == r.checksum_now();
    }

    fn checksum_now(r: *const Record) u32 {
        const bytes = std.mem.asBytes(r)[0..@offsetOf(Record, "checksum")];
        assert(bytes.len == @sizeOf(Record) - 4);
        return @truncate(std.hash.Wyhash.hash(0x7265, bytes));
    }

    pub fn invariants(r: *const Record) void {
        assert(r.percent <= 100);
        assert(r.flags.availability <= @backingInt(catalog.Availability.downloading));
        assert(r.flags.unused == 0);
        assert(r.text_len <= blob_bytes_max);

        assert(r.flags.origin.named());
        assert(r.flags.cover_fits());
    }
};

comptime {
    assert(@sizeOf(Record) == 88);
    assert(@offsetOf(Record, "device_last") == 16);
    assert(@offsetOf(Record, "device_percent") == 81);
    assert(@offsetOf(Record, "flags") == 82);
    assert(@sizeOf(Record.Flags) == 2);
    assert(@offsetOf(Record, "wpm") == @offsetOf(Record, "words_left") + @sizeOf(u32));
    assert(blob_bytes_max < std.math.maxInt(u16) * 8);
}

/// The texts of a book, as kept in its blob, in this order.
const Field = enum(u3) { path, title, author, series, thumbnail, key, kind, guid };

/// The kind and version of the index's files, raised with a change in how a record is written
/// or anything in it worked out: what each version changed is in docs/SAVED_DATA.md.
pub const file_format: saved_file.Format = .{ .magic = "NFLB".*, .version = 20 };

/// The print of what the test "an index is written as its version's recorded print"
/// (builder.zig) builds, recorded again whenever `file_format`'s version is raised.
pub const made_by_print: u64 = 0xfae048986f9d6121;

pub const file_head_bytes: u32 = saved_file.head_bytes;

pub const Header = extern struct {
    /// Its version, and the build it describes as its key, which its data files' heads name
    /// too.
    head: saved_file.Head,
    /// Books listed: ids from 0.
    count: u32,
    /// Books on the device, listed or hidden.
    local: u32,
    /// Books coming down, listed or hidden.
    downloading: u32,
    /// Books hidden, after those listed: ids from `count`.
    hidden: u32 = 0,
    sources: Sources,
    text_size: u64,
    /// Of every byte before it.
    checksum: u64 = 0,

    /// The header of build `generation`, built from `sources` into `built`.
    pub fn of_build(build: u64, built: Built, sources: Sources) Header {
        assert(build != 0);
        assert(built.local <= @as(u64, built.count) + built.hidden);
        assert(built.downloading <= @as(u64, built.count) + built.hidden);
        return .{
            .head = file_format.head(build),
            .count = built.count,
            .local = built.local,
            .downloading = built.downloading,
            .hidden = built.hidden,
            .sources = sources,
            .text_size = built.text_size,
        };
    }

    /// What a build made: its books, counted as `Header`'s fields of the same names, and
    /// its text file's size.
    pub const Built = struct {
        count: u32,
        local: u32,
        downloading: u32,
        hidden: u32 = 0,
        text_size: u64,
    };

    /// The build the header describes, which its data files' heads name too.
    pub fn generation(h: *const Header) u64 {
        assert(h.head.key != 0);
        return h.head.key;
    }

    /// Every book's record, listed and hidden alike.
    pub fn records(h: *const Header) u32 {
        const books = @as(u64, h.count) + h.hidden;
        assert(books <= std.math.maxInt(u32));
        return @intCast(books);
    }

    /// The ids of the books listed, or of those hidden.
    pub fn ids(h: *const Header, part: Part) Ids {
        const result: Ids = switch (part) {
            .listed => .{ .first = 0, .len = h.count },
            .hidden => .{ .first = h.count, .len = h.hidden },
        };
        assert(result.first + result.len <= h.records());
        assert(result.len <= h.records());
        return result;
    }

    /// Sets the checksum, as the header is now: last, before it's written.
    pub fn seal(h: *Header) void {
        h.checksum = checksum_of(h);
        assert(h.valid());
    }

    /// Whether the header reads as whole and of this format, a build's number its key.
    pub fn valid(h: *const Header) bool {
        const key = file_format.key_of(std.mem.asBytes(&h.head)) orelse return false;
        if (key == 0) return false;
        if (h.checksum != checksum_of(h)) return false;
        if (@as(u64, h.count) + h.hidden > std.math.maxInt(u32)) return false;
        return h.local <= h.records() and h.downloading <= h.records();
    }

    fn checksum_of(h: *const Header) u64 {
        comptime assert(@offsetOf(Header, "checksum") == @sizeOf(Header) - 8);
        const bytes = std.mem.asBytes(h)[0..@offsetOf(Header, "checksum")];
        assert(bytes.len == @sizeOf(Header) - 8);
        return std.hash.Wyhash.hash(0x6e66, bytes);
    }
};

/// The books the library lists, or those hidden from it (model/hidden.zig), each its own
/// run of ids.
pub const Part = enum {
    listed,
    hidden,

    /// The part book `e` is in.
    pub fn of(e: *const catalog.Entry) Part {
        const part: Part = if (e.hidden) .hidden else .listed;
        assert((part == .hidden) == e.hidden);
        return part;
    }
};

/// A run of ids: `len` of them from `first`.
pub const Ids = struct { first: u32, len: u32 };

/// What an index was built from: when any differs, it's built again.
pub const Sources = extern struct {
    catalog_size: u64 = 0,
    catalog_modified: i64 = 0,
    overrides_size: u64 = 0,
    overrides_modified: i64 = 0,
    /// The list of hidden books (model/hidden.zig).
    hidden_size: u64 = 0,
    hidden_modified: i64 = 0,
    /// The books noface's walk found, by their paths alone (`builder.sources_now`).
    walked: u64 = 0,
    /// Where the books are (`builder.places_hash`).
    places: u64 = 0,
};

/// A book read back: its entry, with its texts in `text`, and which record it is.
pub const Slot = struct {
    entry: catalog.Entry = undefined,
    /// Null while it holds none.
    id: ?u32 = null,
    text: [blob_bytes_max]u8 = undefined,

    pub fn holds(s: *const Slot) bool {
        if (s.id != null) assert(s.entry.percent <= 100);
        return s.id != null;
    }
};

/// How an index is read: how much of each of its files is mapped at once, and the heartbeat
/// that beats as that moves, null in the tests.
pub const Reading = struct {
    records_window: u32 = 16 << 20,
    text_window: u32 = 32 << 20,
    heartbeat: ?[*:0]const u8,
};

/// The least each of `Reading`'s windows may be.
pub const records_window_min = file.Window.bytes_min(@sizeOf(Record));
pub const text_window_min = file.Window.bytes_min(blob_bytes_max);

/// An index open: its header, and its files, each read through a window.
pub const Index = struct {
    dir: []const u8,
    header: Header,
    records_file: file.Window,
    text_file: file.Window,
    /// The ids of the books coming down.
    coming_file: file.Window,
    beats: heartbeat.Beats,

    /// The index in `dir`, or an error when it's missing or doesn't read as whole.
    pub fn open(dir: []const u8, reading: Reading) !Index {
        return open_as(dir, reading, try read_header(dir));
    }

    /// The index in `dir` as `header` says it is: for a build, before its header is written.
    pub fn open_as(dir: []const u8, reading: Reading, header: Header) !Index {
        assert(header.downloading <= header.records());
        const generation = header.generation();
        var ix: Index = .{
            .dir = dir,
            .header = header,
            .records_file = try open_data(dir, .records, generation, reading.records_window),
            .text_file = undefined,
            .coming_file = undefined,
            .beats = .start(reading.heartbeat),
        };
        errdefer ix.records_file.close();
        ix.text_file = try open_data(dir, .text, generation, reading.text_window);
        errdefer ix.text_file.close();
        ix.coming_file = try open_data(dir, .coming, generation, reading.records_window);
        errdefer ix.coming_file.close();
        try ix.check_whole();
        return ix;
    }

    pub fn close(ix: *Index) void {
        assert(ix.records_file.size >= file_head_bytes);
        assert(ix.text_file.size == ix.header.text_size);
        ix.records_file.close();
        ix.text_file.close();
        ix.coming_file.close();
    }

    /// Whether every file is as long as the header says, and every book reads as whole.
    fn check_whole(ix: *Index) !void {
        const header = &ix.header;
        const records_bytes = @as(u64, header.records()) * @sizeOf(Record);
        const coming_bytes = @as(u64, header.downloading) * @sizeOf(u32);
        if (ix.records_file.size != file_head_bytes + records_bytes) return error.Damaged;
        if (ix.coming_file.size != file_head_bytes + coming_bytes) return error.Damaged;
        if (ix.text_file.size != header.text_size) return error.Damaged;
        for (0..header.downloading) |i| {
            const bytes = try ix.read_from(&ix.coming_file, coming_at(@intCast(i)), @sizeOf(u32));
            const id = std.mem.bytesToValue(u32, bytes[0..@sizeOf(u32)]);
            if (id >= header.records()) return error.Damaged;
        }
        for (0..header.records()) |id| try ix.check(@intCast(id));
        assert(header.downloading <= header.records());
    }

    /// The `len` bytes at `offset` of `window`, one of the index's, good until it's read again.
    fn read_from(ix: *Index, window: *file.Window, offset: u64, len: u32) ![]const u8 {
        assert(len > 0);
        assert(offset >= file_head_bytes);
        if (!window.holds(offset, len)) ix.beats.when_due();
        return window.at(offset, len);
    }

    /// As `read_from`, of an index that read as whole when it was opened.
    fn read_whole(ix: *Index, window: *file.Window, offset: u64, len: u32) []const u8 {
        assert(offset + len <= window.size);
        return ix.read_from(window, offset, len) catch |err| {
            std.debug.panic("the library's index can't be read any more: {t}", .{err});
        };
    }

    /// The id of the `i`th of the books that were coming down as it was built.
    pub fn coming(ix: *Index, i: u32) u32 {
        assert(i < ix.header.downloading);
        const bytes = ix.read_whole(&ix.coming_file, coming_at(i), @sizeOf(u32));
        return std.mem.bytesToValue(u32, bytes[0..@sizeOf(u32)]);
    }

    fn coming_at(i: u32) u64 {
        return file_head_bytes + @as(u64, i) * @sizeOf(u32);
    }

    fn record_at(id: u32) u64 {
        return file_head_bytes + @as(u64, id) * @sizeOf(Record);
    }

    /// Whether book `id`'s record and texts read as whole: once, as it's opened.
    fn check(ix: *Index, id: u32) !void {
        assert(id < ix.header.records());
        const bytes = try ix.read_from(&ix.records_file, record_at(id), @sizeOf(Record));
        const r = std.mem.bytesToValue(Record, bytes[0..@sizeOf(Record)]);
        if (!r.sound()) return error.Damaged;
        if (r.text_len == 0 or r.text_len > blob_bytes_max) return error.Damaged;
        if (r.text_offset < file_head_bytes) return error.Damaged;
        if (r.text_offset > ix.text_file.size) return error.Damaged;
        if (r.text_len > ix.text_file.size - r.text_offset) return error.Damaged;
        try check_book(&r, try ix.read_from(&ix.text_file, r.text_offset, r.text_len));
    }

    /// Book `id`'s record, checked as the index opened (`check`) and each time it was
    /// written since (`write_record`), so not hashed again here.
    pub fn record(ix: *Index, id: u32) Record {
        assert(id < ix.header.records());
        const bytes = ix.read_whole(&ix.records_file, record_at(id), @sizeOf(Record));
        const r = std.mem.bytesToValue(Record, bytes[0..@sizeOf(Record)]);
        r.invariants();
        return r;
    }

    fn blob(ix: *Index, r: *const Record) []const u8 {
        assert(r.text_len > 0);
        return ix.read_whole(&ix.text_file, r.text_offset, r.text_len);
    }

    /// Book `id`, its texts in the window mapped: good until another book's are read.
    pub fn entry(ix: *Index, id: u32) catalog.Entry {
        const r = ix.record(id);
        var texts: [8][:0]const u8 = undefined;
        const whole = split_blob(ix.blob(&r), &texts);
        assert(whole);
        const e = ix.entry_of(id, &r, &texts);
        e.cover_invariants();
        return e;
    }

    /// Book `id` without its texts, all empty, and so nothing said of its cover.
    pub fn numbers(ix: *Index, id: u32) catalog.Entry {
        const r = ix.record(id);
        const none: [8][:0]const u8 = @splat("");
        const e = ix.entry_of(id, &r, &none);
        assert(e.title.len == 0);
        return e;
    }

    /// Book `id` read into `slot`, its texts copied: valid after the index is closed.
    pub fn read(ix: *Index, id: u32, slot: *Slot) void {
        const r = ix.record(id);
        const bytes = ix.blob(&r);
        assert(bytes.len <= slot.text.len);
        @memcpy(slot.text[0..bytes.len], bytes);
        var texts: [8][:0]const u8 = undefined;
        const whole = split_blob(slot.text[0..bytes.len], &texts);
        assert(whole);
        slot.entry = ix.entry_of(id, &r, &texts);
        slot.entry.cover_invariants();
        slot.id = id;
        assert(slot.holds());
    }

    /// Book `id`'s entry from its record `r` and texts.
    fn entry_of(
        ix: *const Index,
        id: u32,
        r: *const Record,
        texts: *const [8][:0]const u8,
    ) catalog.Entry {
        assert(id < ix.header.records());
        var e = entry_from(r, texts);
        e.hidden = id >= ix.header.count;
        assert(e.hidden == (ix.header.ids(.hidden).first <= id));
        return e;
    }

    /// Writes book `id`'s record, listed or hidden, over the old one in place, and reads it
    /// back through the window: `CantWrite` when that doesn't show it byte for byte.
    pub fn write_record(ix: *Index, id: u32, r: *Record) !void {
        assert(id < ix.header.records());
        assert(ix.dir.len > 0);
        r.seal();
        r.invariants();
        var path_buffer: [files.path_bytes_max]u8 = undefined;
        const path = try data_path(&path_buffer, ix.dir, .records, ix.header.generation());
        if (!files.write_at(path, record_at(id), std.mem.asBytes(r))) return error.CantWrite;
        const now = ix.read_whole(&ix.records_file, record_at(id), @sizeOf(Record));
        if (!std.mem.eql(u8, now, std.mem.asBytes(r))) return error.CantWrite;
    }

    /// Writes the header afresh, beside the old one and then over it.
    pub fn write_header(ix: *Index) !void {
        assert(ix.dir.len > 0);
        try write_header_to(ix.dir, &ix.header);
    }
};

pub fn write_header_to(dir: []const u8, header: *Header) !void {
    assert(dir.len > 0);
    header.seal();
    var path_buffer: [files.path_bytes_max]u8 = undefined;
    const path = try path_in(&path_buffer, dir, "header");
    var buffer: [@sizeOf(Header)]u8 = undefined;
    var out: file.Beside = undefined;
    try out.create(path, &buffer);
    defer out.abandon();
    out.writer.write(std.mem.asBytes(header));
    const size = try out.finish();
    assert(size == @sizeOf(Header));
    try out.replace();
}

fn read_header(dir: []const u8) !Header {
    assert(dir.len > 0);
    var path_buffer: [files.path_bytes_max]u8 = undefined;
    const path = try path_in(&path_buffer, dir, "header");
    var buffer: [@sizeOf(Header) + 1]u8 = undefined;
    const bytes = file.read_system(path, &buffer);
    if (bytes.len != @sizeOf(Header)) return error.Damaged;
    const header = std.mem.bytesToValue(Header, bytes[0..@sizeOf(Header)]);
    if (!header.valid()) return error.Damaged;
    return header;
}

/// Removes the files in `dir`, the index's folder, but the header and those of the build it
/// names: another build's, and what a noface stopped while building or sorting left.
pub fn remove_others(dir: [:0]const u8) void {
    const Others = struct {
        dir: []const u8,
        kept: [kept_max][:0]const u8 = undefined,
        kept_count: u32 = 0,

        const kept_max = 1 + std.enums.values(Data).len;

        fn entry(others: *@This(), name: []const u8, is_dir: bool) void {
            assert(name.len > 0);
            if (is_dir) return;
            var path_buffer: [files.path_bytes_max]u8 = undefined;
            const path = path_in(&path_buffer, others.dir, name) catch return;
            for (others.kept[0..others.kept_count]) |kept| {
                if (std.mem.eql(u8, kept, path)) return;
            }
            files.remove(path);
        }
    };
    assert(dir.len > 0);
    var buffers: [Others.kept_max][files.path_bytes_max]u8 = undefined;
    var others: Others = .{ .dir = dir };
    others.kept[0] = path_in(&buffers[0], dir, "header") catch return;
    others.kept_count = 1;
    const built: ?Header = read_header(dir) catch null;
    if (built) |header| {
        for (std.enums.values(Data), buffers[1..], others.kept[1..]) |data, *buffer, *kept| {
            kept.* = data_path(buffer, dir, data, header.generation()) catch return;
        }
        others.kept_count = Others.kept_max;
    }
    const listing = calls.each_entry(dir, &others, Others.entry);
    if (listing != .whole) log.info("library: files left behind not all found", .{});
}

/// A data file of the index, checked to be of the build `generation`.
fn open_data(dir: []const u8, data_of: Data, generation: u64, window: u32) !file.Window {
    assert(window > 0);
    var path_buffer: [files.path_bytes_max]u8 = undefined;
    var data: file.Window = try .open(
        try data_path(&path_buffer, dir, data_of, generation),
        window,
    );
    errdefer data.close();
    if (data.size < file_head_bytes) return error.Damaged;
    if (!file_format.holds(try data.at(0, file_head_bytes), generation)) return error.Damaged;
    assert(data.size >= file_head_bytes);
    return data;
}

/// Whether `r`, sound, and its texts in `blob` are as a build would have written them.
fn check_book(r: *const Record, blob: []const u8) error{Damaged}!void {
    assert(blob.len == r.text_len);
    if (r.percent > 100 or r.device_percent > 100) return error.Damaged;
    if (r.flags.availability > @backingInt(catalog.Availability.downloading)) {
        return error.Damaged;
    }
    if (r.flags.unused != 0) return error.Damaged;
    if (!r.flags.origin.named()) return error.Damaged;
    if (r.text_len > blob_bytes_max) return error.Damaged;
    var texts: [8][:0]const u8 = undefined;
    if (!split_blob(blob, &texts)) return error.Damaged;
    const has_picture_path = texts[@backingInt(Field.thumbnail)].len > 0;
    if (r.flags.cover != .none and !has_picture_path) return error.Damaged;
    if (!r.flags.cover_fits()) return error.Damaged;
    assert(r.text_len > 0);
}

/// A book outside an index, as a build sorts it: its record, then its texts.
pub const Loose = struct {
    bytes: []const u8,

    pub const bytes_max: u32 = @sizeOf(Record) + blob_bytes_max;

    /// Book `e` written into `buffer`, its series set by hand or not.
    pub fn of(buffer: *[bytes_max]u8, e: *const catalog.Entry, series_by_hand: bool) Loose {
        const len = write_blob(buffer[@sizeOf(Record)..], e);
        var r = record_of(e, 0, len);
        r.flags.series_by_hand = series_by_hand;
        r.seal();
        buffer[0..@sizeOf(Record)].* = std.mem.toBytes(r);
        assert(@sizeOf(Record) + len <= bytes_max);
        return .{ .bytes = buffer[0 .. @sizeOf(Record) + len] };
    }

    /// The book `of` wrote as `bytes`, read back from a file.
    pub fn read(bytes: []const u8) error{Damaged}!Loose {
        if (bytes.len < @sizeOf(Record)) return error.Damaged;
        const loose: Loose = .{ .bytes = bytes };
        const r = loose.record();
        if (!r.sound()) return error.Damaged;
        if (r.text_len != loose.blob().len) return error.Damaged;
        try check_book(&r, loose.blob());
        return loose;
    }

    pub fn record(loose: *const Loose) Record {
        assert(loose.bytes.len >= @sizeOf(Record));
        return std.mem.bytesToValue(Record, loose.bytes[0..@sizeOf(Record)]);
    }

    pub fn blob(loose: *const Loose) []const u8 {
        assert(loose.bytes.len >= @sizeOf(Record));
        return loose.bytes[@sizeOf(Record)..];
    }

    /// Its entry, whose texts are in `bytes`.
    pub fn entry(loose: *const Loose) catalog.Entry {
        const r = loose.record();
        var texts: [8][:0]const u8 = undefined;
        const whole = split_blob(loose.blob(), &texts);
        assert(whole);
        const e = entry_from(&r, &texts);
        e.cover_invariants();
        return e;
    }
};

/// The entry of a book whose record is `r` and texts `texts`, not hidden.
fn entry_from(r: *const Record, texts: *const [8][:0]const u8) catalog.Entry {
    r.invariants();
    const e: catalog.Entry = .{
        .path = texts[@backingInt(Field.path)],
        .title = texts[@backingInt(Field.title)],
        .author = texts[@backingInt(Field.author)],
        .percent = r.percent,
        .last = r.last,
        .finished = r.flags.finished,
        .seconds_read = r.seconds_read,
        .words_left = if (r.flags.words_known) r.words_left else null,
        .wpm = r.wpm_known(),
        .device_percent = r.device_percent,
        .device_last = r.device_last,
        .thumbnail = unless_empty(texts[@backingInt(Field.thumbnail)]),
        .cover = r.flags.cover,
        .file_size = r.file_size,
        .file_modified = r.file_modified,
        .added = r.added,
        .availability = @fromBackingInt(r.flags.availability),
        .key = texts[@backingInt(Field.key)],
        .kind = texts[@backingInt(Field.kind)],
        .guid = texts[@backingInt(Field.guid)],
        .sideloaded = r.flags.sideloaded,
        .origin = r.flags.book_origin(),
        .outside = if (r.outside_last > 0)
            .{ .short = r.outside_short, .last = r.outside_last }
        else
            null,
        .series = if (unless_empty(texts[@backingInt(Field.series)])) |name|
            .{ .name = name, .index = r.series_index }
        else
            null,
    };
    assert(e.percent <= 100);
    return e;
}

/// A text kept, or null for the empty one that stands for none.
fn unless_empty(text: [:0]const u8) ?[:0]const u8 {
    return if (text.len > 0) text else null;
}

/// The eight texts of a blob (their lengths, u16 each, then each followed by a 0) into
/// `out`: false when it doesn't read as whole, or as `write_blob` would have written it.
fn split_blob(bytes: []const u8, out: *[8][:0]const u8) bool {
    assert(bytes.len <= blob_bytes_max);
    if (bytes.len < 16) return false;
    var at: u32 = 16;
    for (out, 0..) |*text, i| {
        const len = std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little);
        if (len > field_bytes_max(@fromBackingInt(@intCast(i)))) return false;
        if (at + len + 1 > bytes.len or bytes[at + len] != 0) return false;
        text.* = bytes[at .. at + len :0];
        at += len + 1;
    }
    assert(at <= bytes.len);
    return at == bytes.len;
}

/// The longest text a blob keeps in `field`.
fn field_bytes_max(field: Field) u32 {
    return switch (field) {
        .path, .thumbnail => files.path_bytes_max,
        .title, .author, .series, .key, .kind, .guid => text_bytes_max,
    };
}

/// Writes `e`'s texts as a blob into `out`, each cut to what's kept, a 0 inside one, which
/// would end it early, as a space: its length.
pub fn write_blob(out: *[blob_bytes_max]u8, e: *const catalog.Entry) u32 {
    var texts: [8][]const u8 = undefined;
    texts[@backingInt(Field.path)] = cut(e.path, field_bytes_max(.path));
    texts[@backingInt(Field.thumbnail)] = cut(e.thumbnail orelse "", field_bytes_max(.thumbnail));
    texts[@backingInt(Field.title)] = clip(e.title);
    texts[@backingInt(Field.author)] = clip(e.author);
    texts[@backingInt(Field.series)] = if (e.series) |s| clip(s.name) else "";
    texts[@backingInt(Field.key)] = clip(e.key);
    texts[@backingInt(Field.kind)] = clip(e.kind);
    texts[@backingInt(Field.guid)] = clip(e.guid);
    var at: u32 = 16;
    for (texts, 0..) |text, i| {
        std.mem.writeInt(u16, out[i * 2 ..][0..2], @intCast(text.len), .little);
        @memcpy(out[at..][0..text.len], text);
        std.mem.replaceScalar(u8, out[at..][0..text.len], 0, ' ');
        out[at + text.len] = 0;
        at += @intCast(text.len + 1);
    }
    assert(at <= blob_bytes_max);
    assert(at >= 16 + 8);
    return at;
}

/// The start of `text`, at most `max` bytes.
fn cut(text: []const u8, max: u32) []const u8 {
    assert(max > 0);
    const result = text[0..@min(text.len, max)];
    assert(result.len <= max);
    return result;
}

/// `text` cut to `text_bytes_max` bytes, at a whole UTF-8 character.
pub fn clip(text: []const u8) []const u8 {
    if (text.len <= text_bytes_max) return text;
    const end = unicode.start_at_or_before(text, text_bytes_max);
    assert(end <= text_bytes_max);
    assert(end + 3 >= text_bytes_max);
    return text[0..end];
}

/// The record of entry `e`, its texts at `text_offset` (`text_len` long).
pub fn record_of(e: *const catalog.Entry, text_offset: u64, text_len: u32) Record {
    assert(text_len <= blob_bytes_max);
    e.cover_invariants();
    const series_index = if (e.series) |s| s.index else 0;
    var r: Record = .{
        .last = e.last,
        .added = e.added,
        .device_last = e.device_last,
        .seconds_read = e.seconds_read,
        .words_left = 0,
        .wpm = 0,
        .text_offset = text_offset,
        .file_size = e.file_size,
        .file_modified = e.file_modified,
        .text_len = text_len,
        .series_index = if (std.math.isInf(series_index)) 0 else series_index,
        .outside_short = if (e.outside) |o| o.short else 0,
        .outside_last = if (e.outside) |o| @intCast(@min(o.last, std.math.maxInt(u32))) else 0,
        .percent = @intCast(@min(e.percent, 100)),
        .device_percent = @intCast(@min(e.device_percent, 100)),
        .flags = .{
            .finished = e.finished,
            .sideloaded = e.sideloaded,
            .origin = .of(e.origin),
            .cover = e.cover,
            .availability = @backingInt(e.availability),
        },
    };
    r.set_words_left(e.words_left);
    r.set_wpm(e.wpm);
    r.seal();
    assert(r.text_offset == text_offset);
    return r;
}

test "a book's record and texts read back as the entry they were made from" {
    const e: catalog.Entry = .{
        .path = "/mnt/us/documents/Dune.kfx",
        .title = "Dune",
        .author = "Herbert, Frank",
        .percent = 40,
        .last = 99,
        .finished = true,
        .seconds_read = 600,
        .words_left = 12000,
        .wpm = 240,
        .device_percent = 30,
        .device_last = 98,
        .thumbnail = "/t/dune.jpg",
        .file_size = 1 << 20,
        .file_modified = 1_700_000_000,
        .added = 5,
        .availability = .downloading,
        .key = "B000",
        .kind = "EBOK",
        .guid = "g",
        .outside = .{ .short = 4321, .last = 1_800_000_000 },
        .series = .{ .name = "The Dune Saga", .index = 1.5 },
    };
    var bytes: [blob_bytes_max]u8 = undefined;
    const len = write_blob(&bytes, &e);
    const r = record_of(&e, 0, len);
    var texts: [8][:0]const u8 = undefined;
    try std.testing.expect(split_blob(bytes[0..len], &texts));
    const back = entry_from(&r, &texts);
    const info = @typeInfo(catalog.Entry).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (T == []const u8 or T == [:0]const u8) {
            try std.testing.expectEqualStrings(@field(e, name), @field(back, name));
        } else if (T == ?[:0]const u8) {
            try std.testing.expectEqualStrings(@field(e, name).?, @field(back, name).?);
        } else if (T == ?catalog.Series) {
            try std.testing.expectEqualStrings(e.series.?.name, back.series.?.name);
            try std.testing.expectEqual(e.series.?.index, back.series.?.index);
        } else {
            try std.testing.expectEqual(@field(e, name), @field(back, name));
        }
    }
    try std.testing.expect(!split_blob(bytes[0 .. len - 1], &texts));
}

test "words left not known read back as not known, not as none left" {
    var e: catalog.Entry = .{
        .path = "/a.kfx",
        .title = "A",
        .author = "",
        .percent = 0,
        .last = 0,
        .words_left = null,
    };
    var bytes: [blob_bytes_max]u8 = undefined;
    const len = write_blob(&bytes, &e);
    var texts: [8][:0]const u8 = undefined;
    try std.testing.expect(split_blob(bytes[0..len], &texts));
    const r_unknown = record_of(&e, 0, len);
    try std.testing.expect(r_unknown.sound());
    try std.testing.expectEqual(@as(?u64, null), entry_from(&r_unknown, &texts).words_left);
    e.words_left = 0;
    const r_none = record_of(&e, 0, len);
    try std.testing.expectEqual(@as(?u64, 0), entry_from(&r_none, &texts).words_left);
}

test "a 0 inside a text reads back as a space, the texts after it whole" {
    const e: catalog.Entry = .{
        .path = "/a.kfx",
        .title = "One\x00Two",
        .author = "Someone",
        .percent = 0,
        .last = 0,
    };
    var bytes: [blob_bytes_max]u8 = undefined;
    const len = write_blob(&bytes, &e);
    var texts: [8][:0]const u8 = undefined;
    try std.testing.expect(split_blob(bytes[0..len], &texts));
    try std.testing.expectEqualStrings("One Two", texts[@backingInt(Field.title)]);
    try std.testing.expectEqualStrings("Someone", texts[@backingInt(Field.author)]);
}

test "a series' place is kept as given, none as none, and one past any number as 0" {
    const places = [_]f32{ 2.5, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) };
    const kept = [_]f32{ 2.5, std.math.nan(f32), 0, 0 };
    for (places, kept) |place, want| {
        const e: catalog.Entry = .{
            .path = "/a.kfx",
            .title = "A",
            .author = "",
            .percent = 0,
            .last = 0,
            .series = .{ .name = "S", .index = place },
        };
        const got = record_of(&e, 0, 0).series_index;
        try std.testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(got)));
    }
}

test "every flag a record keeps reads back both ways, with each cover and origin" {
    const base: catalog.Entry = .{
        .path = "/mnt/us/documents/a.epub",
        .title = "A",
        .author = "",
        .percent = 0,
        .last = 0,
        .thumbnail = "/d/cover-0000000000000001",
    };
    var bytes: [blob_bytes_max]u8 = undefined;
    var texts: [8][:0]const u8 = undefined;
    const origins = [_]catalog.Origin{
        .device,
        .{ .walked = .epub },
        .{ .walked = .pdf },
        .{ .walked = .locked_pdf },
        .{ .walked = .by_name },
    };
    comptime assert(origins.len == std.enums.values(catalog.Format).len + 1);
    comptime assert(origins.len == std.enums.values(Record.Found).len);
    for ([_]bool{ false, true }) |on| {
        for (origins) |origin| {
            for (std.enums.values(catalog.CoverState)) |cover| {
                const locked = origin == .walked and origin.walked == .locked_pdf;
                const flags: Record.Flags = .{ .origin = .of(origin), .cover = cover };
                if (!flags.cover_fits()) continue;
                var e = base;
                e.finished = on;
                e.sideloaded = on;
                e.words_left = if (on) 7 else null;
                e.availability = if (on) .downloading else .local;
                e.origin = origin;
                e.cover = cover;
                const len = write_blob(&bytes, &e);
                var r = record_of(&e, 0, len);
                r.flags.series_by_hand = on;
                r.seal();
                const back_bytes = std.mem.asBytes(&r).*;
                const back_record = std.mem.bytesToValue(Record, &back_bytes);
                try std.testing.expect(back_record.sound());
                try std.testing.expect(split_blob(bytes[0..len], &texts));
                const back = entry_from(&back_record, &texts);
                try std.testing.expectEqual(on, back.finished);
                try std.testing.expectEqual(on, back.sideloaded);
                try std.testing.expectEqual(e.words_left, back.words_left);
                try std.testing.expectEqual(on, back_record.flags.series_by_hand);
                try std.testing.expectEqual(e.origin, back.origin);
                try std.testing.expectEqual(Record.Found.of(origin), back_record.flags.origin);
                try std.testing.expectEqual(locked, back.needs_password());
                try std.testing.expectEqual(e.availability, back.availability);
                try std.testing.expectEqual(cover, back.cover);
            }
        }
    }
}

test "a header that changed after it was sealed doesn't read as whole" {
    const built: Header.Built = .{ .count = 3, .local = 2, .downloading = 0, .text_size = 100 };
    var h: Header = .of_build(7, built, .{});
    h.seal();
    try std.testing.expect(h.valid());
    h.count = 4;
    try std.testing.expect(!h.valid());
    h.seal();
    try std.testing.expect(h.valid());
}

/// Whether an index whose one book has a path `path_len` bytes long, and every other text empty,
/// reads as whole.
fn test_check_path(path_len: u16) !void {
    var blob: [blob_bytes_max]u8 = @splat(0);
    std.mem.writeInt(u16, blob[0..2], path_len, .little);
    @memset(blob[16..][0..path_len], 'x');
    const blob_len: u32 = 16 + @as(u32, path_len) + 8;
    try test_check_text(blob[0..blob_len], blob_len);
}

/// Whether an index of one book, its record giving its texts as `text_len` bytes, reads as whole
/// with `text` all its text file has.
fn test_check_text(text: []const u8, text_len: u32) !void {
    assert(text.len <= blob_bytes_max);
    const e: catalog.Entry = .{ .path = "", .title = "", .author = "", .percent = 0, .last = 0 };
    const r = record_of(&e, file_head_bytes, text_len);
    const built: Header.Built = .{
        .count = 1,
        .local = 1,
        .downloading = 0,
        .text_size = file_head_bytes + text.len,
    };
    const generation = 1;
    const head = file_format.head(generation);
    var dir_buffer: [64]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "index");
    defer test_paths.remove_folder(dir);
    const contents = [_][]const u8{ std.mem.asBytes(&r), text, "" };
    for (std.enums.values(Data), contents) |data, bytes| {
        var whole: [file_head_bytes + blob_bytes_max]u8 = undefined;
        whole[0..file_head_bytes].* = std.mem.toBytes(head);
        @memcpy(whole[file_head_bytes..][0..bytes.len], bytes);
        var path_buffer: [96]u8 = undefined;
        const path = try data_path(&path_buffer, dir, data, generation);
        try std.testing.expect(file.write_small(path, whole[0 .. file_head_bytes + bytes.len]));
    }
    var ix = try Index.open_as(dir, .{ .heartbeat = null }, .of_build(generation, built, .{}));
    ix.close();
}

test "a text file shorter than its one book's texts reads as damage" {
    const all_empty: [16 + 8]u8 = @splat(0);
    try test_check_text(&all_empty, all_empty.len);
    try std.testing.expectError(error.Damaged, test_check_text(all_empty[0..1], all_empty.len));
}

test "what's in the index's folder but its header and its build's files is removed" {
    var dir_buffer: [64]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "index-others");
    defer test_paths.remove_folder(dir);
    const built: Header.Built = .{ .count = 0, .local = 0, .downloading = 0, .text_size = 0 };
    const generation = 0xab;
    var header: Header = .of_build(generation, built, .{});
    const left = [_][]const u8{
        "records",                 "text-00000000000000ac", "coming-00000000000000ac.tmp",
        "records-00000000000000a", "titles-0.run",          "header.tmp",
    };
    const its_own = [_][]const u8{
        "records-00000000000000ab", "text-00000000000000ab", "coming-00000000000000ab",
    };
    var buffer: [96]u8 = undefined;
    for (left ++ its_own) |name| {
        try std.testing.expect(file.write_small(try path_in(&buffer, dir, name), "left"));
    }
    try write_header_to(dir, &header);
    remove_others(dir);
    for (left) |name| {
        try std.testing.expect(!file.exists(try path_in(&buffer, dir, name)));
    }
    for (its_own) |name| try std.testing.expect(file.exists(try path_in(&buffer, dir, name)));
    files.remove(try path_in(&buffer, dir, "header"));
    remove_others(dir);
    for (its_own) |name| {
        try std.testing.expect(!file.exists(try path_in(&buffer, dir, name)));
    }
}

test "a text longer than any kept reads as damage, built again, though its record is sound" {
    try test_check_path(@intCast(files.path_bytes_max));
    try std.testing.expectError(error.Damaged, test_check_path(files.path_bytes_max + 1));
    const lengths_adding_up = 4200;
    comptime assert(lengths_adding_up > files.path_bytes_max);
    try std.testing.expectError(error.Damaged, test_check_path(lengths_adding_up));
}
