//! PDFs written for the tests and the fuzzer (tools/fuzz/pdf_regressions.zig, through
//! core.zig): whole files with correct offsets, their stream objects, Flate data as a
//! stream holds it, and the damaged files both the tests and the fuzzer's regressions
//! open. Nothing here is read by the app.
const std = @import("std");
const assert = std.debug.assert;
const xref = @import("xref.zig");
const inflate = @import("../base/inflate.zig");

const Allocator = std.mem.Allocator;

/// A small PDF with correct offsets: `bodies` are objects 1, 2, ... in order, the
/// catalog object 1.
pub fn pdf(alloc: Allocator, bodies: []const []const u8) error{OutOfMemory}![]u8 {
    assert(bodies.len > 0); // The catalog at least
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.4\n");
    const offsets = try alloc.alloc(usize, bodies.len); // usize: list lengths in a test
    for (bodies, offsets, 1..) |body, *offset, number| {
        offset.* = out.items.len;
        try out.print(alloc, "{d} 0 obj\n{s}\nendobj\n", .{ number, body });
    }
    const table_at = out.items.len;
    assert(table_at > offsets[offsets.len - 1]);
    try out.print(alloc, "xref\n0 {d}\n0000000000 65535 f \n", .{bodies.len + 1});
    for (offsets) |offset| try out.print(alloc, "{d:0>10} 00000 n \n", .{offset});
    try out.print(alloc, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{
        bodies.len + 1, table_at,
    });
    return out.items;
}

/// A stream object of `dict`'s entries and `data`, its `/Length` right.
pub fn stream(alloc: Allocator, dict: []const u8, data: []const u8) error{OutOfMemory}![]u8 {
    assert(std.mem.indexOf(u8, dict, "/Length") == null); // Given here, right
    const object = try std.fmt.allocPrint(alloc, "<< {s} /Length {d} >>\nstream\n{s}\nendstream", .{
        dict, data.len, data,
    });
    assert(object.len > data.len);
    return object;
}

/// `data` Flate-compressed, zlib-wrapped as a stream's `/FlateDecode` holds it.
pub fn flate(alloc: Allocator, data: []const u8) error{OutOfMemory}![]const u8 {
    assert(data.len <= std.math.maxInt(u32));
    // Room for the compressor's own buffering, which it writes through whole
    const room_min = 4096;
    var compressed: std.Io.Writer.Allocating = try .initCapacity(alloc, room_min);
    const window = try alloc.create([std.compress.flate.max_window_len]u8);
    const Compress = std.compress.flate.Compress;
    var compress = Compress.init(&compressed.writer, window, .zlib, .fastest) catch
        return error.OutOfMemory;
    // Into memory: only memory can fail
    compress.writer.writeAll(data) catch return error.OutOfMemory;
    compress.writer.flush() catch return error.OutOfMemory;
    compress.finish() catch return error.OutOfMemory;
    const out = compressed.written();
    assert(out.len > 0); // A zlib header at least
    return out;
}

/// A zlib stream of `blocks` empty stored blocks and an empty last one, as a stream's
/// `/FlateDecode` holds it: one that reads on and makes nothing.
pub fn flate_of_nothing(alloc: Allocator, blocks: u32) error{OutOfMemory}![]const u8 {
    assert(blocks > 0);
    // A block's header byte, its last bit set on the last, then a length of none and
    // its complement (RFC 1951, 3.2.4)
    const empty_block = [_]u8{ 0, 0, 0, 0xff, 0xff };
    const last_block = [_]u8{ 1, 0, 0, 0xff, 0xff };
    const adler_of_none = [_]u8{ 0, 0, 0, 1 }; // RFC 1950, 9: its sums start at 1 and 0
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, &inflate.zlib_header);
    for (0..blocks) |_| try out.appendSlice(alloc, &empty_block);
    try out.appendSlice(alloc, &last_block);
    try out.appendSlice(alloc, &adler_of_none);
    assert(out.items.len > blocks);
    return out.items;
}

/// A PDF whose table is a stream of `/W [1 4 2]` rows: objects 1 (the catalog) and 2
/// (the page tree) at their offsets, then `extra`'s rows, then the table's own.
pub fn stream_table(alloc: Allocator, extra: []const [3]u32) error{OutOfMemory}![]const u8 {
    assert(extra.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n");
    const catalog_at: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const pages_at: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const table_at: u32 = @intCast(out.items.len);
    var rows: std.ArrayList([3]u32) = .empty;
    try rows.appendSlice(alloc, &.{ .{ 1, catalog_at, 0 }, .{ 1, pages_at, 0 } });
    try rows.appendSlice(alloc, extra);
    try rows.append(alloc, .{ 1, table_at, 0 });
    const count = rows.items.len;
    try out.print(alloc, "{d} 0 obj\n<< /Type /XRef /Size {d} /Index [1 {d}] /Root 1 0 R " ++
        "/W [1 4 2] /Length {d} >>\nstream\n", .{ count, count + 1, count, count * row_bytes });
    try write_rows(alloc, &out, rows.items);
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    assert(out.items.len > table_at);
    return out.items;
}

/// A PDF whose page's `/Rotate`, and whose `/Info`, is in object stream 100000 of
/// `count`, each stream's `/Filter` an object in the next: reading it reads each inside
/// the last's reading.
pub fn object_stream_chain(alloc: Allocator, count: u32) error{OutOfMemory}![]const u8 {
    assert(count > 0);
    var out: std.ArrayList(u8) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n");
    const plain = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Rotate 200000 0 R >>",
    };
    for (plain, 1..) |body, i| {
        try offsets.append(alloc, @intCast(out.items.len));
        try out.print(alloc, "{d} 0 obj\n{s}\nendobj\n", .{ i, body });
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
    var rows: std.ArrayList([3]u32) = .empty;
    for (offsets.items) |offset| try rows.append(alloc, .{ 1, offset, 0 });
    for (0..count) |i| try rows.append(alloc, .{ 2, @intCast(100000 + i), 0 });
    try rows.append(alloc, .{ 1, table_at, 0 });
    try out.print(alloc, "900000 0 obj\n<< /Type /XRef /Size 900001 /Root 1 0 R " ++
        "/Info 200000 0 R /W [1 4 2] /Index [1 3 100000 {d} 200000 {d} 900000 1] " ++
        "/Length {d} >>\nstream\n", .{ count, count, rows.items.len * row_bytes });
    try write_rows(alloc, &out, rows.items);
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    assert(out.items.len > table_at);
    return out.items;
}

/// Ten thousand object streams, each one's filter in the next (`object_stream_chain`).
pub fn object_streams_nested(alloc: Allocator) error{OutOfMemory}![]const u8 {
    return object_stream_chain(alloc, 10_000);
}

/// A table stream's row of `/W [1 4 2]`: its kind, a number and a generation or index.
const row_bytes = 1 + 4 + 2;

/// `rows` written to `out` as a table stream of `/W [1 4 2]` holds them.
fn write_rows(alloc: Allocator, out: *std.ArrayList(u8), rows: []const [3]u32) !void {
    assert(rows.len > 0);
    const start = out.items.len;
    for (rows) |row| {
        try out.append(alloc, @intCast(row[0]));
        try out.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToBig(u32, row[1])));
        try out.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(row[2]))));
    }
    assert(out.items.len - start == rows.len * row_bytes);
}

/// A PDF whose object 3 is in object stream number `xref.objects_max`, past any
/// object's number.
pub fn object_stream_numbered_out(alloc: Allocator) error{OutOfMemory}![]const u8 {
    return stream_table(alloc, &.{.{ 2, xref.objects_max, 0 }});
}

/// A one-page PDF whose `/Info`, object 4, the table gives an offset past the file's
/// end; its object's head still in the file.
pub fn info_past_file(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const file = try pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Title (t) >>",
    });
    const root = "/Root 1 0 R";
    const with_info = try std.mem.replaceOwned(u8, alloc, file, root, root ++ " /Info 4 0 R");
    const line_4 = std.mem.indexOf(u8, with_info, "xref\n").? + "xref\n0 5\n".len + 4 * 20;
    assert(std.mem.startsWith(u8, with_info[line_4..], "00000"));
    @memcpy(with_info[line_4..][0..10], "4000000000");
    assert(with_info.len == file.len + " /Info 4 0 R".len);
    return with_info;
}

/// A one-page PDF whose table stream, of thousands of bytes, inflates to `xref`'s most
/// one-byte rows: room for each would be over a gigabyte.
// Assertions: it writes a fixed input, the same each time, nothing of ours to check.
pub fn table_rows_unbounded(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const count = xref.objects_max - 1;
    const rows = try alloc.alloc(u8, count);
    @memset(rows, 1); // In use, at offset 0: the row's other fields are none wide
    const compressed = try flate(alloc, rows);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    try out.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] >>\nendobj\n");
    try out.appendSlice(alloc, "3 0 obj\n<< /Type /Page >>\nendobj\n");
    const table_at = out.items.len;
    try out.print(alloc, "9 0 obj\n<< /Type /XRef /Size {d} /Root 1 0 R /W [1 0 0] " ++
        "/Filter /FlateDecode /Length {d} >>\nstream\n", .{ count, compressed.len });
    try out.appendSlice(alloc, compressed);
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    return out.items;
}
