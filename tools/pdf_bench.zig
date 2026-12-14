//! Times each stage of opening and reading a PDF as noface does it, on this computer
//! or on the device: the file read, its document opened, every page's text read (what
//! the reader's open does before the first page shows, its ink with it), the book's
//! box found from that ink (or from sample pages drawn, for a book with little text),
//! then each page measured, drawn and its words found as the reader shows it, and the
//! library's cover. Then what the reader saves of it beside its state
//! (screens/reader/fixed_store.zig), saved and read back as a book opened again reads
//! it. Prints a table of milliseconds.
//!
//! A page asked to be broken down, counted from 1, is then shown again in a view of
//! its own: measured and drawn with its letters made afresh, drawn again with them all
//! kept, and drawn with them let go of but its fonts and pictures' files kept, each
//! timed with the letters it made, then its resources listed, each picture's samples'
//! size, packing and masks. Whether a page's time goes to its letters or the rest reads
//! from the difference.
//!
//! Usage: pdf_bench <file.pdf> [pages] [CJK face] [page broken down]
//! Built by `zig build pdf-bench`: zig-out/bin/pdf_bench_host for this computer and
//! zig-out/bin/pdf_bench for the device. Reads the book; writes only its saved file,
//! `saved_name` in the folder it's run in, and removes it after.
//!
//! A page is shown through the reader's own view (render/view.zig), in the reader's area
//! (screens/reader/pdf_place.zig): what's timed here is what the reader draws. Fonts
//! noface can't draw are drawn in its stand-in faces, the CJK one read from the file
//! given, else from where the reader finds it (beside the app on the device), as the
//! reader draws them; the library's cover leaves them out. A book's sample pages
//! measured for its box are timed with the box, not among the pages measured as
//! they're shown.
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
    const cover = core.pdf_cover;
    const store = core.pdf_store;
    const shown = core.pdf_shown;
    const place = core.pdf_place;
    const view = core.pdf_view;
};
const Document = pdf.document.Document;
const Matrix = core.pdf_matrix.Matrix;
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
/// The bytes of the file a page of memory holds: one read of each brings it all in.
const file_page_bytes = 4096;
/// The book's saved file, written and read back in the folder the bench is run in: never
/// beside the reader's own state. Made a whole path there (`main`), as a file is saved
/// beside itself and its folder synced (sys/file.zig `Beside`).
const saved_name = "pdf_bench.fixed";
/// The page left on, saved as shown, beside it, removed after as it is.
const shown_name = "pdf_bench.shown";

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

/// The reader's area for a page (render/view.zig `Area`).
const Area = pdf.view.Area;
const View = pdf.view.View;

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
    /// The book's box found again as it opens again, every page measured saved: no
    /// page drawn for it.
    samples_again_us: u64 = 0,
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
    /// The page left on, page 1, saved as shown (reader/shown_store.zig) as the reader
    /// stops, and put back from it as the book opens again, its words found, in a view
    /// opened afresh as the reader's is; and the file's size.
    shown_save_us: u64 = 0,
    shown_put_us: u64 = 0,
    shown_bytes: u64 = 0,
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

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 2 or args.len > 5) {
        std.debug.print("usage: pdf_bench <file.pdf> [pages] [CJK face] [page]\n", .{});
        std.process.exit(2);
    }
    assert(args.len >= 2);
    const asked: ?u32 = if (args.len >= 3) try std.fmt.parseInt(u32, args[2], 10) else null;
    const cjk_face = if (args.len >= 4) args[3].ptr else core.setup.stand_in_paths.cjk;
    const broken: ?u32 = if (args.len == 5) try std.fmt.parseInt(u32, args[4], 10) else null;
    // The symbols face where the device keeps it, beside the app
    const symbols_face = core.setup.stand_in_paths.symbols;
    const faces = core.setup.stand_in_faces(.{ .cjk = cjk_face, .symbols = symbols_face });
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
    const kept = book_memory.allocator();
    const here = try std.process.currentPathAlloc(init.io, gpa);
    const saved_path = try core.path.path_in_allocated(gpa, here, saved_name);
    const shown_path = try core.path.path_in_allocated(gpa, here, shown_name);
    const showing: Showing = .{ .ink = ink, .faces = faces, .shown_path = shown_path };
    const measured = try time_pages(&results, &pages, kept, data, asked, showing);
    time_cover(&results, data);
    try time_saved(&results, data, book, measured, saved_path);
    var buffer: [1 << 12]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    try print_results(&writer.interface, &results, args[1]);
    if (broken) |number| {
        if (number == 0 or number > results.pages) return error.NoSuchPage;
        try break_down(&writer.interface, &pages, data, ink, faces, number - 1);
    }
    try writer.interface.flush();
}

/// What page `index` is shown again for, in a view of its own: its letters made afresh,
/// all kept, and let go of while its fonts are kept.
const passes = [_][]const u8{
    "drawn, its letters new",
    "drawn again, letters kept",
    "drawn, letters let go of",
};

/// Page `index` shown in a view of its own, opened afresh, its work in `region`:
/// measured, then shown as `passes` says, each timed with the letters it made, then
/// what its resources hold.
fn break_down(
    w: *std.Io.Writer,
    region: *memory.Region,
    data: []const u8,
    ink: []const ?pdf.ink.Shape,
    faces: core.pdf_stand_in.Faces,
    index: u32,
) !void {
    assert(index < ink.len);
    assert(region.kind == .bump);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const limit = region.bytes.len;
    var budget: memory.Budget = .{ .name = "pdf page", .region = region, .limit = limit };
    budget.reset(.keep); // The pages shown before let go of
    const area = pdf.place.device_area();
    const page: Page = .{
        .buf = try alloc.alloc(u8, area.width * area.height),
        .width = area.width,
        .height = area.height,
        .stride = area.width,
    };
    const doc = try Document.open(alloc, data, "");
    var view = try View.open(
        alloc,
        core.decoder_memory.lent(),
        doc,
        faces,
        ink,
        null,
        area,
        &budget,
    );
    if (view.book == null) view.find_book(&budget);
    try w.print("\npage {d} broken down: ms, letters made\n", .{index + 1});
    const letters = &view.fonts.letters;
    var made = letters.map.count();
    var t0 = core.os.now_us();
    _ = view.measure(&budget, index);
    try print_pass(w, "measured, its letters new", t0, letters.map.count() - made);
    for (passes, 0..) |name, pass| {
        if (pass == passes.len - 1) letters.empty();
        made = letters.map.count();
        t0 = core.os.now_us();
        if (view.show(&budget, index, page).held == null) return error.NothingShown;
        try print_pass(w, name, t0, letters.map.count() - made);
    }
    try print_resources(w, &view.doc, view.doc.pages[index].resources);
}

/// A pass's line: its name, its time since `t0` and the letters it made.
fn print_pass(w: *std.Io.Writer, name: []const u8, t0: u64, made: u32) !void {
    assert(name.len > 0);
    const us = core.os.now_us() - t0;
    assert(us < std.math.maxInt(u64));
    try w.print("  {s:<28} {d:>8.1} {d:>6}\n", .{ name, ms(us), made });
}

/// The resources of a page.
const Resources = @FieldType(pdf.document.Page, "resources");

/// What `resources` holds, read from `doc`: each picture (`print_picture`), and how
/// many forms, shadings, patterns and fonts.
// Assertions: it reads the file's own dictionaries, outside data.
fn print_resources(w: *std.Io.Writer, doc: *Document, resources: Resources) !void {
    var forms: u32 = 0;
    if (try doc.dict_of(resources.get("XObject"))) |xobjects| {
        for (xobjects.entries) |entry| {
            const dict = try doc.dict_of(entry.value) orelse continue;
            const subtype = (dict.get("Subtype") orelse continue).as_name() orelse continue;
            if (std.mem.eql(u8, subtype, "Image")) {
                try print_picture(w, doc, entry.key, dict);
            } else forms += 1;
        }
    }
    try w.print("  forms {d}, shadings {d}, patterns {d}, fonts {d}\n", .{
        forms,
        try count_of(doc, resources, "Shading"),
        try count_of(doc, resources, "Pattern"),
        try count_of(doc, resources, "Font"),
    });
}

/// Picture `name`'s line, from its dictionary `dict` in `doc`: its samples' size and
/// depth, its colour space and first filter, and whether it's masked or a stencil.
// Assertions: it reads the file's own dictionaries, outside data.
fn print_picture(w: *std.Io.Writer, doc: *Document, name: []const u8, dict: Resources) !void {
    const width = (try doc.deref(dict.get("Width") orelse .null)).number() orelse 0;
    const height = (try doc.deref(dict.get("Height") orelse .null)).number() orelse 0;
    const depth = (try doc.deref(dict.get("BitsPerComponent") orelse .null)).number() orelse 0;
    const space = try doc.deref(dict.get("ColorSpace") orelse .null);
    const filter = try doc.deref(dict.get("Filter") orelse .null);
    const filter_name = switch (filter) {
        .array => |filters| if (filters.len > 0) filters[0].as_name() orelse "?" else "none",
        else => filter.as_name() orelse "none",
    };
    try w.print("  picture /{s}: {d}x{d}, {d} bits, {s}, {s}{s}{s}{s}\n", .{
        name,
        width,
        height,
        depth,
        space.as_name() orelse "array",
        filter_name,
        if (dict.get("SMask") != null) ", soft mask" else "",
        if (dict.get("Mask") != null) ", mask" else "",
        if (dict.get("ImageMask") != null) ", stencil" else "",
    });
}

/// How many entries the dictionary `resources` names under `key` holds, in `doc`.
fn count_of(doc: *Document, resources: Resources, key: []const u8) !u32 {
    assert(key.len > 0);
    const dict = try doc.dict_of(resources.get(key)) orelse return 0;
    assert(dict.entries.len <= std.math.maxInt(u32));
    return @intCast(dict.entries.len);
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
/// again: what's read back is checked against `book`, the parse's. `saved_path` is a
/// whole path, as the reader's are.
fn time_saved(
    results: *Results,
    data: []const u8,
    book: core.book.Book,
    measured: []const ?pdf.crop.Measured,
    saved_path: [:0]const u8,
) !void {
    assert(book.paragraphs.len == measured.len);
    assert(saved_path[0] == '/');
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const screen = core.device.screen(core.device.target);
    const on: pdf.store.Screen = .{ .width = screen.width_px, .height = screen.height_px };
    // No stand-in face is loaded, so none is drawn: its print is never read
    const no_face = 0;
    const k = pdf.store.key(core.formats.print(data, .pdf), on);
    var store: pdf.store.Store = .{ .path = saved_path, .key = k, .faces_print = no_face };
    defer _ = core.calls.unlink(saved_path); // Ignored: only the bench's folder is left fuller
    const none = try alloc.alloc(?pdf.crop.Measured, measured.len);
    @memset(none, null);
    const t0 = core.os.now_us();
    pdf.store.save(&store, alloc, book.paragraphs, book.page_ink, none, false);
    const t1 = core.os.now_us();
    pdf.store.save(&store, alloc, book.paragraphs, book.page_ink, measured, false);
    const t2 = core.os.now_us();
    var again: pdf.store.Store = .{ .path = saved_path, .key = k, .faces_print = no_face };
    const pages: u32 = @intCast(book.paragraphs.len);
    const back = pdf.store.load(&again, alloc, pages) orelse return error.NotSaved;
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
/// the book's view opened, its box found from `ink`, its pages' ink, or measured, then
/// each page shown as the reader shows it. Each page as measured, in `kept`.
fn time_pages(
    results: *Results,
    region: *memory.Region,
    kept: std.mem.Allocator,
    data: []const u8,
    asked: ?u32,
    showing: Showing,
) ![]const ?pdf.crop.Measured {
    const ink = showing.ink;
    const faces = showing.faces;
    assert(results.pages > 0);
    assert(ink.len == results.pages);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var doc = try Document.open(arena.allocator(), data, "");
    assert(region.empty());
    const limit = region.bytes.len;
    var budget: memory.Budget = .{ .name = "pdf page", .region = region, .limit = limit };
    budget.reset(.keep); // The pages shown before let go of
    const count = @min(asked orelse results.pages, results.pages);
    for (0..count) |i| {
        budget.reset(.keep);
        const t0 = core.os.now_us();
        const chars = pdf.text.chars(&doc, budget.allocator(), doc.pages[i]) catch &.{};
        _ = try pdf.text.page_text(budget.allocator(), chars);
        results.text.add(core.os.now_us() - t0, @intCast(i));
    }
    const area = pdf.place.device_area();
    // The screen's buffer, as the display's slot is: not the page budget's
    const screen = try arena.allocator().alloc(u8, area.width * area.height);
    const t0 = core.os.now_us();
    var view = try View.open(
        arena.allocator(),
        core.decoder_memory.lent(),
        doc,
        faces,
        ink,
        null,
        area,
        &budget,
    );
    results.book_from_text = view.book != null;
    if (view.book == null) view.find_book(&budget);
    results.book = view.book.?;
    results.samples_us = core.os.now_us() - t0;
    for (0..count) |i| try time_view(results, &view, &budget, screen, @intCast(i));
    results.work_peak = budget.peak;
    results.samples_again_us = try time_book_again(&view, &budget, arena.allocator(), showing);
    try time_shown(results, &view, &budget, arena.allocator(), showing);
    assert(results.view.count == count);
    return kept.dupe(?pdf.crop.Measured, view.measured);
}

/// The book's box found in a view opened afresh with every page `view` measured, as the
/// book opens again with its saved measures, in `budget` and `alloc`: its time.
fn time_book_again(
    view: *const View,
    budget: *memory.Budget,
    alloc: std.mem.Allocator,
    showing: Showing,
) !u64 {
    assert(view.book != null);
    const doc = try Document.open(alloc, view.doc.data, "");
    const area = view.area;
    var again = try View.open(
        alloc,
        core.decoder_memory.lent(),
        doc,
        showing.faces,
        showing.ink,
        view.measured,
        area,
        budget,
    );
    const t0 = core.os.now_us();
    if (again.book == null) again.find_book(budget);
    const took = core.os.now_us() - t0;
    assert(std.meta.eql(again.book.?, view.book.?));
    return took;
}

/// What the pages are shown with: their ink as their text lays it out, the stand-in
/// faces, and where the page left on is saved as shown.
const Showing = struct {
    ink: []const ?pdf.ink.Shape,
    faces: core.pdf_stand_in.Faces,
    shown_path: [:0]const u8,
};

/// Page 1 saved as shown from `view`, every page it showed measured, as the reader saves
/// the page it's left on, then put back from the file in a view opened afresh with those
/// measures, as the book opens again, and its words found, each timed, in `budget` and
/// `alloc`; the file removed after.
fn time_shown(
    results: *Results,
    view: *View,
    budget: *memory.Budget,
    alloc: std.mem.Allocator,
    showing: Showing,
) !void {
    assert(view.measured.len == results.pages);
    assert(showing.shown_path[0] == '/');
    const shown = pdf.shown;
    // Ignored: only the bench's folder is left fuller
    defer _ = core.calls.unlink(showing.shown_path);
    const area = view.area;
    const size: shown.Size = .{ .width = area.width, .height = area.height };
    var store: shown.Store = .{ .path = showing.shown_path, .key = 0 };
    const t0 = core.os.now_us();
    shown.save(&store, alloc, view, budget, 0, size);
    results.shown_save_us = core.os.now_us() - t0;
    if (store.held == null) return; // Not drawn whole: not saved, drawn as it opens
    results.shown_bytes = core.file.size_of(showing.shown_path);
    const page: Page = .{
        .buf = try alloc.alloc(u8, area.width * area.height),
        .width = area.width,
        .height = area.height,
        .stride = area.width,
    };
    const doc = try Document.open(alloc, view.doc.data, "");
    var again = try View.open(
        alloc,
        core.decoder_memory.lent(),
        doc,
        showing.faces,
        showing.ink,
        view.measured,
        area,
        budget,
    );
    var back: shown.Store = .{ .path = showing.shown_path, .key = 0 };
    const t1 = core.os.now_us();
    const saved = shown.load(&back, alloc) orelse return error.NotSaved;
    _ = shown.put(saved, &again, budget, 0, page) orelse return error.NotPut;
    const work = budget.allocator();
    const chars = try pdf.text.chars(&again.doc, work, again.doc.pages[0]);
    const found = try work.alloc(pdf.text.Word, words_max);
    std.mem.doNotOptimizeAway(pdf.text.words(chars, found));
    results.shown_put_us = core.os.now_us() - t1;
}

/// Page `index` shown as the reader shows it: measured (once, timed the one time it
/// is), cropped, drawn within what it may draw on, and its words found.
fn time_view(
    results: *Results,
    view: *View,
    budget: *memory.Budget,
    screen: []u8,
    index: u32,
) !void {
    assert(index < view.doc.pages.len);
    const area = view.area;
    assert(screen.len == area.width * area.height);
    const t0 = core.os.now_us();
    const unmeasured = view.measured[index] == null;
    _ = view.measure(budget, index);
    const measured_us = core.os.now_us() - t0;
    if (unmeasured) results.measure.add(measured_us, index);
    if (index == 0) results.first_measure_us = measured_us;
    const page: Page = .{
        .buf = screen,
        .width = area.width,
        .height = area.height,
        .stride = area.width,
    };
    const t1 = core.os.now_us();
    const showing = view.show(budget, index, page);
    const t2 = core.os.now_us();
    const p = view.doc.pages[index];
    place_column(results, index, p, showing.device, area);
    if (showing.held == null) return error.NothingShown;
    results.fonts_peak = @max(results.fonts_peak, view.fonts.used());
    results.letters_peak = @max(results.letters_peak, view.fonts.letters.used());
    const drawn = showing.drawn.? catch |err| drawn: {
        std.debug.print("page {d} not drawn whole: {s}\n", .{ index + 1, @errorName(err) });
        break :drawn null;
    };
    const work = budget.allocator();
    const chars = drawn orelse try pdf.text.chars(&view.doc, work, p);
    const found = try work.alloc(pdf.text.Word, words_max);
    std.mem.doNotOptimizeAway(pdf.text.words(chars, found));
    const t3 = core.os.now_us();
    results.draw.add(t2 - t1, index);
    results.words.add(t3 - t2, index);
    results.view.add(t3 - t0, index);
    if (index == 0) results.first_page_us = t3 - t0;
    note_slow(results, index, t3 - t0);
    const ink = try ink_columns(page) orelse return; // A blank page: no ink to stand off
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
    if (p.rotate != .none) return;
    const side = results.book.sides[index % 2];
    const x0 = p.crop.x0;
    const w = p.crop.width();
    const left = device.apply(x0 + side.left * w, 0)[0];
    const right = device.apply(x0 + (1 - side.right) * w, 0)[0];
    results.column.left[index] = left;
    results.column.right[index] = @as(f32, @floatFromInt(area.width)) - right;
    results.column.scale[index] = @abs(device.a);
}

/// The median of `values` of pages of parity `parity` (or all, for null), NaN left out
/// as the crop leaves out a page unmeasured (`crop.measured_of`), gathered and sorted in
/// `buffer`; NaN for none.
fn median_of(values: []const f32, parity: ?u32, buffer: []f32) f32 {
    assert(buffer.len >= values.len);
    const copied = buffer[0..values.len];
    @memcpy(copied, values);
    const measured = pdf.crop.measured_of(copied, parity);
    if (measured.len == 0) return std.math.nan(f32);
    return pdf.crop.median(measured);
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

/// The first and one past the last column of `page` with any ink, specks and all, as the
/// crop counts it (render/crop.zig `count_columns`, model/page_ink.zig `any_ink`),
/// counted outside the page's memory, whose peak is what the page itself takes: null
/// for none.
fn ink_columns(page: Page) error{OutOfMemory}!?[2]u32 {
    assert(page.holds_rows());
    assert(page.width > 0);
    const counts = try std.heap.page_allocator.alloc(u32, page.width);
    defer std.heap.page_allocator.free(counts);
    @memset(counts, 0);
    for (0..page.height) |y| {
        pdf.crop.count_columns(page.buf[y * page.stride ..][0..page.width], counts);
    }
    const inked = pdf.ink.any_ink(counts) orelse return null;
    assert(inked[1] <= page.width);
    return inked;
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

/// The library's cover drawn and written as a PNG, as its build does the first time it
/// finds the book.
fn time_cover(results: *Results, data: []const u8) void {
    assert(data.len > 0);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const width: u32 = core.style.cover.hero_width;
    const height: u32 = core.style.cover.hero_height;
    const t0 = core.os.now_us();
    // In the screen's decoders: what the cover's own lend is as large
    const decoders = core.decoder_memory.lent();
    const png = pdf.cover.first_page(arena.allocator(), decoders, data, width, height);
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
    const area = pdf.place.device_area();
    const small = area.measured();
    try w.print("pdf_bench {s}\n", .{path});
    try w.print("{d} pages, {d} KB, area {d}x{d}, measured at {d}x{d}\n\n", .{
        results.pages, results.bytes >> 10, area.width, area.height, small.width, small.height,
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

/// Opening again with page 1 left on and saved as shown: `again`, what's read before the
/// view draws, then its margins and page 1 put back with its words; and the saved page.
fn print_shown(w: *std.Io.Writer, results: *const Results, again: u64) !void {
    assert(results.pages > 0);
    if (results.shown_bytes == 0) return w.print("page 1 not drawn whole: not saved shown\n", .{});
    assert(results.shown_put_us > 0);
    try w.print("open again, page 1 saved shown: as above, page 1 put back {d:.1}", .{
        ms(results.shown_put_us),
    });
    try w.print(" = {d:.1} ms; saved shown {d} bytes, written {d:.1} ms\n", .{
        ms(again + results.samples_again_us + results.shown_put_us),
        results.shown_bytes,
        ms(results.shown_save_us),
    });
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
        ms(results.samples_again_us),
        ms(first_saved),
        ms(again + results.samples_again_us + first_saved),
    });
    try print_shown(w, results, again);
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
