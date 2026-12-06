//! The report: each suite's totals by status, its gaps summed by group (an EPUB
//! test's category, the features a PDF uses, a PngSuite file's kind), its failures,
//! and every crash and hang with where it happened. Printed, and written to
//! `report.txt` in the cache, never into the repository.
const std = @import("std");
const common = @import("common.zig");
const driver = @import("driver.zig");
const assert = std.debug.assert;

const Status = common.Status;
const status_count = std.meta.fieldNames(Status).len;

/// One test's line in the report.
pub const Row = struct {
    suite: []const u8,
    name: []const u8,
    status: Status,
    /// What its gaps are summed by: a comma between several.
    group: []const u8 = "",
    /// MUST, SHOULD, MAY or deprecated, where the suite says.
    required: []const u8 = "",
    detail: []const u8 = "",
};

/// The row for a child that ran test `name`: its own result when it printed one, else
/// how it ended. `stage` is where a child that saves it was (a PDF's page).
pub fn row_of(
    ctx: *const common.Context,
    suite: []const u8,
    name: []const u8,
    outcome: *const driver.Outcome,
    stage: []const u8,
) !Row {
    assert(suite.len > 0);
    assert(name.len > 0);
    var row: Row = .{ .suite = suite, .name = name, .status = .fail };
    switch (outcome.ending) {
        .timed_out => {
            row.status = .hang;
            row.detail = try std.fmt.allocPrint(ctx.gpa, "no result after {d} ms{s}{s}", .{
                outcome.ms, if (stage.len > 0) ", at " else "", stage,
            });
        },
        .not_started => {
            row.detail = try std.fmt.allocPrint(ctx.gpa, "not started: {s}", .{outcome.stderr});
        },
        .signalled, .exited => row = try ended_row(ctx, row, outcome, stage),
    }
    assert(row.detail.len > 0 or row.status == .pass or row.status == .needs_eyes);
    return row;
}

fn ended_row(
    ctx: *const common.Context,
    row: Row,
    outcome: *const driver.Outcome,
    stage: []const u8,
) !Row {
    assert(outcome.ending == .exited or outcome.ending == .signalled);
    var ended = row;
    const crash = driver.Crash.of_stderr(outcome.stderr);
    if (outcome.ending == .signalled or crash.why.len > 0) {
        ended.status = .crash;
        const format = "{s} at {s} in {s}{s}{s} (signal/code {d})";
        ended.detail = try std.fmt.allocPrint(ctx.gpa, format, .{
            if (crash.why.len > 0) crash.why else "killed",
            if (crash.at.len > 0) crash.at else "?",
            if (crash.function.len > 0) crash.function else "?",
            if (stage.len > 0) ", " else "",
            stage,
            outcome.code,
        });
        return ended;
    }
    if (common.Result.of_output(outcome.stdout)) |result| {
        ended.status = result.status;
        ended.group = result.group;
        ended.detail = result.detail;
        return ended;
    }
    const said = std.mem.trim(u8, outcome.stderr, " \n");
    const last = said[if (std.mem.lastIndexOfScalar(u8, said, '\n')) |at| at + 1 else 0..];
    ended.detail = try std.fmt.allocPrint(ctx.gpa, "ended without a result ({d}): {s}", .{
        outcome.code, last,
    });
    assert(ended.status == .fail);
    return ended;
}

/// What a group of tests came to.
const Tally = struct {
    name: []const u8,
    counts: [status_count]u32 = @splat(0),

    fn gaps(t: *const Tally) u32 {
        assert(t.name.len > 0);
        const c = t.counts;
        return c[@backingInt(Status.fail)] + c[@backingInt(Status.crash)] +
            c[@backingInt(Status.hang)] + c[@backingInt(Status.needs_eyes)];
    }

    fn total(t: *const Tally) u32 {
        assert(t.name.len > 0);
        var sum: u32 = 0;
        for (t.counts) |count| sum += count;
        assert(sum >= t.gaps());
        return sum;
    }
};

/// Writes the report of `rows` to standard output and to `report.txt` in the cache.
pub fn write(ctx: *const common.Context, rows: []const Row, suites: []const Suite) !void {
    assert(suites.len > 0);
    var out: std.Io.Writer.Allocating = .init(ctx.gpa);
    const w = &out.writer;
    try w.print("noface conformance report\n", .{});
    for (suites) |suite| try write_suite(ctx, w, rows, suite);
    try write_crashes(w, rows);
    try write_later(w);
    const text = out.written();
    const path = try ctx.path(&.{"report.txt"});
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = text });
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(ctx.io, &buffer);
    try stdout.interface.writeAll(text);
    try stdout.interface.print("\nwritten to {s}\n", .{path});
    try stdout.interface.flush();
    assert(text.len > 0);
}

/// A suite's name in the rows, its title, and how its groups read.
pub const Suite = struct {
    name: []const u8,
    title: []const u8,
    group_title: []const u8,
};

fn write_suite(
    ctx: *const common.Context,
    w: *std.Io.Writer,
    rows: []const Row,
    suite: Suite,
) !void {
    assert(suite.name.len > 0);
    assert(suite.title.len > 0);
    var all: Tally = .{ .name = suite.title };
    var required: Tally = .{ .name = "MUST" };
    var groups: std.ArrayList(Tally) = .empty;
    for (rows) |row| {
        if (!std.mem.eql(u8, row.suite, suite.name)) continue;
        all.counts[@backingInt(row.status)] += 1;
        if (std.ascii.eqlIgnoreCase(row.required, "must")) {
            required.counts[@backingInt(row.status)] += 1;
        }
        var names = std.mem.tokenizeScalar(u8, if (row.group.len > 0) row.group else "(none)", ',');
        while (names.next()) |name| {
            const tally = try tally_of(ctx, &groups, name);
            tally.counts[@backingInt(row.status)] += 1;
        }
    }
    if (all.total() == 0) return;
    try w.print("\n== {s}: {d} tests\n", .{ suite.title, all.total() });
    try write_counts(w, "all", &all);
    if (required.total() > 0) try write_counts(w, "MUST only", &required);
    std.mem.sortUnstable(Tally, groups.items, {}, more_gaps);
    try w.print("\n  {s}, by gaps (fail + crash + hang + needs eyes):\n", .{suite.group_title});
    for (groups.items) |*tally| try write_counts(w, tally.name, tally);
    try write_reasons(ctx, w, rows, suite.name);
    try write_list(w, rows, suite.name, .fail, "failures");
    try write_list(w, rows, suite.name, .needs_eyes, "needs eyes");
    try write_list(w, rows, suite.name, .out_of_scope, "out of scope");
}

fn tally_of(ctx: *const common.Context, groups: *std.ArrayList(Tally), name: []const u8) !*Tally {
    assert(name.len > 0);
    for (groups.items) |*tally| {
        if (std.mem.eql(u8, tally.name, name)) return tally;
    }
    try groups.append(ctx.gpa, .{ .name = name });
    assert(groups.items.len > 0);
    return &groups.items[groups.items.len - 1];
}

fn more_gaps(_: void, a: Tally, b: Tally) bool {
    assert(a.name.len > 0);
    assert(b.name.len > 0);
    if (a.gaps() != b.gaps()) return a.gaps() > b.gaps();
    return std.mem.lessThan(u8, a.name, b.name);
}

fn write_counts(w: *std.Io.Writer, name: []const u8, tally: *const Tally) !void {
    assert(name.len > 0);
    assert(tally.total() >= tally.gaps());
    const c = tally.counts;
    const format = "  {s:<34} {d:>5} | pass {d:>4}  fail {d:>4}  out {d:>4}  eyes {d:>4}" ++
        "  crash {d:>3}  hang {d:>3}\n";
    try w.print(format, .{
        name,
        tally.total(),
        c[@backingInt(Status.pass)],
        c[@backingInt(Status.fail)],
        c[@backingInt(Status.out_of_scope)],
        c[@backingInt(Status.needs_eyes)],
        c[@backingInt(Status.crash)],
        c[@backingInt(Status.hang)],
    });
}

/// Failures summed by their reason: a detail up to its first parenthesis or
/// semicolon, which is where the counts of one file start.
fn write_reasons(
    ctx: *const common.Context,
    w: *std.Io.Writer,
    rows: []const Row,
    suite: []const u8,
) !void {
    assert(suite.len > 0);
    assert(rows.len <= std.math.maxInt(u32));
    var reasons: std.ArrayList(Tally) = .empty;
    for (rows) |row| {
        if (!std.mem.eql(u8, row.suite, suite) or row.status != .fail) continue;
        const end = std.mem.indexOfAny(u8, row.detail, "(;") orelse row.detail.len;
        const reason = std.mem.trim(u8, row.detail[0..end], " ");
        const tally = try tally_of(ctx, &reasons, if (reason.len > 0) reason else "(no reason)");
        tally.counts[@backingInt(Status.fail)] += 1;
    }
    if (reasons.items.len == 0) return;
    std.mem.sortUnstable(Tally, reasons.items, {}, more_gaps);
    try w.print("\n  failures by reason:\n", .{});
    for (reasons.items) |tally| try w.print("  {d:>5}  {s}\n", .{ tally.gaps(), tally.name });
}

fn write_list(
    w: *std.Io.Writer,
    rows: []const Row,
    suite: []const u8,
    status: Status,
    title: []const u8,
) !void {
    assert(title.len > 0);
    assert(suite.len > 0);
    var first = true;
    for (rows) |row| {
        if (!std.mem.eql(u8, row.suite, suite) or row.status != status) continue;
        if (first) try w.print("\n  {s}:\n", .{title});
        first = false;
        try w.print("    {s}", .{row.name});
        if (row.required.len > 0) try w.print(" [{s}]", .{row.required});
        if (row.group.len > 0) try w.print(" ({s})", .{row.group});
        try w.print(": {s}\n", .{row.detail});
    }
}

fn write_crashes(w: *std.Io.Writer, rows: []const Row) !void {
    assert(rows.len <= std.math.maxInt(u32));
    assert(rows.len > 0);
    try w.print("\n== Crashes and hangs\n", .{});
    var count: u32 = 0;
    for (rows) |row| {
        if (row.status != .crash and row.status != .hang) continue;
        count += 1;
        try w.print("  {t} {s} {s}: {s}\n", .{ row.status, row.suite, row.name, row.detail });
    }
    if (count == 0) try w.print("  none\n", .{});
}

// Assertions: it prints a fixed text, with nothing of its own to check.
fn write_later(w: *std.Io.Writer) !void {
    try w.print(
        \\
        \\== Suites not built yet
        \\  Unicode's UAX #14 (LineBreakTest.txt) and UAX #29 (WordBreakTest.txt,
        \\  GraphemeBreakTest.txt), JPEG's ISO 10918-2 conformance streams, ITU-T T.4/T.6
        \\  (CCITT fax) and T.88 (JBIG2) test images.
        \\
    , .{});
}
