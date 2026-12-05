//! What a book laid out by its file (a PDF) was read to hold, saved beside its state so
//! opening it again skips reading every page's text and measuring its pages: each
//! page's text (its paragraph), where that text lays out ink (what the book's box is
//! found from), and each page as measured for its crop, once it has been.
//!
//! All of it depends on the file, on the screen (pages are measured at a quarter of
//! it) and on the code that reads and measures pages. That goes into a key; a saved
//! file with another key is never read, and is written over. The code's part is
//! `version`, raised by hand when reading or measuring finds anything else: the test
//! "what the test PDFs are read to hold is what saved files were made by" fails until
//! it is. The file is read with read(), never mapped: one renamed over on the user drive
//! while mapped faults the program on its next read of the mapping.
//!
//! A page whose measure ran out of memory is saved as not measured: running out
//! depends on what else its memory held then (fonts read in it once the kept ones
//! fill), not on the page, so it's measured again next time.
//!
//! A book opened with a password is never saved: its text would lie on the drive
//! unlocked.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../../model/book.zig");
const page_ink = @import("../../model/page_ink.zig");
const crop = @import("../../render/crop.zig");
const file = @import("../../sys/file.zig");
const state = @import("../../sys/state.zig");
const calls = @import("../../sys/calls.zig");
const memory = @import("../../base/memory.zig");
const pdf_format = @import("../../pdf/format.zig");
const pdf_document = @import("../../pdf/document.zig");
const render = @import("../../render/page.zig");

const magic = "NFFX";

/// Raised by hand when reading a PDF's text or its ink (pdf/text.zig, pdf/text_ink.zig,
/// model/page_ink.zig) or measuring its pages (render/) finds anything else, so saved
/// files are read again; `made_by_print` says when.
/// 1: the first. 2: pages measured with text's contrast (render/page.zig `text_ink`),
/// its faint edges no longer ink; the test PDFs' print the same, their text solid.
/// 3: letters drawn once and painted again at the nearest quarter pixel
/// (render/letters.zig), their edges an eighth of a pixel off at most; the test PDFs'
/// print the same, their letters set on whole pixels.
/// 4: dashed lines drawn with their dashes (render/page.zig `stroke_of`), which before
/// were read from memory already let go of, mostly not drawn at all; the test PDFs'
/// print the same, as they have none.
const version: u64 = 4;

/// The print of what the test PDFs are read and measured to hold (`print_of`) by the code
/// that made `version`'s files. Recorded by hand with `version`, raised with it.
const made_by_print: u64 = 0xb9f02b6fd4d79fe9;

/// How much of the book's start and end the key reads: a file changed in place almost
/// always changes there (a PDF's header, and its cross-reference table and trailer at
/// its end), and its size with them, without reading all of it at every open.
const ends_bytes = 1024;

/// Where a book's saved file is, the key it's saved under, and how many of its pages
/// the file on the drive holds measured: null while there's none for this key.
pub const Store = struct {
    path: [:0]const u8,
    key: u64,
    measured: ?u32 = null,
};

/// What a saved file holds: the book as its format's parse makes it, and each page as
/// measured (null where it wasn't).
pub const Saved = struct {
    book: book_model.Book,
    measured: []const ?crop.Measured,
};

/// The store for the book in `data`, kept as `state_path`'s, its path in `alloc`: null
/// for one opened with a password, never saved.
pub fn store_at(
    alloc: std.mem.Allocator,
    state_path: []const u8,
    data: []const u8,
    screen: Screen,
    password: []const u8,
) !?Store {
    assert(state_path.len > 0);
    assert(data.len > 0);
    if (password.len > 0) return null;
    var buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try state.sibling(&buffer, state_path, .fixed);
    return .{ .path = try alloc.dupeSentinel(u8, path, 0), .key = key(data, screen) };
}

/// The screen pages are measured for: its whole width and height in pixels.
pub const Screen = struct { width: u32, height: u32 };

/// Everything what's saved depends on: the file's size and its ends, the screen, and
/// `version`.
pub fn key(data: []const u8, screen: Screen) u64 {
    assert(data.len > 0);
    assert(screen.width > 0);
    assert(screen.height > 0);
    const ends = @min(data.len, ends_bytes);
    const parts = [_]u64{
        data.len,
        std.hash.Wyhash.hash(0, data[0..ends]),
        std.hash.Wyhash.hash(0, data[data.len - ends ..]),
        screen.width,
        screen.height,
    };
    return std.hash.Wyhash.hash(version, std.mem.sliceAsBytes(&parts));
}

/// What's saved under `s`'s key, read whole into `alloc`, which keeps it: the pages'
/// text points into it. Null when there's nothing saved for the key, or it's damaged.
pub fn load(s: *Store, alloc: std.mem.Allocator) ?Saved {
    assert(s.path.len > 0);
    assert(s.measured == null); // Read once, as the book opens
    const data = file.read_whole(alloc, s.path) catch return null;
    const saved = decode(alloc, data, s.key) orelse {
        alloc.free(data);
        return null;
    };
    s.measured = measured_count(saved.measured);
    return saved;
}

/// Saves the book's pages' text `paragraphs`, their ink `ink` and `measured`, when the
/// file on the drive holds less than they do: none yet, or fewer pages measured. Its
/// records made in `alloc`, let go of after. Not saved only costs reading the book
/// again next time.
pub fn save(
    s: *Store,
    alloc: std.mem.Allocator,
    paragraphs: []const book_model.Paragraph,
    ink: []const ?page_ink.Shape,
    measured: []const ?crop.Measured,
) void {
    assert(paragraphs.len == ink.len);
    assert(paragraphs.len == measured.len);
    const count = measured_count(measured);
    if (s.measured) |held| if (count <= held) return;
    const head = encode_head(alloc, s.key, paragraphs, ink, measured) catch return;
    defer alloc.free(head);
    const parts = alloc.alloc([]const u8, paragraphs.len + 1) catch return;
    defer alloc.free(parts);
    parts[0] = head;
    for (parts[1..], paragraphs) |*part, p| part.* = p.text;
    if (file.write_parts(s.path, parts)) s.measured = count;
}

/// The pages of `measured` a saved file holds measured: those whose measure found
/// something, not those that ran out of memory.
fn measured_count(measured: []const ?crop.Measured) u32 {
    var count: u32 = 0;
    for (measured) |m| count += @intFromBool(m != null and m.? != .failed);
    assert(count <= measured.len);
    return count;
}

/// The magic, the key, the page count and the text's bytes; each page's record follows,
/// then every page's text, one after another.
const header_len = magic.len + 8 + 4 + 4;
/// A page's record: its text's length, its ink as its text lays it out, its measure.
const record_len = measure_at + slot_len;
/// Where a record's ink slot and measure slot start, past its text's length (a u32).
const ink_at = 4;
const measure_at = ink_at + slot_len;
/// A shape's slot: what it holds (`Held`), which bands it has, then its 16 numbers.
const slot_len = floats_at + shape_floats * 4;
/// Where a slot's numbers start, past what it holds and its bands, a byte each; each
/// number an f32's 4 bytes.
const floats_at = 2;
/// A shape's numbers: its middle, its head's box and rest, its foot's, its column.
const shape_floats = 4 + 5 + 5 + 2;

/// What a shape's slot holds: for a page's ink, a shape or none; for its measure, none
/// taken yet (or one that ran out of memory) or what it found.
const Held = enum(u8) { none, ink, blank };

/// The bits of a slot's second byte saying which bands its shape has.
const head_bit: u8 = 1 << 0;
const foot_bit: u8 = 1 << 1;

comptime {
    // The offsets below are written out from these
    assert(magic.len == 4);
    assert(header_len == 20);
    assert(record_len == 136);
}

/// The file's start, before the pages' text: the header and each page's record.
fn encode_head(
    alloc: std.mem.Allocator,
    k: u64,
    paragraphs: []const book_model.Paragraph,
    ink: []const ?page_ink.Shape,
    measured: []const ?crop.Measured,
) ![]u8 {
    assert(paragraphs.len > 0);
    assert(paragraphs.len == ink.len);
    assert(ink.len == measured.len);
    const out = try alloc.alloc(u8, header_len + paragraphs.len * record_len);
    var text_bytes: u64 = 0;
    for (paragraphs) |p| text_bytes += p.text.len;
    // Lengths are u32: a book's text fits its memory budget, far below that
    assert(text_bytes <= std.math.maxInt(u32));
    @memcpy(out[0..magic.len], magic);
    std.mem.writeInt(u64, out[4..12], k, .little);
    std.mem.writeInt(u32, out[12..16], @intCast(paragraphs.len), .little);
    std.mem.writeInt(u32, out[16..20], @intCast(text_bytes), .little);
    for (paragraphs, ink, measured, 0..) |p, shape, m, i| {
        const record = out[header_len + i * record_len ..][0..record_len];
        std.mem.writeInt(u32, record[0..4], @intCast(p.text.len), .little);
        const ink_held: Held = if (shape != null) .ink else .none;
        put_slot(record[ink_at..][0..slot_len], ink_held, shape);
        const m_held: Held = if (m) |found| switch (found) {
            .ink => .ink,
            .blank => .blank,
            .failed => .none, // Ran out of memory, not the page's own: measured again
        } else .none;
        const m_shape: ?page_ink.Shape = if (m) |found| switch (found) {
            .ink => |s| s,
            .blank, .failed => null,
        } else null;
        put_slot(record[measure_at..][0..slot_len], m_held, m_shape);
    }
    return out;
}

fn put_slot(slot: *[slot_len]u8, held: Held, shape: ?page_ink.Shape) void {
    assert((held == .ink) == (shape != null));
    @memset(slot, 0); // A band or shape not there: zeros, never read back
    slot[0] = @backingInt(held);
    const s = shape orelse return;
    assert(s.well_made()); // As it's read back, or it would be refused
    slot[1] = (if (s.head != null) head_bit else 0) | (if (s.foot != null) foot_bit else 0);
    const none: page_ink.Band = .{ .box = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }, .rest = 0 };
    const head = s.head orelse none;
    const foot = s.foot orelse none;
    const floats = [shape_floats]f32{
        s.middle.x0, s.middle.y0, s.middle.x1, s.middle.y1,
        head.box.x0, head.box.y0, head.box.x1, head.box.y1,
        head.rest,   foot.box.x0, foot.box.y0, foot.box.x1,
        foot.box.y1, foot.rest,   s.column[0], s.column[1],
    };
    for (floats, 0..) |f, i| {
        std.mem.writeInt(u32, slot[floats_at + i * 4 ..][0..4], @bitCast(f), .little);
    }
}

/// Reads a saved file, `data`, kept in `alloc`, which the pages' text points into. It
/// comes from the drive, so anything off reads as nothing saved: another key, a length
/// that doesn't add up, a slot holding what no slot holds, or a shape not as page_ink
/// makes them.
// Assertions: it reads a file from the drive, outside data.
pub fn decode(alloc: std.mem.Allocator, data: []const u8, want: u64) ?Saved {
    if (data.len < header_len) return null;
    if (!std.mem.eql(u8, data[0..magic.len], magic)) return null;
    if (std.mem.readInt(u64, data[4..12], .little) != want) return null;
    const count = std.mem.readInt(u32, data[12..16], .little);
    const text_bytes = std.mem.readInt(u32, data[16..20], .little);
    if (count == 0) return null;
    if (data.len != header_len + @as(u64, count) * record_len + text_bytes) return null;
    const paragraphs = alloc.alloc(book_model.Paragraph, count) catch return null;
    const ink = alloc.alloc(?page_ink.Shape, count) catch {
        alloc.free(paragraphs);
        return null;
    };
    const measured = alloc.alloc(?crop.Measured, count) catch {
        alloc.free(ink);
        alloc.free(paragraphs);
        return null;
    };
    if (!decode_pages(data, paragraphs, ink, measured)) {
        // Let go of in turn, last first, as a region of the book's memory takes them back
        alloc.free(measured);
        alloc.free(ink);
        alloc.free(paragraphs);
        return null;
    }
    return .{ .book = book_model.fixed(paragraphs, ink), .measured = measured };
}

/// Each page's record and text read from `data`, whose header says there are as many
/// as `paragraphs` holds: false for anything off.
// Assertions: it reads a file from the drive, outside data.
fn decode_pages(
    data: []const u8,
    paragraphs: []book_model.Paragraph,
    ink: []?page_ink.Shape,
    measured: []?crop.Measured,
) bool {
    var at: u64 = header_len + @as(u64, paragraphs.len) * record_len;
    for (paragraphs, ink, measured, 0..) |*p, *shape, *m, i| {
        const record = data[header_len + i * record_len ..][0..record_len];
        const len = std.mem.readInt(u32, record[0..4], .little);
        if (at + len > data.len) return false;
        p.* = .{ .text = data[@intCast(at)..][0..len] };
        at += len;
        const ink_slot = read_slot(record[ink_at..][0..slot_len]) orelse return false;
        shape.* = switch (ink_slot.held) {
            .none => null,
            .ink => ink_slot.shape,
            .blank => return false, // A page's text lays out ink or none
        };
        const m_slot = read_slot(record[measure_at..][0..slot_len]) orelse return false;
        m.* = switch (m_slot.held) {
            .none => null,
            .ink => .{ .ink = m_slot.shape.? },
            .blank => .blank,
        };
    }
    return at == data.len;
}

const Slot = struct { held: Held, shape: ?page_ink.Shape };

/// A shape's slot as read: null when it holds what no slot holds.
// Assertions: it reads a file from the drive, outside data.
fn read_slot(slot: *const [slot_len]u8) ?Slot {
    const held = std.enums.fromInt(Held, slot[0]) orelse return null;
    if (held != .ink) return .{ .held = held, .shape = null };
    const bands = slot[1];
    if (bands & ~(head_bit | foot_bit) != 0) return null;
    var f: [shape_floats]f32 = undefined;
    for (&f, 0..) |*v, i| {
        v.* = @bitCast(std.mem.readInt(u32, slot[floats_at + i * 4 ..][0..4], .little));
    }
    const head: page_ink.Band = .{
        .box = .{ .x0 = f[4], .y0 = f[5], .x1 = f[6], .y1 = f[7] },
        .rest = f[8],
    };
    const foot: page_ink.Band = .{
        .box = .{ .x0 = f[9], .y0 = f[10], .x1 = f[11], .y1 = f[12] },
        .rest = f[13],
    };
    const shape: page_ink.Shape = .{
        .middle = .{ .x0 = f[0], .y0 = f[1], .x1 = f[2], .y1 = f[3] },
        .head = if (bands & head_bit != 0) head else null,
        .foot = if (bands & foot_bit != 0) foot else null,
        .column = .{ f[14], f[15] },
    };
    if (!shape.well_made()) return null;
    return .{ .held = held, .shape = shape };
}

/// The PDFs the tests read, whose print stands for what reading and measuring find.
const test_pdfs = [_][]const u8{
    @embedFile("../../pdf/testdata/plain.pdf"),
    @embedFile("../../testdata/pages.pdf"),
};

/// The size the print's pages are measured at: a quarter of a screen, as the reader
/// measures them, of no device in particular, so every layout's tests agree.
const print_measure: Screen = .{ .width = 300, .height = 400 };

/// A PDF read as the reader reads it and each of its pages measured, into `alloc`.
fn read_as_reader(alloc: std.mem.Allocator, data: []const u8) !Saved {
    assert(data.len > 0);
    var region = try memory.Region.reserve("fixed store test", .bump, 4 << 20);
    defer region.release();
    const b = try pdf_format.parse(alloc, &region, data);
    var doc = try pdf_document.Document.open(alloc, data, "");
    var r = try render.Raster.init(alloc, print_measure.width, print_measure.height);
    var fonts = try render.Fonts.init(alloc, null);
    const measured = try alloc.alloc(?crop.Measured, b.paragraphs.len);
    for (measured, 0..) |*m, i| {
        const w = print_measure.width;
        const h = print_measure.height;
        m.* = crop.measure(&doc, alloc, @intCast(i), w, h, &fonts, &r);
    }
    assert(measured.len == doc.pages.len); // Read from the same file
    return .{ .book = b, .measured = measured };
}

/// What the test PDFs are read and measured to hold, as one number: their saved files'
/// bytes hashed.
fn print_of(alloc: std.mem.Allocator) !u64 {
    var h = std.hash.Wyhash.init(0);
    for (test_pdfs) |data| {
        const read = try read_as_reader(alloc, data);
        const b = read.book;
        assert(b.fixed_layout);
        assert(b.page_ink.len == read.measured.len);
        const head = try encode_head(alloc, 0, b.paragraphs, b.page_ink, read.measured);
        h.update(head);
        for (b.paragraphs) |p| h.update(p.text);
    }
    return h.final();
}

test "what the test PDFs are read to hold is what saved files were made by" {
    // A change to how a PDF's text, its ink or its pages' measures are found changes
    // this: raise `version`, so every reader's saved files are read again, and record
    // the new print in `made_by_print`
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const print = try print_of(arena.allocator());
    if (print != made_by_print) std.debug.print("print now 0x{x:0>16}\n", .{print});
    try std.testing.expectEqual(made_by_print, print);
}

/// A saved file's bytes, as `save` writes them.
fn test_file(alloc: std.mem.Allocator, k: u64, read: Saved) ![]u8 {
    const b = read.book;
    assert(b.paragraphs.len > 0);
    assert(b.paragraphs.len == read.measured.len);
    const head = try encode_head(alloc, k, b.paragraphs, b.page_ink, read.measured);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, head);
    for (b.paragraphs) |p| try out.appendSlice(alloc, p.text);
    return out.items;
}

test "a saved PDF reads back as a fresh parse; another key, or a damaged file, as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (test_pdfs) |data| {
        const fresh = try read_as_reader(alloc, data);
        const k = key(data, print_measure);
        const bytes = try test_file(alloc, k, fresh);
        const back = decode(alloc, bytes, k).?;
        const a = fresh.book;
        const b = back.book;
        try std.testing.expect(b.fixed_layout);
        try std.testing.expectEqual(a.paragraphs.len, b.paragraphs.len);
        for (a.paragraphs, b.paragraphs) |want, got| {
            try std.testing.expectEqualStrings(want.text, got.text);
            try std.testing.expectEqual(want.position, got.position);
            try std.testing.expectEqual(want.page_start, got.page_start);
        }
        try std.testing.expectEqualSlices(?page_ink.Shape, a.page_ink, b.page_ink);
        try std.testing.expectEqualSlices(?crop.Measured, fresh.measured, back.measured);
        try std.testing.expect(decode(alloc, bytes, k +% 1) == null);
        try std.testing.expect(decode(alloc, bytes[0 .. bytes.len - 1], k) == null);
        // A shape's number out of the page
        const spoilt = try alloc.dupe(u8, bytes);
        if (a.page_ink[0] != null) {
            const x1 = header_len + ink_at + floats_at + 2 * 4; // Its middle's x1
            std.mem.writeInt(u32, spoilt[x1..][0..4], @bitCast(@as(f32, 2)), .little);
            try std.testing.expect(decode(alloc, spoilt, k) == null);
        }
    }
}

test "a changed file, another screen or another version is another key" {
    const data = test_pdfs[0];
    const k = key(data, print_measure);
    var changed = data.*;
    changed[changed.len - 2] +%= 1; // Its trailer, at its end
    try std.testing.expect(key(&changed, print_measure) != k);
    changed = data.*;
    changed[3] +%= 1; // Its header
    try std.testing.expect(key(&changed, print_measure) != k);
    try std.testing.expect(key(data[0 .. data.len - 1], print_measure) != k);
    const wider: Screen = .{ .width = print_measure.width + 1, .height = print_measure.height };
    try std.testing.expect(key(data, wider) != k);
}

test "saved and read back through the drive; a store saves only what it lacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var path_buffer: [64]u8 = undefined;
    const format = "/tmp/noface-fixed-{d}";
    const path = try std.fmt.bufPrintSentinel(&path_buffer, format, .{calls.getpid()}, 0);
    _ = calls.unlink(path); // Ignored: only there after a run that stopped
    defer _ = calls.unlink(path); // Ignored: only /tmp is left fuller
    const data = test_pdfs[1];
    const fresh = try read_as_reader(alloc, data);
    const b = fresh.book;
    var store: Store = .{ .path = path, .key = key(data, print_measure) };
    try std.testing.expect(load(&store, alloc) == null);
    // Its text first, nothing measured
    const none = try alloc.alloc(?crop.Measured, b.paragraphs.len);
    @memset(none, null);
    save(&store, alloc, b.paragraphs, b.page_ink, none);
    try std.testing.expectEqual(@as(?u32, 0), store.measured);
    var again: Store = .{ .path = path, .key = store.key };
    const back = load(&again, alloc).?;
    try std.testing.expectEqual(@as(?u32, 0), again.measured);
    try std.testing.expectEqualStrings(b.paragraphs[0].text, back.book.paragraphs[0].text);
    // Then its measures, once taken
    save(&again, alloc, b.paragraphs, b.page_ink, fresh.measured);
    const count: u32 = @intCast(b.paragraphs.len);
    try std.testing.expectEqual(@as(?u32, count), again.measured);
    var third: Store = .{ .path = path, .key = store.key };
    const measured = load(&third, alloc).?.measured;
    try std.testing.expectEqualSlices(?crop.Measured, fresh.measured, measured);
    // Under another key, none
    var stale: Store = .{ .path = path, .key = store.key +% 1 };
    try std.testing.expect(load(&stale, alloc) == null);
}

test "a page whose measure ran out of memory is saved unmeasured, to be measured again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const data = test_pdfs[1];
    const fresh = try read_as_reader(alloc, data);
    const b = fresh.book;
    const k = key(data, print_measure);
    const measured = try alloc.dupe(?crop.Measured, fresh.measured);
    measured[0] = .failed;
    const read: Saved = .{ .book = b, .measured = measured };
    const back = decode(alloc, try test_file(alloc, k, read), k).?;
    try std.testing.expect(back.measured[0] == null);
    try std.testing.expectEqual(measured_count(fresh.measured) - 1, measured_count(measured));
    // Saved after such a page alone, a store that holds none writes nothing more
    var store: Store = .{ .path = "/nonexistent/noface-fixed", .key = k, .measured = 0 };
    const none = try alloc.alloc(?crop.Measured, b.paragraphs.len);
    @memset(none, null);
    none[0] = .failed;
    save(&store, alloc, b.paragraphs, b.page_ink, none);
    try std.testing.expectEqual(@as(?u32, 0), store.measured);
}

test "a book opened with a password is never saved" {
    const data = test_pdfs[0];
    const state_path = "/d/state-0bee89b07a248e27";
    const alloc = std.testing.allocator;
    try std.testing.expect(try store_at(alloc, state_path, data, print_measure, "pw") == null);
    const store = (try store_at(alloc, state_path, data, print_measure, "")).?;
    defer alloc.free(store.path);
    try std.testing.expectEqualStrings("/d/fixed-0bee89b07a248e27", store.path);
}
