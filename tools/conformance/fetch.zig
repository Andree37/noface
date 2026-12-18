//! Downloads the suites into the cache, and builds the EPUB tests' books: run once
//! (`zig build conformance -- fetch`), and again to fill in what's missing. Nothing is
//! downloaded into the repository: the test files' licences are their own (W3C, the
//! pdf.js project and the files' authors, Willem van Schaik's), and none is committed.
//! `curl`, `tar` and `zip` do the work, as macOS has them.
const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const driver = @import("driver.zig");
const unicode_suite = @import("unicode_suite.zig");
const assert = std.debug.assert;

const epub_tests_url = "https://codeload.github.com/w3c/epub-tests/tar.gz/refs/heads/main";
const pdfjs_url = "https://codeload.github.com/mozilla/pdf.js/tar.gz/refs/heads/master";
const pngsuite_url = "http://www.schaik.com/pngsuite/PngSuite-2017jul19.tgz";

/// How long a download of a repository may take, and one linked PDF.
const archive_timeout_ms = 900_000;
const linked_timeout_ms = 90_000;
/// The largest linked PDF downloaded: past it, it's skipped.
const linked_bytes_max = "64M";
/// How long zipping one EPUB test may take.
const zip_timeout_ms = 60_000;
/// The largest `.link` file read: one URL.
const link_bytes_max = 4096;

pub fn run(ctx: *const common.Context) !void {
    assert(ctx.cache.len > 0);
    assert(ctx.links <= std.math.maxInt(u16));
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(ctx.io, try ctx.path(&.{"downloads"}));
    const epub_tests = [_][]const u8{ "--strip-components=1", "*/tests/*" };
    try archive(ctx, epub_tests_url, "epub-tests.tgz", "epub-tests", &epub_tests);
    try build_epubs(ctx);
    const pdfs = [_][]const u8{ "--strip-components=3", "*/test/pdfs/*" };
    try archive(ctx, pdfjs_url, "pdfjs.tgz", "pdfjs", &pdfs);
    try linked_pdfs(ctx);
    try archive(ctx, pngsuite_url, "PngSuite.tgz", "pngsuite", &.{});
    const line_break_test = unicode_suite.line_break_test_name;
    try single(ctx, unicode_suite.line_break_test_url, "unicode", line_break_test);
    std.debug.print("fetched into {s}\n", .{ctx.cache});
}

/// Downloads `url` as `name` in the downloads folder and unpacks it into `folder`, the
/// paths `patterns` keep, unless `folder` is there already.
fn archive(
    ctx: *const common.Context,
    url: []const u8,
    name: []const u8,
    folder: []const u8,
    patterns: []const []const u8,
) !void {
    assert(url.len > 0);
    assert(folder.len > 0);
    const target = try ctx.path(&.{folder});
    if (ctx.exists(target)) return;
    const file = try ctx.path(&.{ "downloads", name });
    if (!ctx.exists(file)) {
        std.debug.print("downloading {s}\n", .{url});
        const partial = try std.fmt.allocPrint(ctx.gpa, "{s}.part", .{file});
        try driver.must(ctx, .{
            .argv = &.{ "curl", "-sSfL", "-o", partial, url },
            .timeout_ms = archive_timeout_ms,
        });
        try std.Io.Dir.cwd().rename(partial, std.Io.Dir.cwd(), file, ctx.io);
    }
    const unpacking = try std.fmt.allocPrint(ctx.gpa, "{s}.part", .{target});
    try std.Io.Dir.cwd().createDirPath(ctx.io, unpacking);
    const head = [_][]const u8{ "tar", "xzf", file, "-C", unpacking };
    const argv = try std.mem.concat(ctx.gpa, []const u8, &.{ &head, patterns });
    try driver.must(ctx, .{ .argv = argv, .timeout_ms = archive_timeout_ms });
    // Renamed whole once unpacked, so a run cut short unpacks again
    try std.Io.Dir.cwd().rename(unpacking, std.Io.Dir.cwd(), target, ctx.io);
    assert(ctx.exists(target));
}

/// Downloads `url` as `name` in `folder`, unless it's there already: a file read as it
/// is, renamed into place once whole.
fn single(ctx: *const common.Context, url: []const u8, folder: []const u8, name: []const u8) !void {
    assert(url.len > 0);
    assert(name.len > 0);
    try std.Io.Dir.cwd().createDirPath(ctx.io, try ctx.path(&.{folder}));
    const file = try ctx.path(&.{ folder, name });
    if (ctx.exists(file)) return;
    std.debug.print("downloading {s}\n", .{url});
    const partial = try std.fmt.allocPrint(ctx.gpa, "{s}.part", .{file});
    try driver.must(ctx, .{
        .argv = &.{ "curl", "-sSfL", "-o", partial, url },
        .timeout_ms = linked_timeout_ms,
    });
    try std.Io.Dir.cwd().rename(partial, std.Io.Dir.cwd(), file, ctx.io);
    assert(ctx.exists(file));
}

/// Each EPUB test's folder zipped into a book as tests/generateEpubs.sh zips it: its
/// `mimetype` first, stored, then the rest.
fn build_epubs(ctx: *const common.Context) !void {
    assert(ctx.cache.len > 0);
    const folder = try ctx.path(&.{ "epub-tests", "tests" });
    const books = try ctx.path(&.{"epub"});
    try std.Io.Dir.cwd().createDirPath(ctx.io, books);
    var dir = try std.Io.Dir.cwd().openDir(ctx.io, folder, .{ .iterate = true });
    defer dir.close(ctx.io);
    var it = dir.iterate();
    var built: u32 = 0;
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .directory) continue;
        const book = try std.fmt.allocPrint(ctx.gpa, "{s}/{s}.epub", .{ books, entry.name });
        if (ctx.exists(book)) continue;
        const source = try core.path.path_in_allocated(ctx.gpa, folder, entry.name);
        try zip_book(ctx, source, book);
        built += 1;
    }
    std.debug.print("built {d} EPUB tests\n", .{built});
    assert(ctx.exists(books));
}

fn zip_book(ctx: *const common.Context, source: []const u8, book: []const u8) !void {
    assert(source.len > 0);
    assert(book.len > 0);
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.appendSlice(ctx.gpa, &.{ "zip", "-rDX9", book });
    var dir = try std.Io.Dir.cwd().openDir(ctx.io, source, .{ .iterate = true });
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        // The first entry, added on its own; and the Finder's, never part of a book
        const left_out = std.mem.eql(u8, entry.name, "mimetype") or
            std.mem.eql(u8, entry.name, ".DS_Store");
        if (left_out) continue;
        try parts.append(ctx.gpa, try ctx.gpa.dupe(u8, entry.name));
    }
    const first: driver.Job = .{
        .argv = &.{ "zip", "-X0", book, "mimetype" },
        .timeout_ms = zip_timeout_ms,
        .cwd = source,
    };
    try driver.must(ctx, first);
    try driver.must(ctx, .{ .argv = parts.items, .timeout_ms = zip_timeout_ms, .cwd = source });
}

/// A sample of the PDFs pdf.js links to rather than keeps (its `.link` files, a URL
/// each): `ctx.links` of them, spread evenly over the names in order, so the same
/// sample is taken each time. One that won't download, or isn't a PDF, is skipped.
fn linked_pdfs(ctx: *const common.Context) !void {
    assert(ctx.cache.len > 0);
    const links = try link_names(ctx);
    const target = try ctx.path(&.{"pdfjs-linked"});
    try std.Io.Dir.cwd().createDirPath(ctx.io, target);
    const count = @min(ctx.links, links.len);
    var jobs: std.ArrayList(driver.Job) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    for (0..count) |k| {
        const name = links[k * links.len / count];
        const pdf_name = name[0 .. name.len - ".link".len];
        const file = try core.path.path_in_allocated(ctx.gpa, target, pdf_name);
        if (ctx.exists(file)) continue;
        const url = link_url(ctx, name) catch continue;
        const argv = try ctx.gpa.dupe([]const u8, &.{
            "curl", "-sSfL", "--max-filesize", linked_bytes_max, "-o", file, url,
        });
        try jobs.append(ctx.gpa, .{ .argv = argv, .timeout_ms = linked_timeout_ms });
        try files.append(ctx.gpa, file);
    }
    const outcomes = try ctx.gpa.alloc(driver.Outcome, jobs.items.len);
    try driver.run_all(ctx, "linked PDFs", jobs.items, outcomes);
    var kept: u32 = 0;
    for (outcomes, files.items) |outcome, file| {
        if (outcome.succeeded() and try starts_as_pdf(ctx, file)) {
            kept += 1;
        } else {
            // Ignored: a download that never came leaves nothing to remove
            std.Io.Dir.cwd().deleteFile(ctx.io, file) catch {};
        }
    }
    std.debug.print("linked PDFs: {d} of {d} new ones downloaded\n", .{ kept, jobs.items.len });
}

/// The `.link` files in pdf.js's folder, sorted.
fn link_names(ctx: *const common.Context) ![]const []const u8 {
    assert(ctx.cache.len > 0);
    var names: std.ArrayList([]const u8) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(ctx.io, try ctx.path(&.{"pdfjs"}), .{ .iterate = true });
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".pdf.link")) continue;
        try names.append(ctx.gpa, try ctx.gpa.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, names.items, {}, common.less_than);
    assert(names.items.len <= std.math.maxInt(u32));
    return names.items;
}

/// The URL a `.link` file holds: its first line.
fn link_url(ctx: *const common.Context, name: []const u8) ![]const u8 {
    assert(name.len > 0);
    const path = try ctx.path(&.{ "pdfjs", name });
    const limit: std.Io.Limit = .limited(link_bytes_max);
    const text = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, limit);
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const line = std.mem.trim(u8, text[0..end], " \r\t");
    if (!std.mem.startsWith(u8, line, "http")) return error.NotAUrl;
    assert(line.len > 0);
    return line;
}

fn starts_as_pdf(ctx: *const common.Context, file: []const u8) !bool {
    assert(file.len > 0);
    const head = std.Io.Dir.cwd().readFileAlloc(ctx.io, file, ctx.gpa, .limited(64 << 20)) catch
        return false;
    return std.mem.indexOf(u8, head[0..@min(head.len, 1024)], "%PDF") != null;
}
