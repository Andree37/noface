//! What the conformance tool's parts share: where its files are kept, the statuses a
//! test ends with, and the line a child process prints for its parent to read.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;

/// How a test ended. A child process says pass, fail, out of scope or needs eyes; the
/// parent says crash or hang, from how the child ended.
pub const Status = enum {
    pass,
    fail,
    out_of_scope,
    needs_eyes,
    crash,
    hang,

    /// The status a child's result line names, null for none of them.
    pub fn of_name(name: []const u8) ?Status {
        assert(name.len <= line_bytes_max);
        const status = std.meta.stringToEnum(Status, name) orelse return null;
        assert(@backingInt(status) < std.meta.fieldNames(Status).len);
        return status;
    }
};

/// What starts the line a child prints for its parent: a test's status, the group the
/// report sums its gaps by, and what happened, separated by tabs.
pub const result_tag = "RESULT\t";

/// The longest result line a child prints: what's past it is cut.
pub const line_bytes_max = 4096;

/// What every part is given. `gpa` is safe across threads; `self` is this program's own path,
/// which each test runs in a child process of.
pub const Context = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cache: []const u8,
    font: []const u8,
    cjk_face: [:0]const u8,
    symbols_face: [:0]const u8,
    self: []const u8,
    workers: u32,
    links: u32,
    timeout_scale: u32,

    /// `parts` joined under the cache folder, with a zero after it for the system.
    pub fn path(ctx: *const Context, parts: []const []const u8) ![:0]const u8 {
        assert(ctx.cache.len > 0);
        assert(parts.len > 0);
        var joined: std.ArrayList(u8) = .empty;
        try joined.appendSlice(ctx.gpa, ctx.cache);
        for (parts) |part| {
            try joined.append(ctx.gpa, '/');
            try joined.appendSlice(ctx.gpa, part);
        }
        return joined.toOwnedSliceSentinel(ctx.gpa, 0);
    }

    /// Removes the file at `whole_path`, when there's one: left behind, it's only space in the
    /// cache, so a failure is said.
    pub fn remove(ctx: *const Context, whole_path: []const u8) void {
        assert(whole_path.len > 0);
        std.Io.Dir.cwd().deleteFile(ctx.io, whole_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.debug.print("{s} wasn't removed ({t})\n", .{ whole_path, err }),
        };
    }

    /// Whether there's a file or a folder at `whole_path`.
    pub fn exists(ctx: *const Context, whole_path: []const u8) bool {
        std.Io.Dir.cwd().access(ctx.io, whole_path, .{}) catch return false;
        return true;
    }

    /// The command that runs one test in a child of this program: its options as
    /// this one has them, then `one` and `arguments`.
    pub fn child_argv(ctx: *const Context, arguments: []const []const u8) ![]const []const u8 {
        assert(ctx.self.len > 0);
        assert(arguments.len > 0);
        const head = [_][]const u8{
            ctx.self,         "--font",     ctx.font,
            "--cjk-face",     ctx.cjk_face, "--symbols-face",
            ctx.symbols_face, "--cache",    ctx.cache,
            "one",
        };
        return std.mem.concat(ctx.gpa, []const u8, &.{ &head, arguments });
    }
};

/// The order names are listed and run in, by their bytes: a run's order is the same on
/// any computer, whatever order its folders list them in.
pub fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Prints a child's result line on its standard output, for its parent: tabs and line
/// ends in `detail` made spaces, so the line stays one line of four fields.
pub fn print_result(status: Status, group: []const u8, detail: []const u8) void {
    assert(group.len < line_bytes_max);
    assert(std.mem.indexOfScalar(u8, group, '\t') == null);
    var line: [line_bytes_max]u8 = undefined;
    const head = std.fmt.bufPrint(&line, "{s}{t}\t{s}\t", .{ result_tag, status, group }) catch
        return;
    const room = line.len - head.len - 1;
    const kept = detail[0..@min(detail.len, room)];
    for (kept, line[head.len..][0..kept.len]) |c, *out| {
        out.* = if (c == '\t' or c == '\n' or c == '\r') ' ' else c;
    }
    line[head.len + kept.len] = '\n';
    const printed = core.file.write_all(1, line[0 .. head.len + kept.len + 1]);
    if (!printed) std.debug.print("the result wasn't printed: nobody reads it\n", .{});
}

/// A child's result read back from what it printed: its last result line's fields.
pub const Result = struct {
    status: Status,
    group: []const u8,
    detail: []const u8,

    /// The last result line in `out`, null when there's none whole.
    pub fn of_output(out: []const u8) ?Result {
        assert(result_tag.len > 0);
        const at = std.mem.lastIndexOf(u8, out, result_tag) orelse return null;
        const rest = out[at + result_tag.len ..];
        const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse return null];
        var fields = std.mem.splitScalar(u8, line, '\t');
        const status = Status.of_name(fields.next() orelse return null) orelse return null;
        const group = fields.next() orelse return null;
        const result: Result = .{ .status = status, .group = group, .detail = fields.rest() };
        assert(result.detail.len <= line.len);
        return result;
    }
};

test "a result line is read back as it was printed" {
    const printed = "noise\nRESULT\tfail\tjpx\tpage 2: Unsupported\n";
    const r = Result.of_output(printed).?;
    try std.testing.expectEqual(Status.fail, r.status);
    try std.testing.expectEqualStrings("jpx", r.group);
    try std.testing.expectEqualStrings("page 2: Unsupported", r.detail);
    try std.testing.expect(Result.of_output("RESULT\tpass\tx") == null);
}
