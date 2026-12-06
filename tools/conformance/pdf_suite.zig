//! The pdf.js test corpus (https://github.com/mozilla/pdf.js, test/pdfs, Apache-2.0):
//! the PDFs in the repository and a sample of those it links to, each opened through
//! noface's own code as the reader opens a book: the document opened, every page's
//! text read (render/../pdf/format.zig `parse`, what the reader's open does), then
//! every page measured, cropped and placed on the device's screen as the reader places
//! it (screens/reader/pdf_place.zig), drawn and its words found (render/page.zig
//! `draw`, pdf/text.zig `words`). Its first pages are drawn again at
//! a fixed width and compared with CoreGraphics' drawing of them (reference.zig);
//! one that differs much is flagged as looking wrong. What the file uses that noface
//! doesn't draw yet (JBIG2, CCITT, JPX, Type 3 fonts, shadings, blend modes and the
//! like) is found by reading every object, and named as the file's group.
const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const driver = @import("driver.zig");
const reference = @import("reference.zig");
const assert = std.debug.assert;

const pdf = struct {
    const document = core.pdf_document;
    const format = core.pdf_format;
    const text = core.pdf_text;
    const render = core.pdf_render;
    const crop = core.pdf_crop;
    const fit = core.pdf_fit;
    const place = core.pdf_place;
};
const Document = pdf.document.Document;
/// A PDF's dictionary and object, by the types the document's table holds them as.
const Dict = @FieldType(@FieldType(Document, "table"), "trailer");
const Object = @FieldType(@typeInfo(@FieldType(Dict, "entries")).pointer.child, "value");
const Page = core.page.Page;
const memory = core.memory;

/// How long one file may take, every page drawn: a long book takes a while.
const timeout_ms = 180_000;
/// The first pages compared with the reference.
const compared_pages = 2;
/// The width those pages are drawn at for the comparison, and the tallest a page may
/// be for it, as a multiple of the width.
const compare_width = 600;
const compare_tall_max = 4;
/// A page looks wrong when this share of its inked blocks differ from the
/// reference's (reference.zig `Blocks`): a picture, a shading or a run of text
/// missing, or drawn where the reference has none.
const wrong_share = 0.25;
/// And at least this many blocks differ: on a page of a word or two, the edges of its
/// letters alone are a large share.
const wrong_blocks_min = 6;
/// The most objects read for what the file uses.
const objects_scanned_max = 1 << 18;
/// Words a page's hits hold, as the reader's.
const words_max = @typeInfo(@FieldType(core.text.Hits, "words")).array.len;

comptime {
    assert(compared_pages > 0);
    assert(compare_width <= core.style.screen_width); // The view's raster is that wide
    assert(wrong_share < 1);
}

/// What a file uses that noface doesn't draw, or draws another way.
pub const Feature = enum {
    jpx,
    ccitt,
    jbig2,
    type3_font,
    type1_font,
    font_not_embedded,
    shading,
    tiling_pattern,
    blend_mode,
    soft_mask,
    optional_content,
    annotations,
    forms,
    transparency_group,
    encrypted,
};
const Features = std.EnumSet(Feature);

/// A job for each PDF in the corpus's folder and in the linked sample's, in `names`'
/// order: each name its folder and file.
pub fn plan(ctx: *const common.Context, names: *std.ArrayList([]const u8)) ![]driver.Job {
    assert(names.items.len == 0);
    assert(ctx.cache.len > 0);
    try list_pdfs(ctx, "pdfjs", names);
    try list_pdfs(ctx, "pdfjs-linked", names);
    const program = try reference.built(ctx);
    const jobs = try ctx.gpa.alloc(driver.Job, names.items.len);
    for (names.items, jobs) |name, *job| {
        const file = try ctx.path(&.{name});
        const out = try ctx.path(&.{ "out", "pdf", name });
        const argv = try ctx.child_argv(&.{ "pdf", file, out, program });
        job.* = .{ .argv = argv, .timeout_ms = timeout_ms };
    }
    assert(jobs.len == names.items.len);
    return jobs;
}

fn list_pdfs(
    ctx: *const common.Context,
    folder: []const u8,
    names: *std.ArrayList([]const u8),
) !void {
    assert(folder.len > 0);
    const first = names.items.len;
    const path = try ctx.path(&.{folder});
    var dir = std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch {
        std.debug.print("no PDFs in {s}: run `fetch` first\n", .{path});
        return;
    };
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.name, ".pdf")) continue;
        try names.append(ctx.gpa, try said(ctx, "{s}/{s}", .{ folder, entry.name }));
    }
    std.mem.sortUnstable([]const u8, names.items[first..], {}, less_than);
    assert(names.items.len >= first);
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// What a file came to, as it's opened and drawn.
const Report = struct {
    pages: u32 = 0,
    drawn: u32 = 0,
    failed: u32 = 0,
    first_failure: []const u8 = "",
    first_failed_page: u32 = 0,
    words: u64 = 0,
    parse_error: []const u8 = "",
    features: Features = .empty,
    started_us: u64 = 0,
    /// The comparison of each first page with the reference: null for one not compared.
    compared: [compared_pages]?reference.Blocks = @splat(null),
    not_compared: []const u8 = "",
};

/// In the child: opens `file` as the reader does, draws it, compares its first pages,
/// and prints how it went. What's drawn for the comparison is kept in `out` when it
/// looks wrong, with the stage it's at (a crash or a hang leaves it saying where).
pub fn child(
    ctx: *const common.Context,
    file: []const u8,
    out: []const u8,
    program: []const u8,
) !void {
    assert(file.len > 0);
    assert(out.len > 0);
    try std.Io.Dir.cwd().createDirPath(ctx.io, out);
    const data = core.file.map(try ctx.gpa.dupeSentinel(u8, file, 0)) catch |err| {
        return common.print_result(.fail, "", try said(ctx, "not read: {t}", .{err}));
    };
    if (!pdf.document.sniff(data)) return common.print_result(.fail, "", "refused: not a PDF");
    core.decoder_memory.use(try core.setup.decoders());
    var book_memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const alloc = book_memory.allocator();
    var report: Report = .{ .started_us = core.os.now_us() };
    var doc = Document.open(alloc, data, "") catch |err| {
        if (err == error.NeedsPassword) {
            return common.print_result(.out_of_scope, "encrypted", "needs a password");
        }
        return refused(ctx, .{ .file = file, .out = out, .program = program }, err);
    };
    report.pages = @intCast(doc.pages.len);
    var scratch = try memory.Region.reserve("scratch", .bump, core.setup.region_bytes.scratch);
    try stage(ctx, out, "parse", 0);
    // Its pages' ink as their text lays it out, which the book's box is found from
    var ink: []const ?core.page_ink.Shape = &.{};
    if (pdf.format.parse(alloc, &scratch, data)) |parsed| {
        ink = parsed.page_ink;
    } else |err| {
        report.parse_error = @errorName(err);
    }
    const stand_in = try stand_in_face(ctx);
    var fonts = try pdf.render.Fonts.init(alloc, stand_in);
    var raster = try pdf.render.Raster.init(alloc, core.style.screen_width, pdf.render.raster_rows);
    var pages = try memory.Region.reserve("pages", .bump, core.setup.region_bytes.pages);
    var budget: memory.Budget = .{ .name = "pdf page", .region = &pages, .limit = pages.bytes.len };
    var view: View = .{
        .doc = &doc,
        .budget = &budget,
        .fonts = &fonts,
        .raster = &raster,
        .measured = try alloc.alloc(?pdf.crop.Measured, doc.pages.len),
        .book = .{},
    };
    @memset(view.measured, null);
    try stage(ctx, out, "book", 0);
    view.book = try book_of(&view, ink);
    try draw_pages(ctx, &view, out, &report);
    try compare_pages(ctx, &view, .{ .file = file, .out = out, .program = program }, &report);
    try stage(ctx, out, "scan", 0);
    report.features = scan(&doc);
    try finish(ctx, &report);
}

/// A file noface won't open: out of scope when the reference won't draw its first
/// page either (a file damaged past reading, of which the corpus keeps several on
/// purpose), a failure when it will.
fn refused(ctx: *const common.Context, paths: Paths, err: anyerror) !void {
    assert(paths.file.len > 0);
    assert(paths.program.len > 0);
    const out = try said(ctx, "{s}/refused.gray", .{paths.out});
    const arguments = [_][]const u8{ "pdf", paths.file, "1", "8", "8", out };
    var why: []const u8 = "";
    const drawn = try reference.picture(ctx, paths.program, &arguments, &why);
    if (drawn == null) {
        const both = try said(ctx, "damaged: noface says {t}, CoreGraphics {s}", .{ err, why });
        return common.print_result(.out_of_scope, "", both);
    }
    common.print_result(.fail, "", try said(ctx, "refused: {t}", .{err}));
}

fn said(ctx: *const common.Context, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(ctx.gpa, format, args);
}

/// The face text in fonts a PDF doesn't carry is drawn in, as the reader's book face.
fn stand_in_face(ctx: *const common.Context) !@FieldType(core.font.Font, "info") {
    assert(ctx.font.len > 0);
    const ttf = try std.Io.Dir.cwd().readFileAlloc(ctx.io, ctx.font, ctx.gpa, .limited(16 << 20));
    const face = try core.font.Font.init(ttf, core.settings.sizes[0], 1);
    assert(face.scale > 0);
    return face.info;
}

/// Writes where the child is (`stage`, and the page), for the parent to read when it
/// crashes or hangs.
fn stage(ctx: *const common.Context, out: []const u8, name: []const u8, page: u32) !void {
    assert(name.len > 0);
    assert(out.len > 0);
    var buffer: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{s} {d}", .{ name, page });
    const path = try std.fmt.allocPrint(ctx.gpa, "{s}/stage", .{out});
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = text });
}

/// The document and what drawing it keeps between pages, as the reader's view keeps
/// them (screens/reader/pdf_view.zig `View`): its fonts and raster, a budget each
/// page's work is made in and let go of after, each page as measured, and the book's
/// box its pages are cropped by.
const View = struct {
    doc: *Document,
    budget: *memory.Budget,
    fonts: *pdf.render.Fonts,
    raster: *pdf.render.Raster,
    measured: []?pdf.crop.Measured,
    book: pdf.crop.Book,
};

/// The reader's area for a page on the device the build is laid out for
/// (pdf_place.zig `Area`).
fn device_area() pdf.place.Area {
    const screen = core.device.screen(core.device.target);
    const area = pdf.place.Area.of_screen(screen.width_px, screen.height_px);
    assert(area.width == screen.width_px);
    assert(area.height < screen.height_px);
    return area;
}

/// The book's box, as the reader's view finds it: from `ink`, its pages' ink as their
/// text lays it out, or, with too little text, from its sample pages measured.
fn book_of(view: *View, ink: []const ?core.page_ink.Shape) !pdf.crop.Book {
    assert(view.measured.len == view.doc.pages.len);
    assert(ink.len == 0 or ink.len == view.doc.pages.len);
    if (try pdf.place.book_from_text(view.budget, ink)) |book| return book;
    const pages: u32 = @intCast(view.doc.pages.len);
    const count = @min(pages, pdf.crop.samples_max);
    for (0..count) |k| _ = measure_page(view, pdf.crop.sample_page(@intCast(k), count, pages));
    return pdf.place.book_from_samples(view.budget, view.measured);
}

/// Page `index` as measured, once, as the reader's view measures it, in the view's
/// budget, emptied after.
fn measure_page(view: *View, index: u32) pdf.crop.Measured {
    assert(index < view.measured.len);
    if (view.measured[index]) |m| return m;
    view.budget.reset(.keep);
    view.doc.work = view.budget.allocator();
    defer view.doc.work = view.doc.alloc;
    const small = device_area().measured();
    const work = view.budget.allocator();
    const doc = view.doc;
    const fonts = view.fonts;
    const m = pdf.crop.measure(doc, work, index, small.width, small.height, fonts, view.raster);
    view.budget.reset(.keep);
    view.measured[index] = m;
    return m;
}

fn draw_pages(
    ctx: *const common.Context,
    view: *View,
    out: []const u8,
    report: *Report,
) !void {
    assert(report.pages == view.doc.pages.len);
    const area = device_area();
    const screen = try ctx.gpa.alloc(u8, area.width * area.height);
    for (0..report.pages) |index| {
        try stage(ctx, out, "page", @intCast(index + 1));
        view.budget.reset(.keep);
        view.doc.work = view.budget.allocator();
        defer view.doc.work = view.doc.alloc;
        const page: Page = .{
            .buf = screen,
            .width = area.width,
            .height = area.height,
            .stride = area.width,
        };
        if (draw_page(view, @intCast(index), page)) |words| {
            report.drawn += 1;
            report.words += words;
        } else |err| {
            if (report.failed == 0) {
                report.first_failure = @errorName(err);
                report.first_failed_page = @intCast(index + 1);
            }
            report.failed += 1;
        }
    }
    view.budget.reset(.keep);
    assert(report.drawn + report.failed == report.pages);
}

/// Page `index` measured for its margins, cropped by the book's box, placed on `page`
/// and drawn within what it may draw on with its characters collected, and its words
/// found: what the reader does for a page (pdf_view.zig `View.draw`). The count of
/// words, 0 for a page of which nothing is shown.
fn draw_page(view: *View, index: u32, page: Page) !u32 {
    assert(index < view.doc.pages.len);
    assert(page.holds_rows());
    const m = measure_page(view, index);
    view.doc.work = view.budget.allocator();
    const work = view.budget.allocator();
    const doc = view.doc;
    const area: pdf.place.Area = .{ .width = page.width, .height = page.height };
    const p = doc.pages[index];
    const how = pdf.crop.shown(view.book, index, m, p, pdf.place.crop_area(area));
    const shown = how.margins.cropped(p);
    const device = pdf.place.placed(shown, area);
    const held = pdf.place.clip(device, how.drawn.cropped(p), shown, area);
    pdf.place.fill_around(page, held);
    const h = held orelse return 0; // Nothing of it on the screen
    const target = pdf.place.target_of(page, h, device);
    var collector: pdf.text.Collector = .{ .alloc = work };
    const into = target.page;
    try pdf.render.draw(doc, work, index, into, target.device, view.fonts, view.raster, &collector);
    const found = try work.alloc(pdf.text.Word, words_max);
    const words = pdf.text.words(collector.list.items, found);
    assert(words <= found.len);
    return words;
}

/// Where a comparison's files are: the PDF, the folder its pictures are kept in, and
/// the reference program.
const Paths = struct { file: []const u8, out: []const u8, program: []const u8 };

fn compare_pages(
    ctx: *const common.Context,
    view: *const View,
    paths: Paths,
    report: *Report,
) !void {
    assert(paths.file.len > 0);
    assert(report.pages == view.doc.pages.len);
    const count = @min(compared_pages, report.pages);
    for (0..count) |index| {
        try stage(ctx, paths.out, "compare", @intCast(index + 1));
        view.budget.reset(.keep);
        view.doc.work = view.budget.allocator();
        defer view.doc.work = view.doc.alloc;
        report.compared[index] = try compare_page(ctx, view, paths, @intCast(index), report);
    }
    view.budget.reset(.keep);
}

/// Page `index` drawn upright at `compare_width` and compared with the reference's
/// drawing of it, both kept as PNGs when they differ much. Null when it can't be.
fn compare_page(
    ctx: *const common.Context,
    view: *const View,
    paths: Paths,
    index: u32,
    report: *Report,
) !?reference.Blocks {
    assert(index < view.doc.pages.len);
    const p = view.doc.pages[index];
    if (p.rotate != 0) {
        report.not_compared = "turned page";
        return null;
    }
    const shown = p.shown_size();
    const tall = @as(f32, compare_width) * shown[1] / shown[0];
    if (!(tall >= 1 and tall <= compare_width * compare_tall_max)) {
        report.not_compared = "odd page shape";
        return null;
    }
    const height: u32 = @intFromFloat(@round(tall));
    const pixels = try ctx.gpa.alloc(u8, compare_width * height);
    const page: Page = .{
        .buf = pixels,
        .width = compare_width,
        .height = height,
        .stride = compare_width,
    };
    const device = pdf.fit.into(p, page.width, page.height);
    const work = view.budget.allocator();
    // Ignored: a page not drawn whole was counted as it was drawn at the device's size
    pdf.render.draw(view.doc, work, index, page, device, view.fonts, view.raster, null) catch {};
    const theirs = try reference_page(ctx, paths, index, height, report) orelse return null;
    const blocks = reference.compare_blocks(pixels, &theirs);
    if (looks_wrong(&blocks)) try keep_pictures(ctx, paths.out, index, page, &theirs);
    assert(blocks.off <= blocks.count);
    return blocks;
}

fn reference_page(
    ctx: *const common.Context,
    paths: Paths,
    index: u32,
    height: u32,
    report: *Report,
) !?reference.Picture {
    assert(height > 0);
    assert(paths.program.len > 0);
    const number = try said(ctx, "{d}", .{index + 1});
    const width = try said(ctx, "{d}", .{compare_width});
    const tall = try said(ctx, "{d}", .{height});
    const out = try said(ctx, "{s}/p{d}.gray", .{ paths.out, index + 1 });
    const arguments = [_][]const u8{ "pdf", paths.file, number, width, tall, out };
    var why: []const u8 = "";
    const theirs = try reference.picture(ctx, paths.program, &arguments, &why) orelse {
        report.not_compared = try said(ctx, "no reference: {s}", .{why});
        return null;
    };
    if (theirs.width != compare_width or theirs.height != height) return null;
    return theirs;
}

fn looks_wrong(blocks: *const reference.Blocks) bool {
    assert(blocks.off <= blocks.count);
    return blocks.off >= wrong_blocks_min and blocks.off_share() > wrong_share;
}

/// Page `index` as noface drew it and as the reference did, as PNGs side by side in
/// `out`, for an eye to compare.
fn keep_pictures(
    ctx: *const common.Context,
    out: []const u8,
    index: u32,
    ours: Page,
    theirs: *const reference.Picture,
) !void {
    assert(ours.width == theirs.width);
    assert(ours.height == theirs.height);
    const grays = try ctx.gpa.alloc(u8, ours.buf.len);
    for (grays, 0..) |*g, i| g.* = theirs.gray(@intCast(i));
    const their_page: Page = .{
        .buf = grays,
        .width = ours.width,
        .height = ours.height,
        .stride = ours.width,
    };
    const cwd = std.Io.Dir.cwd();
    const ours_path = try said(ctx, "{s}/p{d}-noface.png", .{ out, index + 1 });
    const theirs_path = try said(ctx, "{s}/p{d}-coregraphics.png", .{ out, index + 1 });
    const ours_png = try core.png_write.gray(ctx.gpa, ours);
    const theirs_png = try core.png_write.gray(ctx.gpa, their_page);
    try cwd.writeFile(ctx.io, .{ .sub_path = ours_path, .data = ours_png });
    try cwd.writeFile(ctx.io, .{ .sub_path = theirs_path, .data = theirs_png });
}

/// Prints the file's result: the first way it went wrong, its reason before any
/// parenthesis (what the report sums failures by), the file's own numbers in it.
fn finish(ctx: *const common.Context, report: *const Report) !void {
    assert(report.drawn + report.failed == report.pages);
    var group: std.ArrayList(u8) = .empty;
    var it = report.features.iterator();
    while (it.next()) |feature| {
        if (group.items.len > 0) try group.append(ctx.gpa, ',');
        try group.appendSlice(ctx.gpa, @tagName(feature));
    }
    const ms = (core.os.now_us() - report.started_us) / std.time.us_per_ms;
    const counts = try said(ctx, "{d} pages, {d} drawn, {d} words, {d} ms", .{
        report.pages, report.drawn, report.words, ms,
    });
    var status: common.Status = .fail;
    var why: []const u8 = undefined;
    if (report.parse_error.len > 0) {
        why = try said(ctx, "text not read: {s}", .{report.parse_error});
    } else if (report.failed > 0) {
        why = try said(ctx, "not drawn whole: {s} ({d} pages, first p{d})", .{
            report.first_failure, report.failed, report.first_failed_page,
        });
    } else if (first_wrong(report)) |w| {
        why = try said(ctx, "looks wrong (p{d}: {d:.0}% of inked blocks off)", .{
            w.page, w.share * 100,
        });
    } else {
        status = .pass;
        why = report.not_compared;
    }
    common.print_result(status, group.items, try said(ctx, "{s}; {s}", .{ why, counts }));
}

const Wrong = struct { page: u32, share: f32 };

fn first_wrong(report: *const Report) ?Wrong {
    assert(report.compared.len == compared_pages);
    for (report.compared, 0..) |compared, index| {
        const blocks = compared orelse continue;
        if (!looks_wrong(&blocks)) continue;
        assert(blocks.off > 0);
        return .{ .page = @intCast(index + 1), .share = blocks.off_share() };
    }
    return null;
}

/// What the document uses that noface doesn't draw, found by reading each of its
/// objects (at most `objects_scanned_max`): their dictionaries' filters, font types,
/// shadings, patterns, blend modes, masks, groups and annotations.
fn scan(doc: *Document) Features {
    assert(doc.cache.len == doc.table.entries.len);
    var found: Features = .empty;
    if (doc.crypt != null) found.insert(.encrypted);
    const count = @min(doc.table.entries.len, objects_scanned_max);
    for (doc.table.nums[0..count], doc.table.entries[0..count]) |num, entry| {
        const value = doc.value(.{ .num = num, .gen = entry.gen() }) catch continue;
        if (value != .dict) continue;
        note_dict(doc, value.dict, &found);
    }
    if (doc.table.trailer.get("Root")) |root| {
        if (doc.dict_of(root) catch null) |catalog| {
            if (catalog.get("OCProperties") != null) found.insert(.optional_content);
            if (catalog.get("AcroForm") != null) found.insert(.forms);
        }
    }
    assert(found.count() <= std.meta.fieldNames(Feature).len);
    return found;
}

fn note_dict(doc: *Document, d: Dict, found: *Features) void {
    assert(found.count() <= Features.len);
    if (d.get("Filter")) |filter| note_filters(filter, found);
    const subtype = name_of(d.get("Subtype"));
    if (eq(subtype, "Type3")) found.insert(.type3_font);
    if (eq(subtype, "Widget")) found.insert(.forms);
    if (d.get("AP") != null and !eq(subtype, "Link")) found.insert(.annotations);
    if (d.get("FontFile") != null) found.insert(.type1_font);
    if (eq(name_of(d.get("Type")), "FontDescriptor") and !embedded(d)) {
        found.insert(.font_not_embedded);
    }
    if (d.get("ShadingType") != null) found.insert(.shading);
    if (number_of(d.get("PatternType")) == 1) found.insert(.tiling_pattern);
    if (d.get("BM")) |bm| {
        const mode = name_of(bm);
        const plain = eq(mode, "Normal") or eq(mode, "Compatible");
        if (bm == .array or !plain) found.insert(.blend_mode);
    }
    if (d.get("SMask")) |mask| {
        if (!eq(name_of(mask), "None")) found.insert(.soft_mask);
    }
    if (d.get("OC") != null) found.insert(.optional_content);
    if (d.get("Group")) |g| {
        const group = doc.dict_of(g) catch null;
        if (group) |gd| {
            if (eq(name_of(gd.get("S")), "Transparency")) found.insert(.transparency_group);
        }
    }
}

fn note_filters(filter: Object, found: *Features) void {
    const names: []const Object = if (filter == .array) filter.array else &.{filter};
    for (names) |n| {
        const name = name_of(n);
        if (eq(name, "JPXDecode")) found.insert(.jpx);
        if (eq(name, "CCITTFaxDecode") or eq(name, "CCF")) found.insert(.ccitt);
        if (eq(name, "JBIG2Decode")) found.insert(.jbig2);
    }
}

fn embedded(d: Dict) bool {
    return d.get("FontFile") != null or d.get("FontFile2") != null or d.get("FontFile3") != null;
}

fn name_of(o: ?Object) []const u8 {
    const value = o orelse return "";
    return value.as_name() orelse "";
}

fn number_of(o: ?Object) f64 {
    const value = o orelse return 0;
    return value.number() orelse 0;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
