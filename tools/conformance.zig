//! Runs public conformance suites against noface's own code on this computer, and
//! reports each test as passed, failed, out of scope (with the reason), needing an eye,
//! crashed or hung: the W3C's EPUB 3 reading system tests, the pdf.js test corpus and
//! PngSuite. Each test file is opened in a child process of this program with a time
//! limit, so one that crashes or hangs is reported and the run goes on.
//!
//! Usage (`zig build conformance -- <command>`, which gives the font and builds it):
//!   conformance --font <ttf> --cjk-face <otf> --symbols-face <ttf> [--cache <dir>]
//!               [--jobs <n>] [--links <n>] [--timeout-scale <n>]
//!               fetch | run [epub] [pdf] [png]
//! `fetch` downloads the suites into the cache (~/.cache/noface-conformance unless
//! asked) and builds the EPUB tests; `run` runs them, all unless named, and writes
//! `report.txt` there. The test files stay in the cache, never in the repository.
//! `one <suite> <arguments>` is what each child runs.
//!
//! macOS only: the pictures are compared with CoreGraphics' (conformance/reference.zig).
const std = @import("std");
const core = @import("core");
const common = @import("conformance/common.zig");
const driver = @import("conformance/driver.zig");
const epub_suite = @import("conformance/epub_suite.zig");
const fetch = @import("conformance/fetch.zig");
const pdf_suite = @import("conformance/pdf_suite.zig");
const png_suite = @import("conformance/png_suite.zig");
const report = @import("conformance/report.zig");
const unicode_suite = @import("conformance/unicode_suite.zig");
const assert = std.debug.assert;

/// The linked PDFs downloaded unless asked otherwise: a sample of the corpus's ~460.
const links_default = 60;

const usage =
    \\usage: conformance --font <ttf> --cjk-face <otf> --symbols-face <ttf> [--cache <dir>]
    \\                   [--jobs <n>] [--links <n>] [--timeout-scale <n>]
    \\                   fetch | run [epub] [pdf] [png] [unicode]
    \\
;

const suites = [_]report.Suite{
    .{ .name = "epub", .title = "EPUB 3 (W3C epub-tests)", .group_title = "by category" },
    .{
        .name = "pdf",
        .title = "PDF (pdf.js test corpus)",
        .group_title = "by feature the file uses",
    },
    .{ .name = "png", .title = "PNG (PngSuite)", .group_title = "by kind of file" },
    .{ .name = "unicode", .title = "Unicode (UAX #14 tests)", .group_title = "by algorithm" },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    var ctx: common.Context = .{
        .gpa = gpa,
        .io = init.io,
        .cache = "",
        .font = "",
        .cjk_face = "",
        .symbols_face = "",
        .self = try std.process.executablePathAlloc(init.io, gpa),
        .workers = @intCast(@min(driver.workers_max, std.Thread.getCpuCount() catch 4)),
        .links = links_default,
        .timeout_scale = 1,
    };
    const home = init.environ_map.get("HOME") orelse ".";
    ctx.cache = try core.path.path_in_allocated(gpa, home, ".cache/noface-conformance");
    const rest = options(&ctx, args[1..]) catch {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };
    const faces_given = ctx.cjk_face.len > 0 and ctx.symbols_face.len > 0;
    if (rest.len == 0 or ctx.font.len == 0 or !faces_given) {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    }
    assert(ctx.cache.len > 0);
    assert(ctx.workers > 0);
    const command = rest[0];
    if (std.mem.eql(u8, command, "fetch")) return fetch.run(&ctx);
    if (std.mem.eql(u8, command, "run")) return run(&ctx, rest[1..]);
    if (std.mem.eql(u8, command, "one")) return one(&ctx, rest[1..]);
    std.debug.print("{s}", .{usage});
    std.process.exit(2);
}

/// Reads the options before the command into `ctx`; the command and its arguments.
fn options(ctx: *common.Context, args: []const [:0]const u8) ![]const [:0]const u8 {
    assert(ctx.workers > 0);
    var index: u32 = 0;
    for (0..args.len) |_| {
        if (index + 1 >= args.len or !std.mem.startsWith(u8, args[index], "--")) break;
        const name = args[index];
        const value = args[index + 1];
        if (std.mem.eql(u8, name, "--font")) {
            ctx.font = value;
        } else if (std.mem.eql(u8, name, "--cjk-face")) {
            ctx.cjk_face = value;
        } else if (std.mem.eql(u8, name, "--symbols-face")) {
            ctx.symbols_face = value;
        } else if (std.mem.eql(u8, name, "--cache")) {
            ctx.cache = value;
        } else if (std.mem.eql(u8, name, "--jobs")) {
            ctx.workers = @max(1, @min(driver.workers_max, try std.fmt.parseInt(u32, value, 10)));
        } else if (std.mem.eql(u8, name, "--links")) {
            ctx.links = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, name, "--timeout-scale")) {
            ctx.timeout_scale = @max(1, try std.fmt.parseInt(u32, value, 10));
        } else {
            return error.UnknownOption;
        }
        index += 2;
    }
    assert(index <= args.len);
    return args[index..];
}

/// Runs the suites `names` names, or all of them, and writes the report.
fn run(ctx: *const common.Context, names: []const [:0]const u8) !void {
    assert(ctx.font.len > 0);
    var rows: std.ArrayList(report.Row) = .empty;
    var chosen: std.ArrayList(report.Suite) = .empty;
    for (suites) |suite| {
        if (!wanted(names, suite.name)) continue;
        try chosen.append(ctx.gpa, suite);
        if (std.mem.eql(u8, suite.name, "epub")) try run_epub(ctx, &rows);
        if (std.mem.eql(u8, suite.name, "pdf")) try run_pdf(ctx, &rows);
        if (std.mem.eql(u8, suite.name, "png")) try run_png(ctx, &rows);
        if (std.mem.eql(u8, suite.name, "unicode")) try unicode_suite.run(ctx, &rows);
    }
    if (chosen.items.len == 0) {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    }
    assert(chosen.items.len <= suites.len);
    try report.write(ctx, rows.items, chosen.items);
}

fn wanted(names: []const [:0]const u8, name: []const u8) bool {
    assert(name.len > 0);
    assert(names.len <= std.math.maxInt(u32));
    if (names.len == 0) return true;
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn run_epub(ctx: *const common.Context, rows: *std.ArrayList(report.Row)) !void {
    assert(ctx.cache.len > 0);
    var tests: std.ArrayList(epub_suite.Test) = .empty;
    const jobs = try epub_suite.plan(ctx, &tests);
    const outcomes = try ctx.gpa.alloc(driver.Outcome, jobs.len);
    try driver.run_all(ctx, "epub", jobs, outcomes);
    for (tests.items, outcomes) |t, *outcome| {
        var row = try report.row_of(ctx, "epub", t.id, outcome, "");
        row.group = t.coverage;
        row.required = t.required;
        const kept = row.status == .crash or row.status == .hang;
        if (t.out) |why| {
            if (!kept) {
                row.status = .out_of_scope;
                row.detail = why;
            }
        }
        if (row.status == .needs_eyes) {
            const pages = try ctx.path(&.{ "out", "epub", t.id });
            const detail = row.detail;
            row.detail = try std.fmt.allocPrint(ctx.gpa, "{s}; pages in {s}", .{ detail, pages });
        }
        try rows.append(ctx.gpa, row);
    }
    assert(outcomes.len == tests.items.len);
}

fn run_pdf(ctx: *const common.Context, rows: *std.ArrayList(report.Row)) !void {
    assert(ctx.cache.len > 0);
    var names: std.ArrayList([]const u8) = .empty;
    const jobs = try pdf_suite.plan(ctx, &names);
    const outcomes = try ctx.gpa.alloc(driver.Outcome, jobs.len);
    try driver.run_all(ctx, "pdf", jobs, outcomes);
    for (names.items, outcomes) |name, *outcome| {
        const stage_path = try ctx.path(&.{ "out", "pdf", name, "stage" });
        const limit: std.Io.Limit = .limited(256);
        const stage = std.Io.Dir.cwd().readFileAlloc(ctx.io, stage_path, ctx.gpa, limit) catch "";
        try rows.append(ctx.gpa, try report.row_of(ctx, "pdf", name, outcome, stage));
    }
    assert(outcomes.len == names.items.len);
}

fn run_png(ctx: *const common.Context, rows: *std.ArrayList(report.Row)) !void {
    assert(ctx.cache.len > 0);
    var names: std.ArrayList([]const u8) = .empty;
    const jobs = try png_suite.plan(ctx, &names);
    const outcomes = try ctx.gpa.alloc(driver.Outcome, jobs.len);
    try driver.run_all(ctx, "png", jobs, outcomes);
    for (names.items, outcomes) |name, *outcome| {
        var row = try report.row_of(ctx, "png", name, outcome, "");
        // Its kind from its name, also when it crashed before saying
        row.group = png_suite.group_of(name);
        try rows.append(ctx.gpa, row);
    }
    assert(outcomes.len == names.items.len);
}

/// In a child: one test file of one suite.
fn one(ctx: *const common.Context, args: []const [:0]const u8) !void {
    assert(ctx.font.len > 0);
    assert(ctx.self.len > 0);
    if (args.len == 4 and std.mem.eql(u8, args[0], "epub")) {
        return epub_suite.child(ctx, args[1], args[2], args[3]);
    }
    if (args.len == 4 and std.mem.eql(u8, args[0], "pdf")) {
        return pdf_suite.child(ctx, args[1], args[2], args[3]);
    }
    if (args.len == 4 and std.mem.eql(u8, args[0], "png")) {
        return png_suite.child(ctx, args[1], args[2], args[3]);
    }
    std.debug.print("one: unknown arguments\n", .{});
    std.process.exit(2);
}

test {
    _ = common;
    _ = driver;
    _ = epub_suite;
    _ = pdf_suite;
    _ = png_suite;
    _ = report;
    _ = unicode_suite;
}
