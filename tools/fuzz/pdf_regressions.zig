//! The PDFs that once crashed or hung noface, made again for every fuzzing run, its
//! unit test's too (fuzz/pdf.zig): each through every entry point, so none ever does
//! again. Each says what it once did.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;

const test_pdf = core.pdf_document.test_pdf;
const Allocator = std.mem.Allocator;

/// Most of an i64, which a file can write as any integer.
const i64_most = "9223372036854775807";

/// Every regression, made in `alloc`.
pub fn all(alloc: Allocator) error{OutOfMemory}![]const []const u8 {
    const makers = [_]*const fn (Allocator) error{OutOfMemory}![]const u8{
        stream_length_overflows,  table_first_overflows,    key_length_overflows,
        differences_overflow,     font_without_subtype,     to_unicode_unreadable,
        to_unicode_ranges_repeat, object_streams_nested,    forms_multiplied,
        heads_left_open,          table_rows_unbounded,     object_stream_numbered_out,
        xobject_named_empty,      crypt_filter_named_empty, offset_past_file,
    };
    comptime assert(makers.len > 0);
    const inputs = try alloc.alloc([]const u8, makers.len + wholes.len);
    for (makers, inputs[0..makers.len]) |maker, *input| input.* = try maker(alloc);
    for (wholes, inputs[makers.len..]) |whole, *input| input.* = try whole.make(alloc);
    assert(inputs.len == makers.len + wholes.len);
    return inputs;
}

const Maker = *const fn (Allocator) error{OutOfMemory}![]const u8;

/// A regression that once lost its page whole, though only a part of it was broken or
/// large, and text the page must now read besides `tail_text`.
pub const Whole = struct { make: Maker, text: []const u8 };

/// The regressions that once lost a page whole: each draws `tail` after the part that
/// lost it, so its test (fuzz/pdf.zig) sees the rest of the page drawn and read.
pub const wholes = [_]Whole{
    .{ .make = to_unicode_object_unreadable, .text = "abc" },
    .{ .make = content_large, .text = "" },
    .{ .make = font_in_place_set_often, .text = "" },
    .{ .make = forms_past_the_walk, .text = "" },
    .{ .make = operands_large, .text = "" },
};

/// What each of `wholes` draws after the part that lost its page: the page's lower half
/// filled black, and `tail_text` written in a font of its own, `/Tail`.
const tail = "\n0 g 0 0 612 396 re f BT /Tail 24 Tf 72 700 Td (end) Tj ET";
pub const tail_text = "end";
/// The share of the page `tail` fills: its lower half, of a page US Letter.
pub const tail_ink_share = 0.5;
/// The `/Tail` font's entry in a page's `/Font` resources.
const tail_font = "/Tail << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>";

/// One of `wholes`' pages: its content, before `tail`; its `/F1` font's entry in its
/// resources and its `/XObject` entries; and the objects 5 on.
const WholePage = struct {
    content: []const u8,
    font: []const u8 = "5 0 R",
    xobjects: []const u8 = "",
    objects: []const []const u8,
};

/// The PDF of `page`, its content and `tail` in one stream, object 4, deflated.
fn whole_page(alloc: Allocator, page: WholePage) ![]u8 {
    assert(page.content.len > 0);
    const dict = try std.fmt.allocPrint(alloc, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
        "/Resources << /Font << /F1 {s} {s} >> /XObject << {s} >> >> >>", .{
        page.font, tail_font, page.xobjects,
    });
    const joined = try std.mem.concat(alloc, u8, &.{ page.content, tail });
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        dict,
        try stream(alloc, "/Filter /FlateDecode", try deflate(alloc, joined)),
    });
    try bodies.appendSlice(alloc, page.objects);
    assert(bodies.items.len == 4 + page.objects.len);
    return test_pdf(alloc, bodies.items);
}

/// A font's `/ToUnicode` naming an object that can't be read: the page lost whole, as
/// reading the font failed at it, though a map is the font's to do without.
fn to_unicode_object_unreadable(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 6 0 R >>";
    const content = "BT /F1 24 Tf 72 600 Td (abc) Tj ET";
    return whole_page(alloc, .{ .content = content, .objects = &.{ font, "<< /Unclosed" } });
}

/// Fourteen megabytes of content, `q Q` over and over, under half the most a page's
/// content may hold: copied whole to join it with none, and its unpacking grown past
/// it, the page ran out of its memory.
fn content_large(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const saves = "q Q\n";
    const bytes = 14 << 20;
    const content = try alloc.alloc(u8, bytes);
    for (0..bytes / saves.len) |i| @memcpy(content[i * saves.len ..][0..saves.len], saves);
    return whole_page(alloc, .{ .content = content, .objects = &.{"null"} });
}

/// Twelve forms of three megabytes each, drawn once each: each unpacked whole before
/// it was found longer than the bytes of forms the page may still read, the page ran
/// out of its memory.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
fn forms_past_the_walk(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const count = 12;
    const saves = "q Q\n";
    const form_bytes = 3 << 20;
    const form_content = try alloc.alloc(u8, form_bytes);
    for (0..form_bytes / saves.len) |i| {
        @memcpy(form_content[i * saves.len ..][0..saves.len], saves);
    }
    const form = try stream(alloc, "/Type /XObject /Subtype /Form /BBox [0 0 612 792] " ++
        "/Filter /FlateDecode", try deflate(alloc, form_content));
    var content: std.ArrayList(u8) = .empty;
    var xobjects: std.ArrayList(u8) = .empty;
    const objects = try alloc.alloc([]const u8, count + 1);
    objects[0] = "null"; // `/F1`, unused
    for (0..count) |i| {
        try content.print(alloc, "/X{d} Do ", .{i});
        try xobjects.print(alloc, "/X{d} {d} 0 R ", .{ i, 6 + i });
        objects[1 + i] = form;
    }
    const page: WholePage = .{
        .content = content.items,
        .xobjects = xobjects.items,
        .objects = objects,
    };
    return whole_page(alloc, page);
}

/// A text-showing array of four hundred thousand numbers, its operands needing the
/// most room an operator's are given: each room it outgrew on the way kept, twice its
/// last in all, the page ran out of its memory.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
fn operands_large(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const count = 400_000;
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "BT [");
    for (0..count) |_| try content.appendSlice(alloc, "1 ");
    try content.appendSlice(alloc, "] TJ ET");
    return whole_page(alloc, .{ .content = content.items, .objects = &.{"null"} });
}

/// Twenty thousand `Tf`s setting a font given in place, not by reference, its map read
/// each time: the text of each kept in the page's memory, the page ran out of it.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
fn font_in_place_set_often(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const count = 20_000;
    const shown = "/F1 12 Tf (a) Tj\n";
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(alloc, "BT 72 600 Td\n");
    for (0..count) |_| try content.appendSlice(alloc, shown);
    try content.appendSlice(alloc, "ET");
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 5 0 R >>";
    const map = "begincmap 1 begincodespacerange <00> <FF> endcodespacerange " ++
        "1 beginbfrange <00> <FF> <0041> endbfrange endcmap";
    const page: WholePage = .{
        .content = content.items,
        .font = font,
        .objects = &.{try stream(alloc, "", map)},
    };
    return whole_page(alloc, page);
}

/// A page's catalog and page tree, with `rest` after them as objects 3 on.
fn with_page(alloc: Allocator, page: []const u8, rest: []const []const u8) ![]u8 {
    assert(rest.len <= 4); // The few objects a regression needs
    assert(page.len > 0);
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        page,
    });
    try bodies.appendSlice(alloc, rest);
    assert(bodies.items.len == 3 + rest.len);
    return test_pdf(alloc, bodies.items);
}

fn stream(alloc: Allocator, dict: []const u8, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "<< {s} /Length {d} >>\nstream\n{s}\nendstream", .{
        dict, data.len, data,
    });
}

/// `/Length` of most of an i64, added to its stream's start: overflowed, at every start.
fn stream_length_overflows(alloc: Allocator) error{OutOfMemory}![]const u8 {
    return test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R /Length " ++ i64_most ++ " >>\nstream\nxx\nendstream",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
    });
}

/// A table's first number of most of an i64, added to its count: overflowed.
fn table_first_overflows(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const pdf = try with_page(alloc, "<< /Type /Page /Parent 2 0 R >>", &.{});
    return std.mem.replaceOwned(u8, alloc, pdf, "xref\n0 4", "xref\n" ++ i64_most ++ " 4");
}

/// `/Length` of minus most of an i64 in bytes, scaled to bits: overflowed.
fn key_length_overflows(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const encrypt = "<< /Filter /Standard /V 4 /R 4 /Length -" ++ i64_most ++
        " /O <00> /U <00> /P -4 >>";
    const pdf = try with_page(alloc, "<< /Type /Page /Parent 2 0 R >>", &.{encrypt});
    return std.mem.replaceOwned(u8, alloc, pdf, "/Root 1 0 R", "/Encrypt 4 0 R /Root 1 0 R");
}

/// A page showing text in font `font`, with `extra` as object 6.
fn with_font(alloc: Allocator, font: []const u8, extra: []const u8) ![]u8 {
    const page = "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
        "/Resources << /Font << /F1 5 0 R >> >> >>";
    const show = try stream(alloc, "", "BT /F1 12 Tf (abc) Tj ET");
    return with_page(alloc, page, &.{ show, font, extra });
}

/// `/Differences` starting at most of an i64, counted up for each name: overflowed.
fn differences_overflow(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding " ++
        "<< /Differences [" ++ i64_most ++ " /a /b] >> >>";
    return with_font(alloc, font, "null");
}

/// A font's empty dictionary: an assertion it had `/Subtype` tripped.
fn font_without_subtype(alloc: Allocator) error{OutOfMemory}![]const u8 {
    return with_font(alloc, "<< >>", "null");
}

/// A `ToUnicode` stream of a filter noface has none of: the page's text was lost.
fn to_unicode_unreadable(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 6 0 R >>";
    return with_font(alloc, font, "<< /Filter /Bogus /Length 2 >>\nstream\nxx\nendstream");
}

/// Sixteen thousand ranges of every two-byte code: a billion map writes, for each page.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
fn to_unicode_ranges_repeat(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const count = 16_000;
    var map: std.ArrayList(u8) = .empty;
    try map.appendSlice(alloc, "beginbfrange ");
    for (0..count) |_| try map.appendSlice(alloc, "<0000><FFFF><0041>\n");
    try map.appendSlice(alloc, "endbfrange");
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 6 0 R >>";
    return with_font(alloc, font, try stream(alloc, "", map.items));
}

/// Ten thousand object streams, each one's filter in the next: the stack ran out.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
fn object_streams_nested(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const count = 10_000;
    var out: std.ArrayList(u8) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n");
    const plain = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Rotate 200000 0 R >>",
    };
    for (plain, 1..) |b, i| {
        try offsets.append(alloc, @intCast(out.items.len));
        try out.print(alloc, "{d} 0 obj\n{s}\nendobj\n", .{ i, b });
    }
    for (0..count) |i| {
        try offsets.append(alloc, @intCast(out.items.len));
        const body = try std.fmt.allocPrint(alloc, "{d} 0 []", .{200000 + i});
        const filter = if (i + 1 < count)
            try std.fmt.allocPrint(alloc, "/Filter {d} 0 R ", .{200000 + i + 1})
        else
            "";
        try out.print(alloc, "{d} 0 obj\n<< /Type /ObjStm /N 1 /First {d} {s}/Length {d} >>" ++
            "\nstream\n{s}\nendstream\nendobj\n", .{
            100000 + i, body.len - "[]".len, filter, body.len, body,
        });
    }
    const table_at: u32 = @intCast(out.items.len);
    var rows: std.ArrayList(u8) = .empty;
    for (offsets.items) |o| try row(alloc, &rows, 1, o);
    for (0..count) |i| try row(alloc, &rows, 2, @intCast(100000 + i));
    try row(alloc, &rows, 1, table_at);
    try out.print(alloc, "900000 0 obj\n<< /Type /XRef /Size 900001 /Root 1 0 R " ++
        "/Info 200000 0 R " ++
        "/W [1 4 2] /Index [1 3 100000 {d} 200000 {d} 900000 1] /Length {d} >>\nstream\n", .{
        count, count, rows.items.len,
    });
    try out.appendSlice(alloc, rows.items);
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    return out.items;
}

/// A cross-reference stream's row of `/W [1 4 2]`: a kind, a number, a zero.
fn row(alloc: Allocator, rows: *std.ArrayList(u8), kind: u8, value: u32) !void {
    try rows.append(alloc, kind);
    try rows.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToBig(u32, value)));
    try rows.appendSlice(alloc, &.{ 0, 0 });
}

/// Seven forms, each drawing the next ten times: ten million drawings, the book refused
/// for want of memory.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
fn forms_multiplied(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const levels = 7;
    const fan = 10;
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /XObject << /X 5 0 R >> >> >>",
    });
    var show: std.ArrayList(u8) = .empty;
    for (0..fan) |_| try show.appendSlice(alloc, "/X Do ");
    try bodies.append(alloc, try stream(alloc, "", show.items));
    const dashes = "[1 2 3 4 5 6 7 8 9 10 11 12] 0 d [1 2 3 4 5 6 7 8 9 10 11 12] 0 d";
    for (0..levels) |level| {
        const data = if (level + 1 < levels) show.items else dashes;
        const dict = try std.fmt.allocPrint(alloc, "/Subtype /Form /Resources " ++
            "<< /XObject << /X {d} 0 R >> >>", .{5 + level + 1});
        try bodies.append(alloc, try stream(alloc, dict, data));
    }
    return test_pdf(alloc, bodies.items);
}

/// Forty thousand objects left open and no table: each read to the file's end.
fn heads_left_open(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const count = 40_000;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.4\n");
    for (0..count) |_| try out.appendSlice(alloc, "1 0 obj <<\n");
    return out.items;
}

/// A table stream of eight thousand bytes inflating to eight million rows: 1.3 GB.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
fn table_rows_unbounded(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const count = (1 << 23) - 1;
    const rows = try alloc.alloc(u8, count);
    @memset(rows, 1);
    const compressed = try deflate(alloc, rows);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const table_at = out.items.len;
    try out.print(alloc, "9 0 obj\n<< /Type /XRef /Size {d} /Root 1 0 R /W [1 0 0] " ++
        "/Filter /FlateDecode /Length {d} >>\nstream\n", .{ count, compressed.len });
    try out.appendSlice(alloc, compressed);
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    return out.items;
}

/// `data` deflated, zlib-wrapped as a PDF keeps it.
pub fn deflate(alloc: Allocator, data: []const u8) error{OutOfMemory}![]const u8 {
    assert(data.len <= std.math.maxInt(u32));
    // Room for the compressor's own buffering, which it writes through whole
    const room_min = 4096;
    var compressed: std.Io.Writer.Allocating = try .initCapacity(alloc, room_min);
    const window = try alloc.create([std.compress.flate.max_window_len]u8);
    var c = std.compress.flate.Compress.init(&compressed.writer, window, .zlib, .default) catch
        return error.OutOfMemory;
    // Into memory: only memory can fail
    c.writer.writeAll(data) catch return error.OutOfMemory;
    c.writer.flush() catch return error.OutOfMemory;
    c.finish() catch return error.OutOfMemory;
    const out = compressed.written();
    assert(out.len > 0); // A zlib header at least
    return out;
}

/// Object 3 in object stream number 8388608, the most numbers there are: an assertion
/// that it was below the most tripped.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
fn object_stream_numbered_out(alloc: Allocator) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n");
    const catalog_at: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const pages_at: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const table_at: u32 = @intCast(out.items.len);
    var rows: std.ArrayList(u8) = .empty;
    try row(alloc, &rows, 1, catalog_at);
    try row(alloc, &rows, 1, pages_at);
    try row(alloc, &rows, 2, 1 << 23);
    try row(alloc, &rows, 1, table_at);
    try out.print(alloc, "4 0 obj\n<< /Type /XRef /Size 5 /Root 1 0 R /W [1 4 2] /Index [1 4] " ++
        "/Length {d} >>\nstream\n", .{rows.items.len});
    try out.appendSlice(alloc, rows.items);
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    return out.items;
}

/// `/ Do`, the empty name: an assertion that no key is empty tripped.
fn xobject_named_empty(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const page = "<< /Type /Page /Parent 2 0 R /Contents 4 0 R " ++
        "/Resources << /XObject << /X 4 0 R >> /ExtGState << >> >> >>";
    return with_page(alloc, page, &.{try stream(alloc, "", "/ Do / gs / cs 1 sc")});
}

/// `/StmF /`, the empty name, looked up in the crypt filters: the same, at every start.
fn crypt_filter_named_empty(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const encrypt = "<< /Filter /Standard /V 4 /R 4 /CF << /StdCF << /CFM /V2 >> >> " ++
        "/StmF / /StrF /StdCF /O <00> /U <00> /P -4 >>";
    const pdf = try with_page(alloc, "<< /Type /Page /Parent 2 0 R >>", &.{encrypt});
    return std.mem.replaceOwned(u8, alloc, pdf, "/Root 1 0 R", "/Encrypt 4 0 R /Root 1 0 R");
}

/// `/Info`'s entry an offset past the file's end: an assertion it was inside tripped.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
fn offset_past_file(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const pdf = try with_page(alloc, "<< /Type /Page /Parent 2 0 R >>", &.{"<< /Title (t) >>"});
    const root = "/Root 1 0 R";
    const with_info = try std.mem.replaceOwned(u8, alloc, pdf, root, root ++ " /Info 4 0 R");
    const line_4 = std.mem.indexOf(u8, with_info, "xref\n").? + "xref\n0 5\n".len + 4 * 20;
    @memcpy(with_info[line_4..][0..10], "4000000000");
    return with_info;
}
