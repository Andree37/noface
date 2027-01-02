//! What runs a scenario: the family's fake device (scenarios/family.zig `Fake`) in a
//! folder of its own, the real app on a screen in memory, the steps played on a clock
//! it moves itself, and what came of them, read back for the checks.
const std = @import("std");
const layout = @import("layout");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
const path_in_allocated = @import("../base/path.zig").path_in_allocated;
const file = @import("../sys/file.zig");
const dry_run = @import("../sys/dry_run.zig");
const own_paths = @import("../sys/paths.zig");
const font_files = @import("../font_files.zig");

const test_paths = @import("../sys/test_paths.zig");
const image = @import("../gfx/image.zig");
const pgm = @import("../base/pgm.zig");
const library_ui = @import("../ui/library.zig");
const app = @import("../app.zig");
const platform = @import("../platform.zig");
const offers_model = @import("../model/offers.zig");
const touch_zones = @import("../input/touch.zig");
const input_mod = @import("../input/input.zig");
const decoder_memory = @import("../gfx/decoder_memory.zig");
const Worker = @import("../sys/worker.zig").Worker;
const memory = @import("../base/memory.zig");
const catalog = @import("../model/catalog.zig");
const settings_model = @import("../model/settings.zig");
const stats = @import("../model/stats.zig");
const journal_model = @import("../model/journal.zig");
const state = @import("../sys/state.zig");
const user_data = @import("../user_data.zig");
const page_store = @import("../screens/reader/page_store.zig");
const session = @import("../screens/reader/session.zig");
const os = @import("../sys/os.zig");
const reader = @import("../screens/reader.zig");
const library_screen = @import("../screens/library.zig");
const screen_loop = @import("../screens/screen.zig");
const style = @import("../ui/style.zig");
const toolbar = @import("../ui/toolbar.zig");
const dictionary = @import("../model/dictionary.zig");
const family = @import("family.zig");
const Fake = family.Fake;
const world_model = @import("../testing/world.zig");
const setup = @import("../setup.zig");
const linux = @import("../sys/calls.zig");
const book_model = @import("../model/book.zig");
const placed = @import("../screens/placed.zig");
const online = @import("../screens/online.zig");
const sync_health = @import("../model/sync_health.zig");
const test_books = @import("../testdata/books.zig");
const device = @import("../model/device.zig");
/// How many grays a pixel may stray from its reference's: fonts render a little differently
/// from one computer to the next.
const snapshot_gray_slack = 48;
/// How many pixels a snapshot holds for each one that may stray further: so few may that a
/// short line of text added or lost is seen.
const snapshot_pixels_per_miss = 5000;
/// When a place a scenario sets as read before was last opened (November 2023): before
/// any run, so a book opened in one reads later.
const read_before_opened = 1_700_000_000;
const go_regular = @embedFile("../testdata/fonts/Go-Regular.ttf");
const hidden = @import("../model/hidden.zig");
const go_bold = @embedFile("../testdata/fonts/Go-Bold.ttf");
const taps = @import("taps.zig");
const Step = taps.Step;
const away_from_word = taps.away_from_word;
const height = taps.height;
const hold = taps.hold;
const tap = taps.tap;
const width = taps.width;

/// The test books, by what a scenario reads: three chapters of plain text, or one with a
/// footnote and a picture.
pub const TestBook = enum {
    scenario,
    notes,
    /// A book of the device's own: in its family's format, named by its own software
    /// (scenarios/family.zig `device_book`).
    device_own,
    /// A PDF copied over the cable, its pages laid out by the file. Its file ends in
    /// ".pdf".
    pdf,
    /// A PDF locked to open: its password "user", or the author's, "owner".
    locked_pdf,

    fn bytes(b: TestBook, alloc: std.mem.Allocator) ![]const u8 {
        const found = switch (b) {
            .scenario => test_books.scenario,
            .notes => test_books.notes,
            .pdf => test_books.pages,
            .locked_pdf => test_books.locked,
            .device_own => try family.device_book.bytes(alloc),
        };
        assert(found.len > 0);
        return found;
    }

    /// The book as the device's catalog lists it, or as noface's walk finds a file copied
    /// over the cable.
    fn names(b: TestBook) Names {
        const n: Names = switch (b) {
            .scenario, .notes => .{ .key = "", .kind = "", .guid = "", .origin = epub_found },
            .pdf => .{ .key = "", .kind = "", .guid = "", .origin = pdf_found },
            .locked_pdf => .{ .key = "", .kind = "", .guid = "", .origin = locked_found },
            .device_own => .{
                .key = family.device_book.key,
                .kind = family.device_book.kind,
                .guid = family.device_book.guid,
            },
        };
        assert((n.key.len > 0) == (n.origin == .device));
        assert((n.kind.len > 0) == (n.origin == .device));
        return n;
    }

    const epub_found: catalog.Origin = .{ .walked = .epub };
    const pdf_found: catalog.Origin = .{ .walked = .pdf };
    const locked_found: catalog.Origin = .{ .walked = .locked_pdf };

    const Names = struct {
        key: []const u8,
        kind: []const u8,
        guid: []const u8,
        origin: catalog.Origin = .device,
    };
};

/// What a run left behind, for the checks.
pub const Outcome = struct {
    saved: state.State,
    updates: u32,
    /// Whether noface's "I turned Wi-Fi off" note is still there.
    wifi_note_left: bool,
    /// Whether the dictionary was opened for a word.
    looked_up: bool,
    /// Whether it still asks to download a missing dictionary.
    offers_dictionary: bool,
    /// How long the run took, by the wall clock.
    ms: u64,
    /// Whether the screen at the end matched its reference image, if one was asked for.
    looks_right: bool,
    /// The screen at the end, hashed.
    screen_hash: u64,
    /// Whether the first two books were opened, and whether they were marked finished.
    opened: [2]bool,
    finished: [2]bool,
    /// How many of each are saved for the book.
    highlights: u32,
    bookmarks: u32,
    /// The most of the book's region, and of the pages', in use at once.
    book_peak: u64,
    pages_peak: u64,
    /// Digests of the page breaks saved for the book and of its notes file, 0 for none.
    breaks: u64,
    notes: u64,
    /// Books hidden from the library, as its file lists them (model/hidden.zig).
    hidden: u32,
    /// Whether every file made unreadable is still there, unread and unwritten.
    unreadable_kept: bool,
    /// Whether the first book's place, made unreadable, was never written over.
    place_kept: bool,
    /// When the book read alone was last opened, as its record says after the run: 0
    /// when no save of its place landed. A library's run reads none of it.
    book_last: u64,
    /// Pages the speed saved in its file has counted.
    saved_speed_pages: u32,
    /// The most of the app's region in use at once, this run or before.
    app_peak: u64,
    /// The pages buffered at the end, as `World.pages_into` asks.
    shown: [3]?Shown,
    /// Running's pace, once it has one.
    running_pace: ?f64,
    /// Whether the device was held awake as the steps ran out, before noface stopped.
    awake_at_end: bool,
    /// What a book laid out by its file was read to hold had been saved as the steps ran
    /// out, before noface was told to stop and closed the book (reader/fixed_store.zig).
    fixed_saved_at_end: bool,
    /// Pages the reader's speed in the hand has counted.
    speed_pages: u32,
    /// Where the app last placed what moves with the page, by `placed.What`: a note's
    /// mark, a picture, a highlight's Delete bubble.
    placed: [placed_kinds]?style.Point,
    /// Whether the book's minutes left, as the log said each page read on, ever rose.
    time_left_rose: bool,
    /// The book's pages once its layout in idle moments ended, as the log said it
    /// (`session.laid_out_log`): null when it didn't end in the run.
    laid_out_pages: ?u32,
    /// The library's page turns as the log said them (`LibraryTurns`).
    library_turns: LibraryTurns,
    library_notices: LibraryNotices,
    /// The longest a wake took to be shown, on the test clock, as the log said each
    /// (screens/screen.zig `woke_log`): null with none.
    woke_ms_max: ?u64,
    /// How often the log the app wrote said each of what may be wrong with the device's
    /// downloads and syncs (screens/online.zig `health_log`).
    health_said: HealthSaid,
    /// What the fake device saw noface do, by feature, its `sets` copied where
    /// `World.sets_into` says.
    seen: World.Seen,
    /// Those in use at the end, and as the settings file has them.
    settings: settings_model.Settings,
    saved_settings: settings_model.Settings,
};

/// The app's messages in a scenario's folder, as noface's own log on the device.
pub const app_log = "noface.log";
pub const placed_kinds = std.enums.values(placed.What).len;

/// A page drawn, and its words where they were drawn.
pub const Shown = struct { page: u32, words: []const book_model.Word };

/// The most books a scenario puts in the documents folder.
pub const books_max = @max(shelf_books, three_pages_books);
/// Enough books to page through three pages of the library: the hero with a first page full
/// under it, a second full, and one over.
pub const three_pages_books = 1 + library_ui.grid_size(true) + library_ui.grid_size(false) + 1;
/// The books in the library's picture (looks.zig).
pub const shelf_books = 6;

/// Where a scenario begins: the app's folder and books, and how the fake device starts.
pub const World = struct {
    /// The web a scenario's fetches reach.
    pub const Web = world_model.Web;
    /// How the device's own software starts, by feature (testing/world.zig).
    pub const Device = world_model.Device;
    /// What it saw noface do, by feature.
    pub const Seen = world_model.Seen;

    device: Device = .{},
    /// The web its fetches reach (testing/world.zig `Web`): none by default.
    web: world_model.Web = .{},
    /// A dictionary there, so holding a word opens its sheet straight away.
    dictionary: bool = false,
    /// The books in the documents folder, all the scenario book under these names. A
    /// scenario that starts in a book opens the first.
    books: []const []const u8 = &.{"book.epub"},
    /// What each of them is.
    book: TestBook = .scenario,
    /// An EPUB the scenario made itself (made_book.zig), written for each of the books in
    /// place of `book`'s.
    custom_epub: ?[]const u8 = null,
    /// Keeps every setting noface changed on the device, in this memory, for the
    /// outcome's `seen.sets`.
    sets_into: ?std.mem.Allocator = null,
    /// Starts in the library, not in the first book.
    library: bool = false,
    /// Runs as a device test does (`noface-launch e2e`): the device tests' switch on,
    /// nothing written into the device's own records nor any sync asked (sys/dry_run.zig).
    device_tests: bool = false,
    /// Typefaces of the reader's own offered after the device's, as from its fonts
    /// folder: each the test font under its own name ("Own 1", "Own 2", ...).
    own_typefaces: u32 = 0,
    /// A book read a while already, so the library shows it to continue, and it opens at its
    /// place, the rest of it laid out on ticks.
    read_before: ?ReadBefore = null,
    /// The first book's notes file before the run, as a sync or an older noface could
    /// have left it: "<highlight|bookmark> <id> <start> <end>" lines. Empty for none.
    notes_before: []const u8 = "",
    /// What the pages' region lets a layout after a settings change take: less than
    /// the device's makes that layout run out of room.
    pages_bytes: u64 = setup.region_bytes.pages,
    /// Room left in the app's budget once it's assembled, when it's to run out (the
    /// device's whole budget when null).
    app_bytes_spare: ?u64 = null,
    /// What an earlier run left in the scenario's folder, its documents' and its data's
    /// both, made in it before the app starts, by the code that writes it: none for null.
    left_before: ?*const fn (dir: [:0]const u8) anyerror!void = null,
    /// Files of the data folder that are there but can't be read, as on a drive that
    /// fails a read: each a link to itself, which noface must never write over.
    unreadable: []const []const u8 = &.{},
    /// The first book's place file there but unreadable, as `unreadable` makes its files.
    place_unreadable: bool = false,
    /// The first book's place can't be saved: the file it's written beside first, to be
    /// renamed over it, can't be made, as on a drive that refuses a write.
    place_unwritable: bool = false,
    /// Where the pages in the app's page buffers at the end are copied, for a scenario
    /// that looks at the words drawn: the run's own memory is gone once it returns.
    pages_into: ?std.mem.Allocator = null,
    /// One of the reader's own books, opened where it is (never written to), with the
    /// device's own fonts, its notes as `device.notes` has them: the self-test's.
    real_book: ?catalog.Entry = null,
    /// The reader has bold word starts on, which lay words out at other widths.
    bold_starts: bool = false,
    /// The reader's text size (settings.zig `sizes`): the largest makes the most pages
    /// of the test book, on a screen of any size.
    text_size: u32 = (settings_model.Settings{}).size,
    /// Compares the screen at the end with the reference image of this name.
    snapshot: ?Snapshot = null,
    /// The reader's speed, as learned before the run: a new reader's by default.
    speed: stats.Speed = .{},
    /// Days read before the run, in the reading journal: none by default.
    read_days: []const ReadDay = &.{},
    /// "Show time left" (Aa, More), on as shipped.
    time_left: bool = true,
    /// Whether each refresh takes the panel's quickest time on the test clock, so a touch
    /// made while one runs finds it running, or is done as it's sent.
    panel_takes_time: bool = false,
};

/// How long a refresh takes in a world whose panel takes time (`World.panel_takes_time`).
const panel_refresh_us = device.refreshes(device.target).quickest_ms * std.time.us_per_ms;
/// How long a wait for the driver takes there: the longest full refresh, as the panel's
/// wait gives one that can't say it's done (panels/kindle_hwtcon.zig `wait_idle`).
const panel_driver_us = device.refreshes(device.target).full_ms_max * std.time.us_per_ms;

/// A day read before the run: how many days before today, and for how long.
pub const ReadDay = struct { days_ago: u32, minutes: u32 };

/// Which book was read before, and its place, as its state file keeps it.
pub const ReadBefore = struct {
    book: u32 = 0,
    para: u32 = 0,
    byte: u32 = 0,
    /// Words from the place to the end, as noface saves them with the place.
    words_left: ?u64 = null,
    /// The book's own speed learned, as saved with the place: none when null.
    speed: ?stats.BookSpeed = null,
};

/// One of the reader's own books, as the self-test opens it.
pub const RealBook = struct {
    /// Its row in the book list, whose key finds its notes; an EPUB's made from its path
    entry: catalog.Entry,
    /// The device's answers for its notes, read before the run, in which the fake device
    /// answers: unreadable when the database gave no whole answer.
    notes: world_model.NotesStart = .{},
};

/// Built as noface-scenarios (GitHub's tests) rather than inside noface: only then are
/// the reference images carried, so they don't weigh on the app.
const with_snapshots = @import("root") == @import("../scenarios.zig");

/// The model this build is laid out for, whose screens and page breaks are recorded in
/// src/testdata/recorded/<model>/ (docs/DEVELOPING.md).
pub const layout_model = layout.model;
const recorded_dir = "../testdata/recorded/" ++ layout.model ++ "/";

/// Where the test book's pages break, as recorded for this model: as shipped, and with
/// bold word starts on, which set words in other widths.
pub const Breaks = struct { plain: u64, bold_starts: u64 };
pub const recorded_breaks: Breaks = breaks: {
    @setEvalBranchQuota(10_000);
    var lines = std.mem.tokenizeScalar(u8, @embedFile(recorded_dir ++ "breaks.txt"), '\n');
    const plain = std.fmt.parseInt(u64, lines.next().?, 16) catch
        @compileError(recorded_dir ++ "breaks.txt: its first line isn't a hex digest");
    const bold_starts = std.fmt.parseInt(u64, lines.next().?, 16) catch
        @compileError(recorded_dir ++ "breaks.txt: its second line isn't a hex digest");
    break :breaks .{ .plain = plain, .bold_starts = bold_starts };
};

/// The folder NOFACE_WRITE_SNAPSHOTS names, where each snapshot's screen is written as
/// <name>.pgm to make new reference images, compared with none.
pub var write_snapshots: ?[]const u8 = null;

/// What each scenario asks of the fake device, as recorded for its family: a
/// "## <scenario>" line, then the commands of each of its runs after a "-- run" line.
const recorded_calls = if (with_snapshots) family.calls_file else "";

/// The commands of the scenario under way, every run of it (`calls_keep`), on the
/// harness's own memory.
var calls_now: std.ArrayList(u8) = .empty;
var calls_overflow: bool = false;
/// What NOFACE_WRITE_SNAPSHOTS writes as calls.txt: every scenario's, in order.
var calls_written: std.ArrayList(u8) = .empty;

/// A run's commands, kept as it ends.
fn calls_keep(fake: *const Fake) void {
    const calls = fake.calls() orelse {
        calls_overflow = true;
        return;
    };
    if (calls_now.items.len + calls.len > Fake.calls_bytes_max) calls_overflow = true;
    if (calls_overflow) return;
    const alloc = std.heap.smp_allocator;
    calls_now.appendSlice(alloc, "-- run\n") catch {
        calls_overflow = true;
    };
    calls_now.appendSlice(alloc, calls) catch {
        calls_overflow = true;
    };
}

/// A scenario starts: none of its commands kept yet.
pub fn calls_begin() void {
    calls_now.clearRetainingCapacity();
    calls_overflow = false;
    assert(calls_now.items.len == 0);
}

/// Whether the commands scenario `name` asked are those recorded for it, where they're
/// carried; while writing snapshots, they're kept to write (`calls_write`).
pub fn calls_end(name: []const u8) bool {
    assert(name.len > 0);
    if (calls_overflow) {
        std.debug.print("    more commands than a transcript holds\n", .{});
        return false;
    }
    if (write_snapshots != null) {
        const alloc = std.heap.smp_allocator;
        calls_written.print(alloc, "## {s}\n{s}", .{ name, calls_now.items }) catch return false;
        return true;
    }
    if (!with_snapshots) return true;
    const recorded = calls_section(recorded_calls, name) orelse {
        std.debug.print("    no commands recorded for it in calls.txt\n", .{});
        return false;
    };
    return calls_same(recorded, calls_now.items);
}

/// The commands recorded for scenario `name` in `all`, or null for none.
fn calls_section(all: []const u8, name: []const u8) ?[]const u8 {
    assert(name.len > 0);
    var line_buffer: [512]u8 = undefined;
    const after_another = std.fmt.bufPrint(&line_buffer, "\n## {s}\n", .{name}) catch return null;
    const heading = after_another[1..];
    const start = if (std.mem.startsWith(u8, all, heading))
        0
    else if (std.mem.indexOf(u8, all, after_another)) |at| at + 1 else return null;
    const body = all[start + heading.len ..];
    const end = if (std.mem.startsWith(u8, body, "## "))
        0
    else if (std.mem.indexOf(u8, body, "\n## ")) |at| at + 1 else body.len;
    const section = body[0..end];
    assert(section.len <= all.len);
    return section;
}

/// Whether the commands run match those recorded, the first that differs said if not.
fn calls_same(recorded: []const u8, now: []const u8) bool {
    if (std.mem.eql(u8, recorded, now)) return true;
    var want = std.mem.splitScalar(u8, recorded, '\n');
    var got = std.mem.splitScalar(u8, now, '\n');
    const lines_max = recorded.len + now.len + 1;
    for (1..lines_max + 1) |line| {
        const w = want.next() orelse "(end)";
        const g = got.next() orelse "(end)";
        if (std.mem.eql(u8, w, g)) continue;
        const said = "    command {d} differs from calls.txt\n      was {s}\n      now {s}\n";
        std.debug.print(said, .{ line, w, g });
        return false;
    }
    return false;
}

/// Writes every scenario's commands, kept as they ran, as <dir>/calls.txt.
pub fn calls_write() void {
    const dir = write_snapshots orelse return;
    var path_buffer: [512]u8 = undefined;
    const path = path_in(&path_buffer, dir, "calls.txt") catch return;
    if (!file.write_small(path, calls_written.items)) {
        std.debug.print("calls.txt not written to {s}\n", .{dir});
    }
}

pub fn reference_image(comptime name: []const u8) []const u8 {
    if (!with_snapshots) return "";
    return @embedFile(recorded_dir ++ name ++ ".png");
}

/// The screens compared with a reference image, src/testdata/recorded/<model>/<name>.png,
/// each recorded for the models whose family offers what it needs (`snapshot_needs`).
pub const Snapshot = enum {
    page,
    toolbar,
    @"aa-font",
    @"aa-themes",
    @"aa-own-settings",
    @"aa-running",
    panel,
    definition,
    library,
    lock,
    search,
    @"library-search",
    running,
    series,
    note,
    picture,
    @"text-marks",
    @"drawing-words",
    styled,
    tables,
    highlight,
    offer,
    hide,
    filters,
    pin,
    @"hidden-books",
    downloading,
    @"download-ask",
    @"download-coming",
    downloads,
    @"download-tapped",
    @"download-waiting",
    @"download-failed",
    @"download-asked",
    @"download-unconnected",
    @"menu-no-mark",
    @"sync-page",
    @"sync-page-problems",
    @"sync-page-ask",
    @"sync-page-ask-retry",
    @"sync-page-book",
    @"sync-page-unseen",
    @"sync-page-restarting",
    @"sync-page-restarted",
    @"sync-notice",
    @"sync-notice-later-page",
    articles,
    follow,
    @"articles-waiting",
    @"articles-got",
    delete,
    @"panel-library",
    sources,
    @"articles-list",
    @"sources-remove",
    @"stats-book",
    @"stats-reading",
    @"catalog-remove",
    catalog,
    @"catalog-books",
    @"catalog-book",
    @"catalog-saved",
    @"catalog-search",
    @"catalog-results",
    @"catalog-found",
    @"catalog-row-saved",
    @"catalog-search-address",
};

/// What a cloud book's actions, its download from the store and its cards need.
const cloud_books: std.EnumSet(offers_model.Feature) = .initMany(&.{ .catalog, .store });

/// What the device's word on how downloads are getting on needs.
const downloads_told: std.EnumSet(offers_model.Feature) =
    .initMany(&.{ .catalog, .store, .sync_health });

/// What the page of syncs and downloads, and the library's notice of them, need.
const syncs: std.EnumSet(offers_model.Feature) =
    .initMany(&.{ .catalog, .store, .sync_services });

/// What a family must offer for screen `which` to be taken, as the scenarios taking it
/// need: a feature's own screens are recorded only for the models of a family with it.
fn snapshot_needs(which: Snapshot) std.EnumSet(offers_model.Feature) {
    return switch (which) {
        .offer => .initOne(.reading_place),
        .hide, .downloading, .@"menu-no-mark" => cloud_books,
        .@"download-ask", .@"download-coming" => cloud_books,
        .downloads,
        .@"download-tapped",
        .@"download-waiting",
        .@"download-failed",
        .@"download-asked",
        .@"download-unconnected",
        => downloads_told,
        .@"sync-page", .@"sync-page-problems", .@"sync-page-unseen" => syncs,
        .@"sync-page-ask", .@"sync-page-ask-retry", .@"sync-page-book" => syncs,
        .@"sync-page-restarting", .@"sync-page-restarted" => syncs,
        .@"sync-notice", .@"sync-notice-later-page" => syncs,
        .page,
        .toolbar,
        .@"aa-font",
        .@"aa-themes",
        .@"aa-own-settings",
        .@"aa-running",
        .panel,
        .definition,
        .library,
        .lock,
        .search,
        .@"library-search",
        .running,
        .series,
        .note,
        .picture,
        .@"text-marks",
        .@"drawing-words",
        .styled,
        .tables,
        .highlight,
        .filters,
        .pin,
        .@"hidden-books",
        .articles,
        .follow,
        .@"articles-waiting",
        .@"articles-got",
        .delete,
        .@"panel-library",
        .sources,
        .@"articles-list",
        .@"sources-remove",
        .@"stats-book",
        .@"stats-reading",
        .@"catalog-remove",
        .catalog,
        .@"catalog-books",
        .@"catalog-book",
        .@"catalog-saved",
        .@"catalog-search",
        .@"catalog-results",
        .@"catalog-found",
        .@"catalog-row-saved",
        .@"catalog-search-address",
        => .empty,
    };
}

/// Whether `pixels`, the whole screen, match the reference image of `which`, as far as
/// `snapshot_gray_slack` and `snapshot_pixels_per_miss` let them stray.
pub fn matches_reference(alloc: std.mem.Allocator, which: Snapshot, pixels: []const u8) !bool {
    assert(pixels.len == width * height);
    assert(platform.offers.has.supersetOf(snapshot_needs(which)));
    const name = @tagName(which);
    if (write_snapshots) |dir| {
        try matches_reference_write(alloc, dir, name, pixels);
        return true;
    }
    if (!with_snapshots) return true;
    const encoded = switch (which) {
        inline else => |w| if (comptime platform.offers.has.supersetOf(snapshot_needs(w)))
            reference_image(@tagName(w))
        else
            "",
    };
    const want = image.decode_gray(alloc, encoded) orelse return error.BadSnapshot;
    if (want.width != width or want.height != height) return false;
    var off: u32 = 0;
    for (pixels, want.pixels) |got, w| {
        if (@max(got, w) - @min(got, w) > snapshot_gray_slack) off += 1;
    }
    assert(off <= pixels.len);
    if (@as(u64, off) * snapshot_pixels_per_miss > pixels.len) {
        std.debug.print("    {d} pixels differ from the {s} reference\n", .{ off, name });
        return false;
    }
    return true;
}

/// Writes the screen as <dir>/<name>.pgm, for a new reference image.
pub fn matches_reference_write(
    alloc: std.mem.Allocator,
    dir: []const u8,
    name: []const u8,
    pixels: []const u8,
) !void {
    assert(name.len > 0);
    assert(pixels.len == width * height);
    var dir_buf: [256]u8 = undefined;
    os.make_folder(try std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0));
    var name_buf: [256]u8 = undefined;
    const file_name = try std.fmt.bufPrint(&name_buf, "{s}.pgm", .{name});
    var path_buf: [256]u8 = undefined;
    const path = try path_in(&path_buf, dir, file_name);
    var head_buf: pgm.Header = undefined;
    const head = try pgm.header(&head_buf, width, height);
    const out = try alloc.alloc(u8, head.len + pixels.len);
    @memcpy(out[0..head.len], head);
    @memcpy(out[head.len..], pixels);
    if (!file.write_small(path, out)) return error.CantWrite;
}

/// Every word in the scenario book, for a small English dictionary of them, sorted as its
/// lookup needs.
pub const book_words = [_][]const u8{
    "a",     "bright", "chapter", "evening", "garden", "green", "house",  "letter",
    "light", "long",   "morning", "new",     "old",    "page",  "quiet",  "reader",
    "river", "road",   "slow",    "small",   "the",    "turns", "window",
};

comptime {
    for (book_words[0 .. book_words.len - 1], book_words[1..]) |earlier, later| {
        assert(std.mem.order(u8, earlier, later) == .lt);
    }
}

/// A dictionary file, in the format of model/dictionary.zig, with `book_words`.
pub fn write_dictionary(alloc: std.mem.Allocator, path: [*:0]const u8) !void {
    var body: std.ArrayList(u8) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    for (book_words) |w| {
        try offsets.append(alloc, @intCast(body.items.len));
        const definition = "{s}\x00{s}\x00noun\n1 the scenario book's word \"{s}\"\n";
        try body.print(alloc, definition, .{ w, w, w });
    }
    try offsets.append(alloc, @intCast(body.items.len));
    assert(offsets.items.len == book_words.len + 1);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, dictionary.magic);
    var word: [4]u8 = undefined;
    std.mem.writeInt(u32, &word, book_words.len, .little);
    try out.appendSlice(alloc, &word);
    for (offsets.items) |o| {
        std.mem.writeInt(u32, &word, o, .little);
        try out.appendSlice(alloc, &word);
    }
    try out.appendSlice(alloc, body.items);
    assert(dictionary.Dictionary.open(out.items) != null);
    if (!file.write_small(path, out.items)) return error.CantWrite;
}

/// How many books the hidden books' file lists: none when there's no file.
fn hidden_count(a: *const app.App) u32 {
    assert(a.state_dir.len > 0);
    var path_buf: [file.own_path_bytes_max]u8 = undefined;
    const path = hidden.file_path(&path_buf, a.state_dir) catch return 0;
    const content = file.map(path) catch return 0;
    defer file.unmap(content);
    var n: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    while (lines.next()) |l| {
        if (hidden.named(l) != null) n += 1;
    }
    assert(n <= content.len);
    return n;
}

/// How many lines of `kind` the book's notes file holds.
pub fn count_notes(state_path: []const u8, kind: []const u8) u32 {
    assert(kind.len > 0);
    assert(state_path.len > 0);
    var path_buf: [file.own_path_bytes_max]u8 = undefined;
    const path = state.sibling(&path_buf, state_path, .notes) catch return 0;
    const content = file.map(path) catch return 0;
    defer file.unmap(content);
    var n: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, kind)) n += 1;
    }
    return n;
}

pub var run_counter: u32 = 0;

pub fn play(steps: []const Step) !Outcome {
    return play_on(.{}, steps);
}

/// Opens the scenario book in a fresh app on a fake device, its memory reserved and sealed as
/// on the device, plays `steps`, and returns what was saved and what the device was asked.
pub fn play_on(world: World, steps: []const Step) !Outcome {
    assert(world.books.len > 0);
    assert(world.books.len <= books_max);
    if (world.read_before) |before| assert(before.book < world.books.len);
    var harness_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer harness_arena.deinit();
    const harness = harness_arena.allocator();

    var dir_buf: [96]u8 = undefined;
    const dir = try play_on_dir(&dir_buf);
    defer clean_up(dir);
    var book_paths: [books_max][:0]const u8 = undefined;
    try play_on_folder(harness, world, dir, &book_paths);
    var library_buf: [128]u8 = undefined;
    const library_path = try path_in(&library_buf, dir, "library.tsv");

    os.fake_us = 1_000_000_000;
    defer os.fake_us = null;

    var fake = try Fake.init(harness);
    try fake.start(&world.device, world.web, dir);
    fake.install();
    defer fake.release();
    defer calls_keep(&fake);
    var switch_buf: [file.own_path_bytes_max]u8 = undefined;
    dry_run.at = try path_in(&switch_buf, dir, "noface-dry-run");
    defer dry_run.at = own_paths.dry_run;
    if (!dry_run.set(world.device_tests)) return error.CantWrite;

    var state_buf: [file.own_path_bytes_max]u8 = undefined;
    const state_path = try state.path_for(&state_buf, dir, book_paths[0]);
    var fixed_buf: [file.own_path_bytes_max]u8 = undefined;
    const fixed_name = try state.sibling(&fixed_buf, state_path, .fixed);
    const fixed_path = try harness.dupeSentinel(u8, fixed_name, 0);
    const devices = try play_on_devices(harness, steps, &fake, fixed_path);
    if (world.panel_takes_time) {
        devices.screen.memory_refresh_us = panel_refresh_us;
        devices.screen.memory_driver_us = panel_driver_us;
    }

    const decoders_budget = try setup.decoders();
    decoder_memory.use(decoders_budget);
    defer decoder_memory.stop_using(decoders_budget);
    try setup.use_glyph_cache();

    return play_on_app(world, steps, .{
        .harness = harness,
        .dir = dir,
        .library_path = library_path,
        .book_paths = &book_paths,
        .fake = &fake,
        .devices = devices,
    });
}

/// What `play_on` made for a scenario's app, which outlives it.
pub const Stage = struct {
    harness: std.mem.Allocator,
    dir: [:0]const u8,
    library_path: [*:0]const u8,
    book_paths: *const [books_max][:0]const u8,
    fake: *const Fake,
    devices: Devices,
};

/// Assembles the scenario's app on the device's budget, plays the steps in it, and
/// lets it go: what it left, once it has given all of its memory back.
pub fn play_on_app(world: World, steps: []const Step, stage: Stage) !Outcome {
    assert(world.pages_bytes <= setup.region_bytes.pages);
    const kept = try play_on_kept(stage.harness, stage.dir);
    const app_budget = try app_memory();
    const live_before = app_budget.live;
    defer app_budget.limit_to(setup.region_bytes.app);
    var work: Worker = .{ .runs = .in_turn };
    try work.start();
    defer work.stop();
    var a = try setup.assemble(.{
        .alloc = app_budget.allocator(),
        .app_budget = app_budget,
        .work = &work,
        .screen = stage.devices.screen,
        .input = stage.devices.input,
        .kit = kept.kit,
        .data_dir = stage.dir,
        .files = kept.files,
        .library_path = stage.library_path,
        .offered = try own_offered(stage.harness, stage.dir, world.own_typefaces),
    });
    const outcome = outcome: {
        defer a.release();
        if (world.app_bytes_spare) |spare| app_budget.limit_to(app_budget.live + spare);
        try play_on_start(&a, world, stage.dir, stage.book_paths);
        const run = try play_on_sealed(&a, world, stage.book_paths[0], stage.dir);
        const every_step_played = stage.devices.script.at == steps.len;
        try expect(every_step_played, "noface left before the script ended");
        break :outcome try play_on_outcome(&a, world, stage.book_paths, .{
            .alloc = stage.harness,
            .fake = stage.fake,
            .last_screen = stage.devices.last_screen,
            .awake_at_end = stage.devices.keep.awake,
            .fixed_saved_at_end = stage.devices.keep.watched_existed,
            .ms = run.ms,
            .book_last = run.book_last,
            .dir = stage.dir,
        });
    };
    try expect(app_budget.live == live_before, "the app kept memory after it ended");
    return outcome;
}

/// The app's region in the scenarios, reserved by the first and kept for good, with the
/// device's size and limit: an app that needs more than the device gives fails here too.
pub var app_region: memory.Region = undefined;
pub var app_budget_kept: memory.Budget = undefined;
pub var app_reserved = false;

pub fn app_memory() !*memory.Budget {
    if (!app_reserved) {
        const size = setup.region_bytes.app;
        app_region = try .reserve("app", .heap, size);
        app_budget_kept = .{ .name = "app", .region = &app_region, .limit = size };
        app_reserved = true;
    }
    assert(app_budget_kept.region == &app_region);
    assert(app_budget_kept.limit == setup.region_bytes.app);
    return &app_budget_kept;
}

/// Plays the script with memory sealed, as the device runs: any memory asked of the
/// system from here on fails the scenario.
pub fn play_on_sealed(
    a: *app.App,
    world: World,
    book_path: [:0]const u8,
    dir: []const u8,
) !Played {
    assert(!memory.sealed);
    assert(a.app_budget.region != null);
    const late_before = memory.late_requests;
    memory.seal();
    defer memory.sealed = false;
    const run = try play_on_run(a, world, book_path, dir);
    try expect(memory.late_requests == late_before, "memory was asked of the system after startup");
    return run;
}

/// A new folder for a scenario under /tmp, named for this run and process.
pub fn play_on_dir(buffer: []u8) ![:0]const u8 {
    const runs_before = run_counter;
    run_counter += 1;
    var name_buffer: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "scenarios-{d}", .{run_counter});
    const dir = try test_paths.folder_path(buffer, name);
    assert(run_counter > runs_before);
    assert(std.mem.indexOf(u8, dir, name) != null);
    return dir;
}

/// The screen and touches a scenario plays on, and where the screen is kept as the
/// steps left it.
pub const Devices = struct {
    screen: *platform.Screen,
    script: *input_mod.Script,
    input: *platform.Input,
    last_screen: []u8,
    keep: *const Keep,
};

/// A screen in memory and a script of touches, kept in `alloc`, which outlives the App.
pub fn play_on_devices(
    alloc: std.mem.Allocator,
    steps: []const Step,
    fake: *const Fake,
    watched: [:0]const u8,
) !Devices {
    assert(watched.len > 0);
    const screen = try alloc.create(platform.Screen);
    screen.* = try platform.Screen.fake(alloc, width, height);
    const script = try alloc.create(input_mod.Script);
    script.* = .{ .steps = steps };
    const last_screen = try alloc.alloc(u8, width * height);
    @memset(last_screen, 0xff);
    const keep = try alloc.create(Keep);
    keep.* = .{ .screen = screen, .into = last_screen, .fake = fake, .watched = watched };
    script.at_end = .{ .ctx = keep, .call = Keep.call };
    const input = try alloc.create(platform.Input);
    input.* = platform.Input.scripted(.{
        .touch = -1,
        .width = width,
        .height = height,
        .x_max = width,
        .y_max = height,
        .script = script,
    });
    assert(screen.pixels.len == last_screen.len);
    assert(script.stops_given == 0);
    return .{
        .screen = screen,
        .script = script,
        .input = input,
        .last_screen = last_screen,
        .keep = keep,
    };
}

/// The most typefaces of the reader's own a scenario offers.
pub const own_typefaces_max = 16;

/// The device's typefaces, then `count` of the reader's own, each the test font written into
/// the scenario's folder `dir` under a name of its own, kept in `alloc`.
pub fn own_offered(alloc: std.mem.Allocator, dir: []const u8, count: u32) !font_files.Offered {
    assert(count <= own_typefaces_max);
    if (count == 0) return .{};
    const regular = try path_in_allocated(alloc, dir, "own-regular.ttf");
    const bold = try path_in_allocated(alloc, dir, "own-bold.ttf");
    if (!file.write_small(regular, go_regular)) return error.CantWrite;
    if (!file.write_small(bold, go_bold)) return error.CantWrite;
    const names = try alloc.alloc([]const u8, settings_model.builtin_families.len + count);
    @memcpy(names[0..settings_model.builtin_families.len], &settings_model.builtin_families);
    const own = try alloc.alloc([4][:0]const u8, count);
    for (names[settings_model.builtin_families.len..], own, 1..) |*name, *files, n| {
        name.* = try std.fmt.allocPrint(alloc, "Own {d}", .{n});
        files.* = .{ regular, bold, regular, bold };
    }
    const offered: font_files.Offered = .{ .families = .offer(names), .own = own };
    assert(offered.families.count() == settings_model.builtin_families.len + count);
    return offered;
}

/// What an App points at for as long as it lives: its fonts and data file paths.
pub const Kept = struct { kit: *setup.Kit, files: *setup.DataFiles };

/// The test fonts and a scenario's data file paths, kept in `alloc`, which outlives
/// the App: the harness's, as main.zig keeps them outside the App's budget too.
pub fn play_on_kept(alloc: std.mem.Allocator, dir: [:0]const u8) !Kept {
    assert(dir.len > 0);
    const kit = try alloc.create(setup.Kit);
    kit.* = try setup.Kit.init(.{
        .book = go_regular,
        .book_bold = go_bold,
        .ui = go_regular,
        .ui_bold = go_bold,
    });
    const files = try alloc.create(setup.DataFiles);
    files.* = .{};
    try files.init(dir);
    assert(std.mem.startsWith(u8, files.settings, dir));
    return .{ .kit = kit, .files = files };
}

/// Keeps the screen as the script left it, called when its steps run out.
pub const Keep = struct {
    screen: *platform.Screen,
    into: []u8,
    fake: *const Fake,
    /// Whether the device was held awake as the steps ran out, before noface was told
    /// to stop, which lets it sleep whatever was before
    awake: bool = false,
    /// A file looked for as the steps ran out, and whether it was there then.
    watched: [:0]const u8,
    watched_existed: bool = false,

    fn call(ctx: *anyopaque) void {
        const k: *@This() = @ptrCast(@alignCast(ctx));
        assert(k.into.len <= k.screen.pixels.len);
        assert(k.into.len == width * height);
        @memcpy(k.into, k.screen.pixels[0..k.into.len]);
        k.awake = k.fake.held_awake();
        k.watched_existed = file.exists(k.watched);
    }
};

/// When a scenario's books were last changed, which the library takes as when they were
/// added: the start of time, as the fixtures' books, so none sorts by the scenario's clock.
const book_modified_s = 0;

/// Fills a scenario's folder: its books, and the dictionary if asked for (the device's
/// own list is its fake's). `book_paths` gets each book's path, the first the one opened.
pub fn play_on_folder(
    alloc: std.mem.Allocator,
    world: World,
    dir: [:0]const u8,
    book_paths: *[books_max][:0]const u8,
) !void {
    assert(world.books.len <= book_paths.len);
    assert(std.mem.startsWith(u8, dir, "/tmp/"));
    for (world.books, 0..) |name, i| {
        book_paths[i] = try path_in_allocated(alloc, dir, name);
        if (world.real_book == null) {
            const bytes = world.custom_epub orelse try world.book.bytes(alloc);
            if (!file.write_small(book_paths[i], bytes)) return error.CantWrite;
            try test_paths.date_file(book_paths[i], book_modified_s);
        }
    }
    if (world.real_book) |real| book_paths[0] = real.path;
    if (world.dictionary) {
        var dict_buf: [128]u8 = undefined;
        const dict_path = try path_in(&dict_buf, dir, "dict-en");
        try write_dictionary(alloc, dict_path);
    }
    for (world.unreadable) |name| {
        var link_buffer: [file.path_bytes_max]u8 = undefined;
        const link = try path_in(&link_buffer, dir, name);
        if (os.failed(linux.symlink(link, link))) return error.CantWrite;
    }
    if (world.left_before) |leave| try leave(dir);
}

/// Whether every file the scenario made unreadable is still the link it was: open
/// fails on it, where noface renaming its own file over it would make it readable.
pub fn unreadable_kept(world: World, dir: []const u8) !bool {
    assert(dir.len > 0);
    assert(std.fs.path.isAbsolute(dir));
    for (world.unreadable) |name| {
        var link_buffer: [file.path_bytes_max]u8 = undefined;
        const link = try path_in(&link_buffer, dir, name);
        if (!still_unopened(link)) return false;
    }
    return true;
}

/// Whether `path` is still the link to itself a scenario made it, never opened: one
/// gone, emptied or written over is not.
fn still_unopened(path: [*:0]const u8) bool {
    const data = file.map(path) catch |err| switch (err) {
        error.OpenFailed => return true,
        error.NotFound, error.SeekFailed, error.EmptyFile, error.MmapFailed => return false,
    };
    file.unmap(data);
    return false;
}

/// The pages the reader's speed, as saved in its file, has counted.
fn saved_speed_pages(a: *const app.App) u32 {
    var kept = file.Kept.at(a.user.files.speed.path);
    return user_data.load_speed(&kept).speed.pages;
}

/// The reading journal with the days of `read_days` read, counted back from `today`.
fn journal_of(today: i32, read_days: []const ReadDay) journal_model.Journal {
    var j: journal_model.Journal = .{};
    var day_index = read_days.len;
    while (day_index > 0) {
        day_index -= 1;
        const read = read_days[day_index];
        assert(read.days_ago <= today);
        const day = today - @as(i32, @intCast(read.days_ago));
        j.add(day, read.minutes * std.time.s_per_min, read.minutes);
    }
    assert(j.len <= read_days.len);
    return j;
}

/// Sets the App up as a new reader's, in the scenario's folder.
pub fn play_on_start(
    a: *app.App,
    world: World,
    dir: [:0]const u8,
    book_paths: *const [books_max][:0]const u8,
) !void {
    assert(a.display.screen.width == width);
    assert(a.display.screen.height == height);
    a.documents = dir;
    a.logs_placed = true;
    a.checks_copies = true;
    a.regions.book.restart_peak();
    a.regions.pages_budget.limit_to(world.pages_bytes);
    assert(world.text_size < settings_model.sizes.len);
    a.user.settings = .{
        .bold_starts = world.bold_starts,
        .size = world.text_size,
        .time_left = world.time_left,
    };
    a.user.running_pace = null;
    a.user.speed = world.speed;
    a.user.journal = journal_of(a.today(), world.read_days);
    if (world.real_book == null) {
        a.typefaces.stand_in = .{ go_regular, go_bold, go_regular, go_bold };
    }
    try a.apply_settings();

    if (world.notes_before.len > 0) {
        var state_buf: [file.own_path_bytes_max]u8 = undefined;
        const state_path = try a.state_path(&state_buf, book_paths[0]);
        var notes_buf: [file.own_path_bytes_max]u8 = undefined;
        const notes_path = try state.sibling(&notes_buf, state_path, .notes);
        if (!file.write_small(notes_path, world.notes_before)) return error.CantWrite;
    }
    if (world.read_before) |before| {
        var before_buf: [file.own_path_bytes_max]u8 = undefined;
        const before_path = try a.state_path(&before_buf, book_paths[before.book]);
        const saved_before = state.save(&file.Kept.at(before_path), .{
            .para = before.para,
            .byte = before.byte,
            .percent = 5,
            .opened = read_before_opened,
            .seconds = 600,
            .words_left = before.words_left,
            .speed_pages = if (before.speed) |b| b.pages else 0,
            .speed_words = if (before.speed) |b| b.words else 0,
            .speed_ms = if (before.speed) |b| b.ms else 0,
        });
        if (!saved_before) return error.CantWrite;
    }
    if (world.place_unreadable) {
        var place_buf: [file.own_path_bytes_max]u8 = undefined;
        const place_path = try a.state_path(&place_buf, book_paths[0]);
        if (os.failed(linux.symlink(place_path, place_path))) return error.CantWrite;
    }
    if (world.place_unwritable) {
        var place_buf: [file.own_path_bytes_max]u8 = undefined;
        const place_path = try a.state_path(&place_buf, book_paths[0]);
        var beside_buf: [file.path_bytes_max]u8 = undefined;
        const beside = try file.Beside.path_of(&beside_buf, place_path);
        if (os.failed(linux.symlink(beside, beside))) return error.CantWrite;
    }
}

/// Plays the script in the library or the first book, the app's own messages kept out of the
/// run's in the scenario folder's log (`app_log`).
pub fn play_on_run(a: *app.App, world: World, book_path: [:0]const u8, dir: []const u8) !Played {
    assert(book_path.len > 0);
    assert(hidden_stderr == null);
    const names = world.book.names();
    var entry = if (world.real_book) |real| real else catalog.Entry{
        .path = book_path,
        .title = "Scenario Book",
        .author = "noface tests",
        .percent = 0,
        .last = 0,
        .key = names.key,
        .kind = names.kind,
        .guid = names.guid,
        .origin = names.origin,
    };
    assert(std.mem.eql(u8, entry.path, book_path));
    const saved_stderr: i32 = @intCast(linux.dup(stderr));
    hidden_stderr = saved_stderr;
    defer {
        hidden_stderr = null;
        point_stderr_at(saved_stderr);
        os.close(saved_stderr);
    }
    var log_buffer: [file.own_path_bytes_max]u8 = undefined;
    const log_path = try path_in(&log_buffer, dir, app_log);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
    const quiet = linux.open(log_path, flags, 0o644);
    if (!os.failed(quiet)) {
        point_stderr_at(@intCast(quiet));
        os.close(@intCast(quiet));
    }
    const t0 = real_ms();
    if (world.library) {
        try library_screen.run_library(a);
    } else {
        a.quick = platform.status.read(a.quick);
        const progress = try reader.read_book(a, &entry);
        return .{ .ms = real_ms() - t0, .book_last = progress.last };
    }
    return .{ .ms = real_ms() - t0, .book_last = entry.last };
}

/// How long a run took, by the wall clock, and its book's record's last-opened time
/// as the run left it (`Outcome.book_last`).
pub const Played = struct { ms: u64, book_last: u64 };

/// What `play_on_outcome` reads besides the App.
pub const Ran = struct {
    alloc: std.mem.Allocator,
    fake: *const Fake,
    last_screen: []const u8,
    /// As `Keep` found them when the steps ran out.
    awake_at_end: bool,
    fixed_saved_at_end: bool,
    ms: u64,
    book_last: u64,
    /// The scenario's folder.
    dir: []const u8,
};

/// The log the app wrote in the scenario's folder `dir`, mapped (let go of with
/// `file.unmap`), or null when it wrote nothing.
fn app_log_mapped(dir: []const u8) !?[]const u8 {
    assert(dir.len > 0);
    var log_buffer: [file.own_path_bytes_max]u8 = undefined;
    const log_path = try path_in(&log_buffer, dir, app_log);
    const text = file.map(log_path) catch |err| switch (err) {
        error.EmptyFile => return null,
        else => return err,
    };
    assert(text.len > 0);
    return text;
}

/// Whether the book's minutes left ever rose from one page read on to the next, as the
/// log the app wrote in the scenario's folder `dir` says (`session.time_left_log`).
pub fn time_left_rose(dir: []const u8) !bool {
    assert(dir.len > 0);
    const text = (try app_log_mapped(dir)) orelse return false;
    defer file.unmap(text);
    assert(text.len > 0);
    const said = session.time_left_log.start;
    const after = session.time_left_log.end;
    var last: ?u64 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, said)) continue;
        if (!std.mem.endsWith(u8, line, after)) continue;
        assert(line.len >= said.len + after.len);
        const number = line[said.len .. line.len - after.len];
        const minutes = std.fmt.parseInt(u64, number, 10) catch continue;
        if (last) |l| if (minutes > l) return true;
        last = minutes;
    }
    return false;
}

/// The book's pages as its layout in idle moments ended, the last time the log the app
/// wrote says it did (`session.laid_out_log`), or null if it never did.
pub fn laid_out_logged(dir: []const u8) !?u32 {
    assert(dir.len > 0);
    const text = (try app_log_mapped(dir)) orelse return null;
    defer file.unmap(text);
    assert(text.len > 0);
    var pages: ?u32 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, session.laid_out_log)) continue;
        const after = line[session.laid_out_log.len..];
        const end = std.mem.indexOfScalar(u8, after, ' ') orelse continue;
        pages = std.fmt.parseInt(u32, after[0..end], 10) catch continue;
    }
    return pages;
}

/// The library's page turns, as the log the app wrote says: copied from a page drawn ahead or
/// drawn, and each copy as a fresh drawing of its page found it (`App.checks_copies`).
pub const LibraryTurns = struct {
    copied: u32 = 0,
    drawn: u32 = 0,
    /// Pages drawn whole, shown or ahead of a turn.
    pages_drawn: u32 = 0,
    copies_same: u32 = 0,
    copies_unlike: u32 = 0,
    copies_unchecked: u32 = 0,
};

/// The library's page turns, as the log the app wrote in the scenario's folder `dir`
/// says them (screens/library.zig `log_turn`, `check_copy`).
pub fn library_turns_logged(dir: []const u8) !LibraryTurns {
    assert(dir.len > 0);
    var turns: LibraryTurns = .{};
    const text = (try app_log_mapped(dir)) orelse return turns;
    defer file.unmap(text);
    assert(text.len > 0);
    var lines = std.mem.splitScalar(u8, text, '\n');
    const copy_log = library_screen.copy_log;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, copy_log.same)) turns.copies_same += 1;
        if (std.mem.startsWith(u8, line, copy_log.unlike)) turns.copies_unlike += 1;
        if (std.mem.startsWith(u8, line, copy_log.unchecked)) turns.copies_unchecked += 1;
        if (std.mem.startsWith(u8, line, library_screen.draw_log)) turns.pages_drawn += 1;
        if (!std.mem.startsWith(u8, line, library_screen.turn_log)) continue;
        const made = library_screen.turn_made_log;
        if (std.mem.indexOf(u8, line, made.copy) != null) turns.copied += 1;
        if (std.mem.indexOf(u8, line, made.draw) != null) turns.drawn += 1;
    }
    return turns;
}

/// The longest any wake took to be shown, as the log the app wrote in the scenario's
/// folder `dir` says (screens/screen.zig `woke_log`), or null if none was.
pub fn woke_ms_logged(dir: []const u8) !?u64 {
    assert(dir.len > 0);
    const text = (try app_log_mapped(dir)) orelse return null;
    defer file.unmap(text);
    assert(text.len > 0);
    var longest: ?u64 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, screen_loop.woke_log) orelse continue;
        const after = line[at + screen_loop.woke_log.len ..];
        const end = std.mem.indexOfScalar(u8, after, ' ') orelse continue;
        const ms = std.fmt.parseInt(u64, after[0..end], 10) catch continue;
        longest = @max(longest orelse 0, ms);
    }
    return longest;
}

/// The notices the library said, as the log the app wrote says: drawn on a library
/// page, or at once over whatever was on screen.
pub const LibraryNotices = struct { drawn: u32 = 0, at_once: u32 = 0 };

/// The notices the library said, as the log the app wrote in the scenario's folder
/// `dir` says them (screens/library.zig `ready_shown`, `say_at_once`).
pub fn library_notices_logged(dir: []const u8) !LibraryNotices {
    assert(dir.len > 0);
    var notices: LibraryNotices = .{};
    const text = (try app_log_mapped(dir)) orelse return notices;
    defer file.unmap(text);
    assert(text.len > 0);
    const notice_log = library_screen.notice_log;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, notice_log.drawn)) notices.drawn += 1;
        if (std.mem.startsWith(u8, line, notice_log.at_once)) notices.at_once += 1;
    }
    return notices;
}

/// How often each of what may be wrong with the device's downloads and syncs was said.
pub const HealthSaid = std.EnumArray(sync_health.Problem, u32);

/// What the log the app wrote in the scenario's folder `dir` says of the device's
/// downloads and syncs (screens/online.zig `health_log`).
pub fn health_logged(dir: []const u8) !HealthSaid {
    assert(dir.len > 0);
    var said: HealthSaid = .initFill(0);
    const text = (try app_log_mapped(dir)) orelse return said;
    defer file.unmap(text);
    assert(text.len > 0);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        inline for (comptime std.enums.values(sync_health.Problem)) |problem| {
            const start = @field(online.health_log, @tagName(problem));
            if (std.mem.startsWith(u8, line, start)) said.getPtr(problem).* += 1;
        }
    }
    return said;
}

/// Where the app last placed what moves with the page, by `placed.What`, as the log it
/// wrote in the scenario's folder `dir` says.
pub fn placed_logged(dir: []const u8) ![placed_kinds]?style.Point {
    assert(dir.len > 0);
    var placed_at: [placed_kinds]?style.Point = @splat(null);
    const text = (try app_log_mapped(dir)) orelse return placed_at;
    defer file.unmap(text);
    assert(text.len > 0);
    for (std.enums.values(placed.What), &placed_at) |what, *at| {
        at.* = placed.find(text, @tagName(what));
    }
    return placed_at;
}

/// What the fake device saw, its settings copied into `into` to outlive it, or none.
pub fn seen_kept(into: ?std.mem.Allocator, fake: *const Fake) !World.Seen {
    var seen = fake.seen();
    const alloc = into orelse {
        seen.sets = &.{};
        return seen;
    };
    const copied = try alloc.alloc([]const u8, seen.sets.len);
    for (copied, seen.sets) |*c, set| c.* = try alloc.dupe(u8, set);
    assert(copied.len == seen.sets.len);
    seen.sets = copied;
    return seen;
}

/// What a finished run left: in the App, its folder and the fake device.
pub fn play_on_outcome(
    a: *app.App,
    world: World,
    book_paths: *const [books_max][:0]const u8,
    ran: Ran,
) !Outcome {
    assert(ran.last_screen.len == width * height);
    try expect(a.display.screen.updates > 0, "nothing was drawn");
    var state_buf: [file.own_path_bytes_max]u8 = undefined;
    var note_buf: [8]u8 = undefined;
    const state_path = try a.state_path(&state_buf, book_paths[0]);
    var opened: [2]bool = @splat(false);
    var finished: [2]bool = @splat(false);
    for (world.books[0..@min(2, world.books.len)], 0..) |_, i| {
        var b: [file.own_path_bytes_max]u8 = undefined;
        const s = state.look(try a.state_path(&b, book_paths[i]));
        opened[i] = s.opened > read_before_opened;
        finished[i] = s.finished;
    }
    var looks_right = true;
    if (world.snapshot) |name| {
        looks_right = try matches_reference(ran.alloc, name, ran.last_screen);
    }
    return .{
        .seen = try seen_kept(world.sets_into, ran.fake),
        .placed = try placed_logged(ran.dir),
        .time_left_rose = try time_left_rose(ran.dir),
        .laid_out_pages = try laid_out_logged(ran.dir),
        .library_turns = try library_turns_logged(ran.dir),
        .library_notices = try library_notices_logged(ran.dir),
        .woke_ms_max = try woke_ms_logged(ran.dir),
        .health_said = try health_logged(ran.dir),
        .ms = ran.ms,
        .looks_right = looks_right,
        .screen_hash = std.hash.Wyhash.hash(0, ran.last_screen),
        .opened = opened,
        .finished = finished,
        .saved = state.look(state_path),
        .looked_up = a.languages.looked_up(),
        .offers_dictionary = a.user.settings.offer_dictionary,
        .highlights = count_notes(state_path, "highlight"),
        .bookmarks = count_notes(state_path, "bookmark"),
        .book_peak = a.regions.book.end_peak,
        .pages_peak = a.regions.pages_budget.peak,
        .breaks = breaks_digest(state_path),
        .notes = notes_digest(state_path),
        .hidden = hidden_count(a),
        .unreadable_kept = try unreadable_kept(world, ran.dir),
        .place_kept = !world.place_unreadable or still_unopened(state_path),
        .book_last = ran.book_last,
        .saved_speed_pages = saved_speed_pages(a),
        .app_peak = a.app_budget.peak,
        .shown = if (world.pages_into) |into| try pages_shown(into, a) else @splat(null),
        .updates = a.display.screen.updates,
        .running_pace = a.user.running_pace,
        .awake_at_end = ran.awake_at_end,
        .fixed_saved_at_end = ran.fixed_saved_at_end,
        .speed_pages = a.user.speed.pages,
        .settings = a.user.settings,
        .saved_settings = a.user.saved_settings(),
        .wifi_note_left = file.read_system(a.wifi_note.path(), &note_buf).len > 0,
    };
}

/// A digest of the page breaks saved beside the book's state file, of any length, without
/// the key they're saved under or the words saved after them: 0 when none were saved.
pub fn breaks_digest(state_path: []const u8) u64 {
    assert(state_path.len > 0);
    var path_buf: [file.own_path_bytes_max]u8 = undefined;
    const path = page_store.path_for(&path_buf, state_path) catch return 0;
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (os.failed(rc)) return 0;
    const fd: i32 = @intCast(rc);
    defer os.close(fd);
    var header: [page_store.header_len]u8 = undefined;
    const got_header = linux.read(fd, &header, header.len);
    if (os.failed(got_header) or got_header != header.len) return 0;
    var left = page_store.breaks_len(&header) orelse return 0;
    if (left == 0) return 0;
    var h = std.hash.Wyhash.init(0);
    var buf: [4096]u8 = undefined;
    while (left > 0) {
        const want: u32 = @intCast(@min(left, buf.len));
        const got = linux.read(fd, &buf, want);
        if (os.failed(got) or got == 0) break;
        h.update(buf[0..got]);
        left -= got;
    }
    return h.final();
}

/// A digest of the book's notes file, 0 when it has none: whether two runs left the
/// same highlights, bookmarks and notes, in the same places.
pub fn notes_digest(state_path: []const u8) u64 {
    assert(state_path.len > 0);
    var path_buf: [file.own_path_bytes_max]u8 = undefined;
    const path = state.sibling(&path_buf, state_path, .notes) catch return 0;
    assert(std.mem.startsWith(u8, path, std.fs.path.dirname(state_path) orelse ""));
    const content = file.map(path) catch return 0;
    defer file.unmap(content);
    assert(content.len > 0);
    return std.hash.Wyhash.hash(0, content);
}

/// The pages the app's page buffers hold, with their words copied into `alloc`: they
/// stay as last drawn after the book closes.
pub fn pages_shown(alloc: std.mem.Allocator, a: *const app.App) ![3]?Shown {
    var shown: [3]?Shown = @splat(null);
    comptime assert(shown.len == a.display.slots.len);
    for (a.display.slots, &shown) |slot, *out| {
        const page = slot.page orelse continue;
        assert(slot.hits.word_count <= slot.hits.words.len);
        const words = slot.hits.words[0..slot.hits.word_count];
        out.* = .{ .page = page, .words = try alloc.dupe(book_model.Word, words) };
    }
    return shown;
}

/// Removes a scenario's folder (`play_on_dir`) and what's in it: one left is said, for the
/// room it takes in the device's small /tmp.
pub fn clean_up(dir: [:0]const u8) void {
    assert(dir.len > 0);
    assert(dir[0] == '/');
    test_paths.remove_folder(dir);
    if (file.presence(dir) != .absent) std.debug.print("not removed: {s}\n", .{dir});
}

pub fn same_place(a: state.State, b: state.State) bool {
    return a.para == b.para and a.byte == b.byte;
}

/// A scenario: its name, what it plays, and the features it needs of the device family
/// (model/offers.zig), run only where the family offers them all (`runnable`).
pub const Scenario = struct {
    name: []const u8,
    run: *const fn () anyerror!void,
    needs: std.EnumSet(offers_model.Feature) = .empty,
};

/// Those of `all` whose needs the family built offers, in their order.
pub fn runnable(comptime all: []const Scenario) []const Scenario {
    comptime {
        @setEvalBranchQuota(20_000);
        assert(all.len > 0);
        var kept: []const Scenario = &.{};
        for (all) |s| {
            if (platform.offers.has.supersetOf(s.needs)) kept = kept ++ .{s};
        }
        assert(kept.len <= all.len);
        for (kept) |s| assert(s.needs.subsetOf(platform.offers.has));
        const frozen = kept[0..kept.len].*;
        return &frozen;
    }
}

/// Whether two of the pages shown are next to each other in the book.
pub fn adjacent_pages(shown: [3]?Shown) bool {
    comptime assert(shown.len >= 2);
    for (shown, 0..) |first, index| {
        const one = first orelse continue;
        for (shown[index + 1 ..]) |second| {
            const other = second orelse continue;
            assert(one.page != other.page);
            if (one.page + 1 == other.page or other.page + 1 == one.page) return true;
        }
    }
    return false;
}

/// Whether any page drawn at the end has no words on it.
pub fn blank_page_shown(shown: [3]?Shown) bool {
    for (shown) |slot| {
        const one = slot orelse continue;
        if (one.words.len == 0) return true;
    }
    return false;
}

/// The words drawn on page `page`, none when it isn't among those shown.
pub fn shown_words(shown: [3]?Shown, page: u32) []const book_model.Word {
    for (shown) |slot| {
        const one = slot orelse continue;
        if (one.page == page) return one.words;
    }
    return &.{};
}

/// A hold on the first word of the page `before` leaves the book on, where the app's
/// log says it drew it (screens/placed.zig): a word wherever the layout puts it.
pub fn word_held(world: World, before: []const Step) !Step {
    const shown = try play_on(world, before);
    const at = shown.placed[@backingInt(placed.What.word)] orelse return error.WordNotPlaced;
    try expect(at.y >= touch_zones.top_zone, "the word is in the top edge's strip");
    try expect(at.y < toolbar.bottom_top, "the word is under the toolbar's bottom");
    const clear = away_from_word.act.tap.y > at.y + 2 * style.fingertip;
    try expect(clear, "a tap away from the word would land on it");
    return hold(at.x, at.y);
}

/// The word drawn next after `word` on its line, if any.
pub fn word_after(words: []const book_model.Word, word: book_model.Word) ?book_model.Word {
    assert(word.w > 0);
    var after: ?book_model.Word = null;
    for (words) |other| {
        if (other.y != word.y or other.x <= word.x) continue;
        if (after == null or other.x < after.?.x) after = other;
    }
    if (after) |found| assert(found.x > word.x);
    return after;
}

/// Whether any word was drawn on two of the pages shown.
pub fn word_shown_twice(shown: [3]?Shown) bool {
    comptime assert(shown.len >= 2);
    for (shown, 0..) |first, index| {
        const one = first orelse continue;
        for (shown[index + 1 ..]) |second| {
            const other = second orelse continue;
            assert(one.page != other.page);
            for (one.words) |word| {
                for (other.words) |again| {
                    if (word.para == again.para and word.start == again.start) return true;
                }
            }
        }
    }
    return false;
}

pub fn expect(ok: bool, why: []const u8) !void {
    assert(why.len > 0);
    if (!ok) {
        std.debug.print("    {s}\n", .{why});
        return error.ScenarioFailed;
    }
}

/// The real stderr, kept aside while a scenario's app writes to its log: null when it's in
/// place.
var hidden_stderr: ?i32 = null;

/// Has what's written to stderr go to the file open on `fd`.
fn point_stderr_at(fd: i32) void {
    if (!os.failed(linux.dup2(fd, stderr))) return;
    std.debug.print("stderr still goes where it did\n", .{});
}

const stderr = 2;

/// Puts the real stderr back in place for a crash's message to be seen.
pub fn show_crashes() void {
    if (hidden_stderr) |real| point_stderr_at(real);
}

/// Milliseconds on a clock that's never set back, for how long a scenario really took: the
/// app's own clock is the fake one.
pub fn real_ms() u64 {
    var ts: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &ts);
    assert(!os.failed(rc));
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// The most of the reader's books the self-test opens of each kind, and looks at.
pub const selftest_books_opened_max = 3;
pub const selftest_books_tried_max = 12;

comptime {
    assert(selftest_books_opened_max <= selftest_books_tried_max);
}
