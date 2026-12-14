//! Putting an App together: its fonts at their sizes, its screen buffers, the files
//! it keeps in the data folder, and the page layout's margins. The device (main.zig)
//! and the scenario tests (scenarios.zig) both start here, so a size or margin changed
//! here changes in both.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("base/path.zig").path_in;
const app = @import("app.zig");
const aa = @import("ui/aa.zig");
const user_data = @import("user_data.zig");
const font_files = @import("font_files.zig");
const Regions = @import("regions.zig").Regions;
const display = @import("display.zig");
const lock_ui = @import("ui/lock.zig");
const paths = @import("sys/paths.zig");
const memory = @import("base/memory.zig");
const Worker = @import("sys/worker.zig").Worker;
const picture_cache = @import("gfx/picture_cache.zig");
const platform = @import("platform.zig");
const NotePath = @import("sys/wifi_note.zig").NotePath;
const Input = platform.Input;
const Font = @import("gfx/font.zig").Font;
const Fonts = @import("ui/fonts.zig").Fonts;
const text = @import("layout/text.zig");
const books = @import("screens/books.zig");
const library_screens = @import("screens/library.zig");
const covers = @import("ui/covers.zig");
const book_model = @import("model/book.zig");
const glyph_cache = @import("gfx/glyph_cache.zig");
const workspace = @import("gfx/workspace.zig");
const image = @import("gfx/image.zig");
const png = @import("gfx/png.zig");
const div_ceil = @import("base/arithmetic.zig").div_ceil;
const png_write = @import("gfx/png_write.zig");
const inflate = @import("base/inflate.zig");
const records = @import("base/record.zig");
const decoder_memory = @import("gfx/decoder_memory.zig");
const device = @import("model/device.zig");
const style = @import("ui/style.zig");
const settings_model = @import("model/settings.zig");
const file = @import("sys/file.zig");
const page_work = @import("render/page_work.zig");
const pdf_cover = @import("render/cover.zig");
const stand_in = @import("render/stand_in.zig");
const truetype = @import("gfx/truetype.zig");
const sfnt = @import("gfx/sfnt.zig");
const page_shapes = @import("gfx/page.zig").Shapes;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.setup);

/// What each memory region reserves, taken once at startup (`memory.Region`). Pages
/// come in as they're first touched, so a region costs what's used, not its size.
/// Sized from the peaks logged opening eight books of 1 to 70 MB (the
/// largest used 78 MB of the book's region), with room to spare.
pub const region_bytes = struct {
    /// The screens the app keeps and the open book's pictures, worked out from the
    /// screen it runs on, and the rest it keeps: never less than the Paperwhite's
    /// 64 MB, measured (16 to 24 MB used), with room for glyphs of many sizes.
    pub const app: u32 = std.mem.alignForward(
        u32,
        @max(app_floor, (app_screens_kept + app_screens_later + app_pictures) * screen_bytes +
            app_shapes + app_rest),
        memory.unit_bytes,
    );
    /// The glyph cache: its table and its log of bitmaps (`glyph_cache.Config`), at
    /// most 16 MB however many glyphs, fonts and sizes are drawn.
    pub const glyphs: u32 =
        std.mem.alignForward(u32, glyph_cache.Config.default.bytes(), memory.unit_bytes);
    /// Where a glyph is drawn before it's kept: its outline, the lines its curves are
    /// cut into, and its bitmap. Emptied before each glyph.
    pub const glyph_scratch: u32 = glyph_cache.scratch_bytes;
    /// Pictures being decoded: 15 MB for a large cover, but kept at
    /// the 128 MB the stb C libraries had, so every picture they decoded still decodes.
    /// The Zig decoders hand a picture on row by row, scaled as it comes: drawing an
    /// 8000x6000 JPEG takes 300 KB, where stb needed 120 MB; a progressive one keeps
    /// two bytes a pixel, and one past `workspace.bytes_max` is decoded smaller.
    pub const decoders: u32 = 128 << 20;
    /// The library: an item for every book it can hold (8 bytes each, touched only for
    /// the books there are), the buffers its index is built with, its books read back,
    /// and the pool the covers shown are kept in.
    pub const library: u32 = std.mem.alignForward(
        u32,
        books.shared_bytes_max + books.library_bytes + library_covers + library_screen +
            library_slack,
        memory.unit_bytes,
    );
    /// What the library is found in (`library_finding`). Emptied after each book.
    pub const library_scratch: u32 = std.mem.alignForward(u32, library_finding, memory.unit_bytes);
    /// What a book's cover is made in: what drawing a PDF's first page as its cover takes
    /// (render/cover.zig `first_page_bytes`), the most a cover takes. Emptied after each.
    pub const cover_scratch: u32 = pdf_cover.first_page_bytes;
    /// Where a cover's pictures are decoded (render/cover.zig `decoders_bytes`), used
    /// only between books as the library's scratches are.
    pub const cover_decoders: u32 = pdf_cover.decoders_region_bytes;
    /// An open book: its text, pages and pictures' bytes. 12 to 78 MB measured (the
    /// 78 from a 70 MB EPUB); kept at the old limit, so every book that opened still
    /// does. A larger one shows a notice instead of opening, as before.
    pub const book: u32 = 128 << 20;
    /// An open book's pages after a text setting changed: emptied before each layout,
    /// so changing settings again and again takes no more. A layout's two lists of
    /// where pages start, joined, and the copy saved (see `book_bytes_per_page_min`).
    pub const pages: u32 = 32 << 20;
    /// One action's: a Go To list (27 KB measured) or search results (500 at most).
    pub const scratch: u32 = 8 << 20;
};

/// A whole screen, a byte a pixel: every screen buffer is one.
pub const screen_bytes: u32 = style.screen_width * style.screen_height;
/// Whole screens the app keeps for good, made as it's assembled, each as its owner
/// counts them: the display's (display.zig) and the lock screen's (ui/lock.zig).
pub const app_screens_kept = display.screens_kept + lock_ui.Kept.screens_kept;
/// Whole screens the app makes later: the screen saved as noface starts, put back as
/// it leaves (main.zig), and Define's copy of the page under it
/// (screens/reader/define.zig).
pub const app_screens_later = 2;
/// The open book's pictures kept drawn (gfx/picture_cache.zig), each at most a screen.
pub const app_pictures = picture_cache.Pictures.slots;
/// What the interface's shapes are filled with, made once with the display and lent
/// with each page it hands out (display.zig, gfx/page.zig `Shapes`).
pub const app_shapes: u32 = page_shapes.bytes;
/// Room for the rest the app keeps: its fonts' tables, the settings, hyphenation's
/// patterns, a dictionary's index once one is opened, and the open book's lists of
/// pictures and covers. About 1 MB measured on the Paperwhite before a dictionary is
/// opened; the rest is room left for those, not measured.
const app_rest: u32 = 16 << 20;
/// The app's region on the Paperwhite, measured there: no model's is smaller.
const app_floor: u32 = 64 << 20;
/// The library's own screens, its pages as drawn (the one shown and those either side),
/// and the books read back of the page shown and of a page drawn ahead
/// (screens/library.zig).
const library_screen: u32 = library_screens.pages_kept * screen_bytes +
    library_screens.pages_read * @sizeOf(books.PageBooks);

/// A page holds at least this many bytes of a book's text, at the largest type: the
/// pages region is sized for a book region full of text cut that finely.
const book_bytes_per_page_min = 128;

/// What an EPUB is read for while the library is found: its zip directory, its package
/// document and, the first time, its cover's bytes. Emptied after each book, so it
/// holds one book's at a time; a larger cover is left for type. Below it, for the whole
/// build (library/builder.zig `add_books`): the names of the books hidden from the
/// device's list (two of the catalog's ids each, at most) and the device's listed paths
/// its walk finds too, as 8-byte keys, so tens of thousands of either leave a book's
/// read most of the room.
const library_finding: u32 = 32 << 20;

/// Room in the library's region for the cover pool, and for each of its two blocks
/// being rounded up to whole units.
const library_covers: u32 = covers.bytes + 2 * memory.unit_bytes;
/// Each block of the library's region rounded up to whole units, and room to spare
/// past its measured peak (40 MB of 44 on the Paperwhite).
const library_slack: u32 = 4 << 20;

comptime {
    // The screen this build starts on (epd/fb.zig supported_size) is the one every layout is
    // worked out for (style.screen)
    const runs_on = device.screen(device.target);
    assert(runs_on.width_px == style.screen.width_px);
    assert(runs_on.height_px == style.screen.height_px);
    assert(runs_on.dpi == style.screen.dpi);
}

comptime {
    // Every region in use at once fits in what the device has free beside its own
    // software (model/device.zig): the library's two scratches (its own and its covers')
    // only between books, an open book's three only while it's open, each group emptied
    // before the other is used (asserted as the library loads and as a book opens)
    const regions = region_bytes;
    const book_bytes = regions.book + regions.pages + regions.scratch;
    const between_books = regions.library_scratch + regions.cover_scratch +
        regions.cover_decoders;
    const reading_bytes = regions.library + @max(between_books, book_bytes);
    const glyphs_bytes = regions.glyphs + regions.glyph_scratch;
    const in_use = regions.app + regions.decoders + glyphs_bytes + reading_bytes;
    assert(in_use < device.bytes_free_max(device.target));
    // The shapes' raster and room, a share of the app's region beside its screens, a
    // fraction of the rest it keeps
    assert(app_shapes > 0);
    assert(app_shapes < app_rest / 16);
    // Regions are whole units
    assert(regions.glyphs % memory.unit_bytes == 0);
    assert(regions.glyph_scratch % memory.unit_bytes == 0);
    assert(regions.library % memory.unit_bytes == 0);
    assert(regions.library_scratch % memory.unit_bytes == 0);
    // A book's region holds the largest book measured, with room to spare
    assert(regions.book > 78 << 20);
    // A layout's lists of pages, joined and saved, fit for the most pages a book has
    const pages_most = regions.book / book_bytes_per_page_min;
    assert(4 * pages_most * @sizeOf(book_model.Pos) <= regions.pages);
    assert(regions.pages % memory.unit_bytes == 0);
    // A PDF's page is drawn in the pages region: it holds what drawing one may take
    assert(page_work.page_work_bytes <= regions.pages);
    // A PDF's cover is drawn in the covers' scratch: it holds a page's work, the
    // rooms and fonts made for the cover alone, and its document
    assert(pdf_cover.first_page_bytes <= regions.cover_scratch);
    assert(page_work.page_work_bytes < regions.cover_scratch);
    assert(regions.cover_scratch % memory.unit_bytes == 0);
    assert(regions.cover_decoders % memory.unit_bytes == 0);
    // The decoders have what the stb C libraries had
    assert(regions.decoders >= 128 << 20);
    // A picture's workspace leaves a quarter of the decoders' region to glyphs
    assert(workspace.bytes_max * 4 <= regions.decoders * 3);
}

/// The regions an App reads in, reserved by the first `assemble` and kept for good:
/// the device assembles one App, and the scenario tests one per scenario, in turn, each
/// reading in the same regions.
var reading: Regions = undefined;
var reading_reserved = false;

fn reserve_reading() !*Regions {
    if (reading_reserved) {
        // The last App closed its book and its library, so the next starts with
        // nothing open
        assert(reading.book.empty());
        assert(reading.pages.empty());
        assert(reading.pages_budget.live == 0);
        assert(reading.scratch.empty());
        assert(reading.library_scratch.empty());
        assert(reading.library_scratch_budget.live == 0);
        assert(reading.cover_scratch.empty());
        assert(reading.cover_scratch_budget.live == 0);
        assert(reading.cover_decoders.empty());
        assert(reading.cover_decoders_budget.live == 0);
        // Every library let go of, only the cover pool and the shared buffers left
        assert(reading.library_budget.live == reading.covers_bytes);
        reading.covers.clear(); // The next App's covers may differ under the same names
        return &reading;
    }
    reading.library = try .reserve("library", .heap, region_bytes.library);
    reading.library_budget = .{
        .name = "library",
        .region = &reading.library,
        .limit = region_bytes.library,
    };
    try reading.covers.init(&reading.library_budget);
    try reading.library_shared.init(&reading.library_budget);
    reading.covers_bytes = reading.library_budget.live;
    assert(reading.covers_bytes >= covers.bytes);
    reading.library_scratch = try .reserve("library scratch", .bump, region_bytes.library_scratch);
    reading.library_scratch_budget = .{
        .name = "library scratch",
        .region = &reading.library_scratch,
        .limit = region_bytes.library_scratch,
    };
    reading.cover_scratch = try .reserve("cover scratch", .bump, region_bytes.cover_scratch);
    reading.cover_scratch_budget = .{
        .name = "cover scratch",
        .region = &reading.cover_scratch,
        .limit = region_bytes.cover_scratch,
    };
    reading.cover_decoders = try .reserve("cover decoders", .bump, region_bytes.cover_decoders);
    reading.cover_decoders_budget = .{
        .name = "cover decoders",
        .region = &reading.cover_decoders,
        .limit = region_bytes.cover_decoders,
    };
    reading.book = try .reserve("book", .bump, region_bytes.book);
    reading.pages = try .reserve("pages", .bump, region_bytes.pages);
    reading.pages_budget = .{
        .name = "pages",
        .region = &reading.pages,
        .limit = region_bytes.pages,
    };
    reading.scratch = try .reserve("scratch", .bump, region_bytes.scratch);
    reading_reserved = true;
    return &reading;
}

/// The decoders' region and budget, reserved by the first call and kept for good: the
/// device and the scenario tests decode in the same region, so a
/// picture or font with no room shows off the device too.
var decoders_region: memory.Region = undefined;
var decoders_budget: memory.Budget = undefined;
var decoders_reserved = false;

/// The budget the font and picture decoders take their memory from, for
/// `decoder_memory.use`.
pub fn decoders() !*memory.Budget {
    if (!decoders_reserved) {
        decoders_region = try .reserve("decoders", .heap, region_bytes.decoders);
        decoders_budget = .{
            .name = "decoders",
            .region = &decoders_region,
            .limit = region_bytes.decoders,
        };
        decoders_reserved = true;
    }
    assert(decoders_budget.region == &decoders_region);
    assert(decoders_budget.limit == decoders_region.bytes.len);
    return &decoders_budget;
}

/// The glyph cache and its regions, made by the first call and kept for good, as the
/// decoders' are: the device and the scenario tests draw through the
/// same one.
var glyphs: glyph_cache.Reserved = undefined;
var glyphs_reserved = false;

/// Gives every font the glyph cache, reserved by the first call: before any text is
/// measured or drawn.
pub fn use_glyph_cache() !void {
    if (!glyphs_reserved) {
        try glyphs.reserve(.default, region_bytes.glyphs, region_bytes.glyph_scratch);
        glyphs_reserved = true;
    }
    // The cache took its table and cells once, and nothing since
    assert(glyphs.budgets[0].live <= region_bytes.glyphs);
    assert(glyphs.cache.scratch == &glyphs.budgets[1]);
    glyph_cache.use(&glyphs.cache);
}

/// The files of the faces PDF text is drawn in where its fonts aren't embedded and the
/// program doesn't carry them (render/stand_in.zig `Faces`): the CJK face's and the
/// symbols face's.
pub const StandInPaths = struct {
    cjk: [*:0]const u8,
    symbols: [*:0]const u8,
};

/// Those files beside the app, where its package puts them.
pub const stand_in_paths: StandInPaths = .{
    .cjk = platform.storage.app_dir ++ "/" ++ paths.app.cjk_face,
    .symbols = platform.storage.app_dir ++ "/" ++ paths.app.symbols_face,
};

/// The faces PDF text is drawn in where its fonts aren't embedded (render/stand_in.zig):
/// the CJK face and the symbols face mapped from the files `files` names and kept
/// mapped for good, each when it's there and reads as a font; else none, its glyphs
/// left out. Mapped, each is read in only as its glyphs are found and drawn, and the
/// system lets those pages go as it needs.
pub fn stand_in_faces(files: StandInPaths) stand_in.Faces {
    const faces: stand_in.Faces = .{
        .cjk = mapped_face(files.cjk, "CJK"),
        .symbols = mapped_face(files.symbols, "symbols"),
    };
    if (faces.cjk) |face| assert(face.glyph_count > 0);
    if (faces.symbols) |face| assert(face.glyph_count > 0);
    return faces;
}

/// The face in the file at `face_path`, mapped and kept mapped for good; null, said in
/// the log as the `what` face, when it isn't there or doesn't read as a font.
fn mapped_face(face_path: [*:0]const u8, what: []const u8) ?truetype.Info {
    assert(face_path[0] != 0); // A path, as file.map takes it
    assert(what.len > 0);
    const data = file.map(face_path) catch |err| {
        log.info("no {s} face: {s}", .{ what, @errorName(err) });
        return null;
    };
    const face = if (sfnt.tables_inside(data)) truetype.init(data) else null;
    if (face == null) {
        log.info("no {s} face: not a font", .{what});
        file.unmap(data);
    }
    return face;
}

/// The font files the interface and a book's fallback text are drawn with.
pub const FontFiles = struct {
    book: []const u8, // The book's regular face, for text with no typeface of its own
    book_bold: []const u8, // For titles set in the reading face
    ui: []const u8, // The interface's regular face
    ui_bold: []const u8,
};

/// The fonts an App points at, at their sizes. Lives as long as the App.
pub const Kit = struct {
    body: Font,
    note_font: Font,
    footer: Font, // Under the page: interface text
    reference: Font, // Note marks in the text: the book's own face
    title: Font,
    small: Font,
    caption: Font,
    hero: Font,
    cover_type: Font,

    /// Line heights, as a share of the text's size: the page's open for reading, a
    /// note's a little closer, the interface's closer still.
    pub const body_leading = 1.35;
    const note_leading = 1.3;
    const ui_leading = style.leading;

    pub fn init(files: FontFiles) !Kit {
        const kit: Kit = .{
            .body = try Font.init(files.book, style.text.body, body_leading),
            .note_font = try Font.init(files.book, style.text.sample, note_leading),
            .footer = try Font.init(files.ui, style.text.footer, ui_leading),
            .reference = try Font.init(files.book, style.text.footer, ui_leading),
            .title = try Font.init(files.ui_bold, style.text.title, ui_leading),
            .small = try Font.init(files.ui, style.text.small, ui_leading),
            .caption = try Font.init(files.ui, style.text.caption, ui_leading),
            .hero = try Font.init(files.book_bold, style.text.hero, ui_leading),
            .cover_type = try Font.init(files.book_bold, style.text.sample, ui_leading),
        };
        // Line heights come from the sizes above: a note sets smaller than the page,
        // and the footer smaller still
        assert(kit.note_font.line_height < kit.body.line_height);
        assert(kit.footer.line_height < kit.note_font.line_height);
        return kit;
    }
};

/// The files an App keeps in its data folder, by full path.
pub const DataFiles = struct {
    buffers: [4][file.own_path_bytes_max]u8 = undefined,
    settings: [:0]const u8 = "",
    speed: [:0]const u8 = "",
    journal: [:0]const u8 = "",
    battery: [:0]const u8 = "",

    /// Fills in the paths for data folder `dir`. `files` must stay where it is after.
    pub fn init(files: *DataFiles, dir: []const u8) !void {
        assert(files.settings.len == 0); // Filled in once
        files.settings = try path_in(&files.buffers[0], dir, paths.data.settings);
        files.speed = try path_in(&files.buffers[1], dir, paths.data.speed);
        files.journal = try path_in(&files.buffers[2], dir, paths.data.journal);
        files.battery = try path_in(&files.buffers[3], dir, paths.data.battery);
        // Each in its own buffer, so none overwrites another
        assert(files.settings.ptr != files.battery.ptr);
    }
};

/// Where an App's parts come from. Everything here must outlive the App.
pub const Parts = struct {
    alloc: std.mem.Allocator, // Counted by app_budget
    app_budget: *memory.Budget,
    work: *Worker,
    screen: *platform.Screen,
    input: *Input,
    kit: *Kit,
    data_dir: []const u8,
    files: *const DataFiles,
    library_path: [*:0]const u8,
    /// The typefaces on offer: the device's alone unless the reader's own were found.
    offered: font_files.Offered = .{},
    /// The faces PDF text is drawn in where its fonts aren't embedded: the Latin ones
    /// alone unless the CJK and symbols faces' files were found (`stand_in_faces`).
    stand_in: stand_in.Faces = .{},
};

/// An App with its buffers made and its saved settings, speed and journal read. The
/// caller may change what differs (where books are, the clock's offset, fonts) and
/// then calls `apply_settings`.
pub fn assemble(parts: Parts) !app.App {
    const kit = parts.kit;
    const pixels = parts.screen.pixels.len;
    assert(pixels > 0);
    assert(parts.files.settings.len > 0); // DataFiles.init ran
    const regions = try reserve_reading();
    // The thread that waits for the panel's refreshes, while memory may still be asked
    // for: its stack is
    try parts.screen.start_waiter();
    const ui = Fonts{
        .title = &kit.title,
        .small = &kit.small,
        .caption = &kit.caption,
        .hero = &kit.hero,
        .cover = &kit.cover_type,
    };
    // The reading page's, on the scale; its side margins come from the reader's
    // settings (app.zig `apply_settings`), the default ones until then
    const layout: text.Layout = .{
        .margin_x = settings_model.margins[(settings_model.Settings{}).margin],
        .margin_top = style.reading.top,
        .margin_bottom = style.reading.bottom,
        .indent = style.reading.indent,
        .underline = .{
            .thick_px = style.reading.underline_thick,
            .above_foot_px = style.reading.underline_above_foot,
        },
        .reference = &kit.reference,
    };
    const user: user_data.UserData = .load(.{
        .settings = .at(parts.files.settings),
        .speed = .at(parts.files.speed),
        .journal = .at(parts.files.journal),
    });
    const families = parts.offered.families;
    const chosen = user.settings.family_index(families);
    return .{
        .alloc = parts.alloc,
        .app_budget = parts.app_budget,
        .regions = regions,
        .work = parts.work,
        .display = try display.Display.init(parts.alloc, parts.screen),
        .input = parts.input,
        .body = &kit.body,
        .note_font = &kit.note_font,
        .footer = &kit.footer,
        .ui = ui,
        .lock_kept = try .init(parts.alloc, @intCast(pixels)),
        .state_dir = parts.data_dir,
        .wifi_note = try NotePath.in(parts.data_dir),
        .languages = .{ .dir = parts.data_dir },
        .typefaces = .{ .offered = parts.offered },
        .stand_in = parts.stand_in,
        .library_path = parts.library_path,
        .documents = platform.storage.documents,
        .battery_path = parts.files.battery,
        .user = user,
        // The Aa sheet opens on the page of typefaces with the one chosen, and stays on
        // whichever the reader turns to after
        .aa_kept = .{ .family_first = aa.family_page_of(families, chosen) },
        .layout = layout,
    };
}

/// A JPEG of `width` x `height`, mid gray, in YCbCr at 4:2:0 as cameras write them:
/// every coefficient zero, so its scans are all zero bytes. A progressive one has a
/// scan of every component's DC, then one of the brightness's AC.
fn test_jpeg(alloc: std.mem.Allocator, width: u16, height: u16, progressive: bool) ![]u8 {
    assert(width > 0);
    assert(height > 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const jfif = [_]u8{ 0xff, 0xe0, 0, 16, 'J', 'F', 'I', 'F', 0, 1, 1, 0, 0, 1, 0, 1, 0, 0 };
    try out.appendSlice(alloc, &(.{ 0xff, 0xd8 } ++ jfif ++ .{ 0xff, 0xdb, 0, 67, 0 }));
    try out.appendNTimes(alloc, 1, 64); // Every quantizer 1
    const width_bytes: [2]u8 = @bitCast(std.mem.nativeToBig(u16, width));
    const height_bytes: [2]u8 = @bitCast(std.mem.nativeToBig(u16, height));
    const frame: u8 = if (progressive) 0xc2 else 0xc0;
    try out.appendSlice(alloc, &.{
        0xff,
        frame,
        0,
        17,
        8,
        height_bytes[0],
        height_bytes[1],
        width_bytes[0],
        width_bytes[1],
        3,
    });
    try out.appendSlice(alloc, &.{ 1, 0x22, 0, 2, 0x11, 0, 3, 0x11, 0 });
    // One code each, a 0 bit: for DC "no change", for AC "end of block"
    try out.appendSlice(alloc, &.{ 0xff, 0xc4, 0, 2 + 2 * 18 });
    for ([_]u8{ 0x00, 0x10 }) |table| {
        try out.appendSlice(alloc, &.{ table, 1 });
        try out.appendNTimes(alloc, 0, 16); // 15 more lengths, none; then the symbol 0
    }
    const mcus = div_ceil(u64, width, 16) * div_ceil(u64, height, 16);
    const all = [_]u8{ 0xff, 0xda, 0, 12, 3, 1, 0, 2, 0, 3, 0 };
    if (progressive) {
        try test_jpeg_scan(alloc, &out, &(all ++ .{ 0, 0, 0 }), mcus * 6);
        const luma_blocks = div_ceil(u64, width, 8) * div_ceil(u64, height, 8);
        const luma = [_]u8{ 0xff, 0xda, 0, 8, 1, 1, 0, 1, 63, 0 };
        try test_jpeg_scan(alloc, &out, &luma, luma_blocks);
    } else {
        try test_jpeg_scan(alloc, &out, &(all ++ .{ 0, 63, 0 }), mcus * 6 * 2);
    }
    try out.appendSlice(alloc, &.{ 0xff, 0xd9 });
    return out.toOwnedSlice(alloc);
}

fn test_jpeg_scan(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    header: []const u8,
    bits: u64,
) !void {
    assert(header.len >= 10);
    assert(bits > 0);
    try out.appendSlice(alloc, header);
    try out.appendNTimes(alloc, 0, @intCast(div_ceil(u64, bits, 8)));
}

/// A `side` x `side` RGB PNG, black, its data stored uncompressed in IDAT chunks of
/// `chunk` bytes, as libpng writes them: a joined copy is as large as the pixels' data.
fn test_png(alloc: std.mem.Allocator, side: u32, chunk: u32) ![]u8 {
    assert(side > 0);
    assert(chunk > 0);
    const raw_size = side * (1 + side * 3); // Each row: filter 0, then its samples
    // A zlib stream of the rows' zeros in stored blocks
    const raw = try alloc.alloc(u8, raw_size);
    defer alloc.free(raw);
    @memset(raw, 0);
    var deflated: std.Io.Writer.Allocating = .init(alloc);
    defer deflated.deinit();
    try inflate.write_stored(&deflated.writer, raw, true);
    var stream: std.Io.Writer.Allocating = .init(alloc);
    defer stream.deinit();
    try inflate.write_zlib(&stream.writer, raw, deflated.written());
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(png.signature);
    const header = records.bytes_of(png.HeaderChunk, .{
        .width = side,
        .height = side,
        .depth = 8,
        .colour = .{ .palette = false, .colour = true, .alpha = false, .above = 0 },
        .compression = png.method_only,
        .filter = png.method_only,
        .interlace = png.interlace_none,
    }, .big);
    try png_write.chunk(&out.writer, "IHDR", &header);
    const data = stream.written();
    const chunks: u32 = @intCast(div_ceil(u64, data.len, chunk));
    for (0..chunks) |index| {
        const at = index * chunk;
        const end = @min(at + chunk, data.len);
        try png_write.chunk(&out.writer, "IDAT", data[at..end]);
    }
    try png_write.chunk(&out.writer, "IEND", "");
    return out.toOwnedSlice();
}

test "the decoders' region decodes the largest pictures stb decoded in its 128 MB" {
    var region = try memory.Region.reserve("decoders", .heap, region_bytes.decoders);
    defer region.release();
    var budget = memory.Budget{
        .name = "decoders",
        .region = &region,
        .limit = region_bytes.decoders,
    };
    // Through the app's own way in: its workspace limit, and the smaller decode it
    // falls back to, which a picture's full width below shows wasn't needed
    decoder_memory.use(&budget);
    defer decoder_memory.stop_using(&budget);
    const alloc = std.testing.allocator;
    const Kind = enum { baseline, progressive, png };
    const Case = struct { width: u16, height: u16, kind: Kind };
    const cases = [_]Case{
        // Turned down by a 64 MB region: stb took 28 to 65 MB for these
        .{ .width = 4000, .height = 6000, .kind = .baseline },
        .{ .width = 3000, .height = 4000, .kind = .progressive },
        .{ .width = 3000, .height = 3000, .kind = .png },
        // Near the largest stb read in 128 MB: it took 120 MB, and 114
        .{ .width = 8000, .height = 6000, .kind = .baseline },
        .{ .width = 4000, .height = 5200, .kind = .progressive },
    };
    for (cases) |case| {
        const data = switch (case.kind) {
            .baseline => try test_jpeg(alloc, case.width, case.height, false),
            .progressive => try test_jpeg(alloc, case.width, case.height, true),
            .png => try test_png(alloc, case.width, 8 << 10),
        };
        defer alloc.free(data);
        budget.peak = 0;
        const picture = image.decode_gray(budget.allocator(), data) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u32, case.width), picture.width);
        try std.testing.expectEqual(@as(u32, case.height), picture.height);
        budget.allocator().free(picture.pixels);
        try std.testing.expectEqual(@as(u64, 0), budget.live);
        try std.testing.expect(budget.peak < region_bytes.decoders / 2); // 61 MB at most
    }
}
