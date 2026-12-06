//! Times each stage of opening and reading a PDF as noface does it, on this computer
//! or on the device: the file read, its document opened, every page's text read (what
//! the reader's open does before the first page shows, its ink with it), the book's
//! box found from that ink (or from sample pages drawn, for a book with little text),
//! then each page measured, drawn and its words found as the reader shows it, and the
//! library's cover. Then what the reader saves of it beside its state
//! (screens/reader/fixed_store.zig), saved and read back as a book opened again reads
//! it. Prints a table of milliseconds.
//!
//! Usage: pdf_bench <file.pdf> [pages]
//! Built by `zig build pdf-bench`: zig-out/bin/pdf_bench_host for this computer and
//! zig-out/bin/pdf_bench for the device. Reads the book; writes only its saved file,
//! `saved_path` in the folder it's run in, and removes it after.
//!
//! A page is placed as screens/reader/pdf_view.zig places it (`placed`, `held`,
//! `area`, `book_from_text`, `measure_book`): a change to how the reader fits and crops
//! pages is mirrored here. Fonts noface can't
//! draw are left out (no stand-in face is loaded), as the library's cover leaves them.
//! Shapes are filled in one raster as wide as the screen, a band of its rows at a time,
//! and text drawn in fonts kept from page to page, as the view keeps them.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;

/// The PDF's parts the reader opens it with, by their short names.
const pdf = struct {
    const document = core.pdf_document;
    const format = core.pdf_format;
    const text = core.pdf_text;
    const render = core.pdf_render;
    const crop = core.pdf_crop;
    const ink = core.page_ink;
    const fit = core.pdf_fit;
    const cover = core.pdf_cover;
    const store = core.pdf_store;
};
const Document = pdf.document.Document;
const Matrix = pdf.render.Matrix;
const Page = core.page.Page;
const memory = core.memory;

/// Words a page's hits hold, as the reader's: those past it aren't found by a tap.
const words_max = @typeInfo(@FieldType(core.text.Hits, "words")).array.len;
/// Times the document is opened alone, for its time: the reader opens it once, for its
/// text on a first open (its view drawing through the same) or for its view when its
/// text is read as saved.
const opens = 3;
/// The slowest pages listed.
const slowest_max = 5;
/// Lighter than this is paper, not ink, as render/crop.zig tells them apart.
const ink_below = 0xe0;
/// The bytes of the file a page of memory holds: one read of each brings it all in.
const file_page_bytes = 4096;
/// Where the book's saved file is written and read back, in the folder the bench is run
/// in: never beside the reader's own state.
const saved_path = "pdf_bench.fixed";

comptime {
    assert(words_max > 0);
    assert(opens > 0);
}

/// Times in microseconds of one stage, over the pages it ran on.
const Stat = struct {
    count: u32 = 0,
    total_us: u64 = 0,
    min_us: u64 = std.math.maxInt(u64),
    max_us: u64 = 0,
    max_at: u32 = 0,

    fn add(s: *Stat, us: u64, at: u32) void {
        assert(s.count < std.math.maxInt(u32));
        s.count += 1;
        s.total_us += us;
        s.min_us = @min(s.min_us, us);
        if (us >= s.max_us) {
            s.max_us = us;
            s.max_at = at;
        }
        assert(s.min_us <= s.max_us);
    }

    fn avg_us(s: Stat) u64 {
        assert(s.count > 0);
        assert(s.total_us >= s.max_us);
        return s.total_us / s.count;
    }
};

/// What the reader's area for a page is on the device the build is laid out for:
/// the whole screen's width, above the footer.
const Area = struct {
    width: u32,
    height: u32,

    fn of_device() Area {
        const screen = core.device.screen(core.device.target);
        const footer: u32 = core.style.space.band;
        assert(screen.height_px > footer);
        const area: Area = .{ .width = screen.width_px, .height = screen.height_px - footer };
        assert(area.width > 0);
        return area;
    }

    /// The area as a page is measured in: shrunk, a pixel at least each way.
    fn small(area: Area) Area {
        assert(area.width > 0);
        assert(area.height > 0);
        return .{
            .width = @max(1, area.width / pdf.crop.measure_shrink),
            .height = @max(1, area.height / pdf.crop.measure_shrink),
        };
    }
};

/// Everything timed, and the pages the slowest were.
const Results = struct {
    pages: u32 = 0,
    bytes: u64 = 0,
    map_us: u64 = 0,
    read_us: u64 = 0,
    open: Stat = .{},
    parse_us: u64 = 0,
    plain_us: u64 = 0,
    text: Stat = .{},
    samples_us: u64 = 0,
    measure: Stat = .{},
    draw: Stat = .{},
    words: Stat = .{},
    view: Stat = .{},
    first_page_us: u64 = 0, // Page 0 shown, its margins already measured with the book's
    first_measure_us: u64 = 0, // Of that, page 0 measured: skipped once it's saved
    /// The book's saved file: written as the reader's first open writes it (nothing
    /// measured yet), then with every page measured, as it closes; read back as it
    /// opens again; and its size.
    save_text_us: u64 = 0,
    save_all_us: u64 = 0,
    load_us: u64 = 0,
    saved_bytes: u64 = 0,
    cover_us: u64 = 0,
    cover_bytes: u64 = 0,
    /// Bare screen left and right of the ink drawn, in pixels, not microseconds: odd
    /// pages (a book's right-hand ones) first, then even.
    ink_left: [2]Stat = @splat(.{}),
    ink_right: [2]Stat = @splat(.{}),
    book: pdf.crop.Book = .{},
    book_from_text: bool = false, // Found from the text's ink, not from pages drawn
    column: Column = .{},
    work_peak: u64 = 0,
    fonts_peak: u64 = 0, // What the view's fonts kept, at most, after any page
    letters_peak: u64 = 0, // What the fonts' letters kept, at most, after any page
    slowest: [slowest_max]Slow = @splat(.{}),
};

const Slow = struct { at: u32 = 0, us: u64 = 0 };

/// Where the book's text column (its box before it's widened) lands on the screen on
/// each page: the screen bare left and right of it, and pixels a point it's drawn at.
/// NaN where unknown.
const Column = struct {
    left: []f32 = &.{},
    right: []f32 = &.{},
    scale: []f32 = &.{},
};

/// A column screen pixels moving by more than this from where its side's pages put it
/// is counted as moved: what an eye notices turning the page.
const moved_px = 2;

/// What pdf_view.zig's View keeps while the book is open, made as it makes them: the
/// raster every page is filled in and the fonts every page is drawn in.
const Kept = struct {
    raster: pdf.render.Raster,
    fonts: pdf.render.Fonts,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 2 or args.len > 3) {
        std.debug.print("usage: pdf_bench <file.pdf> [pages]\n", .{});
        std.process.exit(2);
    }
    assert(args.len >= 2);
    const asked: ?u32 = if (args.len == 3) try std.fmt.parseInt(u32, args[2], 10) else null;
    var results: Results = .{};
    const t0 = core.os.now_us();
    const data = try core.file.map(args[1]);
    defer core.file.unmap(data);
    results.map_us = core.os.now_us() - t0;
    results.bytes = data.len;
    results.read_us = time_read(data);
    if (!pdf.document.sniff(data)) return error.NotPdf;
    // Reserved once and kept until the end, as noface keeps its regions
    const bytes = core.setup.region_bytes;
    var scratch = try memory.Region.reserve("scratch", .bump, bytes.scratch);
    var pages = try memory.Region.reserve("pages", .bump, bytes.pages);
    // Pictures decoded in the device's own decoders' region, as the app decodes them
    core.decoder_memory.use(try core.setup.decoders());
    // The parsed book, kept as the reader keeps it while the book is open
    var book_memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer book_memory.deinit();
    const book = try time_opening(&results, &scratch, book_memory.allocator(), data);
    const ink = book.page_ink;
    // Kept to the end, as the results print them
    results.column = .{
        .left = try book_memory.allocator().alloc(f32, results.pages),
        .right = try book_memory.allocator().alloc(f32, results.pages),
        .scale = try book_memory.allocator().alloc(f32, results.pages),
    };
    @memset(results.column.left, std.math.nan(f32));
    @memset(results.column.right, std.math.nan(f32));
    @memset(results.column.scale, std.math.nan(f32));
    const measured = try book_memory.allocator().alloc(?pdf.crop.Measured, results.pages);
    @memset(measured, null);
    try time_pages(&results, &pages, data, asked, ink, measured);
    time_cover(&results, data);
    try time_saved(&results, data, book, measured);
    var buffer: [1 << 12]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    try print_results(&writer.interface, &results, args[1]);
    try writer.interface.flush();
}

/// Reads a byte of each page of the file: the time it takes to come in from storage the
/// first time, nothing once it's cached.
fn time_read(data: []const u8) u64 {
    assert(data.len > 0);
    const t0 = core.os.now_us();
    var sum: u8 = 0;
    var at: u64 = 0;
    while (at < data.len) : (at += file_page_bytes) sum +%= data[@intCast(at)];
    std.mem.doNotOptimizeAway(sum);
    const us = core.os.now_us() - t0;
    assert(at >= data.len);
    return us;
}

/// The document opened, then the book parsed as the reader's open parses it, into
/// `book_memory`: every page's text read, and that text made plain for the layout's
/// searches. Its pages' ink, as their text lays it out.
fn time_opening(
    results: *Results,
    scratch: *memory.Region,
    book_memory: std.mem.Allocator,
    data: []const u8,
) !core.book.Book {
    assert(data.len > 0);
    assert(results.open.count == 0);
    for (0..opens) |_| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const t0 = core.os.now_us();
        const doc = try Document.open(arena.allocator(), data, "");
        results.open.add(core.os.now_us() - t0, 0);
        results.pages = @intCast(doc.pages.len);
    }
    const t0 = core.os.now_us();
    const book = try pdf.format.parse(book_memory, scratch, data);
    const t1 = core.os.now_us();
    core.book.plain_body(book.paragraphs);
    std.mem.doNotOptimizeAway(core.hyphen.detect(book.paragraphs));
    results.parse_us = t1 - t0;
    results.plain_us = core.os.now_us() - t1;
    assert(book.paragraphs.len == results.pages);
    assert(book.page_ink.len == results.pages);
    return book;
}

/// The book's saved file written as the reader writes it, first with nothing measured
/// and then with `measured`, then read back as the reader reads it opening the book
/// again: what's read back is checked against `book`, the parse's.
fn time_saved(
    results: *Results,
    data: []const u8,
    book: core.book.Book,
    measured: []const ?pdf.crop.Measured,
) !void {
    assert(book.paragraphs.len == measured.len);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const screen = core.device.screen(core.device.target);
    const on: pdf.store.Screen = .{ .width = screen.width_px, .height = screen.height_px };
    // No stand-in face is loaded, so none is drawn: its print is never read
    const no_face = 0;
    const k = pdf.store.key(core.formats.print(data, .pdf), on);
    var store: pdf.store.Store = .{ .path = saved_path, .key = k, .face = no_face };
    defer _ = core.calls.unlink(saved_path); // Ignored: only the bench's folder is left fuller
    const none = try alloc.alloc(?pdf.crop.Measured, measured.len);
    @memset(none, null);
    const t0 = core.os.now_us();
    pdf.store.save(&store, alloc, book.paragraphs, book.page_ink, none, false);
    const t1 = core.os.now_us();
    pdf.store.save(&store, alloc, book.paragraphs, book.page_ink, measured, false);
    const t2 = core.os.now_us();
    var again: pdf.store.Store = .{ .path = saved_path, .key = k, .face = no_face };
    const back = pdf.store.load(&again, alloc) orelse return error.NotSaved;
    const t3 = core.os.now_us();
    results.save_text_us = t1 - t0;
    results.save_all_us = t2 - t1;
    results.load_us = t3 - t2;
    results.saved_bytes = core.file.size_of(saved_path);
    // Read back as parsed, or the reader would open it otherwise
    for (book.paragraphs, back.book.paragraphs) |want, got| {
        if (!std.mem.eql(u8, want.text, got.text)) return error.SavedTextDiffers;
    }
    for (book.page_ink, back.book.page_ink) |want, got| {
        if (!std.meta.eql(want, got)) return error.SavedInkDiffers;
    }
    for (measured, back.measured) |taken, got| {
        // A measure that ran out of memory is saved as none, to be taken again
        const want = if (taken != null and taken.? == .failed) null else taken;
        if (!std.meta.eql(want, got)) return error.SavedMeasuresDiffer;
    }
}

/// Each page's text read on its own (`format.parse`'s loop, timed page by page), then
/// the book's box found from `ink`, its pages' ink, or measured, then each page shown
/// as the reader shows it.
fn time_pages(
    results: *Results,
    region: *memory.Region,
    data: []const u8,
    asked: ?u32,
    ink: []const ?pdf.ink.Shape,
    measured: []?pdf.crop.Measured,
) !void {
    assert(results.pages > 0);
    assert(measured.len == results.pages);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var doc = try Document.open(arena.allocator(), data, "");
    assert(region.empty());
    const limit = region.bytes.len;
    var budget: memory.Budget = .{ .name = "pdf page", .region = region, .limit = limit };
    doc.work = budget.allocator();
    const count = @min(asked orelse results.pages, results.pages);
    for (0..count) |i| {
        budget.reset(.keep);
        const t0 = core.os.now_us();
        const chars = pdf.text.chars(&doc, doc.pages[i]) catch &.{};
        _ = try pdf.text.page_text(budget.allocator(), chars);
        results.text.add(core.os.now_us() - t0, @intCast(i));
    }
    const area = Area.of_device();
    // The screen's buffer, as the display's slot is: not the page budget's
    const screen = try arena.allocator().alloc(u8, area.width * area.height);
    // The view's raster and fonts, made as pdf_view.zig `View.open` makes them
    const kept = arena.allocator();
    var view: Kept = .{
        .raster = try .init(kept, core.style.screen_width, pdf.render.raster_rows),
        .fonts = try .init(kept, null),
    };
    const t0 = core.os.now_us();
    if (try book_from_text(&budget, ink)) |b| {
        results.book = b;
        results.book_from_text = true;
    } else {
        results.book = measure_book(results, &doc, &budget, &view, measured, area.small());
    }
    results.samples_us = core.os.now_us() - t0;
    for (0..count) |i| {
        try time_view(results, &doc, &budget, &view, measured, screen, @intCast(i));
    }
    results.work_peak = budget.peak;
    assert(results.view.count == count);
}

/// Page `index` measured once, as the reader measures it, in `budget`: timed the one
/// time it is.
fn measure_page(
    results: *Results,
    doc: *Document,
    budget: *memory.Budget,
    view: *Kept,
    measured: []?pdf.crop.Measured,
    small: Area,
    index: u32,
) pdf.crop.Measured {
    assert(index < measured.len);
    assert(measured.len == doc.pages.len);
    if (measured[index]) |m| return m;
    budget.reset(.keep);
    const t0 = core.os.now_us();
    const work = budget.allocator();
    const fonts = &view.fonts;
    const m = pdf.crop.measure(doc, work, index, small.width, small.height, fonts, &view.raster);
    results.measure.add(core.os.now_us() - t0, index);
    budget.reset(.keep);
    measured[index] = m;
    return m;
}

/// The book's box from its pages' ink as their text lays it out: pdf_view.zig
/// `book_from_text`.
fn book_from_text(budget: *memory.Budget, ink: []const ?pdf.ink.Shape) !?pdf.crop.Book {
    assert(budget.region.?.kind == .bump);
    var with_text: u32 = 0;
    for (ink) |s| with_text += @intFromBool(s != null);
    assert(with_text <= ink.len);
    if (with_text == 0 or with_text * 2 < ink.len) return null;
    budget.reset(.keep);
    defer budget.reset(.keep);
    return try pdf.crop.book_of(budget.allocator(), ink);
}

/// The book's box from its sample pages drawn: pdf_view.zig `measure_book`.
fn measure_book(
    results: *Results,
    doc: *Document,
    budget: *memory.Budget,
    view: *Kept,
    measured: []?pdf.crop.Measured,
    small: Area,
) pdf.crop.Book {
    assert(doc.pages.len > 0);
    assert(measured.len == doc.pages.len);
    const pages: u32 = @intCast(doc.pages.len);
    const count = @min(pages, pdf.crop.samples_max);
    for (0..count) |k| {
        const index = pdf.crop.sample_page(@intCast(k), count, pages);
        _ = measure_page(results, doc, budget, view, measured, small, index);
    }
    budget.reset(.keep);
    defer budget.reset(.keep);
    const work = budget.allocator();
    const shapes = work.alloc(?pdf.ink.Shape, pages) catch return .{};
    @memset(shapes, null);
    for (0..count) |k| {
        const index = pdf.crop.sample_page(@intCast(k), count, pages);
        switch (measured[index].?) {
            .ink => |s| shapes[index] = s,
            .blank, .failed => {},
        }
    }
    return pdf.crop.book_of(work, shapes) catch .{};
}

/// Page `index` shown as the reader shows it: measured (once), cropped, drawn within
/// what it may draw on, and its words found.
fn time_view(
    results: *Results,
    doc: *Document,
    budget: *memory.Budget,
    view: *Kept,
    measured: []?pdf.crop.Measured,
    screen: []u8,
    index: u32,
) !void {
    assert(index < doc.pages.len);
    const area = Area.of_device();
    assert(screen.len == area.width * area.height);
    const t0 = core.os.now_us();
    const small = area.small();
    const m = measure_page(results, doc, budget, view, measured, small, index);
    if (index == 0) results.first_measure_us = core.os.now_us() - t0;
    budget.reset(.keep);
    const work = budget.allocator();
    const p = doc.pages[index];
    const how = pdf.crop.shown(results.book, index, m, p, crop_area(area));
    const shown = how.margins.cropped(p);
    const device = placed(shown, area);
    place_column(results, index, p, device, area);
    const page: Page = .{
        .buf = screen,
        .width = area.width,
        .height = area.height,
        .stride = area.width,
    };
    const t1 = core.os.now_us();
    const h = held(device, how.drawn.cropped(p), shown, area) orelse return error.NothingShown;
    fill_around(page, h); // Paper all round, as the reader fills it
    const drawn = draw_held(doc, work, view, index, page, h, device);
    const t2 = core.os.now_us();
    results.fonts_peak = @max(results.fonts_peak, view.fonts.used());
    results.letters_peak = @max(results.letters_peak, view.fonts.letters.used());
    const chars = drawn orelse try pdf.text.chars(doc, p);
    const found = try work.alloc(pdf.text.Word, words_max);
    std.mem.doNotOptimizeAway(pdf.text.words(chars, found));
    const t3 = core.os.now_us();
    results.draw.add(t2 - t1, index);
    results.words.add(t3 - t2, index);
    results.view.add(t3 - t0, index);
    if (index == 0) results.first_page_us = t3 - t0;
    note_slow(results, index, t3 - t0);
    const ink = ink_columns(page) orelse return; // A blank page: no ink to stand off
    results.ink_left[index % 2].add(ink[0], index);
    results.ink_right[index % 2].add(area.width - ink[1], index);
}

/// Where the book's text column lands on the screen on page `index`, through `device`,
/// kept in `results.column`: for an upright page alone.
fn place_column(
    results: *Results,
    index: u32,
    p: pdf.document.Page,
    device: Matrix,
    area: Area,
) void {
    assert(index < results.pages);
    assert(results.column.left.len == results.pages);
    if (p.rotate != 0) return;
    const side = results.book.sides[index % 2];
    const x0 = @min(p.crop.x0, p.crop.x1);
    const w = p.crop.width();
    const left = device.apply(x0 + side.left * w, 0)[0];
    const right = device.apply(x0 + (1 - side.right) * w, 0)[0];
    results.column.left[index] = left;
    results.column.right[index] = @as(f32, @floatFromInt(area.width)) - right;
    results.column.scale[index] = @abs(device.a);
}

/// The median of `values` of pages of parity `parity` (or all, for null), NaN left out,
/// sorted in `buffer`; NaN for none.
fn median_of(values: []const f32, parity: ?u32, buffer: []f32) f32 {
    assert(buffer.len >= values.len);
    if (parity) |p| assert(p < 2);
    var n: u32 = 0;
    for (values, 0..) |v, i| {
        if (std.math.isNan(v)) continue;
        if (parity) |p| if (i % 2 != p) continue;
        buffer[n] = v;
        n += 1;
    }
    if (n == 0) return std.math.nan(f32);
    return pdf.crop.median(buffer[0..n]);
}

/// The text column on screen: bare beside it on each side's pages, the pages where it
/// moves from its side's place, and the pixels a point text is drawn at.
fn print_column(w: *std.Io.Writer, results: *const Results) !void {
    assert(results.pages > 0);
    const c = results.column;
    if (c.left.len == 0) return;
    assert(c.left.len == results.pages);
    var buffer: [1 << 14]f32 = undefined;
    if (c.left.len > buffer.len) return; // A book too long for this summary
    var moved: u32 = 0;
    for (0..2) |parity| {
        const p: u32 = @intCast(parity);
        const left = median_of(c.left, p, &buffer);
        const right = median_of(c.right, p, &buffer);
        const name = if (p == 0) "odd" else "even";
        try w.print("text column bare, {s} pages (median px): left {d:.0} right {d:.0}\n", .{
            name, left, right,
        });
        for (c.left, 0..) |x, i| {
            if (i % 2 != p or std.math.isNan(x)) continue;
            moved += @intFromBool(@abs(x - left) > moved_px);
        }
    }
    const scale = median_of(c.scale, null, &buffer);
    try w.print("text column moved on {d} pages; text drawn at {d:.3} px a point (median)\n", .{
        moved, scale,
    });
}

/// The first and one past the last column of `page` with any ink: null for none.
fn ink_columns(page: Page) ?[2]u32 {
    assert(page.holds_rows());
    assert(page.width > 0);
    var x0: u32 = page.width;
    var x1: u32 = 0;
    for (0..page.height) |y| {
        const row = page.buf[y * page.stride ..][0..page.width];
        for (row, 0..) |pixel, x| {
            if (pixel >= ink_below) continue;
            x0 = @min(x0, @as(u32, @intCast(x)));
            x1 = @max(x1, @as(u32, @intCast(x)) + 1);
        }
    }
    if (x0 >= x1) return null;
    assert(x1 <= page.width);
    return .{ x0, x1 };
}

/// Keeps the page among the slowest shown, slowest first.
fn note_slow(results: *Results, index: u32, us: u64) void {
    assert(index < results.pages);
    var slow: Slow = .{ .at = index, .us = us };
    for (&results.slowest) |*s| {
        if (slow.us > s.us) std.mem.swap(Slow, s, &slow);
    }
    assert(results.slowest[0].us >= results.slowest[slowest_max - 1].us);
}

/// The paper kept at a page's sides and foot: the narrowest of a book's margins, as
/// pdf_view.zig `paper_side`.
fn paper_side() u32 {
    const side: u32 = @intCast(core.settings.margins[0]);
    assert(side > 0);
    return side;
}

/// The area a page is fitted in and the paper round it: pdf_view.zig `area`.
fn crop_area(area: Area) pdf.crop.Area {
    const side = paper_side();
    const top: u32 = core.style.reading.top;
    assert(area.width > 2 * side);
    assert(area.height > top + side);
    return .{
        .width = @floatFromInt(area.width - 2 * side),
        .height = @floatFromInt(area.height - top - side),
        .side = @floatFromInt(side),
    };
}

/// The matrix drawing `shown` fitted within the area, paper round it and room for the
/// clock over it: pdf_view.zig `placed`.
fn placed(shown: pdf.document.Page, area: Area) Matrix {
    const side = paper_side();
    const top: u32 = core.style.reading.top;
    assert(area.width > 2 * side);
    assert(area.height > top + side);
    const inside = pdf.fit.into(shown, area.width - 2 * side, area.height - top - side);
    const moved: Matrix = .{ .e = @floatFromInt(side), .f = @floatFromInt(top) };
    return inside.then(moved);
}

const Held = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// The pixels page `p`, shown cropped as `shown`, may draw on: pdf_view.zig `clip`.
fn held(device: Matrix, p: pdf.document.Page, shown: pdf.document.Page, area: Area) ?Held {
    assert(area.width > 0);
    assert(area.height > 0);
    const side: f32 = @floatFromInt(paper_side());
    const own = on_device(device, p.crop);
    const kept = on_device(device, shown.crop);
    const x0 = @max(@max(own[0], kept[0] - side), 0);
    const y0 = @max(@max(own[1], kept[1] - side), 0);
    const x1 = @min(@min(own[2], kept[2] + side), @as(f32, @floatFromInt(area.width)));
    const y1 = @min(@min(own[3], kept[3] + side), @as(f32, @floatFromInt(area.height)));
    if (!(x0 < x1 and y0 < y1)) return null;
    const h: Held = .{
        .x0 = @intFromFloat(@floor(x0)),
        .y0 = @intFromFloat(@floor(y0)),
        .x1 = @intFromFloat(@ceil(x1)),
        .y1 = @intFromFloat(@ceil(y1)),
    };
    if (h.x0 >= h.x1 or h.y0 >= h.y1) return null;
    return h;
}

/// The pixels box `b` covers through `device`: its corners' least and most x and y.
// Assertions: arithmetic on the file's own numbers, which may be anything finite.
fn on_device(device: Matrix, b: pdf.document.Box) [4]f32 {
    const corners = [4][2]f32{
        device.apply(b.x0, b.y0), device.apply(b.x1, b.y0),
        device.apply(b.x0, b.y1), device.apply(b.x1, b.y1),
    };
    var low = corners[0];
    var high = corners[0];
    for (corners[1..]) |c| {
        low = .{ @min(low[0], c[0]), @min(low[1], c[1]) };
        high = .{ @max(high[0], c[0]), @max(high[1], c[1]) };
    }
    return .{ low[0], low[1], high[0], high[1] };
}

/// Paper on `page` outside `h`: pdf_view.zig `fill_around`.
fn fill_around(page: Page, h: Held) void {
    assert(h.x1 <= page.width);
    assert(h.y1 <= page.height);
    const white = core.style.white;
    const rows = h.y1 - h.y0;
    page.fill_rect(0, 0, page.width, h.y0, white); // Above
    page.fill_rect(0, h.y1, page.width, page.height - h.y1, white); // Below
    page.fill_rect(0, h.y0, h.x0, rows, white); // Left
    page.fill_rect(h.x1, h.y0, page.width - h.x1, rows, white); // Right
}

/// Page `index` drawn within `h` alone, its characters collected as it's drawn, null
/// when it isn't drawn whole: pdf_view.zig `draw_held`.
fn draw_held(
    doc: *Document,
    work: std.mem.Allocator,
    view: *Kept,
    index: u32,
    page: Page,
    h: Held,
    device: Matrix,
) ?[]const pdf.text.Char {
    assert(h.x0 < h.x1);
    assert(h.y0 < h.y1);
    const target: Page = .{
        .buf = page.buf[h.y0 * page.stride + h.x0 ..],
        .width = h.x1 - h.x0,
        .height = h.y1 - h.y0,
        .stride = page.stride,
    };
    const corner_x: f32 = @floatFromInt(h.x0);
    const corner_y: f32 = @floatFromInt(h.y0);
    const device_held = device.then(.{ .e = -corner_x, .f = -corner_y });
    const fonts = &view.fonts;
    var collector: pdf.text.Collector = .{ .alloc = work };
    const r = &view.raster;
    pdf.render.draw(doc, work, index, target, device_held, fonts, r, &collector) catch |err| {
        std.debug.print("page {d} not drawn whole: {s}\n", .{ index + 1, @errorName(err) });
        return null;
    };
    return collector.list.items;
}

/// The library's cover drawn and written as a PNG, as its build does the first time it
/// finds the book.
fn time_cover(results: *Results, data: []const u8) void {
    assert(data.len > 0);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const width: u32 = core.style.cover.hero_width;
    const height: u32 = core.style.cover.hero_height;
    const t0 = core.os.now_us();
    const png = pdf.cover.first_page(arena.allocator(), data, width, height);
    results.cover_us = core.os.now_us() - t0;
    // A cover not drawn is a size of 0, timed all the same
    results.cover_bytes = if (png) |file| file.len else |_| 0;
    assert(results.cover_us < std.math.maxInt(u64));
}

/// Bare screen beside the ink of one side's pages, in pixels: least, mean and most.
fn print_ink(w: *std.Io.Writer, name: []const u8, results: *const Results, parity: u32) !void {
    assert(parity < 2);
    assert(name.len > 0);
    const l = results.ink_left[parity];
    const r = results.ink_right[parity];
    if (l.count == 0) return;
    const said = "screen bare beside the ink, {s} pages (px): left {d}..{d} avg {d}," ++
        " right {d}..{d} avg {d}\n";
    try w.print(said, .{
        name,     l.min_us, l.max_us,   l.avg_us(),
        r.min_us, r.max_us, r.avg_us(),
    });
}

fn ms(us: u64) f64 {
    assert(us < std.math.maxInt(u64));
    return @as(f64, @floatFromInt(us)) / std.time.us_per_ms;
}

/// One stage's line: its total, and its least, mean and most per page with where the
/// most was.
fn print_stat(w: *std.Io.Writer, name: []const u8, s: Stat) !void {
    assert(name.len > 0);
    if (s.count == 0) return w.print("{s:<28} (not run)\n", .{name});
    assert(s.min_us <= s.max_us);
    const said = "{s:<28} {d:>6} {d:>10.1} {d:>8.1} {d:>8.1} {d:>8.1}  p{d}\n";
    try w.print(said, .{
        name,           s.count,      ms(s.total_us), ms(s.min_us),
        ms(s.avg_us()), ms(s.max_us), s.max_at + 1,
    });
}

fn print_once(w: *std.Io.Writer, name: []const u8, us: u64) !void {
    assert(name.len > 0);
    assert(us < std.math.maxInt(u64));
    try w.print("{s:<28} {d:>6} {d:>10.1}\n", .{ name, 1, ms(us) });
}

fn print_results(w: *std.Io.Writer, results: *const Results, path: []const u8) !void {
    assert(path.len > 0);
    assert(results.pages > 0);
    const area = Area.of_device();
    try w.print("pdf_bench {s}\n", .{path});
    try w.print("{d} pages, {d} KB, area {d}x{d}, measured at {d}x{d}\n\n", .{
        results.pages, results.bytes >> 10, area.width,
        area.height,   area.small().width,  area.small().height,
    });
    try w.print("{s:<28} {s:>6} {s:>10} {s:>8} {s:>8} {s:>8}  {s}\n", .{
        "stage", "n", "total ms", "min", "avg", "max", "max at",
    });
    try print_once(w, "file map", results.map_us);
    try print_once(w, "file read (a byte a page)", results.read_us);
    try print_stat(w, "Document.open", results.open);
    try print_once(w, "format.parse (all text)", results.parse_us);
    try print_once(w, "plain_body + hyphen.detect", results.plain_us);
    try print_stat(w, "page text (chars+join)", results.text);
    try print_once(w, "book margins (samples)", results.samples_us);
    try print_stat(w, "crop.measure (small draw)", results.measure);
    try print_stat(w, "render.draw (full size)", results.draw);
    try print_stat(w, "words (hold)", results.words);
    try print_stat(w, "page shown (all above)", results.view);
    try print_once(w, "cover (first_page + png)", results.cover_us);
    try print_tail(w, results);
}

/// The book's box: where it was found from, each side's margins, and the bands left off.
fn print_book(w: *std.Io.Writer, results: *const Results) !void {
    assert(results.pages > 0);
    const b = results.book;
    assert(b.sides.len == 2);
    const from = if (results.book_from_text) "text" else "pages drawn";
    try w.print("book box (from {s}, share of page):", .{from});
    for (b.sides, [2][]const u8{ "odd", "even" }) |m, name| {
        const said = " {s} pages left {d:.3} right {d:.3} top {d:.3} bottom {d:.3};";
        try w.print(said, .{ name, m.left, m.right, m.top, m.bottom });
    }
    const head = if (b.head) |z| z.y0 else -1;
    const foot = if (b.foot) |z| z.y0 else -1;
    try w.print(" head at {d:.3}, foot at {d:.3} (-1: none)\n", .{ head, foot });
}

fn print_tail(w: *std.Io.Writer, results: *const Results) !void {
    assert(results.pages > 0);
    assert(results.slowest.len == slowest_max);
    const open_us = results.open.min_us;
    // The parse opens the document the view draws through: no second open
    const before_first = results.parse_us + results.plain_us;
    try w.print("\nopen to first page: parse {d:.1} + plain {d:.1}", .{
        ms(results.parse_us), ms(results.plain_us),
    });
    try w.print(" + book margins {d:.1} + page 1 {d:.1} = {d:.1} ms\n", .{
        ms(results.samples_us),
        ms(results.first_page_us),
        ms(before_first + results.samples_us + results.first_page_us),
    });
    const first_saved = results.first_page_us - results.first_measure_us;
    const again = results.load_us + results.plain_us + open_us;
    try w.print("open again, saved: read back {d:.1} + plain {d:.1} + view open {d:.1}", .{
        ms(results.load_us), ms(results.plain_us), ms(open_us),
    });
    try w.print(" + book margins {d:.1} + page 1 unmeasured {d:.1} = {d:.1} ms\n", .{
        ms(results.samples_us),
        ms(first_saved),
        ms(again + results.samples_us + first_saved),
    });
    try w.print("saved file {d} bytes: written {d:.1} ms with its text, {d:.1} ms", .{
        results.saved_bytes, ms(results.save_text_us), ms(results.save_all_us),
    });
    try w.print(" with every page measured; read back {d:.1} ms\n", .{ms(results.load_us)});
    try w.print("slowest pages shown:", .{});
    for (results.slowest) |s| {
        if (s.us > 0) try w.print(" p{d} {d:.1} ms", .{ s.at + 1, ms(s.us) });
    }
    try w.print("\n", .{});
    try print_book(w, results);
    try print_ink(w, "odd", results, 0);
    try print_ink(w, "even", results, 1);
    try print_column(w, results);
    try w.print("cover {d} bytes; page work peak {d} KB; fonts kept peak {d} KB", .{
        results.cover_bytes, results.work_peak >> 10, results.fonts_peak >> 10,
    });
    try w.print("; letters kept peak {d} KB\n", .{results.letters_peak >> 10});
}
