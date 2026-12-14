//! Opening a book: its text and contents parsed from its file, its pages (saved,
//! laid out a little from the reader's place, or all at once), the page it opens at,
//! and what's kept with it (its words counted for time left, its highlights and
//! bookmarks). The reader (screens/reader.zig) puts what's found here into its session.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.book_open);
const app = @import("../../app.zig");
const decoder_memory = @import("../../gfx/decoder_memory.zig");
const book_model = @import("../../model/book.zig");
const catalog = @import("../../model/catalog.zig");
const formats = @import("../../formats.zig");
const hyphen = @import("../../layout/hyphen.zig");
const state = @import("../../sys/state.zig");
const file = @import("../../sys/file.zig");
const page_store = @import("page_store.zig");
const fixed_store = @import("fixed_store.zig");
const shown_store = @import("shown_store.zig");
const crop = @import("../../render/crop.zig");
const note_store = @import("note_store.zig");
const paginate = @import("paginate.zig");
const sess = @import("session.zig");
const pagination = @import("pagination.zig");
const render_view = @import("../../render/view.zig");
const pdf_place = @import("pdf_place.zig");
const page_ink = @import("../../model/page_ink.zig");
const Words = @import("words.zig").Words;
const hl = @import("highlight.zig");
const outside_model = @import("../../model/place.zig");
const pdf_document = @import("../../pdf/document.zig");
const pdf_format = @import("../../pdf/format.zig");

/// A book's text and contents and its language, as far as its text tells; its file as
/// formats.zig `print` tells it apart, what its saved breaks and words are kept under;
/// and what only a book of its kind has as it's parsed.
pub const Parsed = struct {
    book: book_model.Book,
    print: u64,
    lang: ?hyphen.Lang,
    kind: Kind,

    pub const Kind = union(enum) { flowing, fixed: Fixed };

    /// A book laid out by its file: where what it was read to hold is saved (null for
    /// one opened with a password, never saved), its pages as saved measured (null when
    /// nothing is), the document its pages are drawn through, and its pages' ink as
    /// their text lays it out, a page's each.
    pub const Fixed = struct {
        store: ?fixed_store.Store,
        /// Where its page left on is saved as shown, and that page as saved, if any
        /// (shown_store.zig): null for one opened with a password, never saved.
        shown_at: ?shown_store.Store,
        shown: ?shown_store.Shown,
        measured: ?[]const ?crop.Measured,
        document: pdf_document.Document,
        ink: []const ?page_ink.Shape,
    };
};

/// The book's text and contents, from its file, or for a book laid out by its file
/// (a PDF), as saved beside its state `state_path` when it was last read on this
/// screen, so its pages aren't read again.
pub fn parse(
    a: *app.App,
    alloc: std.mem.Allocator,
    data: []const u8,
    password: []const u8,
    state_path: []const u8,
) !Parsed {
    // By what its bytes say it is, whatever its name, worked out once
    const kind = formats.kind(data) orelse return error.UnknownFormat;
    const book_print = formats.print(data, kind);
    const saved_at: Saved = .{ .state_path = state_path, .print = book_print };
    const read = if (kind.fixed_layout())
        try read_fixed(a, alloc, data, kind, password, saved_at)
    else
        try read_flowing(a, alloc, data, kind);
    const book = read.book;
    assert(book.fixed_layout == kind.fixed_layout());
    switch (read.kind) {
        .flowing => assert(!book.fixed_layout),
        // As `View.open` asks
        .fixed => |fixed| assert(fixed.document.pages.len == book.paragraphs.len),
    }
    // Positions are u32: a book's paragraphs fit its memory budget, far below that
    assert(book.paragraphs.len <= std.math.maxInt(u32));
    // Both parsers point the contents inside the book, as Go To relies on
    for (book.chapters) |chapter| assert(chapter.para < book.paragraphs.len);
    book_model.plain_body(book.paragraphs);
    const lang = hyphen.detect(book.paragraphs);
    log.info("language {s}", .{if (lang) |l| @tagName(l) else "unknown"});
    return .{ .book = book, .print = book_print, .lang = lang, .kind = read.kind };
}

/// Where a book's reading is saved: beside its state, under its file's print.
const Saved = struct { state_path: []const u8, print: u64 };

/// A book as read from its file or as saved, and what only its kind has.
const Read = struct { book: book_model.Book, kind: Parsed.Kind };

/// A book noface lays out, read from its file.
fn read_flowing(a: *app.App, alloc: std.mem.Allocator, data: []const u8, kind: formats.Kind) !Read {
    assert(!kind.fixed_layout());
    assert(data.len > 0);
    return switch (try formats.open(alloc, &a.regions.scratch, data, kind, "")) {
        .flowing => |book| .{ .book = book, .kind = .flowing },
        .fixed => unreachable, // A kind not laid out by its file opens flowing
    };
}

/// A book laid out by its file, with `password` if it's locked: as saved beside its
/// state when that's of this file and screen, else read from its file, through the
/// document its pages are then drawn with.
fn read_fixed(
    a: *app.App,
    alloc: std.mem.Allocator,
    data: []const u8,
    kind: formats.Kind,
    password: []const u8,
    book: Saved,
) !Read {
    assert(kind.fixed_layout());
    const screen: fixed_store.Screen = .{
        .width = a.display.screen.width,
        .height = a.display.screen.height,
    };
    const state_path = book.state_path;
    const faces = &a.stand_in;
    var store = try fixed_store.store_at(alloc, state_path, book.print, screen, password, faces);
    var shown_at: ?shown_store.Store = null;
    if (store) |*saved_at| shown_at = try shown_store.store_at(alloc, state_path, saved_at);
    // Opened once, in the book's memory, its pages drawn through it however its text is
    // found: as saved, or read from it now
    const doc = try pdf_document.Document.open(alloc, data, password);
    const pages: u32 = @intCast(doc.pages.len);
    if (store) |*saved_at| {
        // A saved file of another count of pages is read as none, nothing made of it
        if (fixed_store.load(saved_at, alloc, pages)) |saved| {
            assert(saved.book.paragraphs.len == pages);
            log.info("open: pages read as saved", .{});
            // Its page left on as shown, with the measures it was shown by alone
            const shown = if (shown_at) |*at| shown_store.load(at, alloc) else null;
            return .{ .book = saved.book, .kind = .{ .fixed = .{
                .store = store,
                .shown_at = shown_at,
                .shown = shown,
                .measured = saved.measured,
                .document = doc,
                .ink = saved.book.page_ink,
            } } };
        }
    }
    const opened = try pdf_format.parse_document(alloc, &a.regions.scratch, doc);
    assert(opened.book.paragraphs.len == pages);
    return .{
        .book = opened.book,
        .kind = .{
            .fixed = .{
                .store = store,
                .shown_at = shown_at,
                .shown = null, // Drawn as it's shown: none saved with its measures
                .measured = null, // None saved: each is measured as it's first drawn
                .document = opened.doc,
                .ink = opened.book.page_ink,
            },
        },
    };
}

/// Where a book's pages came from as it opened: a book laid out by its file has its
/// file's own.
pub const PagesSource = enum { @"saved pages", @"first pages", @"laid out", @"its own pages" };

/// A book's pages and words as it opens, and the page to open it at.
pub const Opened = struct {
    paging: pagination.Pagination,
    words: Words, // Read back with saved pages, else counted
    start: u32,
    seconds_read: u64,
    source: PagesSource,
    back: ?book_model.Pos, // The Back button's place, as the book was closed
    back_turns: u32,
    place: file.Kept, // The place's file, as read: never saved over if unreadable
    /// The place as read, renumbered as the book is now: what each save changes.
    saved: state.State,
    /// Whether the book opens at its page's top, so the page is read from there: not
    /// at a place partway down it, nor at a page found by the device's percent.
    at_top: bool,
    /// A later place another device read the book to, asked about as it opens.
    offer: ?outside_model.Outside,
};

/// The pages, by the book's `kind`: for a book noface lays out, saved ones, or a first
/// few laid out from the reader's place (the rest follow in idle moments), or all of
/// them at once; for a book laid out by its file, its file's own. The words: saved
/// with the pages, else counted.
pub fn find_pages(
    a: *app.App,
    alloc: std.mem.Allocator,
    entry: *const catalog.Entry,
    book_text: paginate.Text,
    kind: Parsed.Kind,
    options: Options,
) !Opened {
    assert(options.progress.* == null);
    const paragraphs = book_text.paragraphs;
    assert(paragraphs.len > 0); // Parsing refuses a book without any
    // The place's file, its path in the book's memory, as long as the book is open; read
    // once, here: whether it can be saved over is decided as the book opens
    const own = state.open_own(try alloc.dupeSentinel(u8, options.state_path, 0), options.adopted);
    const saved = renumbered(own.saved, paragraphs);
    const went = outside_place(saved, paragraphs, options.outside);
    // The catalog's percent is a page's width at best: only when the device kept no
    // exact place for the book
    const exact = options.outside == .found;
    const from_device = !exact and state.prefer_outside(saved, entry.device_last);
    const found = switch (kind) {
        .flowing => try flowing_pages(a, alloc, book_text, options, .{
            .open_at = went.open_at,
            .from_device = from_device,
        }),
        .fixed => |fixed| try fixed_pages(a, alloc, paragraphs, fixed),
    };
    const pages = found.paging.pages;
    // A first open is laid out only from the reader's own place, never stock's
    const from: StartFrom = if (found.source == .@"first pages")
        .first_laid_out
    else if (from_device) .device_percent else .saved_place;
    const start = start_page(pages, paragraphs, entry, &went.open_at, from);
    assert(start < pages.len);
    // Read elsewhere since: the place is elsewhere, and so is Back's
    var back: ?book_model.Pos = null;
    if (saved.back_para) |para| {
        if (!from_device and !went.moved) back = place_in(paragraphs, para, saved.back_byte);
    }
    return .{
        .paging = found.paging,
        .words = found.words,
        .start = start,
        .seconds_read = saved.seconds,
        .source = found.source,
        .back = back,
        .back_turns = saved.back_turns,
        .place = own.kept,
        .saved = saved,
        .at_top = start == 0 or opens_at_top(pages[start], paragraphs, &went.open_at, from),
        .offer = went.offer,
    };
}

/// What opening a book needs to find its pages and place.
pub const Options = struct {
    book_print: u64, // The book's file as formats.zig `print` tells it apart
    state_path: [:0]const u8,
    adopted: state.Adopted, // Which of 0.2.0's files are settled: the place's or not
    /// Where a first open's layout is kept while it runs, the reader's.
    progress: *?paginate.Progressive,
    /// What the device keeps of the book's place outside noface.
    outside: outside_model.Answer,
};

/// A book's pages as found, its words, and where they came from.
const Found = struct { paging: pagination.Pagination, words: Words, source: PagesSource };

/// A book noface lays out: its saved pages, a first few laid out from `place.open_at`,
/// the reader's place, or all of them at once, as `find_pages` says.
fn flowing_pages(
    a: *app.App,
    alloc: std.mem.Allocator,
    book_text: paginate.Text,
    options: Options,
    place: struct { open_at: state.State, from_device: bool },
) !Found {
    const paragraphs = book_text.paragraphs;
    assert(paragraphs.len > 0);
    var pages_buffer: [file.own_path_bytes_max]u8 = undefined;
    const pages_name = try page_store.path_for(&pages_buffer, options.state_path);
    const pages_path = try alloc.dupeSentinel(u8, pages_name, 0);
    const pages_key = page_store.key(a, options.book_print, book_text);
    const book = page_store.book_key(options.book_print);
    const stored = page_store.load(alloc, pages_path, book, pages_key, paragraphs);
    const stored_pages = if (stored) |s| s.pages else null;
    const words = if (stored) |s| s.words else try Words.count(alloc, paragraphs);
    assert(words.before.len == paragraphs.len + 1);
    // Without saved breaks, lay out a little from the reader's place and show it at
    // once; the rest follows in idle moments. Stock's place is a percent of the
    // pages, so that one needs them all first.
    if (stored_pages == null and !place.from_device) {
        options.progress.* = try progressive(a, alloc, book_text, place.open_at);
    }
    const print = options.book_print;
    var flowing: pagination.Flowing = .{ .pages_path = pages_path, .book_print = print };
    var pages: []const book_model.Pos = &.{};
    var source: PagesSource = .@"laid out";
    if (options.progress.*) |*p| {
        pages = p.pages();
        source = .@"first pages";
        flowing.progress = p;
    } else if (stored_pages) |saved_pages| {
        pages = saved_pages;
        source = .@"saved pages";
        // Used again: kept over those used longer ago, unless they're the latest already
        if (!stored.?.latest) flowing.unsaved = .{ .key = pages_key, .breaks = .reused };
    } else {
        pages = try paginate.book(a, alloc, book_text);
        // Laid out whole as it opened: saved once the reader stops
        flowing.unsaved = .{ .key = pages_key, .breaks = .{ .laid_out = pages } };
    }
    // Saved pages are never none, and a book with paragraphs lays out a page at least
    assert(pages.len > 0);
    return .{
        .paging = .{ .pages = pages, .kind = .{ .flowing = flowing } },
        .words = words,
        .source = source,
    };
}

/// A book laid out by its file: a page for each paragraph, each its PDF page, drawn
/// through a view of its document opened in the book's memory; its words counted.
fn fixed_pages(
    a: *app.App,
    alloc: std.mem.Allocator,
    paragraphs: []const book_model.Paragraph,
    fixed: Parsed.Fixed,
) !Found {
    assert(paragraphs.len > 0); // Parsing refuses a book without any
    assert(fixed.document.pages.len == paragraphs.len);
    if (fixed.measured) |saved| assert(saved.len == paragraphs.len);
    assert(fixed.ink.len == paragraphs.len);
    const pages = try alloc.alloc(book_model.Pos, paragraphs.len);
    for (pages, 0..) |*page, i| page.* = .{ .para = @intCast(i), .byte = 0 };
    const view = try alloc.create(render_view.View);
    const budget = &a.regions.pages_budget;
    const area = pdf_place.area(a.display.screen.width, a.display.screen.height);
    const measured = fixed.measured;
    const faces = a.stand_in;
    const decoders = decoder_memory.lent(); // Shown on the screen's thread
    const doc = fixed.document;
    view.* = try .open(alloc, decoders, doc, faces, fixed.ink, measured, area, budget);
    const paging: pagination.Pagination = .{ .pages = pages, .kind = .{ .fixed = .{
        .view = view,
        .store = fixed.store,
        .ink = fixed.ink,
        .shown_at = fixed.shown_at,
        .shown = fixed.shown,
    } } };
    return .{
        .paging = paging,
        .words = try Words.count(alloc, paragraphs),
        .source = .@"its own pages",
    };
}

/// Where a book opens when a place kept outside noface is later than its own: one the
/// device's own reader made is taken at once, exactly; one made on another device is
/// only offered, the reader asked as the book opens, as the stock reader asks.
const Went = struct { open_at: state.State, moved: bool, offer: ?outside_model.Outside };

fn outside_place(
    saved: state.State,
    paragraphs: []const book_model.Paragraph,
    answer: outside_model.Answer,
) Went {
    assert(paragraphs.len > 0);
    const stay: Went = .{ .open_at = saved, .moved = false, .offer = null };
    const o = switch (answer) {
        .found => |o| o,
        .none, .unknown => return stay,
    };
    assert(o.at.para < paragraphs.len);
    if (!state.prefer_outside(saved, o.when_s)) return stay;
    return switch (o.from) {
        .this_device => .{
            .open_at = at_place(saved, paragraphs, o.at),
            .moved = true,
            .offer = null,
        },
        .elsewhere => .{ .open_at = saved, .moved = false, .offer = o },
    };
}

/// `saved` with its place moved to `at`, numbered as the place file numbers it.
fn at_place(
    saved: state.State,
    paragraphs: []const book_model.Paragraph,
    at: book_model.Pos,
) state.State {
    assert(at.para < paragraphs.len);
    assert(at.byte <= paragraphs[at.para].text.len);
    var moved = saved;
    moved.para = book_model.text_index(paragraphs, at.para);
    moved.byte = at.byte;
    return moved;
}

/// `saved`'s places numbered as the book is now: those 0.2.0 saved, which numbered
/// without the chapters and pictures it couldn't find, mapped past them.
fn renumbered(saved: state.State, paragraphs: []const book_model.Paragraph) state.State {
    if (saved.numbering != state.numbering_0_2) return saved;
    if (!book_model.numbered_otherwise_by_0_2(paragraphs)) return saved; // Read the same
    var now = saved;
    now.para = book_model.text_index_from_0_2(paragraphs, saved.para);
    if (saved.back_para) |p| now.back_para = book_model.text_index_from_0_2(paragraphs, p);
    now.numbering = state.numbering_now;
    assert(now.para >= saved.para); // Paragraphs only come in before it, never go
    return now;
}

/// A first open's layout, from the reader's saved place, or null when nothing is
/// laid out from there and the whole book is to be laid out instead.
fn progressive(
    a: *app.App,
    alloc: std.mem.Allocator,
    book_text: paginate.Text,
    saved: state.State,
) !?paginate.Progressive {
    const paragraphs = book_text.paragraphs;
    // One outside the book starts it from the beginning
    const place = place_in(paragraphs, saved.para, saved.byte) orelse book_model.Pos{};
    assert(place.para <= paragraphs.len);
    // Nothing from there on: null, and it's all laid out instead
    const progress = try paginate.Progressive.start(a, alloc, book_text, place) orelse return null;
    assert(std.meta.eql(progress.pages()[0], place));
    return progress;
}

/// A place saved in a file, by its paragraph's text index, in the book: null for one
/// outside it, as the file may be from another edition or damaged.
fn place_in(paragraphs: []const book_model.Paragraph, text_para: u32, byte: u32) ?book_model.Pos {
    const para = book_model.from_text_index(paragraphs, text_para);
    if (para >= paragraphs.len) return null;
    if (byte > paragraphs[para].text.len) return null;
    return .{ .para = para, .byte = byte };
}

/// Where the page a book opens at comes from: the first page laid out on a first open
/// (laid out from the reader's place), stock's percent when the device's own reader
/// was on the book last, else the saved place.
const StartFrom = enum { first_laid_out, device_percent, saved_place };

/// Whether the place opened at, from `from`, is the top of the page it's on, `top`:
/// nothing to read on the page before it. The book's first page is read from its top
/// however it's found: a book new to noface opens there by the device's percent.
fn opens_at_top(
    top: book_model.Pos,
    paragraphs: []const book_model.Paragraph,
    saved: *const state.State,
    from: StartFrom,
) bool {
    // A page's top is a place on the book; the saved place is only read from a file
    assert(top.para < paragraphs.len);
    assert(top.byte <= paragraphs[top.para].text.len);
    return switch (from) {
        .first_laid_out => true, // Laid out from the place, so it starts the page
        .device_percent => false, // Somewhere on the page, it can't say where
        .saved_place => nothing_before(paragraphs, top, .{
            .para = book_model.from_text_index(paragraphs, saved.para),
            .byte = saved.byte,
        }),
    };
}

/// Whether there's nothing to read from `top` to `place`, on the page `top` starts: the
/// same place, or only pictures and blank lines before it, as a book's start has
/// before its first text, which is where its place is numbered from.
fn nothing_before(
    paragraphs: []const book_model.Paragraph,
    top: book_model.Pos,
    place: book_model.Pos,
) bool {
    assert(top.para < paragraphs.len);
    if (place.para == top.para) return place.byte == top.byte;
    if (place.para < top.para or top.byte != 0 or place.byte != 0) return false;
    if (place.para > paragraphs.len) return false; // Past the book: not a place on it
    assert(place.para > top.para); // Paragraphs between them to look through
    for (paragraphs[top.para..place.para]) |p| {
        if (p.image == null and !book_model.is_blank(p.text)) return false;
    }
    return true;
}

/// The page to open at, from `from`.
fn start_page(
    pages: []const book_model.Pos,
    paragraphs: []const book_model.Paragraph,
    entry: *const catalog.Entry,
    saved: *const state.State,
    from: StartFrom,
) u32 {
    assert(pages.len > 0);
    assert(entry.device_percent <= 100);
    return switch (from) {
        .first_laid_out => 0,
        .device_percent => @intCast(@min(pages.len * entry.device_percent / 100, pages.len - 1)),
        .saved_place => @intCast(book_model.page_containing(
            pages,
            book_model.from_text_index(paragraphs, saved.para),
            saved.byte,
        )),
    };
}

/// What the reader keeps with the book: the book's own speed and the words read as
/// saved with its place, and the highlights and bookmarks, from the device's notes or,
/// for a book the device doesn't sync, from noface's own notes. The words before each
/// paragraph, which these go by, are the session's already (`find_pages`).
pub fn read_notes(
    a: *app.App,
    alloc: std.mem.Allocator,
    entry: *const catalog.Entry,
    files: note_store.Files,
    session: *sess.Session,
) !void {
    const paragraphs = session.paragraphs;
    assert(paragraphs.len > 0); // Parsing refuses a book without any
    assert(session.pace.words.before.len == paragraphs.len + 1);
    session.pace.read_saved(&session.saved);
    try session.notes.load(alloc, entry, files, paragraphs);
    try hl.refresh_marks(a, session, alloc);
}

test "a later place from the device's own reader is opened at; another device's is offered" {
    const paragraphs = [_]book_model.Paragraph{
        .{ .text = "First paragraph." },
        .{ .text = "Second paragraph, read further." },
    };
    const saved: state.State = .{ .para = 0, .byte = 0, .opened = 100 };
    const there: book_model.Pos = .{ .para = 1, .byte = 7 };
    const here: outside_model.Outside = .{ .at = there, .when_s = 200, .from = .this_device };
    const local = outside_place(saved, &paragraphs, .{ .found = here });
    try std.testing.expect(local.moved);
    try std.testing.expect(local.offer == null);
    try std.testing.expectEqual(@as(u32, 7), local.open_at.byte);
    var phone = here;
    phone.from = .{ .elsewhere = outside_model.Name.of("Phone") };
    const offered = outside_place(saved, &paragraphs, .{ .found = phone });
    try std.testing.expect(!offered.moved);
    try std.testing.expect(offered.offer != null);
    try std.testing.expectEqual(saved.byte, offered.open_at.byte);
}

test "noface's own place stays when it's as late, or the device couldn't say" {
    const paragraphs = [_]book_model.Paragraph{.{ .text = "One paragraph." }};
    const saved: state.State = .{ .para = 0, .byte = 4, .opened = 200 };
    const same: outside_model.Outside = .{ .at = .{}, .when_s = 200, .from = .this_device };
    // Equal times are noface's own place, read back from where it kept it
    const echo = outside_place(saved, &paragraphs, .{ .found = same });
    try std.testing.expect(!echo.moved);
    try std.testing.expectEqual(@as(u32, 4), echo.open_at.byte);
    for ([_]outside_model.Answer{ .none, .unknown }) |answer| {
        const kept = outside_place(saved, &paragraphs, answer);
        try std.testing.expect(!kept.moved);
        try std.testing.expect(kept.offer == null);
    }
    // A file from before places had times only gives way when it holds no place
    const old: state.State = .{ .para = 0, .byte = 4, .opened = 0 };
    try std.testing.expect(!outside_place(old, &paragraphs, .{ .found = same }).moved);
}
