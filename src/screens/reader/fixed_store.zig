//! What a book laid out by its file (a PDF) was read to hold, saved beside its state so
//! opening it again reads and measures no page: each page's text, its ink as the text lays
//! it out, and its measure for the crop. What it depends on is in docs/SAVED_DATA.md.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.fixed_store);
const text_draw = @import("../../render/text_draw.zig");
const painter_mod = @import("../../render/painter.zig");
const digest = @import("../../base/digest.zig");
const book_model = @import("../../model/book.zig");
const page_ink = @import("../../model/page_ink.zig");
const crop = @import("../../render/crop.zig");
const Kept = @import("../../render/picture_kept.zig").Kept;
const file = @import("../../sys/file.zig");
const state = @import("../../sys/state.zig");
const calls = @import("../../sys/calls.zig");
const test_paths = @import("../../sys/test_paths.zig");
const memory = @import("../../base/memory.zig");
const pdf_format = @import("../../pdf/format.zig");
const pdf_document = @import("../../pdf/document.zig");
const truetype = @import("../../gfx/truetype.zig");
const stand_in_faces = @import("../../render/stand_in.zig");
const formats = @import("../../formats.zig");
const saved_file = @import("../../base/saved_file.zig");
const workspace = @import("../../gfx/workspace.zig");

/// Raised when reading a PDF's text or measuring its pages finds anything else, or the way
/// the file is written changes.
const version: u32 = 16;

/// A saved file's kind and version, keyed by `key`.
const file_format: saved_file.Format = .{ .magic = "NFFX".*, .version = version };

/// The print of what the test PDFs are read and measured to hold (`print_of`) by the code
/// that made `version`'s files, recorded with `version` and raised with it.
const made_by_print: u64 = 0xbb39d93f157001f4;

/// Where a book's saved file is and what it's saved under.
pub const Store = struct {
    path: [:0]const u8,
    key: u64,
    faces_print: u64,
    measured: ?u32 = null,
    stand_in: bool = false,
};

/// What a saved file holds: the book as its format's parse makes it, and each page as
/// measured, null where it wasn't.
pub const Saved = struct {
    book: book_model.Book,
    measured: []const ?crop.Measured,
    stand_in: bool,
};

/// The store for the book printed `print` (formats.zig `print`), beside its state
/// `state_path`, its path in `alloc`: null for one opened with a password.
pub fn store_at(
    alloc: std.mem.Allocator,
    state_path: []const u8,
    print: u64,
    screen: Screen,
    password: []const u8,
    faces: *const stand_in_faces.Faces,
) !?Store {
    assert(state_path.len > 0);
    assert(screen.width > 0);
    if (password.len > 0) return null;
    var buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try state.sibling(&buffer, state_path, .fixed);
    return .{
        .path = try alloc.dupeSentinel(u8, path, 0),
        .key = key(print, screen),
        .faces_print = stand_in_print(faces),
    };
}

/// The stand-in faces pages are measured in, as one number: each face's print in turn, the
/// CJK face's and the symbols face's last, 0 for one without its file.
fn stand_in_print(faces: *const stand_in_faces.Faces) u64 {
    var print: u64 = 0;
    for (stand_in_faces.faces) |family| {
        for (family) |face| print = digest.of_numbers(print, &.{face_print(face)});
    }
    const cjk_print = if (faces.cjk) |cjk_face| face_print(cjk_face) else 0;
    const symbols_print = if (faces.symbols) |symbols_face| face_print(symbols_face) else 0;
    print = digest.of_numbers(print, &.{ cjk_print, symbols_print });
    assert(stand_in_faces.faces.len > 0);
    return print;
}

/// Which face `face` is, by its file's size, where it starts in it, and its ends
/// (formats.zig `ends_print`), which hold each table's checksum: no face is read whole.
fn face_print(face: truetype.Info) u64 {
    assert(face.data.len > 0);
    assert(face.start < face.data.len);
    return digest.of_numbers(0, &.{ face.data.len, face.start, formats.ends_print(face.data) });
}

/// The screen pages are measured for: its whole width and height in pixels.
pub const Screen = struct { width: u32, height: u32 };

/// Everything what's saved depends on but the code (`version`): the book, by its print
/// (formats.zig `print`), and the screen.
pub fn key(print: u64, screen: Screen) u64 {
    assert(screen.width > 0);
    assert(screen.height > 0);
    return digest.of_numbers(0, &.{ print, screen.width, screen.height });
}

/// What's saved under `s`'s key for a book of `pages`, read whole into `alloc`, which the
/// pages' text points into. Null, saying why, when there's nothing to use.
pub fn load(store: *Store, alloc: std.mem.Allocator, pages: u32) ?Saved {
    assert(store.path.len > 0);
    assert(store.measured == null);
    assert(pages > 0);
    const data = file.read_whole(alloc, store.path) catch |err| {
        log.info("pdf saved: none read: {s}", .{@errorName(err)});
        return null;
    };
    const want: Want = .{ .key = store.key, .faces_print = store.faces_print, .pages = pages };
    const saved = decode(alloc, data, want) orelse {
        const refused = if (file_format.holds(data, want.key)) "its records" else "its head";
        log.info("pdf saved: not read, by {s}", .{refused});
        alloc.free(data);
        return null;
    };
    store.measured = measured_count(saved.measured);
    store.stand_in = saved.stand_in;
    return saved;
}

/// Saves the book's pages' text, `ink` and `measured`, when the file on the drive holds
/// fewer pages measured. `stand_in` says whether any was drawn in a stand-in face.
pub fn save(
    store: *Store,
    alloc: std.mem.Allocator,
    paragraphs: []const book_model.Paragraph,
    ink: []const ?page_ink.Shape,
    measured: []const ?crop.Measured,
    stand_in: bool,
) void {
    assert(paragraphs.len == ink.len);
    assert(paragraphs.len == measured.len);
    const count = measured_count(measured);
    if (store.measured) |held| if (count <= held) return;
    const any_in_stand_in = store.stand_in or stand_in;
    const face: Face = .{ .used = any_in_stand_in, .print = store.faces_print };
    const parts = records(alloc, store.key, face, paragraphs, ink, measured) catch |err| {
        log.info("pdf saved: not made: {s}", .{@errorName(err)});
        return;
    };
    const head = parts[0];
    defer alloc.free(head);
    defer alloc.free(parts);
    if (!file.write_parts(store.path, parts)) {
        log.info("pdf saved: not written", .{});
        return;
    }
    log.info("pdf saved: {d} pages, {d} measured", .{ paragraphs.len, count });
    store.measured = count;
    store.stand_in = face.used;
}

/// A saved file's parts, in `alloc`, as is the first, its head (`encode_head`). Each page's
/// text follows, the book's own.
fn records(
    alloc: std.mem.Allocator,
    book_key: u64,
    face: Face,
    paragraphs: []const book_model.Paragraph,
    ink: []const ?page_ink.Shape,
    measured: []const ?crop.Measured,
) ![][]const u8 {
    assert(paragraphs.len == ink.len);
    const head = try encode_head(alloc, book_key, face, paragraphs, ink, measured);
    errdefer alloc.free(head);
    const parts = try alloc.alloc([]const u8, paragraphs.len + 1);
    parts[0] = head;
    for (parts[1..], paragraphs) |*part, paragraph| part.* = paragraph.text;
    assert(parts.len == paragraphs.len + 1);
    return parts;
}

/// What a saved file says of the stand-in faces: whether any page may have been measured in
/// them, and which they were, read only when one was.
const Face = struct { used: bool, print: u64 };

/// The pages of `measured` a saved file holds measured, those that ran out of memory left
/// out.
fn measured_count(measured: []const ?crop.Measured) u32 {
    var count: u32 = 0;
    for (measured) |page| count += @intFromBool(page != null and page.? != .failed);
    assert(count <= measured.len);
    return count;
}

/// A file's start. Each page's record follows, then every page's text, one after another.
const Header = extern struct {
    head: saved_file.Head,
    page_count: u32,
    text_bytes: u32,
    faces_print: u64,
    /// 1 when used, else 0.
    stand_in: u8,
    /// Zeros, so the header is a whole 8 bytes.
    padding: [7]u8 = @splat(0),
};
const header_len = @sizeOf(Header);
/// A page's record: its text's length, its ink as its text lays it out, its measure.
const record_len = measure_at + slot_len;
/// Where a record's ink slot and measure slot start, past its text's length (a u32).
const ink_at = 4;
const measure_at = ink_at + slot_len;
/// A shape's slot: what it holds (`Held`), which bands it has, then its 16 numbers.
const slot_len = floats_at + shape_floats * 4;
/// A slot's numbers, an f32's 4 bytes each, start past what it holds and its bands.
const floats_at = 2;
/// A shape's numbers: its middle, its head's box and rest, its foot's, its column.
const shape_floats = 4 + 5 + 5 + 2;

/// What a shape's slot holds: a page's ink is a shape or none, its measure none taken, a
/// shape or a blank page.
const Held = enum(u8) { none, ink, blank };

/// The bits of a slot's second byte saying which bands its shape has.
const head_bit: u8 = 1 << 0;
const foot_bit: u8 = 1 << 1;

comptime {
    assert(std.meta.hasUniqueRepresentation(Header));
    assert(@offsetOf(Header, "padding") + @sizeOf(@FieldType(Header, "padding")) == header_len);
    assert(record_len == 136);
}

/// The file's start, before the pages' text: the header and each page's record.
fn encode_head(
    alloc: std.mem.Allocator,
    book_key: u64,
    face: Face,
    paragraphs: []const book_model.Paragraph,
    ink: []const ?page_ink.Shape,
    measured: []const ?crop.Measured,
) ![]u8 {
    assert(paragraphs.len > 0);
    assert(paragraphs.len == ink.len);
    assert(ink.len == measured.len);
    const out = try alloc.alloc(u8, header_len + paragraphs.len * record_len);
    var text_bytes: u64 = 0;
    for (paragraphs) |paragraph| text_bytes += paragraph.text.len;
    assert(text_bytes <= std.math.maxInt(u32));
    const header: Header = .{
        .head = file_format.head(book_key),
        .page_count = @intCast(paragraphs.len),
        .text_bytes = @intCast(text_bytes),
        .faces_print = face.print,
        .stand_in = @intFromBool(face.used),
    };
    @memcpy(out[0..header_len], std.mem.asBytes(&header));
    for (paragraphs, ink, measured, 0..) |paragraph, shape, page_measured, i| {
        const record = out[header_len + i * record_len ..][0..record_len];
        std.mem.writeInt(u32, record[0..4], @intCast(paragraph.text.len), .little);
        const ink_held: Held = if (shape != null) .ink else .none;
        put_slot(record[ink_at..][0..slot_len], ink_held, shape);
        const measure = slot_of(page_measured);
        put_slot(record[measure_at..][0..slot_len], measure.held, measure.shape);
    }
    return out;
}

/// What a page's measure is saved as. One that ran out of memory is saved as not taken, so
/// it's measured again.
fn slot_of(measured: ?crop.Measured) Slot {
    const found = measured orelse return .{ .held = .none, .shape = null };
    return switch (found) {
        .ink => |shape| .{ .held = .ink, .shape = shape },
        .blank => .{ .held = .blank, .shape = null },
        .failed => .{ .held = .none, .shape = null },
    };
}

/// Writes a shape's slot, zeros where it has no band or shape.
fn put_slot(slot: *[slot_len]u8, held: Held, shape: ?page_ink.Shape) void {
    assert((held == .ink) == (shape != null));
    @memset(slot, 0);
    slot[0] = @backingInt(held);
    const given = shape orelse return;
    assert(given.well_made());
    slot[1] = (if (given.head != null) head_bit else 0) | (if (given.foot != null) foot_bit else 0);
    const none: page_ink.Band = .{ .box = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }, .rest = 0 };
    const head = given.head orelse none;
    const foot = given.foot orelse none;
    const floats = [shape_floats]f32{
        given.middle.x0, given.middle.y0, given.middle.x1, given.middle.y1,
        head.box.x0,     head.box.y0,     head.box.x1,     head.box.y1,
        head.rest,       foot.box.x0,     foot.box.y0,     foot.box.x1,
        foot.box.y1,     foot.rest,       given.column[0], given.column[1],
    };
    for (floats, 0..) |float, i| {
        std.mem.writeInt(u32, slot[floats_at + i * 4 ..][0..4], @bitCast(float), .little);
    }
}

/// What a saved file must be to be read: its key's, measured in the stand-in faces of today
/// if in any, and of as many pages as the book's file has.
pub const Want = struct { key: u64, faces_print: u64, pages: u32 };

/// Reads a saved file, `data`, kept in `alloc`, which the pages' text points into. Null for
/// one that isn't as `want`, or as `save` writes it, with `alloc` as it was.
pub fn decode(alloc: std.mem.Allocator, data: []const u8, want: Want) ?Saved {
    if (data.len < header_len) return null;
    if (!file_format.holds(data, want.key)) return null;
    const header = std.mem.bytesToValue(Header, data[0..header_len]);
    const count = header.page_count;
    const text_bytes = header.text_bytes;
    if (count == 0) return null;
    if (count != want.pages) return null;
    if (header.stand_in > 1) return null;
    if (!std.mem.allEqual(u8, &header.padding, 0)) return null;
    const stand_in = header.stand_in == 1;
    if (stand_in and header.faces_print != want.faces_print) return null;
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
        alloc.free(measured);
        alloc.free(ink);
        alloc.free(paragraphs);
        return null;
    }
    const book = book_model.fixed(paragraphs, ink);
    return .{ .book = book, .measured = measured, .stand_in = stand_in };
}

/// Each page's record and text read from `data`, as many as `paragraphs` holds: false for
/// anything off.
fn decode_pages(
    data: []const u8,
    paragraphs: []book_model.Paragraph,
    ink: []?page_ink.Shape,
    measured: []?crop.Measured,
) bool {
    var at: u64 = header_len + @as(u64, paragraphs.len) * record_len;
    for (paragraphs, ink, measured, 0..) |*paragraph, *shape, *page_measured, i| {
        const record = data[header_len + i * record_len ..][0..record_len];
        const len = std.mem.readInt(u32, record[0..4], .little);
        if (at + len > data.len) return false;
        paragraph.* = .{ .text = data[@intCast(at)..][0..len] };
        at += len;
        const ink_slot = read_slot(record[ink_at..][0..slot_len]) orelse return false;
        shape.* = switch (ink_slot.held) {
            .none => null,
            .ink => ink_slot.shape,
            .blank => return false,
        };
        const measured_slot = read_slot(record[measure_at..][0..slot_len]) orelse return false;
        page_measured.* = switch (measured_slot.held) {
            .none => null,
            .ink => .{ .ink = measured_slot.shape.? },
            .blank => .blank,
        };
    }
    return at == data.len;
}

const Slot = struct { held: Held, shape: ?page_ink.Shape };

/// A shape's slot as read: null when it holds what no slot holds.
fn read_slot(slot: *const [slot_len]u8) ?Slot {
    const held = std.enums.fromInt(Held, slot[0]) orelse return null;
    if (held != .ink) return .{ .held = held, .shape = null };
    const bands = slot[1];
    if (bands & ~(head_bit | foot_bit) != 0) return null;
    var floats: [shape_floats]f32 = undefined;
    for (&floats, 0..) |*float, i| {
        float.* = @bitCast(std.mem.readInt(u32, slot[floats_at + i * 4 ..][0..4], .little));
    }
    const head: page_ink.Band = .{
        .box = .{ .x0 = floats[4], .y0 = floats[5], .x1 = floats[6], .y1 = floats[7] },
        .rest = floats[8],
    };
    const foot: page_ink.Band = .{
        .box = .{ .x0 = floats[9], .y0 = floats[10], .x1 = floats[11], .y1 = floats[12] },
        .rest = floats[13],
    };
    const shape: page_ink.Shape = .{
        .middle = .{ .x0 = floats[0], .y0 = floats[1], .x1 = floats[2], .y1 = floats[3] },
        .head = if (bands & head_bit != 0) head else null,
        .foot = if (bands & foot_bit != 0) foot else null,
        .column = .{ floats[14], floats[15] },
    };
    if (!shape.well_made()) return null;
    return .{ .held = held, .shape = shape };
}

/// The PDFs the tests read, whose print stands for what reading and measuring find.
const test_pdfs = [_][]const u8{
    @embedFile("../../pdf/testdata/plain.pdf"),
    @embedFile("../../testdata/pages.pdf"),
};

/// The size the print's pages are measured at, a quarter of a screen as the reader's are,
/// and no device's, so every layout's tests agree.
const print_measure: Screen = .{ .width = 300, .height = 400 };

/// A PDF read as the reader reads it and each of its pages measured, into `alloc`.
fn read_as_reader(alloc: std.mem.Allocator, data: []const u8) !Saved {
    assert(data.len > 0);
    var region = try memory.Region.reserve("fixed store test", .bump, 4 << 20);
    defer region.release();
    const book = try pdf_format.parse(alloc, &region, data);
    var doc = try pdf_document.Document.open(alloc, data, "");
    const measure = print_measure;
    var shape_raster = try painter_mod.Raster.init(alloc, measure.width, measure.height);
    var fonts = try text_draw.Fonts.init(alloc, null);
    var pictures: Kept = .none;
    const decoders: workspace.Memory = .{ .parent = alloc, .limit = workspace.bytes_max };
    const measured = try alloc.alloc(?crop.Measured, book.paragraphs.len);
    for (measured, 0..) |*page, i| {
        const width = print_measure.width;
        const height = print_measure.height;
        const index: u32 = @intCast(i);
        const raster = &shape_raster;
        page.* = crop.measure(
            &doc,
            alloc,
            decoders,
            index,
            width,
            height,
            &fonts,
            &pictures,
            raster,
        );
    }
    assert(measured.len == doc.pages.len);
    assert(!fonts.stand_in_drawn);
    return .{ .book = book, .measured = measured, .stand_in = false };
}

/// What the test PDFs are read and measured to hold, as one number: their saved files'
/// bytes hashed.
fn print_of(alloc: std.mem.Allocator) !u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (test_pdfs) |data| {
        const read = try read_as_reader(alloc, data);
        const book = read.book;
        assert(book.fixed_layout);
        assert(book.page_ink.len == read.measured.len);
        const face: Face = .{ .used = false, .print = 0 };
        const head = try encode_head(alloc, 0, face, book.paragraphs, book.page_ink, read.measured);
        hasher.update(head);
        for (book.paragraphs) |paragraph| hasher.update(paragraph.text);
    }
    return hasher.final();
}

test "what the test PDFs are read to hold is what saved files were made by" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const print = try print_of(arena.allocator());
    try saved_file.expect_print("fixed_store", made_by_print, print);
}

/// A saved file's bytes, as `save` writes them, its pages measured in the stand-in face
/// `face` prints when `read` says so.
fn test_file(alloc: std.mem.Allocator, book_key: u64, face: u64, read: Saved) ![]u8 {
    const book = read.book;
    assert(book.paragraphs.len > 0);
    assert(book.paragraphs.len == read.measured.len);
    const used_face: Face = .{ .used = read.stand_in, .print = face };
    const paragraphs = book.paragraphs;
    const ink = book.page_ink;
    const head = try encode_head(alloc, book_key, used_face, paragraphs, ink, read.measured);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, head);
    for (book.paragraphs) |paragraph| try out.appendSlice(alloc, paragraph.text);
    return out.items;
}

/// How many pages `read` has, as a file read back is checked against.
fn test_pages(read: Saved) u32 {
    assert(read.book.paragraphs.len > 0);
    return @intCast(read.book.paragraphs.len);
}

/// What a file saved from `read` under key `book_key`, in face `face`, is read back as.
fn test_want(book_key: u64, face: u64, read: Saved) Want {
    return .{ .key = book_key, .faces_print = face, .pages = test_pages(read) };
}

test "a saved PDF reads back as a fresh parse; another key, or a damaged file, as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (test_pdfs) |data| {
        const fresh = try read_as_reader(alloc, data);
        const book_key = key(formats.print(data, .pdf), print_measure);
        const bytes = try test_file(alloc, book_key, test_face, fresh);
        const as_saved = test_want(book_key, test_face, fresh);
        const back = decode(alloc, bytes, as_saved).?;
        const fresh_book = fresh.book;
        const back_book = back.book;
        try std.testing.expect(back_book.fixed_layout);
        try std.testing.expectEqual(fresh_book.paragraphs.len, back_book.paragraphs.len);
        for (fresh_book.paragraphs, back_book.paragraphs) |want, got| {
            try std.testing.expectEqualStrings(want.text, got.text);
            try std.testing.expectEqual(want.position, got.position);
            try std.testing.expectEqual(want.page_start, got.page_start);
        }
        try std.testing.expectEqualSlices(?page_ink.Shape, fresh_book.page_ink, back_book.page_ink);
        try std.testing.expectEqualSlices(?crop.Measured, fresh.measured, back.measured);
        var other_key = as_saved;
        other_key.key +%= 1;
        try std.testing.expect(decode(alloc, bytes, other_key) == null);
        var other_count = as_saved;
        other_count.pages += 1;
        try std.testing.expect(decode(alloc, bytes, other_count) == null);
        try std.testing.expect(decode(alloc, bytes[0 .. bytes.len - 1], as_saved) == null);
    }
}

test "a saved shape with a number out of the page reads as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (test_pdfs) |data| {
        const fresh = try read_as_reader(alloc, data);
        try std.testing.expect(fresh.book.page_ink[0] != null);
        const book_key = key(formats.print(data, .pdf), print_measure);
        const spoilt = try test_file(alloc, book_key, test_face, fresh);
        const want = test_want(book_key, test_face, fresh);
        try std.testing.expect(decode(alloc, spoilt, want) != null);
        const middle_x1 = header_len + ink_at + floats_at + 2 * @sizeOf(f32);
        const out_of_page: f32 = 2;
        std.mem.writeInt(u32, spoilt[middle_x1..][0..4], @bitCast(out_of_page), .little);
        try std.testing.expect(decode(alloc, spoilt, want) == null);
    }
}

test "a changed file or another screen is another key" {
    const data = test_pdfs[0];
    const book_key = key(formats.print(data, .pdf), print_measure);
    var changed = data.*;
    const in_trailer = data.len - 2;
    changed[in_trailer] +%= 1;
    try std.testing.expect(key(formats.print(&changed, .pdf), print_measure) != book_key);
    changed = data.*;
    const in_header = 3;
    changed[in_header] +%= 1;
    try std.testing.expect(key(formats.print(&changed, .pdf), print_measure) != book_key);
    const shorter = data[0 .. data.len - 1];
    try std.testing.expect(key(formats.print(shorter, .pdf), print_measure) != book_key);
    const wider: Screen = .{ .width = print_measure.width + 1, .height = print_measure.height };
    try std.testing.expect(key(formats.print(data, .pdf), wider) != book_key);
}

test "saved and read back through the drive; a store saves only what it lacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "fixed");
    defer _ = calls.unlink(path);
    const data = test_pdfs[1];
    const fresh = try read_as_reader(alloc, data);
    const book = fresh.book;
    const book_key = key(formats.print(data, .pdf), print_measure);
    var store: Store = .{ .path = path, .key = book_key, .faces_print = test_face };
    try std.testing.expect(load(&store, alloc, test_pages(fresh)) == null);
    const unmeasured = try alloc.alloc(?crop.Measured, book.paragraphs.len);
    @memset(unmeasured, null);
    save(&store, alloc, book.paragraphs, book.page_ink, unmeasured, false);
    try std.testing.expectEqual(@as(?u32, 0), store.measured);
    var again: Store = .{ .path = path, .key = store.key, .faces_print = test_face };
    const back = load(&again, alloc, test_pages(fresh)).?;
    try std.testing.expectEqual(@as(?u32, 0), again.measured);
    try std.testing.expectEqualStrings(book.paragraphs[0].text, back.book.paragraphs[0].text);
    save(&again, alloc, book.paragraphs, book.page_ink, fresh.measured, false);
    const count: u32 = @intCast(book.paragraphs.len);
    try std.testing.expectEqual(@as(?u32, count), again.measured);
    var third: Store = .{ .path = path, .key = store.key, .faces_print = test_face };
    const measured = load(&third, alloc, test_pages(fresh)).?.measured;
    try std.testing.expectEqualSlices(?crop.Measured, fresh.measured, measured);
    var stale: Store = .{ .path = path, .key = store.key +% 1, .faces_print = test_face };
    try std.testing.expect(load(&stale, alloc, test_pages(fresh)) == null);
}

test "a page whose measure ran out of memory is saved unmeasured, to be measured again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const data = test_pdfs[1];
    const fresh = try read_as_reader(alloc, data);
    const book = fresh.book;
    const book_key = key(formats.print(data, .pdf), print_measure);
    const measured = try alloc.dupe(?crop.Measured, fresh.measured);
    measured[0] = .failed;
    const read: Saved = .{ .book = book, .measured = measured, .stand_in = false };
    const file_data = try test_file(alloc, book_key, test_face, read);
    const back = decode(alloc, file_data, test_want(book_key, test_face, read)).?;
    try std.testing.expect(back.measured[0] == null);
    try std.testing.expectEqual(measured_count(fresh.measured) - 1, measured_count(measured));
}

test "a store that holds no page measured writes nothing for one whose measure failed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const book = (try read_as_reader(alloc, test_pdfs[1])).book;
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "fixed-failed");
    try std.testing.expect(!file.exists(path));
    var store: Store = .{
        .path = path,
        .key = 1,
        .faces_print = test_face,
        .measured = 0,
    };
    const none = try alloc.alloc(?crop.Measured, book.paragraphs.len);
    @memset(none, null);
    none[0] = .failed;
    save(&store, alloc, book.paragraphs, book.page_ink, none, false);
    try std.testing.expectEqual(@as(?u32, 0), store.measured);
    try std.testing.expect(!file.exists(path));
}

test "a book opened with a password is never saved" {
    const data = test_pdfs[0];
    const state_path = "/d/state-0bee89b07a248e27";
    const alloc = std.testing.allocator;
    const print = formats.print(data, .pdf);
    const locked = try store_at(alloc, state_path, print, print_measure, "pw", &.{});
    try std.testing.expect(locked == null);
    const store = (try store_at(alloc, state_path, print, print_measure, "", &.{})).?;
    defer alloc.free(store.path);
    try std.testing.expectEqualStrings("/d/fixed-0bee89b07a248e27", store.path);
    try std.testing.expectEqual(stand_in_print(&.{}), store.faces_print);
}

test "the stand-in faces have a print of their own, the same each time" {
    const regular = face_print(truetype.init(test_fonts[0]).?);
    const latin = stand_in_print(&.{});
    try std.testing.expect(latin != regular);
    try std.testing.expect(latin != 0);
    try std.testing.expectEqual(latin, stand_in_print(&.{}));
    const other = stand_in_print(&.{ .cjk = truetype.init(test_fonts[1]).? });
    const with_cjk = stand_in_print(&.{ .cjk = truetype.init(test_fonts[0]).? });
    try std.testing.expect(with_cjk != latin);
    try std.testing.expect(with_cjk != other);
}

/// Two faces a PDF's pages may be measured in, for fonts noface can't draw.
const test_fonts = [_][]const u8{
    @embedFile("../../testdata/fonts/Go-Regular.ttf"),
    @embedFile("../../testdata/fonts/Go-Bold.ttf"),
};

/// Any face's print, for tests where which doesn't matter.
const test_face: u64 = 1;

test "measures taken in a stand-in face read as none in another; those taken without, kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const regular = face_print(truetype.init(test_fonts[0]).?);
    const bold = face_print(truetype.init(test_fonts[1]).?);
    try std.testing.expect(regular != bold);
    const data = test_pdfs[1];
    const book_key = key(formats.print(data, .pdf), print_measure);
    const fresh = try read_as_reader(alloc, data);
    const without = try test_file(alloc, book_key, regular, fresh);
    try std.testing.expect(!decode(alloc, without, test_want(book_key, bold, fresh)).?.stand_in);
    const read: Saved = .{ .book = fresh.book, .measured = fresh.measured, .stand_in = true };
    const with = try test_file(alloc, book_key, regular, read);
    try std.testing.expect(decode(alloc, with, test_want(book_key, regular, fresh)).?.stand_in);
    try std.testing.expect(decode(alloc, with, test_want(book_key, bold, fresh)) == null);

    const spoilt = try alloc.dupe(u8, with);
    spoilt[@offsetOf(Header, "stand_in")] = 2;
    try std.testing.expect(decode(alloc, spoilt, test_want(book_key, regular, fresh)) == null);
}

test "a store saving pages measured in the stand-in says so, and keeps saying so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "fixed-face");
    defer _ = calls.unlink(path);
    const data = test_pdfs[1];
    const fresh = try read_as_reader(alloc, data);
    const book = fresh.book;
    const book_key = key(formats.print(data, .pdf), print_measure);
    const regular = face_print(truetype.init(test_fonts[0]).?);
    const bold = face_print(truetype.init(test_fonts[1]).?);
    const first = try alloc.alloc(?crop.Measured, book.paragraphs.len);
    @memset(first, null);
    first[0] = fresh.measured[0];
    var store: Store = .{ .path = path, .key = book_key, .faces_print = regular };
    save(&store, alloc, book.paragraphs, book.page_ink, first, true);
    try std.testing.expect(store.stand_in);
    var again: Store = .{ .path = path, .key = book_key, .faces_print = regular };
    _ = load(&again, alloc, test_pages(fresh)).?;
    try std.testing.expect(again.stand_in);
    save(&again, alloc, book.paragraphs, book.page_ink, fresh.measured, false);
    var other: Store = .{ .path = path, .key = book_key, .faces_print = bold };
    try std.testing.expect(load(&other, alloc, test_pages(fresh)) == null);
}
