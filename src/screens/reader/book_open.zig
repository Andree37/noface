//! Opening a book: its text and contents parsed from its file, its pages, the page it opens
//! at, and what's kept with it (its words, highlights and bookmarks). The reader puts
//! what's found here into its session. docs/ARCHITECTURE.md, "How a book is opened and
//! read", says in what order and why.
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

/// A book's text, contents and language, its file's print (formats.zig `print`), which its
/// saved breaks and words are kept under, and what only its kind has.
pub const Parsed = struct {
    book: book_model.Book,
    print: u64,
    lang: ?hyphen.Lang,
    kind: Kind,

    pub const Kind = union(enum) { flowing, fixed: Fixed };

    /// A book laid out by its file: the document its pages are drawn through, and what it
    /// was read to hold.
    pub const Fixed = struct {
        /// Where what it was read to hold is saved: null when opened with a password.
        store: ?fixed_store.Store,
        /// Where its page left on is saved as shown (shown_store.zig): null when opened
        /// with a password.
        shown_at: ?shown_store.Store,
        /// That page as saved, if one is.
        shown: ?shown_store.Shown,
        /// Its pages as saved measured: null when nothing is, each measured as it's drawn.
        measured: ?[]const ?crop.Measured,
        document: pdf_document.Document,
        /// Its pages' ink as their text lays it out, a page's each.
        ink: []const ?page_ink.Shape,
    };
};

/// The book's text and contents: from its file, whose bytes say its kind, or for one laid
/// out by its file as saved beside its state `state_path`, when read on this screen.
pub fn parse(
    a: *app.App,
    alloc: std.mem.Allocator,
    data: []const u8,
    password: []const u8,
    state_path: []const u8,
) !Parsed {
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
        .fixed => |fixed| assert(fixed.document.pages.len == book.paragraphs.len),
    }
    assert(book.paragraphs.len <= std.math.maxInt(u32));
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
        .fixed => unreachable,
    };
}

/// A book laid out by its file, with `password` if it's locked, through the document its
/// pages are drawn with: as saved for this file and screen, or read from its file.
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
    const doc = try pdf_document.Document.open(alloc, data, password);
    const pages: u32 = @intCast(doc.pages.len);
    if (store) |*saved_at| {
        if (fixed_store.load(saved_at, alloc, pages)) |saved| {
            assert(saved.book.paragraphs.len == pages);
            log.info("open: pages read as saved", .{});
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
                .shown = null,
                .measured = null,
                .document = opened.doc,
                .ink = opened.book.page_ink,
            },
        },
    };
}

/// Where a book's pages came from as it opened.
pub const PagesSource = enum { @"saved pages", @"first pages", @"laid out", @"its own pages" };

/// A book's pages and words as it opens, and the page to open it at.
pub const Opened = struct {
    paging: pagination.Pagination,
    /// Read back with saved pages, or counted.
    words: Words,
    start: u32,
    seconds_read: u64,
    source: PagesSource,
    /// The Back button's place, as the book was closed.
    back: ?book_model.Pos,
    back_turns: u32,
    /// The place's file, as read: never saved over if unreadable.
    place: file.Kept,
    /// The place as read, renumbered as the book is now: what each save changes.
    saved: state.State,
    /// Whether the book opens at its page's top, so the page is read from there: not at a
    /// place partway down it, nor by the device's percent.
    at_top: bool,
    /// A later place another device read the book to, asked about as it opens.
    offer: ?outside_model.Outside,
};

/// The pages, by the book's `kind`, its words, the page to open at, and its place as read,
/// once: whether that can be saved over is decided as the book opens.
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
    assert(paragraphs.len > 0);
    const own = state.open_own(try alloc.dupeSentinel(u8, options.state_path, 0), options.adopted);
    const saved = renumbered(own.saved, paragraphs);
    const went = outside_place(saved, paragraphs, options.outside);
    const place_kept_by_device = options.outside == .found;
    const later_on_device = state.prefer_outside(saved, entry.device_last);
    const from_device = !place_kept_by_device and later_on_device;
    const found = switch (kind) {
        .flowing => try flowing_pages(a, alloc, book_text, options, .{
            .open_at = went.open_at,
            .from_device = from_device,
        }),
        .fixed => |fixed| try fixed_pages(a, alloc, paragraphs, fixed),
    };
    const pages = found.paging.pages;
    const from: StartFrom = if (found.source == .@"first pages")
        .first_laid_out
    else if (from_device) .device_percent else .saved_place;
    const start = start_page(pages, paragraphs, entry, &went.open_at, from);
    assert(start < pages.len);
    if (from == .first_laid_out) assert(!from_device);
    const read_elsewhere_since = from_device or went.moved;
    var back: ?book_model.Pos = null;
    if (saved.back_para) |para| {
        if (!read_elsewhere_since) back = place_in(paragraphs, para, saved.back_byte);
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
    /// The book's file as formats.zig `print` tells it apart.
    book_print: u64,
    state_path: [:0]const u8,
    /// Which of 0.2.0's files are settled: the place's or not.
    adopted: state.Adopted,
    /// Where a first open's layout is kept while it runs, the reader's.
    progress: *?paginate.Progressive,
    /// What the device keeps of the book's place outside noface.
    outside: outside_model.Answer,
};

/// A book's pages as found, its words, and where they came from.
const Found = struct { paging: pagination.Pagination, words: Words, source: PagesSource };

/// A book noface lays out: its saved pages, a first few laid out from `place.open_at`, or
/// all of them at once, as the device's percent needs. Its words come with saved pages.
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
        if (!stored.?.latest) flowing.unsaved = .{ .key = pages_key, .breaks = .reused };
    } else {
        pages = try paginate.book(a, alloc, book_text);
        flowing.unsaved = .{ .key = pages_key, .breaks = .{ .laid_out = pages } };
    }
    assert(pages.len > 0);
    return .{
        .paging = .{ .pages = pages, .kind = .{ .flowing = flowing } },
        .words = words,
        .source = source,
    };
}

/// A book laid out by its file: a page a paragraph, each its PDF page, drawn through a view
/// of its document opened in the book's memory; its words counted.
fn fixed_pages(
    a: *app.App,
    alloc: std.mem.Allocator,
    paragraphs: []const book_model.Paragraph,
    fixed: Parsed.Fixed,
) !Found {
    assert(paragraphs.len > 0);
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
    const decoders = decoder_memory.lent();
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

/// Where a book opens when a place kept outside noface is later: at one the device's own
/// reader made, or at its own, one from another device being offered to the reader.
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

/// `saved`'s places numbered as the book is now: those 0.2.0 saved were numbered without
/// the chapters and pictures it couldn't find.
fn renumbered(saved: state.State, paragraphs: []const book_model.Paragraph) state.State {
    if (saved.numbering != state.numbering_0_2) return saved;
    if (!book_model.numbered_otherwise_by_0_2(paragraphs)) return saved;
    var now = saved;
    now.para = book_model.text_index_from_0_2(paragraphs, saved.para);
    if (saved.back_para) |p| now.back_para = book_model.text_index_from_0_2(paragraphs, p);
    now.numbering = state.numbering_now;
    assert(now.para >= saved.para);
    return now;
}

/// A first open's layout from the saved place, or the book's start for one outside it. Null
/// when nothing is laid out from there on, and the whole book is to be.
fn progressive(
    a: *app.App,
    alloc: std.mem.Allocator,
    book_text: paginate.Text,
    saved: state.State,
) !?paginate.Progressive {
    const paragraphs = book_text.paragraphs;
    const place = place_in(paragraphs, saved.para, saved.byte) orelse book_model.Pos{};
    assert(place.para <= paragraphs.len);
    const progress = try paginate.Progressive.start(a, alloc, book_text, place) orelse return null;
    assert(std.meta.eql(progress.pages()[0], place));
    return progress;
}

/// A place saved in a file, by its paragraph's text index, in the book: null for one
/// outside it, as from another edition or a damaged file.
fn place_in(paragraphs: []const book_model.Paragraph, text_para: u32, byte: u32) ?book_model.Pos {
    const para = book_model.from_text_index(paragraphs, text_para);
    if (para >= paragraphs.len) return null;
    if (byte > paragraphs[para].text.len) return null;
    return .{ .para = para, .byte = byte };
}

/// Where the page a book opens at comes from: the first page of a first open, laid out from
/// the reader's place, the device's percent, or the saved place.
const StartFrom = enum { first_laid_out, device_percent, saved_place };

/// Whether the place opened at, from `from`, starts the page at `top`. The device's percent
/// can't say where on its page the reader was.
fn opens_at_top(
    top: book_model.Pos,
    paragraphs: []const book_model.Paragraph,
    saved: *const state.State,
    from: StartFrom,
) bool {
    assert(top.para < paragraphs.len);
    assert(top.byte <= paragraphs[top.para].text.len);
    return switch (from) {
        .first_laid_out => true,
        .device_percent => false,
        .saved_place => nothing_before(paragraphs, top, .{
            .para = book_model.from_text_index(paragraphs, saved.para),
            .byte = saved.byte,
        }),
    };
}

/// Whether there's nothing to read from `top` to `place`, on the page `top` starts: the
/// same place, or only pictures and blank lines between, as at a book's start.
fn nothing_before(
    paragraphs: []const book_model.Paragraph,
    top: book_model.Pos,
    place: book_model.Pos,
) bool {
    assert(top.para < paragraphs.len);
    if (place.para == top.para) return place.byte == top.byte;
    if (place.para < top.para or top.byte != 0 or place.byte != 0) return false;
    if (place.para > paragraphs.len) return false;
    assert(place.para > top.para);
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

/// What the reader keeps with the book: its own speed and the words read, saved with its
/// place, and its highlights and bookmarks, the device's notes or noface's own.
pub fn read_notes(
    a: *app.App,
    alloc: std.mem.Allocator,
    entry: *const catalog.Entry,
    files: note_store.Files,
    session: *sess.Session,
) !void {
    const paragraphs = session.paragraphs;
    assert(paragraphs.len > 0);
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

test "noface's own place read back from where it kept it, at the same time, stays" {
    const paragraphs = [_]book_model.Paragraph{.{ .text = "One paragraph." }};
    const saved: state.State = .{ .para = 0, .byte = 4, .opened = 200 };
    const same: outside_model.Outside = .{ .at = .{}, .when_s = 200, .from = .this_device };
    const echo = outside_place(saved, &paragraphs, .{ .found = same });
    try std.testing.expect(!echo.moved);
    try std.testing.expectEqual(@as(u32, 4), echo.open_at.byte);
}

test "noface's own place stays when the device has none, or couldn't say" {
    const paragraphs = [_]book_model.Paragraph{.{ .text = "One paragraph." }};
    const saved: state.State = .{ .para = 0, .byte = 4, .opened = 200 };
    for ([_]outside_model.Answer{ .none, .unknown }) |answer| {
        const kept = outside_place(saved, &paragraphs, answer);
        try std.testing.expect(!kept.moved);
        try std.testing.expect(kept.offer == null);
    }
}

test "a place saved before places had times stays" {
    const paragraphs = [_]book_model.Paragraph{.{ .text = "One paragraph." }};
    const untimed: state.State = .{ .para = 0, .byte = 4, .opened = 0 };
    const later: outside_model.Outside = .{ .at = .{}, .when_s = 200, .from = .this_device };
    try std.testing.expect(!outside_place(untimed, &paragraphs, .{ .found = later }).moved);
}
