//! PDFs made to break noface's PDF reading, run through what reads them on the device
//! with the memory it has there: the library's reading of a book's title and author at
//! every start (`info.about`), its objects alone (`Document.open_objects`), the book
//! opened as the reader opens it, every page's text read (`format.parse_open`), and its
//! first pages' text read and drawn at the device's size (`text.chars`, `render.draw`).
//! A file of any bytes must come out of each opened or refused, never crash or hang.
//!
//! Inputs are made by pdf_make.zig: whole PDFs of every part noface reads, written as
//! a file would be or broken on purpose, or the corpus's files, each then changed in a
//! few places. The run starts with the inputs that once crashed or hung noface
//! (pdf_regressions.zig), each kept so it never does again. The first input to run an
//! entry point out of its memory is saved too, to look at: a small file that needs
//! the whole of a region is how a bound left out shows.
const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const pdf_make = @import("pdf_make.zig");
const regressions = @import("pdf_regressions.zig");
const assert = std.debug.assert;

const pdf = struct {
    const document = core.pdf_document;
    const format = core.pdf_format;
    const info = core.pdf_info;
    const text = core.pdf_text;
    const render = core.pdf_render;
    const place = core.pdf_place;
};
const memory = core.memory;
const Document = pdf.document.Document;

/// The pages of an input drawn: each takes a screen's fill, and its first few reach
/// what the rest would.
const pages_drawn_max = 3;
/// The longest title and author the library keeps (library/index.zig).
const title_bytes_max = 256;

/// Each entry point an input is run through, by the memory it's run in.
const Entry = enum { about, objects, opened, page };

/// The PDF format of the fuzz tool (common.zig): its inputs and the memory they're run
/// in, reserved once and emptied for each, as the device's regions are.
pub const Format = struct {
    /// An open book's memory: its document, its objects read, its fonts kept.
    book: memory.Region,
    /// What a book's text is read in as it opens, page by page.
    scratch: memory.Region,
    /// What a page is drawn in.
    pages: memory.Region,
    /// What the library reads a book's title in.
    library: memory.Region,
    book_budget: memory.Budget,
    pages_budget: memory.Budget,
    library_budget: memory.Budget,
    raster: pdf.render.Raster,
    screen: []u8,
    /// A page's text as `text.chars` reads it, kept while the page is drawn.
    text_arena: std.heap.ArenaAllocator,
    /// The page drawn last, for a test to look at: where on the screen it is, and its
    /// characters as its text read them, in `text_arena`.
    drawn: ?Drawn = null,
    /// The decoders' budget the pages' pictures and glyphs are decoded in: every input
    /// gives back all it took, as a leak is a finding too.
    decoders: *memory.Budget,
    outcomes: std.EnumArray(Entry, Counts) = .initFill(.{}),
    /// Whether an input that ran each entry point out of memory was saved.
    saved: std.EnumSet(Entry) = .init(.{}),

    /// The regions reserved and the budgets on them, in place, as each budget points
    /// at its region.
    pub fn init(f: *Format, gpa: std.mem.Allocator) !void {
        const bytes = core.setup.region_bytes;
        const decoders = try core.setup.decoders();
        core.decoder_memory.use(decoders);
        const width: u32 = core.style.screen_width;
        const height: u32 = core.style.screen_height;
        f.* = .{
            .book = try .reserve("book", .bump, bytes.book),
            .scratch = try .reserve("scratch", .bump, bytes.scratch),
            .pages = try .reserve("pages", .bump, bytes.pages),
            .library = try .reserve("library scratch", .bump, bytes.library_scratch),
            .book_budget = undefined,
            .pages_budget = undefined,
            .library_budget = undefined,
            .raster = try .init(gpa, width, pdf.render.raster_rows),
            .screen = try gpa.alloc(u8, width * height),
            .text_arena = .init(gpa),
            .decoders = decoders,
        };
        f.book_budget = .{ .name = "book", .region = &f.book, .limit = bytes.book };
        f.pages_budget = .{ .name = "pages", .region = &f.pages, .limit = bytes.pages };
        f.library_budget = .{
            .name = "library scratch",
            .region = &f.library,
            .limit = bytes.library_scratch,
        };
        assert(f.screen.len == width * height);
        assert(f.book.empty());
    }

    /// An input: one of the corpus's files or one made whole, changed in a few places.
    pub fn make(
        f: *Format,
        alloc: std.mem.Allocator,
        random: *std.Random,
        corpus: []const []const u8,
    ) error{OutOfMemory}![]const u8 {
        assert(f.book.empty());
        assert(corpus.len <= std.math.maxInt(u32));
        const files = common.starting_files(corpus, &core.fuzz_corpus.pdfs);
        return pdf_make.input(alloc, random, files);
    }

    /// `input` through each of noface's entry points, each in its memory.
    pub fn check(f: *Format, input: []const u8) void {
        assert(f.book.empty());
        f.note(.about, about(f, input));
        f.note(.objects, objects(f, input));
        f.note(.opened, opened(f, input));
        assert(f.book.empty());
        assert(f.decoders.live == 0);
    }

    /// How entry point `entry` came out: the input saved the first time it ran out of
    /// memory.
    // Assertions: it counts, and saves an input, whatever the outcome.
    fn note(f: *Format, entry: Entry, outcome: Outcome) void {
        f.outcomes.getPtr(entry).counts.getPtr(outcome).* += 1;
        if (outcome != .out_of_memory or f.saved.contains(entry)) return;
        f.saved.insert(entry);
        var name: [32]u8 = undefined;
        // Room for every entry's name: one past it would only be saved under "memory"
        const why = std.fmt.bufPrint(&name, "memory-{t}", .{entry}) catch "memory";
        common.save_current(why);
    }

    // Assertions: it prints what was counted.
    fn print(f: *const Format) void {
        for (std.enums.values(Entry)) |entry| {
            const c = f.outcomes.get(entry).counts;
            std.debug.print("  {t:<8} read {d:>8}  refused {d:>8}  out of memory {d:>6}\n", .{
                entry, c.get(.read), c.get(.refused), c.get(.out_of_memory),
            });
        }
    }
};

/// How an entry point came out: read whole, refused by the file, out of the memory it
/// was given.
const Outcome = enum { read, refused, out_of_memory };

const Counts = struct { counts: std.EnumArray(Outcome, u64) = .initFill(0) };

/// The library's reading of the title and author, at every start.
fn about(f: *Format, input: []const u8) Outcome {
    assert(f.library.empty());
    defer f.library_budget.reset(.keep);
    const alloc = f.library_budget.allocator();
    const found = pdf.info.about(alloc, input, title_bytes_max) catch |err| {
        return switch (err) {
            error.OutOfMemory => .out_of_memory,
        };
    };
    if (found) |a| assert(a.title.len <= title_bytes_max);
    return if (found == null) .refused else .read;
}

/// The document's objects alone, as what it says of itself is read.
fn objects(f: *Format, input: []const u8) Outcome {
    assert(f.book.empty());
    defer f.book_budget.reset(.keep);
    if (!pdf.document.sniff(input)) return .refused;
    const alloc = f.book_budget.allocator();
    const doc = Document.open_objects(alloc, input, "") catch |err| return of_error(err);
    assert(doc.pages.len == 0);
    return .read;
}

/// The book opened as the reader opens it, then its first pages read and drawn.
fn opened(f: *Format, input: []const u8) Outcome {
    assert(f.book.empty());
    defer f.book_budget.reset(.keep);
    if (!pdf.format.sniff(input)) return .refused;
    const alloc = f.book_budget.allocator();
    var book = pdf.format.parse_open(alloc, &f.scratch, input, "") catch |err| {
        return of_error(err);
    };
    assert(f.scratch.empty());
    var fonts = pdf.render.Fonts.init(alloc, null) catch return .out_of_memory;
    const count = @min(book.doc.pages.len, pages_drawn_max);
    for (0..count) |index| f.note(.page, draw_page(f, &book.doc, &fonts, @intCast(index)));
    return .read;
}

/// Page `index`'s text read, then drawn on the device's screen as the reader draws it,
/// each in the page's memory, the characters collected as it's drawn checked against
/// its text's.
fn draw_page(f: *Format, doc: *Document, fonts: *pdf.render.Fonts, index: u32) Outcome {
    assert(index < doc.pages.len);
    const page = doc.pages[index];
    const read = pdf.text.chars(doc, f.pages_budget.allocator(), page) catch |err| {
        f.pages_budget.reset(.keep);
        return of_error(err);
    };
    // Kept past the page's memory, which the drawing has whole, as on the device
    _ = f.text_arena.reset(.retain_capacity);
    const chars = f.text_arena.allocator().dupe(pdf.text.Char, read) catch {
        return .out_of_memory;
    };
    f.pages_budget.reset(.keep);
    defer f.pages_budget.reset(.keep);
    const work = f.pages_budget.allocator();
    const screen = core.device.screen(core.device.target);
    const area = pdf.place.Area.of_screen(screen.width_px, screen.height_px);
    const device = pdf.place.placed(page, area);
    const held = pdf.place.clip(device, page, page, area) orelse return .read;
    const whole: core.page.Page = .{
        .buf = f.screen,
        .width = area.width,
        .height = area.height,
        .stride = area.width,
    };
    const target = pdf.place.target_of(whole, held, device);
    var collector: pdf.text.Collector = .{ .alloc = work };
    const into = target.page;
    const at = target.device;
    f.drawn = .{ .page = into, .chars = chars };
    pdf.render.draw_shown(doc, work, index, into, at, fonts, &f.raster, &collector) catch |err| {
        return of_error(err);
    };
    // The page's characters as it's drawn are its text's, to the bit (pdf/walk.zig)
    const drawn = std.mem.sliceAsBytes(collector.list.items);
    assert(std.mem.eql(u8, drawn, std.mem.sliceAsBytes(chars)));
    return .read;
}

/// What an entry point failing with `err` says of the input.
fn of_error(err: pdf.format.ParseError) Outcome {
    return switch (err) {
        error.Malformed, error.Unsupported, error.TooLarge, error.NeedsPassword => .refused,
        error.OutOfMemory => .out_of_memory,
    };
}

/// The PDF fuzzing run `run` asks for: the regressions, then its inputs.
pub fn fuzz(run: *const common.Run) common.Error!void {
    assert(run.input_ms_max > 0);
    var f: Format = undefined;
    f.init(std.heap.page_allocator) catch return error.OutOfMemory;
    assert(f.book.empty());
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const kept = try regressions.all(arena.allocator());
    try common.drive(run, Format, &f, kept);
    if (run.verbose) {
        const said = "fuzz pdf: {d} regressions and {d} inputs\n";
        std.debug.print(said, .{ kept.len, run.iterations });
        f.print();
    }
}

/// `input` alone through every entry point, as a run would: a saved one read again.
pub fn replay(input: []const u8) common.Error!void {
    var f: Format = undefined;
    f.init(std.heap.page_allocator) catch return error.OutOfMemory;
    f.check(input);
    f.print();
    assert(f.book.empty());
}

/// A page `draw_page` drew: where on the screen, and its characters.
const Drawn = struct { page: core.page.Page, chars: []const pdf.text.Char };

/// An input's first page as the reader shows it: how its drawing came out, its text as
/// it's drawn, the share of the page inked, and a row's share of it.
const FirstPage = struct { outcome: Outcome, text: []const u8, ink_share: f64, row_share: f64 };

/// `input` opened as a book and its first page drawn on a white screen, each with the
/// device's memory, as `opened` and `draw_page` do; its text made in `alloc`.
fn first_page(f: *Format, alloc: std.mem.Allocator, input: []const u8) !FirstPage {
    assert(f.book.empty());
    defer f.book_budget.reset(.keep);
    const book_alloc = f.book_budget.allocator();
    var book = try pdf.format.parse_open(book_alloc, &f.scratch, input, "");
    var fonts = try pdf.render.Fonts.init(book_alloc, null);
    @memset(f.screen, std.math.maxInt(u8));
    f.drawn = null;
    const outcome = draw_page(f, &book.doc, &fonts, 0);
    const drawn = f.drawn orelse
        return .{ .outcome = outcome, .text = "", .ink_share = 0, .row_share = 1 };
    const page = drawn.page;
    var ink: u64 = 0;
    for (0..page.height) |y| {
        for (page.buf[y * page.stride ..][0..page.width]) |gray| ink += 255 - gray;
    }
    const most: f64 = @floatFromInt(@as(u64, 255) * page.width * page.height);
    assert(@as(f64, @floatFromInt(ink)) <= most);
    return .{
        .outcome = outcome,
        .text = try pdf.text.page_text(alloc, drawn.chars),
        .ink_share = @as(f64, @floatFromInt(ink)) / most,
        .row_share = 1 / @as(f64, @floatFromInt(page.height)),
    };
}

test "a page once lost whole to one part of it is drawn and read, the rest of it whole" {
    // Each of these once failed its whole page, nothing drawn and no text read, for a
    // part of it that can't be read or is large, as `regressions.wholes` says: now the
    // part is passed over or bounded, and what the page draws after it is all there
    var f: Format = undefined;
    try f.init(std.heap.page_allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (regressions.wholes) |whole| {
        const seen = try first_page(&f, alloc, try whole.make(alloc));
        try std.testing.expectEqual(Outcome.read, seen.outcome);
        try std.testing.expect(std.mem.indexOf(u8, seen.text, whole.text) != null);
        try std.testing.expect(std.mem.indexOf(u8, seen.text, regressions.tail_text) != null);
        // The lower half's ink, but for its anti-aliased edge, a row at most
        try std.testing.expect(seen.ink_share >= regressions.tail_ink_share - seen.row_share);
    }
}

test "a short run of made PDFs and every regression: none crashes or hangs" {
    const run: common.Run = .{
        .io = std.testing.io,
        .format = "pdf",
        .iterations = 300,
        .seed = 0x706466,
        .corpus = &.{},
        .input_ms_max = 2000,
        .verbose = false,
    };
    try fuzz(&run);
}
