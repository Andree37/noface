//! Makes the table of each character's line breaking class that noface reads where a
//! line may break by (src/text/line_break.zig), from Unicode's LineBreak.txt for the
//! Unicode version noface's other tables are built for: every code point's class, the
//! file's default (`@missing`) where it names none, packed as one u32 a run of code
//! points of one class (`line_break.range_of`), little-endian.
//!
//! Usage: line_break_table <LineBreak.txt> <out file>
//! Built for this computer by `zig build host-tools`, into zig-out/bin.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;
const line_break = core.line_break;
const Class = line_break.Class;

/// The largest file read: LineBreak.txt is about a quarter of a megabyte.
const file_bytes_max = 4 << 20;
/// Every code point, 0 to the last Unicode has room for.
const code_points = core.unicode.code_point_max + 1;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 3) {
        std.debug.print("usage: line_break_table <LineBreak.txt> <out file>\n", .{});
        std.process.exit(2);
    }
    assert(args.len == 3);
    const io = init.io;
    assert(args[1].len > 0);
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const data = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, limit);
    const classes = try gpa.alloc(Class, code_points);
    try read_classes(data, classes);
    const ranges = try packed_ranges(gpa, classes);
    assert(ranges.len > 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = ranges });
    std.debug.print("{d} ranges\n", .{ranges.len / @sizeOf(u32)});
}

/// Each code point's class as LineBreak.txt gives it into `classes`: its default first,
/// from its one `@missing` line, then each line's range.
fn read_classes(data: []const u8, classes: []Class) !void {
    assert(classes.len == code_points);
    var defaulted = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const missing = "# @missing:";
        if (std.mem.startsWith(u8, line, missing)) {
            const entry = try entry_of(line[missing.len..]);
            assert(entry.first == 0); // Its default for every code point
            assert(entry.last == code_points - 1);
            @memset(classes, entry.class);
            defaulted = true;
            continue;
        }
        const comment = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
        const body = std.mem.trim(u8, line[0..comment], " \t\r");
        if (body.len == 0) continue;
        if (!defaulted) return error.NoDefault; // The default comes before every range
        const entry = try entry_of(body);
        @memset(classes[entry.first .. entry.last + 1], entry.class);
    }
    if (!defaulted) return error.NoDefault;
}

const Entry = struct { first: u21, last: u21, class: Class };

/// A line's `first..last; class`, or `cp; class`.
fn entry_of(body: []const u8) !Entry {
    var fields = std.mem.splitScalar(u8, body, ';');
    const range = std.mem.trim(u8, fields.next() orelse return error.BadLine, " \t");
    const name = std.mem.trim(u8, fields.next() orelse return error.BadLine, " \t\r");
    var lowered: [8]u8 = undefined;
    if (name.len > lowered.len) return error.BadLine;
    const class = std.meta.stringToEnum(Class, std.ascii.lowerString(&lowered, name)) orelse
        return error.UnknownClass;
    const dots = std.mem.indexOf(u8, range, "..");
    const first = try std.fmt.parseInt(u21, if (dots) |at| range[0..at] else range, 16);
    const last = if (dots) |at| try std.fmt.parseInt(u21, range[at + 2 ..], 16) else first;
    if (first > last or last >= code_points) return error.BadLine;
    const entry: Entry = .{ .first = first, .last = last, .class = class };
    assert(entry.first <= entry.last);
    assert(entry.last < code_points);
    return entry;
}

/// `classes` as runs of one class, each a u32 (`line_break.range_of`), little-endian.
fn packed_ranges(gpa: std.mem.Allocator, classes: []const Class) ![]const u8 {
    assert(classes.len == code_points);
    var out: std.ArrayList(u8) = .empty;
    var previous: ?Class = null;
    for (classes, 0..) |class, cp| {
        if (previous == class) continue;
        var bytes: [@sizeOf(u32)]u8 = undefined;
        std.mem.writeInt(u32, &bytes, line_break.range_of(@intCast(cp), class), .little);
        try out.appendSlice(gpa, &bytes);
        previous = class;
    }
    assert(out.items.len % @sizeOf(u32) == 0);
    return out.items;
}
