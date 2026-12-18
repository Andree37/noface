//! Unicode's own tests of its text algorithms, for the Unicode version noface's tables
//! are made for: LineBreakTest.txt, the line breaking algorithm's (UAX #14), each
//! line's text broken by noface's own reader of where lines may break
//! (text/line_break.zig `Breaks`) and its places compared with the test's. Run here,
//! not in a child: they're text alone, read in a moment.
const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const report = @import("report.zig");
const assert = std.debug.assert;

/// Where the tests are downloaded from: the version the tables are made for.
pub const line_break_test_url =
    "https://www.unicode.org/Public/18.0.0/ucd/auxiliary/LineBreakTest.txt";
/// Its name in the cache's `unicode` folder.
pub const line_break_test_name = "LineBreakTest.txt";

/// The largest test file read: LineBreakTest.txt is about 3 MB.
const file_bytes_max = 16 << 20;
/// The most characters one test's text has: past any of Unicode's, whose longest are
/// whole sentences.
const characters_max = 4096;

/// A row for each test in LineBreakTest.txt: passed when noface breaks its text at the
/// places the test marks ÷, and nowhere else.
pub fn run(ctx: *const common.Context, rows: *std.ArrayList(report.Row)) !void {
    assert(ctx.cache.len > 0);
    const path = try ctx.path(&.{ "unicode", line_break_test_name });
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, limit) catch |err| {
        std.debug.print("no {s}: run `fetch` first\n", .{path});
        return err;
    };
    assert(data.len <= file_bytes_max);
    const rows_before = rows.items.len;
    var lines = std.mem.splitScalar(u8, data, '\n');
    var number: u32 = 0;
    while (lines.next()) |line| {
        number += 1;
        const body = before_comment(line);
        if (body.len == 0) continue;
        const name = try std.fmt.allocPrint(ctx.gpa, "{s}:{d}", .{ line_break_test_name, number });
        var row: report.Row = .{
            .suite = "unicode",
            .name = name,
            .status = .pass,
            .group = "UAX #14",
        };
        if (try mismatch(ctx.gpa, body)) |why| {
            row.status = .fail;
            row.detail = why;
        }
        try rows.append(ctx.gpa, row);
    }
    assert(rows.items.len - rows_before <= number); // A row a line at most
}

/// `line` up to its comment, trimmed: empty for a comment alone.
fn before_comment(line: []const u8) []const u8 {
    const comment = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
    return std.mem.trim(u8, line[0..comment], " \t\r");
}

/// What differs between where `body`, a test's line before its comment, breaks and
/// where noface breaks its text; null when nothing does.
fn mismatch(gpa: std.mem.Allocator, body: []const u8) !?[]const u8 {
    assert(body.len > 0);
    var text: std.ArrayList(u8) = .empty;
    var wanted: std.ArrayList(u32) = .empty;
    var fields = std.mem.tokenizeAny(u8, body, " \t");
    var characters: u32 = 0;
    while (fields.next()) |field| {
        if (std.mem.eql(u8, field, "÷")) {
            if (text.items.len > 0) try wanted.append(gpa, @intCast(text.items.len));
            continue;
        }
        if (std.mem.eql(u8, field, "×")) continue;
        const cp = std.fmt.parseInt(u21, field, 16) catch return "a code point that doesn't read";
        var buffer: [4]u8 = undefined;
        const encoded = core.unicode.encode(cp, &buffer) orelse
            return "a code point UTF-8 has none for";
        try text.appendSlice(gpa, encoded);
        characters += 1;
        if (characters > characters_max) return "longer than any test";
    }
    var found: std.ArrayList(u32) = .empty;
    var breaks: core.line_break.Breaks = .init(text.items);
    // A break a character at most, and the end
    for (0..characters + 1) |_| {
        const place = breaks.next() orelse break;
        try found.append(gpa, place.at);
    }
    assert(found.items.len <= characters + 1);
    if (std.mem.eql(u32, wanted.items, found.items)) return null;
    return try std.fmt.allocPrint(gpa, "breaks at bytes {any}, the test at {any}", .{
        found.items, wanted.items,
    });
}
