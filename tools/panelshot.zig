//! Renders one of noface's screens to a PGM image on stdout, so it can be checked by
//! eye, in the app's own fonts at the app's own sizes.
//! Usage: panelshot [panel | notes | sheet | lock | format | goto | library [page [read]] |
//!                   library-search | toolbar [text | goto | ...: an Aa tab's name] |
//!                   search [symbols | more | shift | locked | accents]]
const std = @import("std");
const assert = std.debug.assert;
const Page = core.page.Page;
const Font = core.font.Font;
const book_model = core.book;
const catalog = core.catalog;
const Fonts = core.fonts.Fonts;
const core = @import("core");
const linux = std.os.linux;
const cover = core.cover;
const file = core.file;
const library = core.library;
const library_view = core.library_view;
const menu = core.menu;
const notes = core.notes;
const sheet = core.book_actions;
const text = core.text;
const toolbar = core.toolbar;

/// The panel noface is laid out for (`-Dlayout`), which the pictures are drawn on.
const screen_width = core.style.screen.width_px;
const screen_height = core.style.screen.height_px;
/// The device's typefaces the app starts with: the book's and the interface's, each
/// regular, bold, italic and bold italic.
const book_files = core.system_fonts.faces[core.system_fonts.book_face];
const ui_files = core.system_fonts.faces[core.system_fonts.ui_face];
const library_path = core.storage.data_dir ++ "/" ++ core.own_paths.data.library;
const stdout_fd = 1;
/// What it draws, by the name it's asked for.
const Mode = enum {
    panel,
    notes,
    sheet,
    lock,
    format,
    search,
    goto,
    toolbar,
    library,
    @"library-search",
};
/// The brightness the panel's picture shows its slider at.
const sample_brightness = 11;
/// The page dimmed behind the toolbar and its sheets.
const dimmed_gray = 0xe8;
/// The toolbar's invented book: its title, the page showing, and how many there are.
const sample_title = "A sample book title";
const sample_page_index = 36;
const sample_page_count = 280;
/// A body page's layout, as the reader sets one.
const body_layout = text.Layout{
    .margin_x = core.settings.margins[(core.settings.Settings{}).margin],
    .margin_top = core.style.reading.top,
    .margin_bottom = core.style.reading.bottom,
    .indent = core.style.reading.indent,
    .underline = .{
        .thick_px = core.style.reading.underline_thick,
        .above_foot_px = core.style.reading.underline_above_foot,
    },
};

const filler = "Sample body words stand in for a real page and fill the lines around the marks. ";
const sample = filler ++ filler ++
    "One reference2 sits inside a word and a [3] mark stands apart so both shapes can be " ++
    "checked. " ++ filler ++ filler;
const note_line =
    "This is invented text for checking the note panel, long enough to wrap over several lines. ";
const sample_note = note_line ++ note_line ++ note_line;

/// The format preview's text, with a run in bold and one in italics.
const format_body = "This sample paragraph has a few words in bold and some in italics, " ++
    "then carries on as ordinary body text for a line or two more.";
const format_runs = [_]core.book.Run{
    .{ .start = 26, .end = 39, .bold = true, .italic = false },
    .{ .start = 44, .end = 59, .bold = false, .italic = true },
};

/// The two references in `sample`: a digit on a word, and a bracketed mark.
const word_reference = std.mem.indexOf(u8, sample, "reference2").? + "reference".len;
const word_reference_size = 1;
const mark_reference = std.mem.indexOf(u8, sample, "[3]").?;
const mark_reference_size = 3;

comptime {
    assert(menu.height <= screen_height);
    assert(std.mem.eql(u8, sample[word_reference..][0..word_reference_size], "2"));
    assert(std.mem.eql(u8, sample[mark_reference..][0..mark_reference_size], "[3]"));
    assert(sample_page_index < sample_page_count);
    for (format_runs) |run| {
        assert(run.start < run.end);
        assert(run.end <= format_body.len);
    }
}

/// What every shot draws with, and on.
const Shot = struct {
    allocator: std.mem.Allocator,
    covers: *core.covers.Pool,
    argv: std.process.Args.Vector,
    fonts: Fonts,
    page: Page,
    quick: *core.quick.Quick,
    today: library.Day,
    /// The book's regular typeface, for the shots of a page.
    book_regular: []const u8,
};

/// Writes a grayscale screen to stdout as a PGM image.
fn write_image(pixels: []const u8, width: u32, height: u32) !void {
    assert(width > 0);
    assert(pixels.len == @as(u64, width) * height);
    var head: core.pgm.Header = undefined;
    const header = try core.pgm.header(&head, width, height);
    assert(std.mem.startsWith(u8, header, "P5")); // A binary gray picture's mark
    // A picture cut short is said, never left looking whole
    if (!file.write_all(stdout_fd, header)) return error.WriteFailed;
    if (!file.write_all(stdout_fd, pixels)) return error.WriteFailed;
}

/// Faces for the format preview: the book typeface's four files at any size, made on first use.
const PreviewFaces = struct {
    files: [4][]const u8,
    fonts: [4][core.book.size_scales.len]?Font = @splat(@splat(null)),
    allocator: std.mem.Allocator,

    fn pick(context: *anyopaque, bold: bool, italic: bool, size: u8) anyerror!*Font {
        const faces: *PreviewFaces = @ptrCast(@alignCast(context));
        assert(size < core.book.size_scales.len);
        const which: u2 = @as(u2, @intFromBool(bold)) | @as(u2, @intFromBool(italic)) << 1;
        const slot = &faces.fonts[which][size];
        if (slot.* == null) {
            // The page's size and leading, as the app sets its body text
            const size_px = core.style.text.body * core.book.size_scales[size];
            slot.* = try Font.init(faces.files[which], size_px, core.setup.Kit.body_leading);
        }
        assert(slot.* != null);
        return &slot.*.?;
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    const argv = init.args.vector;
    const allocator = std.heap.page_allocator;
    // A tool takes its memory from the system as it goes: its decoders too
    var decoders = core.memory.Budget{ .name = "decoders", .child = allocator, .limit = 256 << 20 };
    core.decoder_memory.use(&decoders);
    const book_regular = try file.map(book_files[0]);
    const book_bold = try file.map(book_files[1]);
    const ui_regular = try file.map(ui_files[0]);
    const ui_bold = try file.map(ui_files[1]);
    assert(argv.len > 0); // The program's own name, at least
    // The app's own fonts, at the sizes it sets them (src/setup.zig `Kit`)
    var kit = try core.setup.Kit.init(.{
        .book = book_regular,
        .book_bold = book_bold,
        .ui = ui_regular,
        .ui_bold = ui_bold,
    });
    const pixels = try allocator.alloc(u8, screen_width * screen_height);
    assert(pixels.len == screen_width * screen_height); // The whole screen, as Shot draws
    @memset(pixels, 0xff);
    const mode = if (argv.len > 1) std.mem.sliceTo(argv[1], 0) else "panel";
    var quick = core.status.read(.{});
    const covers_bytes_max = 64 << 20;
    var covers_budget = core.memory.Budget{
        .name = "covers",
        .child = allocator,
        .limit = covers_bytes_max,
    };
    var covers: core.covers.Pool = undefined;
    try covers.init(&covers_budget);
    const shot = Shot{
        .allocator = allocator,
        .covers = &covers,
        .argv = argv,
        .fonts = .{
            .title = &kit.title,
            .small = &kit.small,
            .caption = &kit.caption,
            .hero = &kit.hero,
            .cover = &kit.cover_type,
        },
        .page = .{
            .buf = pixels,
            .width = screen_width,
            .height = screen_height,
            .stride = screen_width,
        },
        .quick = &quick,
        .today = .of(core.os.unix_time(), quick.utc_offset_s),
        .book_regular = book_regular,
    };

    // A name it doesn't know is a mistake, said, never quietly the panel
    const chosen = std.meta.stringToEnum(Mode, mode) orelse return error.Usage;
    if (chosen == .panel) quick.brightness = sample_brightness;
    return render(&shot, chosen);
}

/// Draws what `mode` names, and writes it to stdout.
fn render(shot: *const Shot, mode: Mode) !void {
    // The panel's picture, and only its, shows the sample brightness
    if (mode == .panel) assert(shot.quick.brightness == sample_brightness);
    assert(shot.page.buf.len == screen_width * screen_height); // Each mode's whole canvas
    switch (mode) {
        .library => return render_library(shot),
        .@"library-search" => return render_library_search(shot),
        .notes => return render_notes(shot),
        .sheet => return render_sheet(shot),
        .lock => return render_lock(shot),
        .format => return render_format(shot),
        .search => return render_search(shot),
        .goto => return render_goto(shot),
        .toolbar => return render_toolbar(shot),
        .panel => {
            try menu.render(core.quick_panel.over_library, shot.fonts, shot.page, shot.quick, null);
            const panel = shot.page.buf[0 .. screen_width * menu.height];
            try write_image(panel, screen_width, menu.height);
        },
    }
}

/// Page `index` of the books `visible` lets through, as the library draws it.
fn page_books(
    entries: []catalog.Entry,
    lead: ?u32,
    visible: []const u32,
    index: u32,
) !library.Books {
    assert(visible.len <= entries.len);
    const Shown = struct {
        var books: [library.page_books_max]catalog.Entry = undefined;
    };
    if (index >= library.page_count(@intCast(visible.len))) return error.NoSuchPage;
    const range = library.page_range(index, @intCast(visible.len));
    for (visible[range.first..range.end], 0..) |entry_index, i| {
        Shown.books[i] = entries[entry_index];
    }
    assert(range.end - range.first <= Shown.books.len);
    // The hero only where a page draws it: the first, without a heading
    const hero: ?*catalog.Entry = if (index == 0) (if (lead) |l| &entries[l] else null) else null;
    return .{
        .shown = Shown.books[0 .. range.end - range.first],
        .hero = hero,
        .count = @intCast(visible.len),
    };
}

/// The books of `entries`, in their order, that `through` lets through but `lead`, as the
/// library finds them (`library_view.count_through`, `library_view.page`): their indexes
/// in `entries`, in `alloc`.
fn shown(
    alloc: std.mem.Allocator,
    entries: []const catalog.Entry,
    through: catalog.Through,
    lead: ?u32,
) ![]u32 {
    const items = try alloc.alloc(library_view.Item, entries.len);
    for (items, 0..) |*item, i| item.* = .{ .id = @intCast(i), .key = 0 };
    const books: catalog.InList = .{ .entries = entries };
    const count = library_view.count_through(books, items, through, lead);
    const visible = try alloc.alloc(u32, count);
    const filled = library_view.page(items, 0, count, visible);
    assert(filled == count);
    return visible;
}

/// The library, at page `index` when given, of the books read when a third argument is.
fn render_library(shot: *const Shot) !void {
    const entries = try read_list(shot.allocator);
    catalog.sort(entries, .recent);
    const filter: catalog.Filter = if (shot.argv.len > 3) .read else .all;
    const lead = catalog.pick_hero(catalog.InList{ .entries = entries });
    const documents = core.storage.documents;
    const view: catalog.Through = .{
        .filter = filter,
        .words = "",
        .documents = documents,
        .lists = &.every,
    };
    const visible = try shown(shot.allocator, entries, view, lead);
    const count: u32 = @intCast(visible.len);
    assert(count <= entries.len);
    for (visible[0..count]) |entry_index| assert(entry_index < entries.len);
    if (lead) |lead_index| assert(lead_index < entries.len);
    var index: u32 = 0;
    if (shot.argv.len > 2) {
        index = try std.fmt.parseInt(u32, std.mem.sliceTo(shot.argv[2], 0), 10);
    }
    try library.render(
        shot.covers,
        shot.fonts,
        shot.page,
        try page_books(entries, lead, visible[0..count], index),
        .{ .index = index, .filter = filter, .today = shot.today },
    );
    try library.draw_status(shot.fonts, shot.page, shot.quick);
    try write_image(shot.page.buf, screen_width, screen_height);
}

/// The library with a search showing: the filled search button and the results
/// header. `panelshot library-search [query]`, "the" by default.
fn render_library_search(shot: *const Shot) !void {
    const entries = try read_list(shot.allocator);
    catalog.sort(entries, .recent);
    const query = if (shot.argv.len > 2) std.mem.sliceTo(shot.argv[2], 0) else "the";
    const documents = core.storage.documents;
    const view: catalog.Through = .{
        .filter = .all,
        .words = query,
        .documents = documents,
        .lists = &.every,
    };
    const visible = try shown(shot.allocator, entries, view, null);
    const count: u32 = @intCast(visible.len);
    assert(count <= entries.len);
    for (visible[0..count]) |entry_index| assert(entry_index < entries.len);
    // The search's heading in the hero's place: every match listed, the hero too
    try library.render(
        shot.covers,
        shot.fonts,
        shot.page,
        try page_books(entries, null, visible[0..count], 0),
        .{ .index = 0, .filter = .all, .query = query, .today = shot.today },
    );
    try library.draw_status(shot.fonts, shot.page, shot.quick);
    try write_image(shot.page.buf, screen_width, screen_height);
}

/// The page's fonts for `render_notes`: its body's, and the smaller its marks are set in.
const NoteFaces = struct {
    body: Font,
    mark: Font,

    fn pick(ctx: *anyopaque, bold: bool, italic: bool, size: u8) anyerror!*Font {
        const faces: *NoteFaces = @ptrCast(@alignCast(ctx));
        assert(!bold); // The sample has neither
        assert(!italic);
        return if (size < book_model.normal_size) &faces.mark else &faces.body;
    }
};

/// A page with both shapes of note reference, and a note's panel open over it.
fn render_notes(shot: *const Shot) !void {
    const body_px = 46;
    const mark_px = body_px * book_model.size_scales[book_model.normal_size - 1];
    var faces: NoteFaces = .{
        .body = try Font.init(shot.book_regular, body_px, 1.35),
        .mark = try Font.init(shot.book_regular, mark_px, 1.35),
    };
    var note_font = try Font.init(shot.book_regular, 36, 1.3);
    const links = [_]book_model.Link{
        .{ .start = word_reference, .end = word_reference + word_reference_size, .target = 1 },
        .{ .start = mark_reference, .end = mark_reference + mark_reference_size, .target = 2 },
    };
    const paragraphs = [_]book_model.Paragraph{
        .{ .text = sample, .links = &links },
        .{ .text = sample_note, .note = true, .note_start = true },
        .{ .text = sample_note, .note = true, .note_start = true },
    };
    var layout = body_layout;
    layout.faces = .{ .ctx = &faces, .pick = NoteFaces.pick };
    _ = try text.render_page(&faces.body, shot.page, &paragraphs, .{}, &layout, null);
    const parts = [_]book_model.Paragraph{.{ .text = sample_note }};
    const fitted = try notes.fit(&note_font, &parts, .{}, screen_width, screen_width, null);
    assert(fitted.height > 0);
    assert(fitted.height <= screen_height);
    const top = screen_height - fitted.height;
    const panel = Page{
        .buf = shot.page.buf[top * screen_width ..],
        .width = screen_width,
        .height = fitted.height,
        .stride = screen_width,
    };
    try notes.render(&note_font, shot.fonts, panel, &parts, .{}, false);
    try write_image(shot.page.buf, screen_width, screen_height);
}

/// The library with the first book's sheet open, asking to confirm when a second
/// argument is given.
fn render_sheet(shot: *const Shot) !void {
    const entries = try read_list(shot.allocator);
    catalog.sort(entries, .recent);
    const lead = catalog.pick_hero(catalog.InList{ .entries = entries });
    const documents = core.storage.documents;
    const view: catalog.Through = .{
        .filter = .all,
        .words = "",
        .documents = documents,
        .lists = &.every,
    };
    const visible = try shown(shot.allocator, entries, view, lead);
    const count: u32 = @intCast(visible.len);
    if (count == 0) return error.EmptyLibrary;
    assert(count <= entries.len);
    assert(visible[0] < entries.len);
    try library.render(
        shot.covers,
        shot.fonts,
        shot.page,
        try page_books(entries, lead, visible[0..count], 0),
        .{ .index = 0, .filter = .all, .today = shot.today },
    );
    try library.draw_status(shot.fonts, shot.page, shot.quick);
    var list: [4]sheet.Option = undefined;
    const asking: ?sheet.Question = if (shot.argv.len > 2) .remove else null;
    const entry = &entries[visible[0]];
    // Nothing said of its download: only the app hears how the device's are getting on
    const options = sheet.options(entry, null, asking, core.offers, documents, &list);
    var row_buffer: [3]core.card.Row = undefined;
    var subtitle_buffer: [320]u8 = undefined;
    const subtitle = sheet.subtitle(&subtitle_buffer, entry, asking, core.offers);
    const rows = sheet.rows(options, core.offers, &row_buffer);
    try core.card.render(shot.fonts, shot.page, entry.title, subtitle, rows);
    try write_image(shot.page.buf, screen_width, screen_height);
}

/// The device's own list of its books, as its launcher last wrote it.
fn read_list(alloc: std.mem.Allocator) ![]catalog.Entry {
    const list = try file.map(library_path);
    const entries = try catalog.parse_list(alloc, list, core.device_catalog.parse_row);
    assert(entries.len <= list.len); // Each from a line of its own
    return entries;
}

/// The lock screen: the cover of the book named on the command line, filling the screen.
fn render_lock(shot: *const Shot) !void {
    if (shot.argv.len < 3) return error.Usage;
    const data = try file.map(shot.argv[2]);
    const kind = core.formats.kind(data) orelse return error.NoCover;
    const jpeg = try core.formats.cover(shot.allocator, data, kind) orelse return error.NoCover;
    std.debug.print("jpeg {d} bytes\n", .{jpeg.len});
    const pixels = shot.page.buf;
    assert(pixels.len == screen_width * screen_height);
    cover.fill_screen(shot.allocator, jpeg, shot.page) catch return error.DecodeFailed;
    try write_image(pixels, screen_width, screen_height);
}

/// Invented text, set the way a chapter opening is.
fn render_format(shot: *const Shot) !void {
    var faces = PreviewFaces{ .allocator = shot.allocator, .files = undefined };
    assert(book_files.len == faces.files.len); // A file for each of the four faces
    for (book_files, &faces.files) |path, *face_file| face_file.* = try file.map(path);
    const chapter_look: core.book.Look = .{
        .bold = true,
        .size = 4,
        .alignment = .center,
        .space_after = 10,
    };
    const subtitle_look: core.book.Look = .{
        .italic = true,
        .alignment = .center,
        .space_after = 10,
    };
    const heading_look: core.book.Look = .{
        .bold = true,
        .size = 2,
        .space_before = 10,
        .space_after = 4,
    };
    const paragraphs = [_]core.book.Paragraph{
        .{ .text = "Chapter One", .look = chapter_look },
        .{ .text = "A subtitle in italics", .look = subtitle_look },
        .{ .text = format_body, .runs = &format_runs },
        .{ .text = format_body },
        .{ .text = "A Section Heading", .look = heading_look },
        .{ .text = format_body },
    };
    const base = try PreviewFaces.pick(&faces, false, false, core.book.normal_size);
    assert(base == &faces.fonts[0][core.book.normal_size].?);
    var layout = body_layout;
    layout.faces = .{ .ctx = &faces, .pick = PreviewFaces.pick };
    _ = try text.render_page(base, shot.page, &paragraphs, .{}, &layout, null);
    try write_image(shot.page.buf, screen_width, screen_height);
}

/// The keyboard as `name` says: "symbols", "more", "shift", "locked", "accents" (e
/// held), or the letters.
fn keys_named(name: []const u8) core.keyboard.State {
    const keyboard = core.keyboard;
    if (std.mem.eql(u8, name, "symbols")) return .{ .layer = .symbols };
    if (std.mem.eql(u8, name, "more")) return .{ .layer = .more };
    if (std.mem.eql(u8, name, "shift")) return .{ .shift = .once };
    if (std.mem.eql(u8, name, "locked")) return .{ .shift = .locked };
    if (std.mem.eql(u8, name, "accents")) {
        const e = keyboard.place(.{ .char = 'e' });
        return .{ .accents = keyboard.held_letter(.{}, e.x, e.y) };
    }
    return .{};
}

/// The toolbar with the search bar and keyboard over the dimmed page.
/// `panelshot search [symbols | more | shift | locked | accents]`.
fn render_search(shot: *const Shot) !void {
    @memset(shot.page.buf, dimmed_gray);
    try render_sample_toolbar(shot, null);
    try core.search_sheet.render_bar(
        shot.fonts,
        shot.page,
        core.toolbar.status_row,
        "lighthouse",
        "Search this book",
        .search,
    );
    const name = if (shot.argv.len > 2) std.mem.sliceTo(shot.argv[2], 0) else "letters";
    const keys = keys_named(name);
    try core.keyboard.render(shot.fonts, shot.page, keys);
    try write_image(shot.page.buf, screen_width, screen_height);
}

/// The contents, or the notes when a second argument is given: invented rows, nested
/// and marked the way books are.
fn render_goto(shot: *const Shot) !void {
    const names = [_][]const u8{
        "Cover",
        "Part One",
        "A first chapter title",
        "A second chapter",
        "Interlude",
        "A much longer chapter title that has to be clipped at the edge of the page",
        "Part Two",
        "Short",
        "Another chapter",
        "Notes",
    };
    const notes_tab = shot.argv.len > 2;
    var list: [24]core.goto.Row = undefined;
    comptime assert(list.len > names.len);
    for (&list, 0..) |*row, index| {
        const nested = !notes_tab and (index % 5 == 2 or index % 5 == 3);
        row.* = .{
            .label = names[index % names.len],
            .page = index * 17,
            .depth = if (nested) 1 else 0,
        };
        if (notes_tab) row.mark = if (index % 3 == 0) .bookmark else .highlight;
    }
    @memset(shot.page.buf, dimmed_gray);
    try render_sample_toolbar(shot, null);
    const tab: core.goto.Tab = if (notes_tab) .notes else .contents;
    try core.goto.render(shot.fonts, shot.page, tab, &list, if (notes_tab) null else 3, 0);
    try write_image(shot.page.buf, screen_width, screen_height);
}

/// The toolbar, with one of its sheets open when a second argument names it by number.
fn render_toolbar(shot: *const Shot) !void {
    assert(shot.page.buf.len == screen_width * screen_height); // The whole screen
    var tab: ?core.aa.Tab = null;
    if (shot.argv.len > 2) {
        const name = std.mem.sliceTo(shot.argv[2], 0);
        tab = std.meta.stringToEnum(core.aa.Tab, name) orelse return error.Usage;
    }
    @memset(shot.page.buf, dimmed_gray);
    try render_sample_toolbar(shot, tab);
    try write_image(shot.page.buf, screen_width, screen_height);
}

/// The toolbar over the invented book, with `tab`'s sheet open if there is one.
fn render_sample_toolbar(shot: *const Shot, tab: ?core.aa.Tab) !void {
    assert(shot.page.width == screen_width);
    assert(shot.page.height == screen_height);
    const font_sheet = tab != null and tab.? == .font;
    const book: toolbar.Book = .{
        .title = sample_title,
        .at = .{ .index = sample_page_index, .total = sample_page_count },
        .running = false,
        .bookmarked = font_sheet, // Its filled icon seen, beside the Font sheet's picture
    };
    try toolbar.render(core.offers, shot.fonts, shot.page, book, shot.quick, tab, .{});
}
