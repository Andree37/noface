//! The W3C's EPUB 3 reading system tests (https://github.com/w3c/epub-tests): each test
//! a small EPUB, built from its folder as the repository's own script builds them
//! (tests/generateEpubs.sh, done by `fetch`), opened through the way the reader opens
//! any book (formats.zig `parse`), laid out at the device's size with the reader's
//! default settings and its pages drawn (layout/text.zig `render_page`), its words
//! read back from where they were drawn.
//!
//! What a test is about comes from its own metadata (its package document's
//! `dc:coverage`, and `belongs-to-collection` for MUST, SHOULD, MAY or deprecated), so
//! scripting, media overlays, audio and video, and deprecated tests are out of scope
//! by what they say they are. Whether one passes is decided here where the test says
//! it in words a program can check (`expectations`): text shown or not, the book
//! refused, its contents' entries, its title. Every other is left for an eye, with
//! its first pages kept as PNGs.
const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const driver = @import("driver.zig");
const assert = std.debug.assert;

const Page = core.page.Page;
const Book = core.book.Book;
const Pos = core.book.Pos;

/// How long one test may take: they're a page or a few.
const timeout_ms = 30_000;
/// The most pages laid out, and of those, the first kept as PNGs for an eye.
const pages_max = 200;
const kept_pages = 3;
/// The largest package or container document read for a test's metadata.
const metadata_bytes_max = 1 << 20;

comptime {
    assert(kept_pages <= pages_max);
}

/// What a test passes by, where a program can tell.
const Check = union(enum) {
    /// Its pages show this text.
    shows: []const u8,
    /// Its pages show `want` and never `refuse`.
    shows_not: struct { want: []const u8, refuse: []const u8 },
    /// Its pages show these, in this order.
    order: []const []const u8,
    /// Its pages show this at least `times` times.
    count: struct { text: []const u8, times: u32 },
    /// The book is refused.
    refused,
    /// A picture is drawn, and none fails.
    picture,
    /// No picture is drawn.
    no_picture,
    /// The contents have entries with these labels.
    contents: []const []const u8,
    /// An entry of the contents leads to where this text is.
    leads: []const u8,
    title_is: []const u8,
    author_starts: []const u8,
    /// The title and author carry no spaces at their ends, nor two in a row.
    tidy_metadata,
    /// Out of scope, for this reason: what the test is about that its category
    /// doesn't say.
    out: []const u8,
};

const Expectation = struct { id: []const u8, check: Check };

const fails_if_seen = "Test fails if you see this.";
const passes_if_seen = "Test passes if you see this.";
const opens = "Test passes if the EPUB opens.";
const spine_order = [_][]const u8{
    "This page must appear first.", "This page must appear second",
    "This page must appear third",  "This page must appear last",
};
const two_links = [_][]const u8{
    "Test passes if you can see two links (first link)",
    "Test passes if you can see two links (second link)",
};
const abbey = [_][]const u8{ "Start page", "Description of the Abbey of S\u{e9}nanque" };
const foreign_spine: Check = .{ .shows_not = .{
    .want = "Test passes if you see this text.",
    .refuse = "Test fails.",
} };
const scripted = "the test computes what it shows in a script";
const leads_here = "Test passes if the navigation link leads here.";
const accessed = "Test passes if this page of the book can be accessed";
const package_found: Check = .{ .shows_not = .{ .want = passes_if_seen, .refuse = fails_if_seen } };
const pages_in_order = [_][]const u8{ "Page 1", "Page 2", "Page 3", "Page 4" };
const epubcheck = "it tests EPUBCheck, not a reading system";
/// Their books, as built from their folders and as the W3C publishes them, are one
/// segment zipped with Deflate alone: they hold nothing for a reader to refuse.
const zip_comp = "its book uses only Deflate, as built and as published";
const zip_mult = "its book is one segment, as built and as published";
/// The owner's choice, against the tests that ask for a book of malformed XML refused.
const lenient_xml = "noface reads a book with a malformed tag rather than refuse it";

/// The tests decided here, by their identifier. Any other is left for an eye.
const expectations = [_]Expectation{
    .{ .id = "cnt-xhtml-support", .check = .{ .shows = passes_if_seen } },
    .{ .id = "cnt-svg-support", .check = .{ .shows = "Test passes if you see this text" } },
    .{ .id = "cnt-svg-embedded", .check = .picture },
    .{ .id = "nav-access", .check = .{ .contents = &.{"Test passes if you can see this link"} } },
    .{ .id = "nav-activation", .check = .{ .leads = leads_here } },
    .{ .id = "nav-non-text_img", .check = .{ .contents = &abbey } },
    .{ .id = "nav-non-text_img_title", .check = .{ .contents = &abbey } },
    .{ .id = "nav-spine_in-spine", .check = .{ .contents = &two_links } },
    .{ .id = "nav-spine_not-in-spine", .check = .{ .contents = &two_links } },
    .{ .id = "ocf-metainf-inc", .check = .{ .shows = accessed } },
    .{ .id = "ocf-metainf-manifest", .check = .{ .shows_not = .{
        .want = "Test passes if only this page of the book is accessible",
        .refuse = "Test fails if you see this page.",
    } } },
    .{ .id = "ocf-package_arbitrary", .check = package_found },
    .{ .id = "ocf-package_multiple", .check = package_found },
    .{ .id = "ocf-url_link-leaking-relative", .check = .picture },
    .{ .id = "ocf-url_link-path-absolute", .check = .picture },
    .{ .id = "ocf-url_link-relative", .check = .picture },
    .{ .id = "ocf-url_manifest", .check = .{ .shows = "Test passes if this page opens." } },
    .{ .id = "ocf-url_relative", .check = .{ .shows = "Test passes if this page opens." } },
    .{ .id = "ocf-url_origin", .check = .{ .out = scripted } },
    .{ .id = "ocf-url_parse-leaking-relative", .check = .{ .out = scripted } },
    .{ .id = "ocf-url_parse-path-absolute", .check = .{ .out = scripted } },
    .{ .id = "ocf-zip-comp", .check = .{ .out = zip_comp } },
    .{ .id = "ocf-zip-mult", .check = .{ .out = zip_mult } },
    .{ .id = "pkg-collections-unknown", .check = .{ .shows = opens } },
    .{ .id = "pkg-manifest-unknown", .check = .{ .shows = opens } },
    .{ .id = "pkg-meta-unknown", .check = .{ .shows = opens } },
    .{ .id = "pkg-spine-unknown", .check = .{ .shows = opens } },
    .{ .id = "pkg-version-backward", .check = .{ .shows = opens } },
    .{ .id = "pkg-creator-order", .check = .{ .author_starts = "Dave Cramer" } },
    .{ .id = "pkg-title-order", .check = .{ .title_is = "pkg-title-order" } },
    .{ .id = "pkg-linked-records", .check = .{ .title_is = "Package metadata title!" } },
    .{ .id = "pkg-meta-whitespace", .check = .tidy_metadata },
    .{ .id = "pkg-manifest-unlisted-resource", .check = .no_picture },
    .{ .id = "pkg-spine-order", .check = .{ .order = &spine_order } },
    .{ .id = "pkg-spine-progression_ltr", .check = .{ .order = &spine_order } },
    .{ .id = "pkg-spine-order-svg", .check = .{ .order = &pages_in_order } },
    .{ .id = "pkg-spine-duplicate-item-rendering", .check = .{ .count = .{
        .text = "This document occurs three times in the spine.",
        .times = 3,
    } } },
    .{ .id = "pub-data-urls_browsing-context", .check = .picture },
    .{ .id = "pub-data-urls_top-level-content", .check = .picture },
    .{ .id = "pub-xml-external-id", .check = .{ .shows_not = .{
        .want = "Test passes unless a failure statement follows this paragraph.",
        .refuse = "The test fails.",
    } } },
    .{ .id = "pub-xml-names", .check = .{ .out = lenient_xml } },
    .{ .id = "pub-xml-non-validating_unclosed", .check = .{ .out = lenient_xml } },
    .{ .id = "pub-xml-non-validating_comment", .check = .{ .shows_not = .{
        .want = "Test passes if the invalid navigation document is not included in the spine.",
        .refuse = "Test fails if you can see this nav document in the spine",
    } } },
    // Neither its spine item nor its fallback is one a reader is bound to read: "If a
    // reading system does not support any resource in the fallback chain, it MUST alert
    // the user that it could not display the content" (EPUB 3.3 Reading Systems, 5.4)
    .{ .id = "pub-foreign_bad-fallback", .check = .refused },
    .{ .id = "pub-foreign_image", .check = .picture },
    .{ .id = "pub-foreign_json-spine", .check = foreign_spine },
    .{ .id = "pub-foreign_xml-spine", .check = foreign_spine },
    .{ .id = "pub-foreign_xml-suffix-spine", .check = foreign_spine },
    .{ .id = "pub-cmt-avif", .check = .picture },
    .{ .id = "pub-cmt-gif", .check = .picture },
    .{ .id = "pub-cmt-jpeg", .check = .picture },
    .{ .id = "pub-cmt-jxl", .check = .picture },
    .{ .id = "pub-cmt-png", .check = .picture },
    .{ .id = "pub-cmt-svg", .check = .picture },
    .{ .id = "pub-cmt-webp", .check = .picture },
    .{ .id = "lay-pp-layout-duplication", .check = .{ .out = epubcheck } },
};

comptime {
    @setEvalBranchQuota(100_000);
    for (expectations, 0..) |e, index| {
        for (expectations[index + 1 ..]) |other| assert(!std.mem.eql(u8, e.id, other.id));
    }
}

fn expectation_of(id: []const u8) ?Check {
    assert(id.len > 0);
    for (expectations) |e| {
        if (std.mem.eql(u8, e.id, id)) return e.check;
    }
    return null;
}

/// A test as its package document describes it.
pub const Test = struct {
    id: []const u8,
    /// Its category (`dc:coverage`): what the report sums its gaps by.
    coverage: []const u8,
    /// MUST, SHOULD, MAY, or deprecated (`belongs-to-collection`, MUST when absent).
    required: []const u8,
    /// Why it's out of scope, by its metadata; null when it isn't.
    out: ?[]const u8,
};

/// A job for each test's EPUB, built by `fetch`, and the tests in the same order.
pub fn plan(ctx: *const common.Context, tests: *std.ArrayList(Test)) ![]driver.Job {
    assert(tests.items.len == 0);
    assert(ctx.cache.len > 0);
    const folder = try ctx.path(&.{ "epub-tests", "tests" });
    try list_tests(ctx, folder, tests);
    const jobs = try ctx.gpa.alloc(driver.Job, tests.items.len);
    for (tests.items, jobs) |t, *job| {
        const name = try std.fmt.allocPrint(ctx.gpa, "{s}.epub", .{t.id});
        const file = try ctx.path(&.{ "epub", name });
        const out = try ctx.path(&.{ "out", "epub", t.id });
        const argv = try ctx.child_argv(&.{ "epub", t.id, file, out });
        job.* = .{ .argv = argv, .timeout_ms = timeout_ms };
    }
    assert(jobs.len == tests.items.len);
    return jobs;
}

fn list_tests(ctx: *const common.Context, folder: []const u8, tests: *std.ArrayList(Test)) !void {
    assert(folder.len > 0);
    var dir = std.Io.Dir.cwd().openDir(ctx.io, folder, .{ .iterate = true }) catch |err| {
        std.debug.print("no EPUB tests in {s}: run `fetch` first\n", .{folder});
        return err;
    };
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .directory) continue;
        // The repository's templates for new tests, not tests
        if (std.mem.startsWith(u8, entry.name, "xx-")) continue;
        const id = try ctx.gpa.dupe(u8, entry.name);
        const t = test_of(ctx, folder, id) catch |err| {
            std.debug.print("{s}: no package document read ({t})\n", .{ id, err });
            continue;
        };
        try tests.append(ctx.gpa, t);
    }
    std.mem.sortUnstable(Test, tests.items, {}, test_less_than);
    assert(tests.items.len > 0);
}

fn test_less_than(_: void, a: Test, b: Test) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

/// Test `id`'s metadata, read from its package document, which its container names.
fn test_of(ctx: *const common.Context, folder: []const u8, id: []const u8) !Test {
    assert(id.len > 0);
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(metadata_bytes_max);
    const container_name = "{s}/{s}/META-INF/container.xml";
    const container_path = try std.fmt.allocPrint(ctx.gpa, container_name, .{ folder, id });
    const container = try cwd.readFileAlloc(ctx.io, container_path, ctx.gpa, limit);
    const package = between(container, "full-path=\"", "\"") orelse return error.NoRootfile;
    const package_path = try std.fmt.allocPrint(ctx.gpa, "{s}/{s}/{s}", .{ folder, id, package });
    const opf = try cwd.readFileAlloc(ctx.io, package_path, ctx.gpa, limit);
    // The element's text, after whatever attributes it has
    const element = between(opf, "<dc:coverage", "</dc:coverage>") orelse ">(uncategorized)";
    const coverage = element[(std.mem.indexOfScalar(u8, element, '>') orelse 0) + 1 ..];
    const required = between(opf, "property=\"belongs-to-collection\">", "<") orelse "must";
    const t: Test = .{
        .id = id,
        .coverage = std.mem.trim(u8, coverage, " \n\t"),
        .required = std.mem.trim(u8, required, " \n\t"),
        .out = out_of_scope(opf, coverage, required, id),
    };
    assert(t.coverage.len <= opf.len);
    return t;
}

/// Why a test is out of scope by what it says it is: its category, its collection, the
/// media it carries; or by `expectations`, for what its category doesn't say.
fn out_of_scope(
    opf: []const u8,
    coverage: []const u8,
    required: []const u8,
    id: []const u8,
) ?[]const u8 {
    assert(id.len > 0);
    assert(opf.len > 0);
    if (std.mem.indexOf(u8, coverage, "Scripting") != null) return "scripting";
    if (std.mem.indexOf(u8, coverage, "Media Overlays") != null) return "media overlays";
    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, required, " \n\t"), "deprecated")) {
        return "deprecated in EPUB 3.4";
    }
    const media = std.mem.indexOf(u8, opf, "media-type=\"audio/") != null or
        std.mem.indexOf(u8, opf, "media-type=\"video/") != null;
    if (media and std.mem.indexOf(u8, coverage, "Core Media Types") != null) {
        return "audio and video";
    }
    if (expectation_of(id)) |check| {
        if (check == .out) return check.out;
    }
    return null;
}

/// The text between `start` and the next `end` after it.
fn between(text: []const u8, start: []const u8, end: []const u8) ?[]const u8 {
    assert(start.len > 0);
    assert(end.len > 0);
    const from = (std.mem.indexOf(u8, text, start) orelse return null) + start.len;
    const to = std.mem.indexOfPos(u8, text, from, end) orelse return null;
    return text[from..to];
}

/// Pictures drawn as the reader draws them (app.zig `draw_image`): decoded or drawn,
/// scaled and dithered (render/book_picture.zig), or a placeholder where one won't.
const Pictures = struct {
    alloc: std.mem.Allocator,
    drawn: u32 = 0,
    failed: u32 = 0,

    fn draw(
        ctx: *anyopaque,
        page: Page,
        image: core.book.Image,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
    ) void {
        const p: *Pictures = @ptrCast(@alignCast(ctx));
        assert(page.holds_rows());
        const size = core.rows.Size{ .width = w, .height = h };
        const box: core.style.Rect = .{ .x = x, .y = y, .w = w, .h = h };
        const ready = core.book_picture.prepare(p.alloc, &image, size) catch {
            p.failed += 1;
            core.cover.placeholder(page, box, core.style.button_corner);
            return;
        };
        p.drawn += 1;
        core.cover.blit(page, ready, box);
        assert(p.drawn > 0);
    }
};

/// What a book's pages showed: their words, one space between each, and how many.
const Shown = struct {
    text: std.ArrayList(u8) = .empty,
    pages: u32 = 0,
    words: u32 = 0,
};

/// The book in `data` opened by what its bytes say it is, as the reader opens one: an
/// error for a file of no format noface opens, or one laid out by its file, which an
/// EPUB test never is.
fn open_flowing(
    alloc: std.mem.Allocator,
    scratch: *core.memory.Region,
    data: []const u8,
) !core.book.Book {
    assert(scratch.kind == .bump);
    const kind = core.formats.kind(data) orelse return error.UnknownFormat;
    const opened = try core.formats.open(alloc, scratch, data, kind, "");
    return switch (opened) {
        .flowing => |book| book,
        .fixed => error.LaidOutByItsFile,
    };
}

/// In the child: opens test `id`'s EPUB `file`, lays it out and draws its pages,
/// keeps its first pages in `out`, and prints whether it passed.
pub fn child(ctx: *const common.Context, id: []const u8, file: []const u8, out: []const u8) !void {
    assert(id.len > 0);
    assert(file.len > 0);
    try std.Io.Dir.cwd().createDirPath(ctx.io, out);
    const check = expectation_of(id);
    const data = core.file.map(try ctx.gpa.dupeSentinel(u8, file, 0)) catch |err| {
        const why = try std.fmt.allocPrint(ctx.gpa, "not built: {t}", .{err});
        return common.print_result(.fail, "", why);
    };
    var book_memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const alloc = book_memory.allocator();
    var scratch = try core.memory.Region.reserve("scratch", .bump, core.setup.region_bytes.scratch);
    const book = open_flowing(alloc, &scratch, data) catch |err| {
        const why = try std.fmt.allocPrint(ctx.gpa, "refused: {t}", .{err});
        if (check != null and check.? == .refused) return common.print_result(.pass, "", why);
        return common.print_result(.fail, "", why);
    };
    if (check != null and check.? == .refused) {
        return common.print_result(.fail, "", "opened, where it must be refused");
    }
    core.decoder_memory.use(try core.setup.decoders());
    try core.setup.use_glyph_cache();
    var pictures: Pictures = .{ .alloc = ctx.gpa };
    const shown = try lay_out(ctx, &book, &pictures, out);
    const info = core.epub_package.info(alloc, data, false) catch null;
    const facts: Facts = .{ .book = &book, .shown = &shown, .pictures = &pictures, .info = info };
    const ended = if (check) |c| judge(c, &facts) else Verdict{ .status = .needs_eyes, .why = "" };
    const counted = "{d} pages, {d} words, {d} pictures drawn, {d} not";
    const counts = try std.fmt.allocPrint(ctx.gpa, counted, .{
        shown.pages, shown.words, pictures.drawn, pictures.failed,
    });
    common.print_result(ended.status, "", try std.fmt.allocPrint(ctx.gpa, "{s}{s}{s}", .{
        ended.why, if (ended.why.len > 0) "; " else "", counts,
    }));
}

/// Lays `book` out on the device's screen at the reader's default settings, drawing
/// every page and reading back the words drawn; the first pages kept in `out`.
fn lay_out(
    ctx: *const common.Context,
    book: *const Book,
    pictures: *Pictures,
    out: []const u8,
) !Shown {
    assert(book.paragraphs.len > 0);
    assert(out.len > 0);
    const settings: core.settings.Settings = .{};
    const ttf = try std.Io.Dir.cwd().readFileAlloc(ctx.io, ctx.font, ctx.gpa, .limited(16 << 20));
    var font = try core.font.Font.init(ttf, settings.px(), 1);
    font.line_height = settings.line_height();
    const layout: core.text.Layout = .{
        .margin_x = core.settings.margins[settings.margin],
        .margin_top = core.style.reading.top,
        .margin_bottom = core.style.reading.bottom,
        .indent = core.style.reading.indent,
        .underline = .{
            .thick_px = core.style.reading.underline_thick,
            .above_foot_px = core.style.reading.underline_above_foot,
        },
        .images = .{ .ctx = pictures, .draw = Pictures.draw },
    };
    const screen = core.device.screen(core.device.target);
    const pixels = try ctx.gpa.alloc(u8, screen.width_px * screen.height_px);
    // A picture's placeholder is a shape: filled with the book's own, as the app's display
    // lends its pages theirs
    var shapes: core.page.Shapes = try .init(ctx.gpa);
    defer shapes.deinit(ctx.gpa);
    const page: Page = .{
        .buf = pixels,
        .width = screen.width_px,
        .height = screen.height_px,
        .stride = screen.width_px,
        .shapes = &shapes,
    };
    const hits = try ctx.gpa.create(core.text.Hits);
    var shown: Shown = .{};
    var position: Pos = .{};
    for (0..pages_max) |index| {
        if (position.para >= book.paragraphs.len) break;
        hits.* = .{};
        const paragraphs = book.paragraphs;
        const next = try core.text.render_page(&font, page, paragraphs, position, &layout, hits);
        try note_words(ctx, book, hits, &shown);
        if (index < kept_pages) try keep_page(ctx, page, out, @intCast(index + 1));
        shown.pages += 1;
        if (!position.is_before(next)) break; // Layout always moves on: never a page twice
        position = next;
    }
    assert(shown.pages <= pages_max);
    return shown;
}

fn note_words(
    ctx: *const common.Context,
    book: *const Book,
    hits: *const core.text.Hits,
    shown: *Shown,
) !void {
    assert(hits.word_count <= hits.words.len);
    for (hits.words[0..hits.word_count]) |word| {
        const text = book.paragraphs[word.para].text[word.start..word.end];
        try shown.text.appendSlice(ctx.gpa, text);
        try shown.text.append(ctx.gpa, ' ');
        shown.words += 1;
    }
    assert(shown.words >= hits.word_count);
}

fn keep_page(ctx: *const common.Context, page: Page, out: []const u8, number: u32) !void {
    assert(number > 0);
    assert(page.holds_rows());
    const png = try core.png_write.gray(ctx.gpa, page, &.{});
    const path = try std.fmt.allocPrint(ctx.gpa, "{s}/page-{d}.png", .{ out, number });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = png });
}

/// What a check is judged on: the book as parsed, what its pages showed, its pictures,
/// and its title and author as the library reads them.
const Facts = struct {
    book: *const Book,
    shown: *const Shown,
    pictures: *const Pictures,
    info: ?core.epub_package.Info,
};

const Verdict = struct { status: common.Status, why: []const u8 };

fn judge(check: Check, facts: *const Facts) Verdict {
    assert(facts.shown.pages > 0);
    assert(check != .refused); // Judged as it's opened
    const text = facts.shown.text.items;
    const pictures = facts.pictures;
    return switch (check) {
        .shows => |want| verdict(appears(text, want), "shown", "not shown"),
        .shows_not => |s| shows_not(text, s.want, s.refuse),
        .order => |phrases| verdict(in_order(text, phrases), "in order", "not shown in order"),
        .count => |c| verdict(
            occurrences(text, c.text) >= c.times,
            "shown each time",
            "shown too few times",
        ),
        .refused => unreachable, // Asserted above
        .picture => verdict(
            pictures.drawn > 0 and pictures.failed == 0,
            "picture drawn",
            "picture not drawn",
        ),
        .no_picture => verdict(pictures.drawn == 0, "no picture drawn", "a picture was drawn"),
        .contents => |labels| verdict(
            in_contents(facts.book, labels),
            "in the contents",
            "missing from the contents",
        ),
        .leads => |phrase| verdict(
            leads_to(facts.book, phrase),
            "the contents lead there",
            "no entry leads there",
        ),
        .title_is => |title| verdict(
            title_is(facts.info, title),
            "title as asked",
            "another title",
        ),
        .author_starts => |author| verdict(
            author_first(facts.info, author),
            "first author as asked",
            "another author first",
        ),
        .tidy_metadata => verdict(tidy(facts.info), "title and author tidy", "stray spaces kept"),
        .out => |why| .{ .status = .out_of_scope, .why = why },
    };
}

fn shows_not(text: []const u8, want: []const u8, refuse: []const u8) Verdict {
    assert(want.len > 0);
    assert(refuse.len > 0);
    if (!appears(text, want)) return .{ .status = .fail, .why = "its pass text isn't shown" };
    const shown = "pass text shown, fail text not";
    return verdict(!appears(text, refuse), shown, "its fail text is shown");
}

fn verdict(passed: bool, yes: []const u8, no: []const u8) Verdict {
    assert(yes.len > 0);
    assert(no.len > 0);
    return if (passed) .{ .status = .pass, .why = yes } else .{ .status = .fail, .why = no };
}

/// Whether `phrase` is in `text`, the words drawn: spaces in either count as one.
fn appears(text: []const u8, phrase: []const u8) bool {
    return find_from(text, phrase, 0) != null;
}

/// Where `phrase` starts in `text`, from `from` on, matched word by word.
fn find_from(text: []const u8, phrase: []const u8, from: u32) ?u32 {
    assert(from <= text.len);
    assert(phrase.len > 0);
    var words: [64][]const u8 = undefined;
    var count: u32 = 0;
    var it = std.mem.tokenizeAny(u8, phrase, " \n\t");
    while (it.next()) |word| : (count += 1) {
        if (count == words.len) break;
        words[count] = word;
    }
    var at: u32 = from;
    for (0..text.len) |_| {
        const start = std.mem.indexOfPos(u8, text, at, words[0]) orelse return null;
        if (matches_from(text, @intCast(start), words[0..count])) return @intCast(start);
        at = @intCast(start + 1);
    }
    return null;
}

/// Whether `words` follow one another from `start`, a space or more between each.
fn matches_from(text: []const u8, start: u32, words: []const []const u8) bool {
    assert(words.len > 0);
    assert(start < text.len);
    var at = start;
    for (words) |word| {
        while (at < text.len and text[at] == ' ') at += 1;
        if (!std.mem.startsWith(u8, text[at..], word)) return false;
        at += @intCast(word.len);
    }
    assert(at <= text.len);
    return true;
}

fn in_order(text: []const u8, phrases: []const []const u8) bool {
    assert(phrases.len > 1);
    var at: u32 = 0;
    for (phrases) |phrase| {
        const found = find_from(text, phrase, at) orelse return false;
        assert(found >= at); // Each found after the one before
        at = found + 1;
    }
    return true;
}

fn occurrences(text: []const u8, phrase: []const u8) u32 {
    assert(phrase.len > 0);
    var count: u32 = 0;
    var at: u32 = 0;
    for (0..text.len) |_| {
        const found = find_from(text, phrase, at) orelse break;
        count += 1;
        at = found + 1;
    }
    assert(count <= text.len);
    return count;
}

fn in_contents(book: *const Book, labels: []const []const u8) bool {
    assert(labels.len > 0);
    assert(book.paragraphs.len > 0);
    for (labels) |label| {
        const found = for (book.chapters) |chapter| {
            if (appears(chapter.title, label)) break true;
        } else false;
        if (!found) return false;
    }
    return true;
}

/// Whether an entry of the contents leads to `phrase`: to its paragraph or one of the
/// next few (a heading may come first).
fn leads_to(book: *const Book, phrase: []const u8) bool {
    assert(phrase.len > 0);
    assert(book.paragraphs.len > 0);
    const near = 4;
    for (book.chapters) |chapter| {
        const last = @min(book.paragraphs.len, chapter.para + near);
        for (book.paragraphs[@min(chapter.para, last)..last]) |p| {
            if (appears(p.text, phrase)) return true;
        }
    }
    return false;
}

fn title_is(info: ?core.epub_package.Info, want: []const u8) bool {
    assert(want.len > 0);
    const i = info orelse return false;
    assert(i.title.len <= std.math.maxInt(u32));
    return std.mem.eql(u8, i.title, want);
}

fn author_first(info: ?core.epub_package.Info, want: []const u8) bool {
    assert(want.len > 0);
    const i = info orelse return false;
    assert(i.author.len <= std.math.maxInt(u32));
    return std.mem.startsWith(u8, i.author, want);
}

fn tidy(info: ?core.epub_package.Info) bool {
    const i = info orelse return false;
    assert(i.title.len <= std.math.maxInt(u32));
    assert(i.author.len <= std.math.maxInt(u32));
    for ([_][]const u8{ i.title, i.author }) |field| {
        if (field.len == 0) return false;
        if (std.mem.trim(u8, field, " \t\n").len != field.len) return false;
        if (std.mem.indexOf(u8, field, "  ") != null) return false;
        if (std.mem.indexOfAny(u8, field, "\t\n") != null) return false;
    }
    return true;
}

test "a phrase is found across the spaces words were drawn with" {
    const text = "This is a multi-page test. This page must appear first. Please ";
    try std.testing.expect(appears(text, "This page must  appear first."));
    try std.testing.expect(!appears(text, "must appear last"));
    try std.testing.expect(in_order(text, &.{ "multi-page", "first." }));
    try std.testing.expect(!in_order(text, &.{ "first.", "multi-page" }));
    try std.testing.expectEqual(@as(u32, 2), occurrences(text, "This"));
}
