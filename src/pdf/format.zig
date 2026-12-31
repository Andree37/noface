//! PDF as one of the book formats noface opens (platform/contracts.zig `Format`): read
//! into a book of one paragraph a page, each page's text, so places, search, words and
//! time left work on it as on any book. Its pages are laid out by the file itself
//! (`Book.fixed_layout`), and drawn by src/render/.
const std = @import("std");
const assert = std.debug.assert;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const memory = @import("../base/memory.zig");
const book = @import("../model/book.zig");
const document = @import("document.zig");
const test_files = @import("test_files.zig");
const text = @import("text.zig");
const text_ink = @import("text_ink.zig");
const walk = @import("walk.zig");
const page_ink = @import("../model/page_ink.zig");
const Document = document.Document;

/// What opening a PDF can fail with: the document's own, a password included.
pub const ParseError = document.OpenError;

/// The bytes of content a book's open may walk and decode for its pages' text whatever
/// its size, a few seconds' reading on the device; past its bound pages have no text.
const walked_min = 256 << 20;
/// And for each byte of its file: content unpacks to a few times its bytes, and a form
/// drawn on every page is walked on each.
const walked_per_file_byte = 16;

/// Whether `data` is a PDF (document.zig `sniff`).
pub fn sniff(data: []const u8) bool {
    return document.sniff(data);
}

/// The PDF's pages as paragraphs, their text read one page at a time through `scratch`,
/// and where each lays out its ink. A page whose text can't be read is kept, empty.
pub fn parse(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
) ParseError!book.Book {
    return parse_locked(alloc, scratch, data, "");
}

/// `parse` for a PDF locked with a password: `NeedsPassword` when `password` opens
/// neither of its locks.
fn parse_locked(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
    password: []const u8,
) ParseError!book.Book {
    const opened = try parse_open(alloc, scratch, data, password);
    assert(opened.book.fixed_layout);
    return opened.book;
}

/// A PDF read as a book, and the document it was read through, open in the same memory
/// for whoever draws its pages next.
pub const Opened = struct { book: book.Book, doc: Document };

/// `parse_locked`, the document kept, the objects read for its text in its cache, in
/// `alloc`.
pub fn parse_open(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    data: []const u8,
    password: []const u8,
) ParseError!Opened {
    assert(sniff(data));
    return parse_document(alloc, scratch, try Document.open(alloc, data, password));
}

/// `parse_open` of a document opened already, in `alloc`: for a reader that opened it
/// to draw pages saved before, then found them not of this file.
pub fn parse_document(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    opened: Document,
) ParseError!Opened {
    assert(opened.pages.len > 0);
    assert(opened.data.len <= std.math.maxInt(u32));
    const walked_max = @max(walked_min, @as(u64, opened.data.len) * walked_per_file_byte);
    return read_pages(alloc, scratch, opened, walked_max);
}

/// `parse_document`, its pages' text read until `walked_max` bytes of content are
/// walked and decoded (`Document.bytes_decoded`), the rest `unread`.
fn read_pages(
    alloc: std.mem.Allocator,
    scratch: *memory.Region,
    opened: Document,
    walked_max: u64,
) ParseError!Opened {
    assert(scratch.kind == .bump);
    assert(opened.pages.len > 0);
    const found_end = scratch.end;
    defer assert(scratch.end == found_end);
    var work = memory.Budget{ .name = "pdf page", .region = scratch, .limit = scratch.bytes.len };
    var doc = opened;
    const paragraphs = try alloc.alloc(book.Paragraph, doc.pages.len);
    const ink = try alloc.alloc(?page_ink.Shape, doc.pages.len);
    var walked: u64 = 0;
    const decoded_before = doc.bytes_decoded;
    const room = fonts_room(alloc);
    defer if (room) |bytes| alloc.free(bytes);
    var kept_fonts: ?text.KeptFonts = null;
    if (room) |bytes| kept_fonts = text.KeptFonts.init(bytes) catch null;
    const kept = if (kept_fonts) |*fonts| fonts else null;
    for (paragraphs, ink, 0..) |*paragraph, *shape, i| {
        const at = work.mark();
        defer work.rewind(at);
        const decoded = doc.bytes_decoded - decoded_before;
        const read = if (walked + decoded < walked_max)
            try read_page_kept(alloc, &doc, &work, kept, @intCast(i), &walked)
        else
            unread;
        paragraph.* = .{ .text = read.text };
        shape.* = read.ink;
    }
    assert(paragraphs.len == doc.pages.len);
    return .{ .book = book.fixed(paragraphs, ink), .doc = doc };
}

/// The room the pages' fonts are kept in while they're read, of the book's memory as a
/// page may need all of its own: null when there's none to spare.
fn fonts_room(alloc: std.mem.Allocator) ?[]u8 {
    return memory.untouched_in(alloc, u8, text.KeptFonts.bytes) catch null;
}

/// A page's text, and where it lays out ink.
const Read = struct { text: []const u8, ink: ?page_ink.Shape };

/// A page whose content can't be read, or doesn't fit the page's memory.
const unread: Read = .{ .text = "", .ink = null };

/// Page `page_index` read as `read_page` reads it, kept in `alloc`: `unread` when `work`,
/// the page's own memory, refuses it, an error when the book's runs out.
fn read_page_kept(
    alloc: std.mem.Allocator,
    doc: *Document,
    work: *memory.Budget,
    kept: ?*text.KeptFonts,
    page_index: u32,
    walked: *u64,
) error{OutOfMemory}!Read {
    assert(page_index < doc.pages.len);
    const refused = work.refused;
    const read = read_page(doc, work, kept, page_index, walked) catch |err| switch (err) {
        error.OutOfMemory => {
            const too_large_for_a_page = work.refused > refused;
            return if (too_large_for_a_page) unread else err;
        },
    };
    assert(read.text.len <= work.limit);
    return .{ .text = try alloc.dupe(u8, read.text), .ink = read.ink };
}

/// Page `page_index` read, its text and ink found in `work`, the text left there; the
/// bytes of content walked for it added to `walked`, whether it's read or not.
fn read_page(
    doc: *Document,
    work: *memory.Budget,
    kept: ?*text.KeptFonts,
    page_index: u32,
    walked: *u64,
) error{OutOfMemory}!Read {
    assert(page_index < doc.pages.len);
    const page = doc.pages[page_index];
    var collector: text.Collector = .{ .alloc = work.allocator() };
    defer walked.* += collector.bytes_walked;
    text.collect(doc, work.allocator(), page, &collector, kept) catch |err| {
        try document.pass_over(err);
        return unread;
    };
    const chars = collector.list.items;
    const joined = try text.page_text(work.allocator(), chars);
    const ink = try text_ink.shape(work.allocator(), page, chars);
    assert(joined.len == 0 or chars.len > 0);
    return .{ .text = joined, .ink = ink };
}

test "a PDF is a book of a paragraph a page, each page's text and where its ink is" {
    var region = try memory.Region.reserve("pdf test", .bump, 4 << 20);
    defer region.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parse(arena.allocator(), &region, @embedFile("testdata/plain.pdf"));
    try std.testing.expect(parsed.fixed_layout);
    try std.testing.expectEqual(@as(usize, 1), parsed.paragraphs.len);
    try std.testing.expect(parsed.paragraphs[0].page_start);
    try std.testing.expectEqual(@as(?u32, 1), parsed.paragraphs[0].position);
    try std.testing.expect(std.mem.indexOf(u8, parsed.paragraphs[0].text, "noface") != null);
    try std.testing.expectEqual(@as(usize, 1), parsed.page_ink.len);
    try std.testing.expect(parsed.page_ink[0] != null);
    try std.testing.expect(region.empty());
}

test "a page too large for the page's memory is read as empty, the book opened" {
    var region = try memory.Region.reserve("pdf test", .bump, memory.unit_bytes);
    defer region.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var large: std.ArrayList(u8) = .empty;
    try large.appendSlice(alloc, "BT /F1 12 Tf [");
    const strings_past_a_page = memory.unit_bytes;
    for (0..strings_past_a_page) |_| try large.appendSlice(alloc, "(a) ");
    try large.appendSlice(alloc, "] TJ ET");
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 5 0 R /Resources 7 0 R >>",
        "<< /Type /Page /Parent 2 0 R /Contents 6 0 R /Resources 7 0 R >>",
        try test_files.stream(alloc, "", large.items),
        try test_files.stream(alloc, "", "BT /F1 12 Tf (small) Tj ET"),
        "<< /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Courier >> >> >>",
    });
    const parsed = try parse(alloc, &region, pdf);
    try std.testing.expectEqual(2, parsed.paragraphs.len);
    try std.testing.expectEqualStrings("", parsed.paragraphs[0].text);
    try std.testing.expectEqualStrings("small", parsed.paragraphs[1].text);
}

test "a page of content three quarters of the page's memory has its text read, never copied" {
    const page_memory = 8 << 20;
    var region = try memory.Region.reserve("pdf test", .bump, page_memory);
    defer region.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "BT /F1 12 Tf (first) Tj ET\n");
    const filler = "q Q\n";
    for (0..page_memory / 4 * 3 / filler.len) |_| try content.appendSlice(alloc, filler);
    const compressed = try test_files.flate(alloc, content.items);
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 " ++
            "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >> >> >> >>",
        try test_files.stream(alloc, "/Filter /FlateDecode", compressed),
    });
    const parsed = try parse(alloc, &region, pdf);
    try std.testing.expectEqualStrings("first", parsed.paragraphs[0].text);
}

test "pages sharing one content stream are read to a bound on the open, the rest unread" {
    var region = try memory.Region.reserve("pdf test", .bump, 8 << 20);
    defer region.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const content_bytes = 64 << 10;
    const walked_max = 16 * content_bytes;
    const pages_past_bound = 8;
    const page_count = walked_max / content_bytes + pages_past_bound;
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "BT /F1 12 Tf (end) Tj ET ");
    for (0..(content_bytes - content.items.len) / "q Q\n".len) |_| {
        try content.appendSlice(alloc, "q Q\n");
    }
    var kids: std.ArrayList(u8) = .empty;
    for (0..page_count) |page| try kids.print(alloc, "{d} 0 R ", .{6 + page});
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        try std.fmt.allocPrint(alloc, "<< /Type /Pages /Kids [{s}] /Count {d} >>", .{
            kids.items, page_count,
        }),
        "<< /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Courier >> >> >>",
        try test_files.stream(alloc, "", content.items),
        "null",
    });
    const page = "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources 3 0 R >>";
    for (0..page_count) |_| try bodies.append(alloc, page);
    const doc = try Document.open(alloc, try test_files.pdf(alloc, bodies.items), "");
    const parsed = (try read_pages(alloc, &region, doc, walked_max)).book;
    try std.testing.expectEqual(page_count, parsed.paragraphs.len);
    var read: u32 = 0;
    for (parsed.paragraphs) |paragraph| {
        if (paragraph.text.len > 0) read += 1;
    }
    try std.testing.expectEqual(div_ceil(u64, walked_max, content.items.len), read);
    try std.testing.expectEqualStrings("end", parsed.paragraphs[0].text);
    try std.testing.expectEqualStrings("", parsed.paragraphs[page_count - 1].text);
}

test "forms each drawing the next ten times, seven deep, are read to a bound, the book opened" {
    var region = try memory.Region.reserve("pdf test", .bump, 64 << 20);
    defer region.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /XObject << /X 5 0 R >> " ++
            "/Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Courier >> >> >> >>",
    });
    const show = "/X Do /X Do /X Do /X Do /X Do /X Do /X Do /X Do /X Do /X Do ";
    const page = "BT /F1 12 Tf (page) Tj ET " ++ show;
    try bodies.append(alloc, try test_files.stream(alloc, "", page));
    const levels = 7;
    for (0..levels) |level| {
        const data = if (level + 1 < levels) show else "[1 2 3 4 5 6 7 8 9 10 11 12] 0 d";
        const dict = try std.fmt.allocPrint(alloc, "/Subtype /Form /Resources " ++
            "<< /XObject << /X {d} 0 R >> >>", .{5 + level + 1});
        try bodies.append(alloc, try test_files.stream(alloc, dict, data));
    }
    const parsed = try parse(alloc, &region, try test_files.pdf(alloc, bodies.items));
    try std.testing.expectEqualStrings("page", parsed.paragraphs[0].text);
}

/// A PDF of `page_count` pages each drawing the one content stream, `content`
/// Flate-compressed.
fn test_shared_pages(alloc: std.mem.Allocator, page_count: u32, content: []const u8) ![]u8 {
    assert(page_count > 0);
    assert(content.len > 0);
    var kids: std.ArrayList(u8) = .empty;
    for (0..page_count) |page| try kids.print(alloc, "{d} 0 R ", .{5 + page});
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        try std.fmt.allocPrint(alloc, "<< /Type /Pages /Kids [{s}] /Count {d} >>", .{
            kids.items, page_count,
        }),
        "<< >>",
        try test_files.stream(alloc, "/Filter /FlateDecode", try test_files.flate(alloc, content)),
    });
    const page = "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources 3 0 R >>";
    for (0..page_count) |_| try bodies.append(alloc, page);
    return test_files.pdf(alloc, bodies.items);
}

test "pages sharing a stream that unpacks past a page's content decode it once, not each" {
    var region = try memory.Region.reserve("pdf test", .bump, 2 * walk.content_size_max);
    defer region.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const spaces = try alloc.alloc(u8, walk.content_size_max + 1);
    @memset(spaces, ' ');
    const page_count = 2000;
    const data = try test_shared_pages(alloc, page_count, spaces);
    const opened = try parse_open(alloc, &region, data, "");
    try std.testing.expectEqual(page_count, opened.book.paragraphs.len);
    try std.testing.expect(opened.doc.bytes_decoded < 2 * walk.content_size_max);
    try std.testing.expectEqual(1, opened.doc.undecodable.count());
}

test "pages sharing a stream the page's memory can't unpack count each try to the open's bound" {
    const page_memory = 4 << 20;
    var region = try memory.Region.reserve("pdf test", .bump, page_memory);
    defer region.release();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const spaces = try alloc.alloc(u8, 2 * page_memory);
    @memset(spaces, ' ');
    const page_count = 2000;
    const data = try test_shared_pages(alloc, page_count, spaces);
    const doc = try Document.open(alloc, data, "");
    const walked_max = 64 << 20;
    const opened = try read_pages(alloc, &region, doc, walked_max);
    try std.testing.expectEqual(page_count, opened.book.paragraphs.len);
    const one_page_try_most = 2 * page_memory;
    try std.testing.expect(opened.doc.bytes_decoded >= walked_max);
    try std.testing.expect(opened.doc.bytes_decoded < walked_max + one_page_try_most);
    try std.testing.expectEqual(0, opened.doc.undecodable.count());
}
