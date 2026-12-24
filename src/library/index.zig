//! The library's index: every book as a record of fixed size and its texts, kept on the
//! user drive in the data folder's "library" folder and mapped whole. The index is a
//! cache, never the truth: it's built from the device's catalog, the EPUBs and PDFs found
//! and the series set by hand (builder.zig), and built again whenever they change or any
//! of its files doesn't read as whole.
//!
//! Files, each starting with the head every saved file starts with (base/saved_file.zig),
//! its version `file_format`'s and its key the build it belongs to:
//!   records   one `Record` per book, by id (the order the builder found them in): the
//!             books listed, then those hidden (model/hidden.zig), which only the
//!             library's list of hidden books looks through
//!   text      each book's texts, which its record points to
//!   header    the build's number, its counts, what it was built from, and a checksum:
//!             written last, so a build cut short leaves the old header, or none
//!
//! A file is checked whole once, as it's mapped; after that only noface writes it, a
//! record at a time and sealed. None mapped is ever replaced: the user drive's FUSE
//! file system faults on a mapped file renamed over, so the index is closed first.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
const unicode = @import("../text/unicode.zig");
const catalog = @import("../model/catalog.zig");
const file = @import("../sys/file.zig");
const files = @import("files.zig");
const test_paths = @import("../sys/test_paths.zig");
const saved_file = @import("../base/saved_file.zig");

/// The most books the library takes: the physical limit of mapping the index whole in
/// a 32-bit address space, not a choice about the reader. Of the 3 GB Linux leaves a
/// 32-bit program (`address_space_bytes`), the index maps at most half
/// (`index_map_bytes_max`), the rest for noface's regions (setup.zig), its code and the
/// open book's file; of that half the text file takes up to `text_file_bytes_max`, and
/// the records the rest, `@sizeOf(Record)` a book, rounded down to a power of two. It's
/// past what a device holds: its catalog is a database on a 500 MB partition, and a row
/// takes more than 125 bytes; an EPUB is a file, 4 KB at the least, on a drive of 12 GB.
/// A build that finds more lists this many, and says so in the log
/// (builder.zig `Build.add`).
pub const books_max: u32 = @intCast(std.math.floorPowerOfTwo(
    u64,
    (index_map_bytes_max - text_file_bytes_max) / @sizeOf(Record),
));

/// What a 32-bit program can address on Linux: 3 GB of the 4 GB, the kernel the rest.
const address_space_bytes: u64 = 3 << 30;
/// The index's share of the address space, mapped whole: its records and text files.
const index_map_bytes_max: u64 = address_space_bytes / 2;

/// A text field kept: a title, author or series is cut to this, at a whole character.
pub const text_bytes_max: u32 = 256;
/// The texts of a book: two paths, six other texts, their lengths, and a 0 after each.
pub const blob_bytes_max: u32 = 8 * 2 + 2 * (files.path_bytes_max + 1) + 6 * (text_bytes_max + 1);
/// How long the text file may grow, mapped whole beside the records: two thirds of the
/// index's share of the address space (`index_map_bytes_max`), the records the third
/// left. A book's texts are its paths, title, author and a few ids, a few hundred bytes
/// for most, so the two fill together: at `books_max` books, each has room for a text
/// field's most (`text_bytes_max`). A library of longer texts fills the text file
/// first, and a build lists the books it holds and says in the log how many it left
/// out (builder.zig `Build.add`).
pub const text_file_bytes_max: u64 = index_map_bytes_max / 3 * 2;

pub const Record = extern struct {
    last: u64,
    added: u64,
    device_last: u64,
    seconds_read: u64,
    /// Read only with `words_known`. A book's words fit 32 bits: a book is mapped
    /// whole, on a device whose addresses are 32 bits.
    words_left: u32,
    /// The book's own words a minute (`catalog.Entry.wpm`), 0 while still learning:
    /// a learned speed is never under `stats.min_wpm`.
    wpm: u32,
    text_offset: u64, // Where its texts start in the text file
    /// A walked book's file as it was read, so the next build needn't open it again
    /// unless it changed (`builder.LastBuild.known_if`), and its cover made again if it
    /// did; 0 for a book of the device's, which its catalog describes.
    file_size: u64,
    file_modified: i64,
    text_len: u32,
    series_index: f32,
    /// The device's own latest place for it from any device (`catalog.Entry.outside`):
    /// its position, and when, in seconds, 0 for none. Seconds fit 32 bits until 2106.
    outside_short: u32,
    outside_last: u32,
    percent: u8,
    device_percent: u8,
    flags: Flags,
    /// Of every byte before it: a record torn by a crash while written in place
    /// doesn't read as whole, and the index is built again.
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
        /// One of `Found`'s named values: any other doesn't read as whole.
        origin: Found = .device,
        cover: catalog.CoverState = .none,
        /// A `catalog.Availability`, as its number: one past them doesn't read as whole.
        availability: u2 = 0,
        /// None used: zeros in a record that reads as whole.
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
                _ => unreachable, // Refused as the index opened (`Index.check`)
            };
            assert(Found.of(book_origin_found) == flags.origin);
            return book_origin_found;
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

        /// Whether it's one of the values named, as `of` gives: any other is damage.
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
        // Only noface's own books have a cover it makes, and a locked PDF none
        if (r.flags.origin == .device) assert(r.flags.cover == .none or r.flags.cover == .saved);
        assert(r.flags.origin.named());
        if (r.flags.origin == .locked_pdf) assert(r.flags.cover == .none);
    }
};

comptime {
    // A record's layout, as `file_format`'s version has it: moving a field is a new
    // version (the recorded print fails till it's raised), and these say so sooner
    assert(@sizeOf(Record) == 88);
    assert(@offsetOf(Record, "device_last") == 16);
    assert(@offsetOf(Record, "device_percent") == 81);
    assert(@offsetOf(Record, "flags") == 82);
    assert(@sizeOf(Record.Flags) == 2);
    assert(@offsetOf(Record, "wpm") == @offsetOf(Record, "words_left") + @sizeOf(u32));
    assert(@as(u64, books_max) * @sizeOf(Record) + text_file_bytes_max <= index_map_bytes_max);
    // The text file and the records fill together, as `text_file_bytes_max` says
    assert(text_file_bytes_max / books_max == text_bytes_max);
    // The count it's always been. It's worked out from the address space's split and a
    // record's size, so a change to either would move how many books a library can
    // hold, which the reader sees: it fails here, to be decided on its own, never moved
    // by the way
    assert(books_max == 1 << 22);
    assert(blob_bytes_max < std.math.maxInt(u16) * 8);
}

/// The texts of a book, as kept in its blob, in this order.
const Field = enum(u3) { path, title, author, series, thumbnail, key, kind, guid };

/// The index's files, each starting with a head (base/saved_file.zig) of its version,
/// keyed by the build it's part of (`Header.generation`): an index written by a noface
/// that wrote it differently is built again. Its version is raised whenever a record,
/// a blob or the header is written differently, or what's in them is worked out
/// otherwise (the test "an index is written as its version's recorded print", in
/// builder.zig, says when). 8: no book in the cloud without its store key (the device's
/// catalog). 9: each book's own reading speed. 10: a PDF's cover, drawn from its first
/// page. 11: a title written as a shared library names its files, its title alone. 12:
/// an EPUB's cover saved at the library's size, so each EPUB is read again once, and its
/// cover, saved whole before, made again over it as the library first shows it. 13: a
/// book's cover in one state (`catalog.CoverState`), a PDF's made as it's first shown as
/// an EPUB's is, and what noface's walk found by its bytes (`Record.Found`), its flags a
/// packed byte; every book read again once, a cover saved before kept. 14: every file
/// starts with the head every saved file does, its version in it, where a magic named
/// it; and a book the walk listed by its name alone is kept so
/// (`catalog.Format.by_name`), read again at the next build, where 13 kept it as read.
/// 13 and 14 never shipped (0.5.0 wrote 12), and the record's layout is the same, so
/// the second change is folded into 14, not a version of its own. 15: a PDF's own
/// information found where a damaged file keeps it (pdf/: a wrong table's missing
/// objects found, a file without its header read), so a PDF's title, author and
/// whether it's read at all can differ; and an EPUB's title and author have their
/// whitespace stripped and collapsed (EPUB 3.3 Reading Systems 5.3), so it's listed by
/// its tidied name: every book read again, once for both. 16: a PDF the reader now
/// opens where it was refused (pdf/: an object stream's objects found where its header
/// numbers them, fonts and pictures read that weren't), so a cover found unmakeable
/// (`catalog.CoverState.failed`) is tried again: every book read again once. Also in
/// 16, as one raise a release: any book may be hidden, on the device as well as in the
/// cloud (model/hidden.zig names a book the store doesn't know by its path), so the
/// hidden ids hold books on the device and coming down too, which `local` and
/// `downloading` now count with those listed. 17: a PDF the empty password doesn't open
/// kept as locked (`catalog.Format.locked_pdf`), without a cover, so opening it asks for
/// its password straight away, never first trying none; its flags two bytes, its
/// availability among them: every book read again once. 18: a locked PDF kept as an
/// origin of its own (`Record.Found.locked_pdf`), three bits where it was a PDF's two
/// and a bit of its own, so the cover's bits moved: every book read again once. 19: a
/// book of the device's catalog whose title cleans away to nothing (none in its
/// database, or only a file name's leftovers) titled by its file's name, as a walked
/// book is, or else its store key, and a row giving none of them not listed; a file's
/// name with nothing ahead of its only dot (".epub") titled by the whole of it: every
/// book has a title. Also in 19, as one raise a release: a PDF's title and author
/// without a text string's language escape (pdf/info.zig), and a damaged PDF whose
/// trailer is its cross-reference stream's dictionary read with its `/Info` and
/// `/Encrypt` (pdf/xref.zig `recover`), so its title, author and lock are its own.
/// Every book is read again once.
pub const file_format: saved_file.Format = .{ .magic = "NFLB".*, .version = 19 };

/// The print of what the test "an index is written as its version's recorded print"
/// (builder.zig) builds from its folder of books, recorded with `file_format`'s version
/// and raised with it.
pub const made_by_print: u64 = 0xb9e770558522c3bd;

pub const file_head_bytes: u32 = saved_file.head_bytes;

pub const Header = extern struct {
    /// Its version, and the build it describes as its key: the data files' heads name
    /// the same build.
    head: saved_file.Head,
    count: u32, // Books listed: ids from 0
    local: u32, // Books on the device, listed or hidden
    downloading: u32, // Books coming down, listed or hidden
    hidden: u32 = 0, // Books hidden, after those listed: ids from `count`
    sources: Sources,
    text_size: u64,
    checksum: u64 = 0, // Of every byte before it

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
        assert(h.count <= books_max);
        assert(@as(u64, h.count) + h.hidden <= books_max);
        return h.count + h.hidden;
    }

    /// The ids of the books listed, or of those hidden.
    pub fn ids(h: *const Header, part: Part) Ids {
        const result: Ids = switch (part) {
            .listed => .{ .first = 0, .len = h.count },
            .hidden => .{ .first = h.count, .len = h.hidden },
        };
        assert(result.first + result.len <= h.records());
        assert(result.len <= books_max);
        return result;
    }

    /// Sets the checksum, as the header is now: last, before it's written, and only
    /// to a header that reads back as valid.
    pub fn seal(h: *Header) void {
        h.checksum = checksum_of(h);
        assert(h.valid());
    }

    /// Whether the header reads as whole and of this format: a damaged one, or one from
    /// another version of noface, means building again.
    pub fn valid(h: *const Header) bool {
        const key = file_format.key_of(std.mem.asBytes(&h.head)) orelse return false;
        if (key == 0) return false; // No build is 0
        if (h.checksum != checksum_of(h)) return false;
        if (h.count > books_max or h.text_size > text_file_bytes_max) return false;
        if (@as(u64, h.count) + h.hidden > books_max) return false;
        return h.local <= h.records() and h.downloading <= h.records();
    }

    fn checksum_of(h: *const Header) u64 {
        comptime assert(@offsetOf(Header, "checksum") == @sizeOf(Header) - 8);
        const bytes = std.mem.asBytes(h)[0..@offsetOf(Header, "checksum")];
        assert(bytes.len == @sizeOf(Header) - 8);
        return std.hash.Wyhash.hash(0x6e66, bytes);
    }
};

/// The books the library lists, or those hidden from it (model/hidden.zig): each its
/// own run of ids, so nothing that looks through the books listed meets a hidden one.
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
    hidden_size: u64 = 0, // The books hidden (model/hidden.zig)
    hidden_modified: i64 = 0,
    /// The books noface's walk found, by their paths alone (`builder.sources_now`).
    walked: u64 = 0,
    places: u64 = 0, // Where the books are (`builder.places_hash`)
};

/// A book of the index, by id, with a number to sort it by: what the library sorts in
/// memory, 8 bytes a book, for an order or to find books by a key.
pub const Item = struct { id: u32, key: u32 };

/// A book read back: its entry, with its texts in `text`, and which record it is.
pub const Slot = struct {
    entry: catalog.Entry = undefined,
    id: ?u32 = null, // Null while it holds none
    text: [blob_bytes_max]u8 = undefined,

    pub fn holds(s: *const Slot) bool {
        const id = s.id orelse return false;
        assert(id < books_max);
        return true;
    }
};

/// An index open: its header, and its records and texts mapped.
pub const Index = struct {
    dir: []const u8,
    header: Header,
    records_file: []const u8,
    text_file: []const u8,

    /// The index in `dir`, or an error when it's missing or doesn't read as whole.
    pub fn open(dir: []const u8) !Index {
        return open_as(dir, try read_header(dir));
    }

    /// The index in `dir` as `header` says it is: for a build, before its header is
    /// written.
    pub fn open_as(dir: []const u8, header: Header) !Index {
        assert(header.records() <= books_max);
        const records_file = try map_data(dir, "records", header.generation());
        errdefer file.unmap(records_file);
        const text_file = try map_data(dir, "text", header.generation());
        errdefer file.unmap(text_file);
        const ix: Index = .{
            .dir = dir,
            .header = header,
            .records_file = records_file,
            .text_file = text_file,
        };
        const records_bytes = @as(u64, header.records()) * @sizeOf(Record);
        if (records_file.len != file_head_bytes + records_bytes) return error.Damaged;
        if (text_file.len != header.text_size) return error.Damaged;
        for (0..header.records()) |id| try ix.check(@intCast(id));
        assert(ix.records_file.len >= file_head_bytes);
        return ix;
    }

    pub fn close(ix: *Index) void {
        assert(ix.records_file.len >= file_head_bytes);
        assert(ix.text_file.len == ix.header.text_size);
        file.unmap(ix.records_file);
        file.unmap(ix.text_file);
    }

    /// Whether book `id`'s record and texts read as whole: once, as it's opened.
    fn check(ix: *const Index, id: u32) !void {
        const r = ix.record_unchecked(id);
        if (!r.sound()) return error.Damaged;
        if (r.percent > 100 or r.device_percent > 100) return error.Damaged;
        if (r.flags.availability > @backingInt(catalog.Availability.downloading)) {
            return error.Damaged;
        }
        if (r.flags.unused != 0) return error.Damaged;
        if (!r.flags.origin.named()) return error.Damaged;
        if (r.text_len > blob_bytes_max) return error.Damaged;
        if (r.text_offset < file_head_bytes) return error.Damaged;
        if (r.text_offset + r.text_len > ix.text_file.len) return error.Damaged;
        var texts: [8][:0]const u8 = undefined;
        if (!split_blob(ix.blob(&r), &texts)) return error.Damaged;
        // A cover's picture has a place to be kept, and only noface's own books have one
        // it makes (`catalog.Entry.cover_invariants`)
        const cover = r.flags.cover;
        if (cover != .none and texts[@backingInt(Field.thumbnail)].len == 0) return error.Damaged;
        if (r.flags.origin == .device and (cover == .unmade or cover == .failed)) {
            return error.Damaged;
        }
        // A locked PDF has no cover (`catalog.Entry.cover_invariants`)
        if (r.flags.origin == .locked_pdf and cover != .none) return error.Damaged;
    }

    fn record_unchecked(ix: *const Index, id: u32) Record {
        assert(id < ix.header.records());
        const offset = file_head_bytes + @as(u64, id) * @sizeOf(Record);
        // usize: a slice's index, which the records' size, mapped, fits
        const at: usize = @intCast(offset);
        return std.mem.bytesToValue(Record, ix.records_file[at..][0..@sizeOf(Record)]);
    }

    /// Book `id`'s record. Not hashed again: every one was as the index opened
    /// (`check`), and each write since was sealed, and is refused unless the mapping
    /// shows it byte for byte (`write_record`), so a sort, reading each record a few
    /// dozen times, needn't.
    pub fn record(ix: *const Index, id: u32) Record {
        const r = ix.record_unchecked(id);
        r.invariants();
        return r;
    }

    fn blob(ix: *const Index, r: *const Record) []const u8 {
        assert(r.text_offset + r.text_len <= ix.text_file.len);
        const at: usize = @intCast(r.text_offset); // usize: as the text file, mapped, fits
        return ix.text_file[at..][0..r.text_len];
    }

    /// Book `id`, its texts in the mapping: valid while the index is open.
    pub fn entry(ix: *const Index, id: u32) catalog.Entry {
        const r = ix.record(id);
        var texts: [8][:0]const u8 = undefined;
        const whole = split_blob(ix.blob(&r), &texts);
        assert(whole); // Checked as opened, and never written since
        const e = ix.entry_of(id, &r, &texts);
        e.cover_invariants(); // Its texts read: where its cover is kept among them
        return e;
    }

    /// Book `id` without its texts, all empty: for sorting by its numbers first, which
    /// needn't find them. Nothing it says of its cover, kept among its texts, is read.
    pub fn numbers(ix: *const Index, id: u32) catalog.Entry {
        const r = ix.record(id);
        const none: [8][:0]const u8 = @splat("");
        const e = ix.entry_of(id, &r, &none);
        assert(e.title.len == 0);
        return e;
    }

    /// Book `id` read into `slot`, its texts copied: valid after the index is closed.
    pub fn read(ix: *const Index, id: u32, slot: *Slot) void {
        const r = ix.record(id);
        const bytes = ix.blob(&r);
        assert(bytes.len <= slot.text.len);
        @memcpy(slot.text[0..bytes.len], bytes);
        var texts: [8][:0]const u8 = undefined;
        const whole = split_blob(slot.text[0..bytes.len], &texts);
        assert(whole); // Checked as opened, and never written since
        slot.entry = ix.entry_of(id, &r, &texts);
        slot.entry.cover_invariants();
        slot.id = id;
        assert(slot.holds());
    }

    /// Book `id`'s entry from its record `r` and texts: hidden when it's one of those.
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

    /// Writes book `id`'s record over the old one, in place: the mapping sees it. A
    /// book listed or hidden alike, as one opened from the hidden books is read on.
    pub fn write_record(ix: *const Index, id: u32, r: *Record) !void {
        assert(id < ix.header.records());
        assert(ix.dir.len > 0);
        r.seal();
        r.invariants(); // Noface's own, checked before it goes to the drive
        var path_buffer: [files.path_bytes_max]u8 = undefined;
        const path = try path_in(&path_buffer, ix.dir, "records");
        const offset = file_head_bytes + @as(u64, id) * @sizeOf(Record);
        if (!files.write_at(path, offset, std.mem.asBytes(r))) return error.CantWrite;
        // The mapping showing a write made through another handle is the drive's
        // promise, not noface's: one that doesn't keep it is a write that didn't land,
        // and what it shows instead is outside data, compared, never asserted on
        const now = ix.record_unchecked(id);
        if (!std.mem.eql(u8, std.mem.asBytes(&now), std.mem.asBytes(r))) return error.CantWrite;
    }

    /// The text file mapped again, grown to `size` by texts written at its end: for a
    /// build, before its header is written.
    pub fn grow_text(ix: *Index, size: u64) !void {
        assert(size >= ix.text_file.len);
        const text_file = try map_data(ix.dir, "text", ix.header.generation());
        // Checked before the old mapping is let go of: on an error the index is left as
        // it was, its mapping and size alike, so it still closes as whole
        errdefer file.unmap(text_file);
        if (text_file.len != size) return error.Damaged;
        if (size > text_file_bytes_max) return error.TooLarge;
        file.unmap(ix.text_file);
        ix.text_file = text_file;
        ix.header.text_size = size;
        assert(ix.text_file.len == ix.header.text_size);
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

/// A data file of the index mapped whole, checked to be of the build `generation`.
fn map_data(dir: []const u8, name: []const u8, generation: u64) ![]const u8 {
    assert(generation != 0);
    var path_buffer: [files.path_bytes_max]u8 = undefined;
    const data = try file.map(try path_in(&path_buffer, dir, name));
    errdefer file.unmap(data);
    // Another version's, or another build's
    if (!file_format.holds(data, generation)) return error.Damaged;
    assert(data.len >= file_head_bytes);
    return data;
}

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
        // An empty path in the file: no cover
        .thumbnail = if (texts[@backingInt(Field.thumbnail)].len > 0)
            texts[@backingInt(Field.thumbnail)]
        else
            null,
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
        // An empty name in the file: not in a series
        .series = if (texts[@backingInt(Field.series)].len > 0)
            .{ .name = texts[@backingInt(Field.series)], .index = r.series_index }
        else
            null,
    };
    assert(e.percent <= 100);
    return e;
}

/// The eight texts of a blob (their lengths, u16 each, then each followed by a 0) into
/// `out`: false when it doesn't read as whole, or as `write_blob` would have written it.
fn split_blob(bytes: []const u8, out: *[8][:0]const u8) bool {
    assert(bytes.len <= blob_bytes_max);
    if (bytes.len < 16) return false;
    var at: u32 = 16;
    for (out, 0..) |*text, i| {
        const len = std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little);
        // The text file is outside data: a text longer than `write_blob` keeps is damage
        if (len > field_bytes_max(@fromBackingInt(@intCast(i)))) return false;
        if (at + len + 1 > bytes.len or bytes[at + len] != 0) return false;
        text.* = bytes[at .. at + len :0];
        at += len + 1;
    }
    assert(at <= bytes.len);
    return at == bytes.len;
}

/// The longest text a blob keeps in `field`: a path as Linux opens one, any other text
/// cut to `text_bytes_max` (`clip`).
fn field_bytes_max(field: Field) u32 {
    return switch (field) {
        .path, .thumbnail => files.path_bytes_max,
        .title, .author, .series, .key, .kind, .guid => text_bytes_max,
    };
}

/// Writes `e`'s texts as a blob into `out`, each cut to what's kept: its length.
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
        // A 0 inside (outside data) would end the text early: it reads as a space
        for (out[at..][0..text.len]) |*c| {
            if (c.* == 0) c.* = ' ';
        }
        out[at + text.len] = 0;
        at += @intCast(text.len + 1);
    }
    assert(at <= blob_bytes_max);
    assert(at >= 16 + 8);
    return at;
}

/// A path cut to what Linux opens: one longer can't be opened, but is still listed.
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
    // A number to keep, or NaN, a place none was given (kept so); infinity is none of them
    const storable = std.math.isFinite(series_index) or std.math.isNan(series_index);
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
        .series_index = if (storable) series_index else 0,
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
    // Words left not known read back as not known, not as none left
    var unknown = e;
    unknown.words_left = null;
    const r_unknown = record_of(&unknown, 0, len);
    try std.testing.expect(r_unknown.sound());
    try std.testing.expectEqual(@as(?u64, null), entry_from(&r_unknown, &texts).words_left);
    var none_left = e;
    none_left.words_left = 0;
    const r_none = record_of(&none_left, 0, len);
    try std.testing.expectEqual(@as(?u64, 0), entry_from(&r_none, &texts).words_left);
}

test "every flag a record keeps reads back both ways, with each cover and origin" {
    // Read back through the record's bytes, as the index's file holds them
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
                // A device book's cover is the device's own, or none; a locked PDF has none
                if (origin == .device and (cover == .unmade or cover == .failed)) continue;
                const locked = origin == .walked and origin.walked == .locked_pdf;
                if (locked and cover != .none) continue;
                var e = base;
                e.finished = on;
                e.sideloaded = on;
                e.words_left = if (on) 7 else null;
                e.availability = if (on) .downloading else .local;
                e.origin = origin;
                e.cover = cover;
                const len = write_blob(&bytes, &e);
                var r = record_of(&e, 0, len);
                r.flags.series_by_hand = on; // Set by the build, after the record is made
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

/// Whether book 0 of an index whose one blob has a path `path_len` bytes long, and
/// every other text empty, reads as whole: the index made in memory, as if mapped.
fn test_check_path(path_len: u16) !void {
    var text: [file_head_bytes + blob_bytes_max]u8 = @splat(0);
    const blob = text[file_head_bytes..];
    std.mem.writeInt(u16, blob[0..2], path_len, .little);
    @memset(blob[16..][0..path_len], 'x');
    const blob_len: u32 = 16 + @as(u32, path_len) + 8;
    var r: Record = .{
        .last = 0,
        .added = 0,
        .device_last = 0,
        .seconds_read = 0,
        .words_left = 0,
        .wpm = 0,
        .text_offset = file_head_bytes,
        .file_size = 0,
        .file_modified = 0,
        .text_len = blob_len,
        .series_index = 0,
        .outside_short = 0,
        .outside_last = 0,
        .percent = 0,
        .device_percent = 0,
        .flags = .{},
    };
    r.seal();
    var records: [file_head_bytes + @sizeOf(Record)]u8 = undefined;
    @memcpy(records[file_head_bytes..], std.mem.asBytes(&r));
    const ix: Index = .{
        .dir = "/tmp",
        .header = .of_build(1, .{
            .count = 1,
            .local = 0,
            .downloading = 0,
            .text_size = file_head_bytes + blob_len,
        }, .{}),
        .records_file = &records,
        .text_file = text[0 .. file_head_bytes + blob_len],
    };
    try ix.check(0);
}

test "a text whose path is longer than any kept reads as damage, built again, not a crash" {
    // A record is checksummed, but the texts it points to are not: lengths that add up,
    // the path's past what Linux opens, are damage in a file on the user drive
    try test_check_path(@intCast(files.path_bytes_max));
    try std.testing.expectError(error.Damaged, test_check_path(files.path_bytes_max + 1));
    try std.testing.expectError(error.Damaged, test_check_path(4200));
}

test "a text file that didn't grow as written leaves the index as it was, and it closes" {
    var dir_buffer: [64]u8 = undefined;
    const dir = try test_paths.folder_path(&dir_buffer, "index");
    defer test_paths.remove_folder(dir);
    const generation = 7;
    var buffers: [2][80]u8 = undefined;
    var paths: [2][:0]const u8 = undefined;
    for ([_][]const u8{ "records", "text" }, &buffers, &paths) |name, *buffer, *path| {
        path.* = try path_in(buffer, dir, name);
        const head = file_format.head(generation);
        try std.testing.expect(file.write_small(path.*, std.mem.asBytes(&head)));
    }
    defer for (paths) |path| files.remove(path);
    const text_path = paths[1];
    const built: Header.Built = .{
        .count = 0,
        .local = 0,
        .downloading = 0,
        .text_size = file_head_bytes,
    };
    var ix = try Index.open_as(dir, .of_build(generation, built, .{}));
    defer ix.close();
    // Told it grew by 5 bytes that were never written: the file mapped again is shorter
    try std.testing.expectError(error.Damaged, ix.grow_text(file_head_bytes + 5));
    try std.testing.expectEqual(@as(u64, file_head_bytes), ix.header.text_size);
    try std.testing.expectEqual(@as(usize, file_head_bytes), ix.text_file.len);
    // Grown as written, it's mapped at its new size
    var append_buffer: [8]u8 = undefined;
    var w = try file.Writer.append(text_path, &append_buffer);
    w.write("12345");
    const size = try w.finish();
    try ix.grow_text(size);
    try std.testing.expectEqual(@as(u64, file_head_bytes + 5), ix.header.text_size);
}
