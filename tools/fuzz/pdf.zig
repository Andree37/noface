//! PDFs made to break noface's PDF reading, run through what reads them on the device
//! with the memory it has there: the library's reading of a book's title and author at
//! every start (`info.about`), its objects alone (`Document.open_objects`), the book
//! opened as the reader opens it, every page's text read (`format.parse_open`), and its
//! first pages' text read, then shown as the reader shows them, measured, cropped and
//! drawn on the device's screen (`text.chars`, render/view.zig `View.show`).
//! A file of any bytes must come out of each opened or refused, never crash or hang.
//!
//! Inputs are made by pdf_make.zig: whole PDFs of every part noface reads, written as
//! a file would be or broken on purpose, or the corpus's files, each then changed in a
//! few places. The run starts with the inputs that once crashed or hung noface
//! (pdf_regressions.zig), each kept so it never does again. The first input to run an
//! entry point out of its memory is saved too, to look at: a small file that needs
//! the whole of a region is how a bound left out shows.
//!
//! The pictures only a PDF holds (ccitt.zig, jbig2.zig) are decoded straight and then
//! drawn through the same entry points, as `DrawnFormat`s.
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
    const place = core.pdf_place;
    const view = core.pdf_view;
};
const memory = core.memory;
const Document = pdf.document.Document;

/// The pages of an input drawn: each takes a screen's fill, and its first few reach
/// what the rest would.
const pages_drawn_max = 3;
/// The longest one input may take, in processor time, as a hang detector's limit: a
/// fixed allowance for the whole input, its library reading, its objects, its opening
/// with every page's text read, and up to `pages_drawn_max` pages read and drawn, of
/// `pages_drawn_max` times the device's page time (common.zig `page_ms`), whatever
/// it draws. It isn't the device's time for each page shown.
pub const input_ms_max = pages_drawn_max * common.page_ms;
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
    screen: []u8,
    /// A page's text as `text.chars` reads it, kept while the page is drawn.
    text_arena: std.heap.ArenaAllocator,
    /// The page drawn last, for a test to look at: where on the screen it was held to,
    /// and its characters as its text read them, in `text_arena`.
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

/// What a format drawn through `Format` makes of an input: how it came out, and the PDF
/// it's drawn as (pdf_make.zig `picture_page`), when there's one.
pub const Checked = struct { outcome: common.Outcome, pdf: ?[]const u8 };

/// A format whose inputs are decoded straight in the fuzzer's `Memory`, which each must
/// leave as it found it, then drawn as a PDF's picture through `Format`, in the device's
/// memory, their outcome tallied. `Kind` declares its `name` and:
///   made(alloc, random, corpus) error{OutOfMemory}![]const u8: an input;
///   checked(gpa, alloc, input) !Checked: the input decoded in `gpa` and checked, and the
///     PDF it's drawn as made in `alloc`, emptied for each; an error only for the
///     check's own memory running out, never the input's.
/// The CCITT and JBIG2 fuzzers are one.
pub fn DrawnFormat(comptime Kind: type) type {
    comptime assert(Kind.name.len > 0);
    comptime assert(@hasDecl(Kind, "made"));
    comptime assert(@hasDecl(Kind, "checked"));
    return struct {
        memory: common.Memory,
        pdf: Format,
        /// The PDF an input is drawn as, made again for each.
        made: std.heap.ArenaAllocator,
        tally: common.Tally = .{},

        const Self = @This();

        pub fn init(f: *Self) !void {
            const page_allocator = std.heap.page_allocator;
            f.* = .{ .memory = undefined, .pdf = undefined, .made = .init(page_allocator) };
            try f.memory.init();
            try f.pdf.init(page_allocator);
            assert(f.memory.decoders == f.pdf.decoders);
            assert(f.tally.counts.get(.read) == 0);
        }

        pub fn deinit(f: *Self) void {
            f.made.deinit();
            f.memory.deinit();
        }

        pub fn make(
            f: *Self,
            alloc: std.mem.Allocator,
            random: *std.Random,
            corpus: []const []const u8,
        ) error{OutOfMemory}![]const u8 {
            assert(f.memory.decoders.live == 0);
            assert(corpus.len <= std.math.maxInt(u32));
            return Kind.made(alloc, random, corpus);
        }

        pub fn check(f: *Self, input: []const u8) void {
            assert(input.len <= std.math.maxInt(u32));
            f.memory.begin();
            defer f.memory.end();
            _ = f.made.reset(.retain_capacity);
            const drawn = Kind.checked(f.memory.gpa(), f.made.allocator(), input) catch |err| {
                std.debug.panic("fuzz {s}: {t}", .{ Kind.name, err });
            };
            if (drawn.pdf) |file| f.pdf.check(file);
            f.tally.note(drawn.outcome);
            assert(f.pdf.book.empty());
        }
    };
}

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

/// The book opened as the reader opens it, its view opened as the reader's is, then its
/// first pages read and shown.
fn opened(f: *Format, input: []const u8) Outcome {
    assert(f.book.empty());
    defer f.book_budget.reset(.keep);
    if (!pdf.format.sniff(input)) return .refused;
    const alloc = f.book_budget.allocator();
    var view = open_view(f, alloc, input) catch |err| return of_error(err);
    const count = @min(view.doc.pages.len, pages_drawn_max);
    for (0..count) |index| f.note(.page, draw_page(f, &view, @intCast(index)));
    return .read;
}

/// `input` parsed as the reader parses a book, in `alloc`, and its view opened there,
/// in the device's area, with no stand-in face.
fn open_view(f: *Format, alloc: std.mem.Allocator, input: []const u8) !pdf.view.View {
    assert(f.book.empty());
    const opened_book = try pdf.format.parse_open(alloc, &f.scratch, input, "");
    assert(f.scratch.empty());
    const area = pdf.place.device_area();
    const ink = opened_book.book.page_ink;
    return pdf.view.View.open(
        alloc,
        core.decoder_memory.lent(),
        opened_book.doc,
        .{},
        ink,
        null,
        area,
        &f.pages_budget,
    );
}

/// Page `index`'s text read, then shown on the device's screen as the reader shows it,
/// each in the page's memory, the characters collected as it's drawn checked against
/// its text's.
fn draw_page(f: *Format, view: *pdf.view.View, index: u32) Outcome {
    assert(index < view.doc.pages.len);
    const page = view.doc.pages[index];
    const read = pdf.text.chars(&view.doc, f.pages_budget.allocator(), page) catch |err| {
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
    const whole: core.page.Page = .{
        .buf = f.screen,
        .width = view.area.width,
        .height = view.area.height,
        .stride = view.area.width,
    };
    const showing = view.show(&f.pages_budget, index, whole);
    const held = showing.held orelse return .read;
    f.drawn = .{ .held = held, .chars = chars };
    const drawn = showing.drawn.? catch |err| return of_error(err);
    // The page's characters as it's drawn are the first of its text's, to the bit, all
    // of them but where the drawing's work ran out first (pdf/walk.zig)
    assert(drawn.len <= chars.len);
    const read_first = std.mem.sliceAsBytes(chars[0..drawn.len]);
    assert(std.mem.eql(u8, std.mem.sliceAsBytes(drawn), read_first));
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

/// A page `draw_page` drew: what of the screen it was held to, and its characters.
const Drawn = struct { held: pdf.view.Held, chars: []const pdf.text.Char };

/// An input's first page as the reader shows it: how its drawing came out, its text as
/// it's drawn, the share of the page inked, and a row's share of it.
const FirstPage = struct { outcome: Outcome, text: []const u8, ink_share: f64, row_share: f64 };

/// `input` opened as a book and its first page shown, each with the device's memory,
/// as `opened` and `draw_page` do; its text made in `alloc`, its ink that of what of
/// the screen it was held to.
fn first_page(f: *Format, alloc: std.mem.Allocator, input: []const u8) !FirstPage {
    assert(f.book.empty());
    defer f.book_budget.reset(.keep);
    var view = try open_view(f, f.book_budget.allocator(), input);
    f.drawn = null;
    const outcome = draw_page(f, &view, 0);
    const drawn = f.drawn orelse
        return .{ .outcome = outcome, .text = "", .ink_share = 0, .row_share = 1 };
    const held = drawn.held;
    const stride = view.area.width;
    var ink: u64 = 0;
    for (held.y0..held.y1) |y| {
        for (f.screen[y * stride ..][held.x0..held.x1]) |gray| ink += 255 - gray;
    }
    const width = held.x1 - held.x0;
    const height = held.y1 - held.y0;
    const most: f64 = @floatFromInt(@as(u64, 255) * width * height);
    assert(@as(f64, @floatFromInt(ink)) <= most);
    return .{
        .outcome = outcome,
        .text = try pdf.text.page_text(alloc, drawn.chars),
        .ink_share = @as(f64, @floatFromInt(ink)) / most,
        .row_share = 1 / @as(f64, @floatFromInt(height)),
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

test "a page once lost whole to a part longer than its time is read as far as its time goes" {
    // Each of these once failed its whole page for a part too large for its memory, as
    // `regressions.past_time` says: now the page is read, and its walk ends at the
    // page's time, inside that part, so what's after it isn't reached
    var f: Format = undefined;
    try f.init(std.heap.page_allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (regressions.past_time) |make| {
        const seen = try first_page(&f, alloc, try make(alloc));
        try std.testing.expectEqual(Outcome.read, seen.outcome);
        try std.testing.expect(std.mem.indexOf(u8, seen.text, regressions.tail_text) == null);
    }
}

test "a short run of made PDFs and every regression: none crashes or hangs" {
    const run: common.Run = .{
        .io = std.testing.io,
        .format = "pdf",
        .iterations = 300,
        .seed = 0x706466,
        .corpus = &.{},
        .input_ms_max = input_ms_max,
        .verbose = false,
    };
    try fuzz(&run);
}
