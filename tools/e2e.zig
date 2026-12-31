//! Plays a script of touches on the Kindle and checks what noface does with them: what it
//! logs, and how soon it draws. It starts noface itself, fresh, on a test folder of its
//! own books (`noface-launch e2e <folder>`), and stops it after, so the reader's books,
//! places and settings stay as they are; the reader's noface is started again by
//! whoever stopped it.
//! Usage: e2e all <folder>
//!        e2e <script> <test folder>
//! `all` plays every script in tools/e2e/, built in, each on the test folder it needs,
//! which it makes in <folder> with the test books built in too (src/testdata/books.zig):
//! books/, whose documents/ hold "Scenario Book.epub" and numbered copies from
//! "Scenario Book 02.epub", one more book than a later library page holds, so the
//! library has two pages, and notes/, whose documents/ hold "Notes and
//! Pictures.epub". It plays them all, says how each went, and exits 1 if any failed.
//! Given a script instead, it plays that one on a test folder named after its shelf,
//! such as one `all` made (<folder>/books), or tour/, whose documents/ and data/ are
//! copied from its seed/ as they are: demo books and a reading history too large and
//! not the project's to build in (tools/tour.zig `seed`). Each run makes documents/ (the
//! books), data/ (noface's) and out/ (the shots) in its test folder anew, so what a run
//! saves into its documents, from the web or a catalog, never reaches the next run.
//!
//! Each line of the script is a step; `#` starts a comment.
//!   tap <target>                    A finger down and up.
//!   hold <target> <ms>              A finger down for <ms>.
//!   drag <target> <target> <ms> [<hold ms>]
//!                                   A finger moved from one point to the other over <ms>,
//!                                   held still first for <hold ms> if given.
//! A target is a point, or "placed <what>": where noface's log says it last drew what
//! moves with the text (screens/placed.zig), such as a footnote's mark or the page's
//! first word, read as the step is played.
//! A point is a control by name, as screens/places.zig lists them ("toolbar.bookmark",
//! "key.s", "card.3.0"), so a script follows layout as it moves, or "<x> <y>" for what
//! isn't a control, like a word on the page. Every name is checked before the first
//! touch.
//!   power                           The power button, which locks or unlocks.
//!   log <text>                      A line with <text> logged since the last touch, within
//!                                   10 s.
//!   drawn <ms> [<label>]            The screen changed within <ms> of the last touch's lift:
//!                                   a speed check, right after its touch. Times the
//!                                   framebuffer, not the panel's own refresh after it.
//!   still                           Waits for noface to have done all the last touch
//!                                   asked, as its log says (input/idle.zig), and
//!                                   the screen to settle: noface drops a touch that lands
//!                                   before its screen is shown.
//!   shot <name>                     The screen once still, saved as <out dir>/<name>.pgm.
//!   wait <ms>                       A pause.
//!   mark <caption>                  The time now, on the clock tools/fbrec.zig stamps its
//!                                   frames with, and <caption>, a line of
//!                                   <out dir>/marks.txt: where a part of a recording
//!                                   starts, and what tools/tour.zig names it. From the
//!                                   first mark on, each touch adds "<time> ^", when its
//!                                   finger went down, and each tap timed by `drawn`
//!                                   "<that time> =<ms> <label>": its time from the
//!                                   finger down until the screen changed, the lift's
//!                                   time and the tap's own down (touchsim.zig `tap_ms`),
//!                                   as docs/DEVELOPING.md measures a step.
//! Each step prints a line; the first that fails stops the run, which exits 1.
const std = @import("std");
const assert = std.debug.assert;
/// Lines a check makes before the run, which the tests keep quiet.
const log = std.log.scoped(.e2e);
const core = @import("core");
const touchsim = @import("touchsim.zig");
const linux = std.os.linux;
const now_us = core.os.now_us;
const sleep_ms = core.os.sleep_ms;

/// The widest row read, in bytes: a row buffer for `Screen.read_row` is this long.
pub const row_size_max = 2048;
/// Rows read to tell one screen from another: every `sample_step`-th, so a sample takes
/// a few milliseconds and still sees any change bigger than a few lines.
const sample_step = 4;
/// How often the screen is looked at while waiting for it to change or settle.
const poll_ms = 5;
/// A screen is still once it hasn't changed for this long.
const still_ms = 400;
/// Longest wait for a log line, or for the screen to settle.
const wait_ms_max = 10_000;
/// The longest a script waits for what a fetch from the web brings (`log_within`): a
/// family's fetch's most, as a slow site may take it.
const web_wait_ms_max = core.downloads.fetch_s_max * 1000;
/// How often Wi-Fi is asked while it's waited for: once a second, as noface's cards
/// waiting on it ask.
const wifi_ask_ms = std.time.ms_per_s;
/// The log written since a touch that's searched, at most: far more than one step logs.
const log_read_max = 256 << 10;
/// A drag's moves come this often, as a touch panel reports a moving finger, about: so
/// a slider is followed at a finger's pace, never held back by the script's.
const drag_move_ms = 10;
/// Moves in a drag, at the fewest: enough for noface to see a quick swipe's path.
const drag_steps_min = 20;
/// The longest drag: as many moves as touchsim's drag counts, one each `drag_move_ms`.
const drag_ms_max = std.math.maxInt(u16) * drag_move_ms;

comptime {
    // A row of the panel noface is laid out for fits
    assert(row_size_max >= core.style.screen.width_px);
    assert(still_ms > poll_ms);
}

/// The screen as noface draws it, read a row at a time at the driver's stride. Also
/// read by tools/fbcap.zig and tools/fbrec.zig, so every tool reads the panel one way.
pub const Screen = struct {
    fd: i32,
    width: u32,
    height: u32,
    stride: u32, // Bytes from one row to the next, as the driver lays them out

    pub fn open() !Screen {
        const rc = linux.open("/dev/fb0", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (core.os.failed(rc)) return error.NoFramebuffer;
        const fd: i32 = @intCast(rc);
        errdefer _ = linux.close(fd); // Ignored: only read from
        const info = core.fb.read_info(fd) catch return error.NoFramebuffer;
        // Read a byte a pixel, as noface draws it
        if (info.bits_per_pixel != 8) return error.UnexpectedDepth;
        const screen = Screen{
            .fd = fd,
            .width = info.width,
            .height = info.height,
            .stride = info.stride,
        };
        if (screen.width > row_size_max) return error.ScreenTooWide;
        if (screen.stride < screen.width) return error.UnexpectedStride;
        assert(screen.fd >= 0);
        assert(screen.width <= row_size_max);
        assert(screen.stride >= screen.width);
        return screen;
    }

    pub fn close(screen: *Screen) void {
        assert(screen.fd >= 0);
        _ = linux.close(screen.fd); // Ignored: only read from
        screen.fd = -1;
    }

    /// Where the shown screen starts in the framebuffer: it may flip between two.
    pub fn top(screen: *const Screen) u32 {
        assert(screen.fd >= 0);
        // Failed: the first screen, where noface always draws on the Kindle
        const info = core.fb.read_info(screen.fd) catch return 0;
        return info.yoffset;
    }

    /// A number standing for what's on screen: two screens that differ give two. Null
    /// when a row couldn't be read: what's on screen isn't known.
    fn sample(screen: *const Screen) ?u64 {
        assert(screen.width <= row_size_max);
        assert(screen.height > 0);
        var hash = std.hash.Wyhash.init(0);
        var row: [row_size_max]u8 = undefined;
        const first = screen.top();
        var y: u32 = 0;
        while (y < screen.height) : (y += sample_step) {
            if (!screen.read_row(&row, first, y)) return null;
            hash.update(row[0..screen.width]);
        }
        return hash.final();
    }

    /// Whether the screen now differs from `before` (a `sample`): one that can't be read
    /// now is never taken for one that changed.
    fn changed_from(screen: *const Screen, before: u64) bool {
        const now = screen.sample() orelse return false;
        return now != before;
    }

    /// Reads row `y` of the screen shown from framebuffer row `first` (`top()`, read once
    /// by the caller: the shown screen may flip, and a whole read should be of one).
    /// False when it isn't read whole: the row then says nothing of the screen.
    pub fn read_row(screen: *const Screen, row: *[row_size_max]u8, first: u32, y: u32) bool {
        assert(screen.width <= row.len);
        assert(y < screen.height);
        const offset: i64 = (@as(i64, first) + y) * screen.stride;
        const got = linux.pread(screen.fd, row, screen.width, offset);
        return !core.os.failed(got) and got == screen.width;
    }

    /// Waits until the screen hasn't changed for `still_ms`, and says whether it did
    /// within `wait_ms_max`.
    fn settle(screen: *const Screen) bool {
        assert(screen.fd >= 0);
        const deadline = now_us() + wait_ms_max * 1000;
        var last = screen.sample();
        var since = now_us();
        while (now_us() < deadline) {
            sleep_ms(poll_ms * 4);
            // A screen that couldn't be read is never taken for one that stayed still
            const now = screen.sample();
            if (now == null or now != last) {
                last = now;
                since = now_us();
            } else if (now_us() - since >= still_ms * 1000) {
                return true;
            }
        }
        assert(now_us() >= deadline);
        return false;
    }

    /// Writes the whole screen to `path` as a PGM image.
    fn save(screen: *const Screen, path: [*:0]const u8) bool {
        assert(screen.width <= row_size_max);
        assert(path[0] != 0);
        const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
        const rc = linux.open(path, flags, 0o644);
        if (core.os.failed(rc)) return false;
        const fd: i32 = @intCast(rc);
        // Ignored: the writes say whether the shot was saved; a shot's close adds nothing
        defer _ = linux.close(fd);
        return screen.write_pgm(fd, 0, screen.height);
    }

    /// Writes `band_height` rows of the screen from row `band_top` on to `fd`, as a PGM
    /// image, and says whether it all went.
    pub fn write_pgm(screen: *const Screen, fd: i32, band_top: u32, band_height: u32) bool {
        assert(screen.width <= row_size_max);
        assert(band_height > 0); // A picture has rows: fbcap refuses none
        assert(band_height <= screen.height);
        assert(band_top <= screen.height - band_height);
        var head: core.pgm.Header = undefined;
        const header = core.pgm.header(&head, screen.width, band_height) catch return false;
        if (!core.file.write_all(fd, header)) return false;
        var row: [row_size_max]u8 = undefined;
        const first = screen.top();
        for (0..band_height) |y| {
            if (!screen.read_row(&row, first, band_top + @as(u32, @intCast(y)))) return false;
            if (!core.file.write_all(fd, row[0..screen.width])) return false;
        }
        return true;
    }
};

/// What a run has to hand: the panel, the screen, the log, and the last touch.
const Run = struct {
    panel: touchsim.Panel,
    screen: Screen,
    log_path: [*:0]const u8,
    out_dir: []const u8,
    /// The log's length as the last touch began: a `log` step reads what came after.
    log_mark: u64 = 0,
    /// Where the line the last `log` step found ends, past `log_mark`: a `still` after it
    /// waits for noface to go idle after that line, so an idle line it wrote before it
    /// had read the touch (the power button's, which powerd tells it late) never counts.
    answered_mark: u64 = 0,
    /// The screen just before the last touch, and when that touch lifted.
    before: ?u64 = null, // Null: not read, so whether it changed can't be told
    lifted_us: u64 = 0,
    /// The last touch's finger-down time, still to write to the marks file: written once
    /// its `drawn` is done, or as the next touch begins, never between a touch and its
    /// timing, whose file write would delay it.
    unwritten_down_us: ?u64 = null,
    /// Just before the last touch's finger was lifted, by the clock the panel stamps
    /// its events with: null for the power button, which lifts none.
    lifting_us: ?u64 = null,
    /// When the power button was pressed, if it was the last touch: null for any other.
    pressed_us: ?u64 = null,
    /// Whether the touches and the taps' times go to the marks file: from the first mark.
    marking: bool = false,
    /// When the last touch's finger went down, and whether it was a tap: what a `drawn`
    /// after it times from (`note_drawn`).
    down_us: u64 = 0,
    tapped: bool = false,

    /// Notes the log's length and the screen, just before a touch.
    fn mark(run: *Run) void {
        assert(run.screen.fd >= 0);
        run.log_mark = core.file.size_of(run.log_path);
        run.answered_mark = run.log_mark;
        run.before = run.screen.sample();
        run.lifting_us = null;
        run.pressed_us = null;
        assert(run.lifted_us <= now_us());
    }

    /// Lifts the finger, noting when first: the panel stamps the lift no earlier.
    fn lift(run: *Run) Failure!void {
        assert(run.panel.finger_down);
        run.lifting_us = now_us();
        try run.panel.up();
    }

    fn lifted(run: *Run) void {
        assert(!run.panel.finger_down);
        run.lifted_us = now_us();
        assert(run.lifted_us > 0);
    }
};

/// Why a step failed, to print.
const Failure = error{
    Usage,
    Timeout,
    TooSlow,
    CantSave,
    NoLog,
    UnknownPlace,
    NotPlaced,
    TouchNotSent, // The panel didn't take a touch: not the app's failing
    ScreenUnread, // The screen before a touch couldn't be read: nothing to compare with
};
const Words = std.mem.TokenIterator(u8, .any);
const Point = core.places.Point;

pub fn main(init: std.process.Init.Minimal) !void {
    const argv = init.args.vector;
    if (argv.len != 3) return error.Usage;
    const folder = std.mem.sliceTo(argv[2], 0);
    if (folder.len == 0) return error.Usage;
    if (std.mem.eql(u8, std.mem.sliceTo(argv[1], 0), "all")) {
        if (!try play_all(folder)) std.process.exit(1);
        return;
    }
    const script = try core.file.map(argv[1]);
    defer core.file.unmap(script);
    if (!script_reads(script)) std.process.exit(1);
    // The shelf the test folder is named after, as `all` names them
    const shelf = std.meta.stringToEnum(Shelf, std.fs.path.basename(folder)) orelse
        return error.Usage;
    var buffers: Folder.Buffers = undefined;
    if (!try play_on(script, try Folder.in(&buffers, folder, shelf))) std.process.exit(1);
}

/// The scripts `all` plays, built in, and the test folder each plays on.
const suite = [_]Script{
    .{ .name = "library", .text = @embedFile("e2e/library.e2e"), .shelf = .books },
    .{ .name = "reader", .text = @embedFile("e2e/reader.e2e"), .shelf = .books },
    .{ .name = "scrub", .text = @embedFile("e2e/scrub.e2e"), .shelf = .books },
    .{ .name = "running", .text = @embedFile("e2e/running.e2e"), .shelf = .books },
    .{ .name = "speed", .text = @embedFile("e2e/speed.e2e"), .shelf = .books },
    .{ .name = "sheets", .text = @embedFile("e2e/sheets.e2e"), .shelf = .books },
    .{ .name = "goto", .text = @embedFile("e2e/goto.e2e"), .shelf = .books },
    .{ .name = "notes", .text = @embedFile("e2e/notes.e2e"), .shelf = .notes },
    .{ .name = "pdf", .text = @embedFile("e2e/pdf.e2e"), .shelf = .pdf },
    .{ .name = "locked", .text = @embedFile("e2e/locked.e2e"), .shelf = .locked },
    .{ .name = "web", .text = @embedFile("e2e/web.e2e"), .shelf = .books },
    .{ .name = "catalog", .text = @embedFile("e2e/catalog.e2e"), .shelf = .books },
};
const Script = struct { name: []const u8, text: []const u8, shelf: Shelf };

/// The test folders, by their folder's name: those `all` makes, each holding a stock of
/// the test books built in, and the tour's, filled from its own seed/.
const Shelf = enum {
    books,
    notes,
    pdf,
    locked,
    tour, // Demo books and a reading history, for recording the tour (tools/tour.zig)

    /// What its documents/, and its data/ for a seed, are filled with as a run starts.
    fn filling(shelf: Shelf) Filling {
        const filled: Filling = switch (shelf) {
            .books => .{ .stock = .books },
            .notes => .{ .stock = .notes },
            .pdf => .{ .stock = .pdf },
            .locked => .{ .stock = .locked },
            .tour => .seed,
        };
        // A stock is its shelf's, by name
        if (filled == .stock) assert(std.mem.eql(u8, @tagName(filled.stock), @tagName(shelf)));
        return filled;
    }
};

/// A shelf's books: a stock of the test books built in, made afresh; or its seed/'s
/// documents/ and data/ copied in as they are, the files' dates kept, which the library
/// orders the books by.
const Filling = union(enum) { stock: Stock, seed };

/// The test books built in, each a shelf's: its book, and how many copies of it.
const Stock = enum {
    books, // The scenario book and its copies: a library of two pages
    notes, // The book with a footnote and a picture
    pdf, // A PDF of three pages
    locked, // A PDF locked with a password: "user", or the author's "owner"

    /// How many copies of its book it holds: one, or enough to fill two library pages.
    fn copies(stock: Stock) u32 {
        const count: u32 = switch (stock) {
            .books => scenario_copies,
            .notes, .pdf, .locked => 1,
        };
        assert(count > 0);
        assert(count <= copy_number_max);
        return count;
    }

    fn book(stock: Stock) []const u8 {
        const bytes = switch (stock) {
            .books => core.test_books.scenario,
            .notes => core.test_books.notes,
            .pdf => core.test_books.pages,
            .locked => core.test_books.locked,
        };
        assert(bytes.len > 0);
        // A book as its name ending says: an EPUB's zip, or a PDF
        const pdf = std.mem.eql(u8, stock.extension(), ".pdf");
        assert(std.mem.startsWith(u8, bytes, if (pdf) "%PDF-" else "PK"));
        return bytes;
    }

    /// Its book's file name ending, as its format's.
    fn extension(stock: Stock) []const u8 {
        return switch (stock) {
            .books, .notes => ".epub",
            .pdf, .locked => ".pdf",
        };
    }

    fn title(stock: Stock) []const u8 {
        return switch (stock) {
            .books => "Scenario Book",
            .notes => "Notes and Pictures",
            .pdf => "Three Pages",
            .locked => "Locked",
        };
    }
};

/// Copies of the scenario book on the books shelf: one more than a later library page
/// holds, so they need two pages and no more, on any Kindle's layout.
const scenario_copies = core.library.page_books_max + 1;

comptime {
    // Two pages of the library, so its scripts can turn on and back: the books bar the
    // hero, which the library's pages leave out
    assert(core.library.page_count(scenario_copies - 1) == 2);
}

/// Plays every script in `suite` on its shelf in `root`, made first, and says whether
/// all of them passed. One that fails doesn't stop the rest.
fn play_all(root: []const u8) !bool {
    assert(root.len > 0);
    for (suite) |script| {
        if (!script_reads(script.text)) return false;
    }
    var failed: u32 = 0;
    for (suite) |script| {
        std.debug.print("== {s}\n", .{script.name});
        // A script that can't even start counts as failed, and the rest still play
        const passed = play_shelved(root, script) catch |err| fail: {
            std.debug.print("FAIL: {s}\n", .{@errorName(err)});
            break :fail false;
        };
        if (!passed) failed += 1;
    }
    assert(failed <= suite.len);
    const passed = suite.len - failed;
    std.debug.print("e2e: {d} of {d} scripts passed\n", .{ passed, suite.len });
    return failed == 0;
}

/// Plays `script` on its shelf in `root`, made first, and says whether it passed.
fn play_shelved(root: []const u8, script: Script) !bool {
    assert(root.len > 0);
    var path_buffer: [core.file.own_path_bytes_max]u8 = undefined;
    const shelf_root = try core.path.path_in(&path_buffer, root, @tagName(script.shelf));
    // Inside the folder given, never beside or above it
    assert(std.mem.startsWith(u8, shelf_root, root));
    assert(shelf_root.len > root.len);
    var buffers: Folder.Buffers = undefined;
    const folder = try Folder.in(&buffers, shelf_root, script.shelf);
    const passed = try play_on(script.text, folder);
    if (!passed) keep_log(root, script.name, folder);
    return passed;
}

/// Keeps the noface log of `name`'s failed run beside the shelves in `root`, as
/// <name>-failed.log: the next script on its shelf makes its data folder anew, log and all.
fn keep_log(root: []const u8, name: []const u8, folder: Folder) void {
    assert(root.len > 0);
    assert(std.mem.startsWith(u8, folder.log, folder.data));
    var name_buffer: [core.file.own_path_bytes_max]u8 = undefined;
    var path_buffer: [core.file.own_path_bytes_max]u8 = undefined;
    const kept_name = std.fmt.bufPrint(&name_buffer, "{s}-failed.log", .{name}) catch {
        std.debug.print("log not kept: its name doesn't fit\n", .{});
        return;
    };
    const kept = core.path.path_in(&path_buffer, root, kept_name) catch {
        std.debug.print("log not kept: its path doesn't fit\n", .{});
        return;
    };
    if (core.file.copy_file(folder.log, kept)) {
        std.debug.print("log kept: {s}\n", .{kept});
    } else {
        std.debug.print("log not kept: it couldn't be copied\n", .{});
    }
}

/// Puts `folder`'s books in its documents/, gone before, as its shelf is filled.
fn shelve(folder: Folder) !void {
    assert(core.file.presence(folder.documents) == .absent);
    assert(core.file.presence(folder.data) == .absent);
    switch (folder.shelf.filling()) {
        .stock => |stock| try shelve_stock(folder, stock),
        .seed => try shelve_seed(folder),
    }
}

/// Writes every copy of `stock`'s book in `folder`'s documents/, each dated as the
/// first, so the library's order by date added never hangs on a second ticking over
/// as they're written: tied, they go by title, run after run.
fn shelve_stock(folder: Folder, stock: Stock) !void {
    assert(stock.copies() > 0); // A shelf holds its book at least once
    assert(core.file.presence(folder.documents) == .absent);
    for ([_][:0]const u8{ folder.root, folder.documents }) |made| {
        const rc = core.calls.mkdir(made, 0o755);
        if (core.os.failed(rc) and !core.file.exists(made)) return error.CantShelve;
    }
    var path_buffer: [core.file.own_path_bytes_max]u8 = undefined;
    for (0..stock.copies()) |i| {
        const book = try book_path(&path_buffer, folder.root, stock, @intCast(i));
        if (!core.file.write_small(book, stock.book())) return error.CantShelve;
    }
    const first = try book_path(&path_buffer, folder.root, stock, 0);
    const written = core.calls.facts_at(first) orelse return error.CantShelve;
    const at: linux.timespec = .{ .sec = @intCast(written.modified_s), .nsec = 0 };
    const times = [2]linux.timespec{ at, at }; // Read, and changed
    for (0..stock.copies()) |i| {
        const book = try book_path(&path_buffer, folder.root, stock, @intCast(i));
        const rc = linux.utimensat(linux.AT.FDCWD, book, &times, 0);
        if (core.os.failed(rc)) return error.CantShelve;
    }
}

/// The longest copying a seed's books in may take: tens of megabytes onto the user
/// drive, far slower than its own reads, with time to spare.
const seed_copy_ms_max = 300_000;

/// Copies `folder`'s seed/documents and seed/data in as its documents/ and data/,
/// each file's dates kept (`cp -p`): the library orders the books by them, and noface
/// reads its reading history from the data.
fn shelve_seed(folder: Folder) !void {
    assert(folder.shelf.filling() == .seed);
    assert(std.mem.startsWith(u8, folder.seed_documents, folder.root));
    if (core.file.presence(folder.seed_documents) != .here) return error.NoSeed;
    if (core.file.presence(folder.seed_data) != .here) return error.NoSeed;
    const deadline = now_us() + seed_copy_ms_max * std.time.us_per_ms;
    const copies = [_][2][:0]const u8{
        .{ folder.seed_documents, folder.documents },
        .{ folder.seed_data, folder.data },
    };
    for (copies) |copy| {
        const argv = [_:null]?[*:0]const u8{ "/bin/cp", "-Rp", copy[0], copy[1] };
        const child = core.process.spawn(&argv) orelse return error.CantShelve;
        _ = linux.close(child.out); // Ignored: cp prints nothing on success, and it's unread
        // Its exit status says whether it copied all: a cp failing part way, on a full
        // drive or a file it can't read, leaves the folder made, and part of what's in it
        const code = core.process.wait_until(child.pid, deadline) orelse return error.CantShelve;
        if (code != 0) return error.CantShelve;
    }
}

/// Copy `i` of `stock`'s book in `shelf_root`'s documents: the first by the book's
/// title, the rest numbered from 02, as a reader's copies would be.
fn book_path(
    buffer: *[core.file.own_path_bytes_max]u8,
    shelf_root: []const u8,
    stock: Stock,
    i: u32,
) ![:0]const u8 {
    assert(i < stock.copies());
    assert(shelf_root.len > 0);
    if (i == 0) {
        var name_buffer: [core.file.own_path_bytes_max]u8 = undefined;
        const name = .{ stock.title(), stock.extension() };
        const in_documents = try std.fmt.bufPrint(&name_buffer, "documents/{s}{s}", name);
        return core.path.path_in(buffer, shelf_root, in_documents);
    }
    const copy_number = i + 1; // The first copy is the book's second
    return copy_path(buffer, shelf_root, stock, copy_number);
}

/// The copy numbered `number` of `stock`'s book, as a reader's would be named.
fn copy_path(
    buffer: *[core.file.own_path_bytes_max]u8,
    shelf_root: []const u8,
    stock: Stock,
    copy_number: u32,
) ![:0]const u8 {
    assert(copy_number >= 2); // The first is named by its title alone
    assert(copy_number <= copy_number_max);
    var name_buffer: [core.file.own_path_bytes_max]u8 = undefined;
    const in_documents = try std.fmt.bufPrint(&name_buffer, "documents/{s} {d:0>2}{s}", .{
        stock.title(), copy_number, stock.extension(),
    });
    return core.path.path_in(buffer, shelf_root, in_documents);
}

/// The highest a copy's number goes: two digits in its name.
const copy_number_max = 99;

/// Starts noface on `folder`, plays `script` against it, and stops it again, whatever
/// the script did: a failed step leaves no noface on the test folder for the reader's
/// own to start beside. Says whether every step passed.
fn play_on(script: []const u8, folder: Folder) !bool {
    assert(script.len > 0);
    try start_noface(folder);
    defer stop_noface();
    return play(script, folder);
}

/// Plays every step of `script` against noface on `folder`, saying how each went:
/// false at the first that fails.
fn play(script: []const u8, folder: Folder) bool {
    assert(script.len > 0);
    assert(folder.out.len > 0);
    var panel = touchsim.Panel.open() catch return false;
    const screen = Screen.open() catch {
        panel.close(); // Opened, and never used
        return false;
    };
    var run = Run{
        .panel = panel,
        .screen = screen,
        .log_path = folder.log,
        .out_dir = folder.out,
    };
    // The run's own, which know whether a finger is still down
    defer run.panel.close();
    defer run.screen.close();
    var lines = std.mem.splitScalar(u8, script, '\n');
    var line_number: u32 = 0;
    var passed: u32 = 0;
    while (lines.next()) |line_raw| {
        line_number += 1;
        const line = script_line(line_raw);
        if (line.len == 0) continue;
        // Read before any touch already (`script_reads`): it reads the same now
        const parsed = parse_step(line) catch |err| return step_failed(line_number, line, err);
        if (parsed == .online) {
            if (!wifi_connects()) {
                std.debug.print("skip {d}: no Wi-Fi, the rest passed over\n", .{line_number});
                return true;
            }
            std.debug.print("ok   {d}: {s}\n", .{ line_number, line });
            continue;
        }
        const took_ms = step(&run, parsed) catch |err| return step_failed(line_number, line, err);
        passed += 1;
        if (took_ms) |ms| {
            std.debug.print("ok   {d}: {s} ({d} ms)\n", .{ line_number, line, ms });
        } else {
            std.debug.print("ok   {d}: {s}\n", .{ line_number, line });
        }
    }
    assert(passed <= line_number);
    // The last touch's finger-down time, still to write after the script's last step
    flush_touch(&run) catch |err| return step_failed(line_number, "the last touch", err);
    std.debug.print("e2e: {d} steps passed\n", .{passed});
    return true;
}

/// Says a step failed, and that the script did: false.
fn step_failed(line_number: u32, line: []const u8, err: Failure) bool {
    assert(line_number > 0);
    assert(line.len > 0);
    std.debug.print("FAIL {d}: {s}: {s}\n", .{ line_number, line, @errorName(err) });
    return false;
}

/// Whether Wi-Fi connects within as long as noface gives it (`wifi_pause.connect_us_max`),
/// asked of the device itself as noface's status strip asks it: the script before may
/// have had it off for reading, and the launcher only just asked it back on.
fn wifi_connects() bool {
    const until_us = now_us() + core.wifi_pause.connect_us_max;
    var asks: u32 = 0;
    while (now_us() < until_us) : (asks += 1) {
        if (core.status.wifi_connected() orelse false) return true;
        sleep_ms(wifi_ask_ms);
    }
    assert(asks > 0);
    return false;
}

/// The test folder (`noface-launch e2e <folder>`): its books in documents/, and what a
/// run makes in it, noface's data, made fresh for each run so noface starts on its
/// library with nothing read, and the shots. Its documents/ are made anew for each run
/// too, so the run owns all it saves there. The reader's own books, places and
/// settings are elsewhere, never touched. A shelf filled from a seed has its books and
/// data in seed/, which a run only reads.
const Folder = struct {
    root: [:0]const u8,
    shelf: Shelf,
    documents: [:0]const u8,
    data: [:0]const u8,
    log: [:0]const u8,
    out: [:0]const u8,
    seed_documents: [:0]const u8,
    seed_data: [:0]const u8,

    const Buffers = [7][core.file.own_path_bytes_max]u8;

    /// The test folder `root`, for `shelf`'s books. Refused unless `root` is a full path
    /// named after the shelf, as `all` makes them, and its documents/ are neither the
    /// Kindle's own nor inside them: a run empties its documents/.
    fn in(buffers: *Buffers, root: []const u8, shelf: Shelf) !Folder {
        if (root.len == 0 or root[0] != '/') return error.NotTestFolder;
        const named = std.fs.path.basename(root);
        if (!std.mem.eql(u8, named, @tagName(shelf))) return error.NotTestFolder;
        const data = try core.path.path_in(&buffers[2], root, "data");
        const f: Folder = .{
            .root = try std.fmt.bufPrintSentinel(&buffers[0], "{s}", .{root}, 0),
            .shelf = shelf,
            .documents = try core.path.path_in(&buffers[1], root, "documents"),
            .data = data,
            .log = try core.path.path_in(&buffers[3], data, core.own_paths.data.log),
            .out = try core.path.path_in(&buffers[4], root, "out"),
            .seed_documents = try core.path.path_in(&buffers[5], root, "seed/documents"),
            .seed_data = try core.path.path_in(&buffers[6], root, "seed/data"),
        };
        if (inside_or_is(f.documents, core.storage.documents)) return error.NotTestFolder;
        // What's removed for a fresh run is inside the test folder, never above it
        assert(std.mem.startsWith(u8, f.documents, root));
        assert(f.documents.len > root.len);
        assert(std.mem.startsWith(u8, f.data, root));
        assert(std.mem.startsWith(u8, f.out, root));
        // And never the seed it's filled from
        assert(!inside_or_is(f.seed_documents, f.documents));
        assert(!inside_or_is(f.seed_data, f.data));
        return f;
    }
};

/// Whether `path` is the folder `folder` or a path inside it.
fn inside_or_is(path: []const u8, folder: []const u8) bool {
    assert(path.len > 0);
    assert(folder.len > 0);
    if (!std.mem.startsWith(u8, path, folder)) return false;
    return path.len == folder.len or path[folder.len] == '/';
}

/// Longest wait for noface to start on the test folder and show its library: it says
/// it's idle once the panel's refresh of it is done, as it takes touches only from then.
const start_ms_max = 40_000;
/// Longest wait for noface and its launcher to stop.
const stop_ms_max = 20_000;
/// A Kindle woken from its screensaver takes this long to show what's under it.
const wake_ms = 3_000;
/// How often a start or a stop is checked on.
const check_ms = 250;

/// Starts noface fresh on `folder`: the Kindle awake and held so for the run, the
/// folder's books, data and shots made anew, and noface on its library.
fn start_noface(folder: Folder) !void {
    // Its log in its data, which is made anew below
    assert(std.mem.startsWith(u8, folder.log, folder.data));
    assert(folder.out.len > folder.root.len);
    // The test folder's own documents, never the Kindle's: they're emptied below
    assert(!inside_or_is(folder.documents, core.storage.documents));
    // A Kindle in its screensaver shows noface's lock, which would take the touches
    if (core.power.state() == .asleep) {
        core.power.wake();
        sleep_ms(wake_ms);
    }
    core.power.hold_awake(true);
    errdefer core.power.hold_awake(false);
    var out: [64]u8 = undefined;
    const remove = [_:null]?[*:0]const u8{
        "/bin/rm", "-rf", folder.documents, folder.data, folder.out,
    };
    _ = core.process.run(&remove, &out) orelse return error.CantClear;
    // Its output says nothing of how it went: the folders gone do
    if (core.file.presence(folder.documents) != .absent) return error.CantClear;
    if (core.file.presence(folder.data) != .absent) return error.CantClear;
    try shelve(folder);
    if (core.os.failed(core.calls.mkdir(folder.out, 0o755))) return error.CantClear;
    const launch = [_:null]?[*:0]const u8{ core.storage.launcher, "e2e", folder.root };
    _ = core.process.run(&launch, &out) orelse return error.CantStart;
    // Started, or starting: stopped again if it never gets ready, so no noface is left
    // on the test folder for the reader's own to start beside
    errdefer stop_noface();
    const deadline = now_us() + start_ms_max * 1000;
    // Bounded by the deadline
    while (!(idle_since(folder.log, 0, 0) catch false)) {
        if (now_us() >= deadline) return error.CantStart;
        sleep_ms(check_ms);
    }
    var screen = Screen.open() catch return error.CantStart;
    defer screen.close();
    if (!screen.settle()) return error.CantStart;
}

/// Stops noface, its launcher with it, and lets the Kindle sleep again.
fn stop_noface() void {
    defer core.power.hold_awake(false);
    const pid = pid_of("noface") orelse return;
    assert(pid > 0); // A process's, never 0 or -1, which would signal many
    _ = linux.kill(pid, linux.SIG.TERM); // Ignored: already gone: nothing to stop
    const deadline = now_us() + stop_ms_max * 1000;
    // Bounded by the deadline
    while (pid_of("noface") != null or pid_of("noface-launch") != null) {
        if (now_us() >= deadline) {
            std.debug.print("noface didn't stop\n", .{});
            return;
        }
        sleep_ms(check_ms);
    }
    assert(pid_of("noface") == null);
}

/// The longest name Linux keeps for a process (its comm, less the closing zero).
const comm_bytes_max = 15;

/// The process named `name`, found by its name in /proc, or null with none.
fn pid_of(name: []const u8) ?i32 {
    assert(name.len > 0);
    assert(name.len <= comm_bytes_max); // Linux keeps no more of a name in comm
    var found: Found = .{ .name = name };
    // Ignored: one not found is looked for again, as a start or a stop is waited on
    _ = core.calls.each_entry("/proc", &found, Found.each);
    return found.pid;
}

/// What `pid_of` looks for as /proc is listed, and what it found.
const Found = struct {
    name: []const u8,
    pid: ?i32 = null,

    fn each(f: *Found, entry: []const u8, is_folder: bool) void {
        assert(entry.len > 0);
        assert(f.name.len <= comm_bytes_max);
        if (f.pid != null or !is_folder) return;
        const pid = std.fmt.parseInt(i32, entry, 10) catch return; // Not a process
        var path: [32]u8 = undefined;
        const comm = std.fmt.bufPrintSentinel(&path, "/proc/{d}/comm", .{pid}, 0) catch return;
        var buffer: [32]u8 = undefined;
        const named = std.mem.trimEnd(u8, core.file.read_system(comm, &buffer), "\n");
        if (std.mem.eql(u8, named, f.name)) f.pid = pid;
    }
};

/// A script's line without its comment and the spaces round it: empty for none.
fn script_line(raw: []const u8) []const u8 {
    const code = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
    const line = std.mem.trim(u8, code, " \t\r");
    assert(line.len <= raw.len);
    return line;
}

/// Whether every step of `script` reads, its places found, before any is made: a
/// mistake in a later line would otherwise show only after the touches before it.
fn script_reads(script: []const u8) bool {
    var lines = std.mem.splitScalar(u8, script, '\n');
    var line_number: u32 = 0;
    var bad: u32 = 0;
    // A `drawn` times the touch just before it: any step between would be timed too, as
    // the screen is looked at only once that step is done
    var after_touch = false;
    while (lines.next()) |line_raw| {
        line_number += 1;
        const line = script_line(line_raw);
        if (line.len == 0) continue;
        const parsed = parse_step(line) catch |err| {
            // Logged, so a test of a script that mustn't read stays quiet (std.testing
            // keeps only warnings), while a run on the Kindle shows which line
            const said = .{ line_number, line, @errorName(err) };
            log.info("FAIL {d}: {s}: {s}, before any touch", said);
            bad += 1;
            continue;
        };
        if (parsed == .drawn and !after_touch) {
            log.info("FAIL {d}: {s}: drawn must follow its touch", .{ line_number, line });
            bad += 1;
        }
        after_touch = parsed == .touch;
    }
    assert(bad <= line_number);
    return bad == 0;
}

/// A step of a script, read whole from its line.
const Step = union(enum) {
    /// The budget, in ms, for the screen to change after the last touch, and what the
    /// step is called where its time is shown (tools/tour.zig), or nothing.
    drawn: struct { budget_ms: u32, label: []const u8 },
    log: []const u8, // Text to wait for in noface's log
    /// Text to wait for in noface's log longer than `log` does: a fetch from the web.
    log_within: struct { ms: u32, wanted: []const u8 },
    /// The rest of the script needs Wi-Fi: waited for, then passed over, the script
    /// passing, without it.
    online,
    still,
    shot: []const u8, // The shot's name
    wait: u32, // In ms
    mark: []const u8, // The caption of the part of a recording starting now
    touch: Touch,
};

/// The step a script's line (comment taken off, `script_line`) asks for.
fn parse_step(line: []const u8) Failure!Step {
    assert(line.len > 0);
    var words = std.mem.tokenizeAny(u8, line, " \t");
    const verb = words.next() orelse return error.Usage;
    if (std.mem.eql(u8, verb, "drawn")) {
        const budget_ms = try number(&words);
        if (budget_ms == 0) return error.Usage; // No time at all: nothing could pass
        const label = std.mem.trim(u8, words.rest(), " \t");
        if (label.len > mark_caption_bytes_max) return error.Usage;
        return .{ .drawn = .{ .budget_ms = budget_ms, .label = label } };
    }
    if (std.mem.eql(u8, verb, "log")) {
        const wanted = std.mem.trim(u8, line[verb.len..], " \t");
        if (wanted.len == 0) return error.Usage;
        return .{ .log = wanted };
    }
    if (std.mem.eql(u8, verb, "log_within")) {
        const ms = try number(&words);
        if (ms <= wait_ms_max or ms > web_wait_ms_max) return error.Usage; // Else `log`
        const wanted = std.mem.trim(u8, words.rest(), " \t");
        if (wanted.len == 0) return error.Usage;
        return .{ .log_within = .{ .ms = ms, .wanted = wanted } };
    }
    if (std.mem.eql(u8, verb, "online")) return .online;
    if (std.mem.eql(u8, verb, "still")) return .still;
    if (std.mem.eql(u8, verb, "shot")) return .{ .shot = words.next() orelse return error.Usage };
    if (std.mem.eql(u8, verb, "wait")) return .{ .wait = try number(&words) };
    if (std.mem.eql(u8, verb, "mark")) {
        const caption = std.mem.trim(u8, line[verb.len..], " \t");
        if (caption.len == 0 or caption.len > mark_caption_bytes_max) return error.Usage;
        return .{ .mark = caption };
    }
    // Anything else is a touch, or a word that isn't a step
    return .{ .touch = try parse_touch(verb, &words) orelse return error.Usage };
}

/// Plays one step, returning how long the screen took to change for a `drawn` step.
fn step(run: *Run, parsed: Step) Failure!?u32 {
    assert(!run.panel.finger_down);
    switch (parsed) {
        .drawn => |d| {
            const took_ms = try drawn(run, d.budget_ms);
            try note_drawn(run, took_ms, d.label);
            return took_ms;
        },
        .log => |wanted| try wait_for_log(run, wanted, wait_ms_max),
        .log_within => |w| try wait_for_log(run, w.wanted, w.ms),
        .online => unreachable, // Played by `play`, which may end the script there
        .still => try settled(run),
        .shot => |name| try shot(run, name),
        .wait => |ms| sleep_ms(ms),
        .mark => |caption| try write_mark(run, caption),
        .touch => |t| try touch(run, t),
    }
    return null;
}

/// A touch a script makes, or the power button, read from its line.
const Touch = union(enum) {
    power,
    tap: Target,
    hold: struct { at: Target, ms: u32 },
    drag: struct { from: Target, to: Target, ms: u32, hold_ms: u32 },
};

/// Where a touch lands: a point known before the run (a control by name, or
/// "<x> <y>"), or what noface placed with the page, by "placed <what>", found in its log
/// as the step is played (screens/placed.zig).
const Target = union(enum) {
    at: Point,
    placed: core.placed.What,

    /// The point, looked up in the log for what noface placed: where it drew it on the
    /// page shown last, or NotPlaced when that page placed none.
    fn resolve(t: Target, run: *const Run) Failure!Point {
        assert(run.log_path[0] != 0);
        const what = switch (t) {
            .at => |p| return p,
            .placed => |w| w,
        };
        const at = core.placed.find(try log_tail(run.log_path), @tagName(what)) orelse
            return error.NotPlaced;
        // Read back as `placed.note` wrote it: on the screen, never off its top or left
        assert(at.x >= 0);
        assert(at.y >= 0);
        return at;
    }
};

/// The touch a line's words say, its points by name or as "<x> <y>"; null for a line
/// that isn't a touch. Every line is read this way before the first touch is made, so a
/// name no place has stops the run before it taps anything.
fn parse_touch(verb: []const u8, words: *Words) Failure!?Touch {
    assert(verb.len > 0);
    if (std.mem.eql(u8, verb, "power")) return .power;
    if (std.mem.eql(u8, verb, "tap")) return .{ .tap = try target(words) };
    if (std.mem.eql(u8, verb, "hold")) {
        const at = try target(words);
        return .{ .hold = .{ .at = at, .ms = try number(words) } };
    }
    if (std.mem.eql(u8, verb, "drag")) {
        const from = try target(words);
        const to = try target(words);
        const ms = try number(words);
        if (ms > drag_ms_max) return error.Usage;
        // A hold first, for selecting: a word that isn't a number is a mistake, not none
        const hold_ms: u32 = if (words.peek() != null) try number(words) else 0;
        return .{ .drag = .{ .from = from, .to = to, .ms = ms, .hold_ms = hold_ms } };
    }
    return null;
}

/// Plays a touch, or the power button.
fn touch(run: *Run, t: Touch) Failure!void {
    assert(!run.panel.finger_down);
    try flush_touch(run); // The touch before's, written once its timing was done
    run.mark();
    run.tapped = t == .tap;
    switch (t) {
        .power => {
            run.pressed_us = now_us();
            run.down_us = run.pressed_us.?;
            core.power.wake();
        },
        .tap => |to| {
            const at = try to.resolve(run);
            run.down_us = now_us();
            try run.panel.down(at.x, at.y);
            sleep_ms(touchsim.tap_ms);
            try run.lift();
        },
        .hold => |h| {
            const at = try h.at.resolve(run);
            run.down_us = now_us();
            try run.panel.down(at.x, at.y);
            sleep_ms(h.ms);
            try run.lift();
        },
        .drag => |d| {
            const from = try d.from.resolve(run);
            const to = try d.to.resolve(run);
            run.down_us = now_us();
            try drag(run, from, to, d.ms, d.hold_ms);
        },
    }
    run.lifted();
    // Written once its timing is done (`flush_touch`): a write now would delay `drawn`
    if (run.marking) run.unwritten_down_us = run.down_us;
}

/// A finger moved in even steps, one each `drag_move_ms`, over `total_ms`, held still
/// at `from` for `hold_ms` first.
fn drag(run: *Run, from: Point, to: Point, total_ms: u32, hold_ms: u32) Failure!void {
    assert(!run.panel.finger_down);
    const steps: u32 = @max(drag_steps_min, total_ms / drag_move_ms);
    assert(steps >= drag_steps_min);
    assert(steps <= std.math.maxInt(u16)); // Its time read no longer than `drag_ms_max`
    try run.panel.drag(.{
        .x0 = @intCast(from.x),
        .y0 = @intCast(from.y),
        .x1 = @intCast(to.x),
        .y1 = @intCast(to.y),
        .steps = @intCast(steps),
        .delay_ms = total_ms / steps,
        .hold_ms = hold_ms,
    });
    assert(run.panel.finger_down);
    try run.lift();
    assert(!run.panel.finger_down);
}

/// Waits for the screen to change from how it was before the last touch, and returns
/// how long after the touch's lift it did. Too slow, or never, fails.
fn drawn(run: *const Run, budget_ms: u32) Failure!u32 {
    assert(run.lifted_us > 0);
    assert(budget_ms > 0);
    const before = run.before orelse return error.ScreenUnread;
    const deadline = run.lifted_us + @as(u64, budget_ms) * 1000;
    // Looked at once at least, a step that ran late finding it drawn already; then
    // bounded by the deadline. A screen that can't be read now is never taken for one
    // that changed: it's read again
    var changed = run.screen.changed_from(before);
    while (!changed and now_us() < deadline) : (sleep_ms(poll_ms)) {
        changed = run.screen.changed_from(before);
    }
    if (!changed) return error.TooSlow;
    // Drawn while the finger was still down (a hold's menu, say) counts as at once
    const took_us = now_us() -| run.lifted_us;
    return @intCast(took_us / 1000);
}

/// Waits for noface to have done all the last touch asked, and for the screen to settle
/// then: a touch made only once both have is never dropped as made too early.
fn settled(run: *const Run) Failure!void {
    const deadline = now_us() + wait_ms_max * 1000;
    // Its lift read, or for the power button anything since it was pressed
    const lifted_us_min = run.lifting_us orelse 0;
    // Bounded by the deadline
    assert(run.answered_mark >= run.log_mark); // The answer came after the touch
    while (!try idle_since(run.log_path, run.answered_mark, lifted_us_min)) {
        if (now_us() >= deadline) return error.Timeout;
        sleep_ms(poll_ms * 10);
    }
    if (!run.screen.settle()) return error.Timeout;
    if (run.pressed_us) |pressed_us| stock_refresh_out(pressed_us);
}

/// After the power button pressed at `pressed_us`, the time the device's own refresh as
/// it wakes or sleeps may take, past: noface's idle line says only its own refreshes are
/// done, and the screen read says nothing of one that paints nothing new. The driver
/// can't be asked from here: what it's busy with is read by collecting its markers of
/// updates done, which would take noface's own. So that refresh is given the longest a
/// full one takes, as the panel's wait for a driver keeping no markers gives it
/// (panels/kindle_hwtcon.zig `wait_idle`), and the next touch never lands behind it.
fn stock_refresh_out(pressed_us: u64) void {
    assert(pressed_us > 0);
    assert(pressed_us <= now_us());
    const refresh_us: u64 = stock_refresh_ms_max * std.time.us_per_ms;
    const done_us = pressed_us + refresh_us;
    const now = now_us();
    const left_ms = (done_us -| now) / std.time.us_per_ms;
    if (now < done_us) sleep_ms(left_ms + 1); // Rounded up, so it's past
    assert(now_us() >= done_us);
}

/// The longest the device's own refresh takes: its longest full one.
const stock_refresh_ms_max = core.device.refreshes(core.device.target).full_ms_max;

/// Waits for the screen to settle and saves it as `<out dir>/<name>.pgm`.
fn shot(run: *const Run, name: []const u8) Failure!void {
    assert(name.len > 0);
    assert(run.out_dir.len > 0);
    try settled(run);
    var file_name_buffer: [std.fs.max_name_bytes]u8 = undefined;
    const file_name = std.fmt.bufPrint(&file_name_buffer, "{s}.pgm", .{name}) catch
        return error.Usage;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const full = core.path.path_in(&path, run.out_dir, file_name) catch return error.Usage;
    if (!run.screen.save(full)) return error.CantSave;
}

/// The longest caption a `mark` takes: a few words, as a recording's caption band holds.
const mark_caption_bytes_max = 120;
/// The file in the out dir the marks go to, one a line: "<time> <caption>", and from
/// the first on the touches, "<time> ^", and the taps' times, "<time> =<ms> <label>".
const marks_name = "marks.txt";
/// A mark's line at its longest: the longest time, a space, the longest caption, its end.
const mark_line_bytes_max = std.fmt.count("{d} ={d} \n", .{
    std.math.maxInt(u64), std.math.maxInt(u32),
}) + mark_caption_bytes_max;

/// Adds a line to `<out dir>/marks.txt`: the time now, in microseconds on the
/// monotonic clock tools/fbrec.zig stamps its frames with, and `caption`. From then on
/// the touches and the taps' times go there too.
fn write_mark(run: *Run, caption: []const u8) Failure!void {
    assert(caption.len > 0);
    assert(caption.len <= mark_caption_bytes_max);
    try write_marks_line(run, "{d} {s}\n", .{ now_us(), caption });
    run.marking = true;
}

/// After a `drawn` step that passed in `took_ms` from the lift: with marks on, the
/// tap's time from its finger down until its screen changed, the lift's time and the
/// tap's own down added, as docs/DEVELOPING.md measures a step, under the finger down's
/// time. A hold's or a drag's finger is down by design, so neither is timed so.
fn note_drawn(run: *Run, took_ms: u32, label: []const u8) Failure!void {
    assert(run.lifted_us >= run.down_us);
    assert(label.len <= mark_caption_bytes_max);
    try flush_touch(run);
    if (!run.marking or !run.tapped) return;
    const from_down_ms = took_ms + touchsim.tap_ms;
    try write_marks_line(run, "{d} ={d} {s}\n", .{ run.down_us, from_down_ms, label });
}

/// Writes the last touch's finger-down time to the marks file, "<time> ^", if it's still
/// to write.
fn flush_touch(run: *Run) Failure!void {
    const down_us = run.unwritten_down_us orelse return;
    assert(run.marking);
    run.unwritten_down_us = null;
    try write_marks_line(run, "{d} ^\n", .{down_us});
}

/// Adds a line made of `format` and `args` to `<out dir>/marks.txt`.
fn write_marks_line(run: *const Run, comptime format: []const u8, args: anytype) Failure!void {
    assert(run.out_dir.len > 0);
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const full = core.path.path_in(&path, run.out_dir, marks_name) catch return error.Usage;
    var line_buffer: [mark_line_bytes_max]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buffer, format, args) catch return error.Usage;
    assert(line.len > 0);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true };
    const rc = linux.open(full, flags, 0o644);
    if (core.os.failed(rc)) return error.CantSave;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd); // Ignored: the write says whether the mark was saved
    if (!core.file.write_all(fd, line)) return error.CantSave;
}

/// Waits for a line with `wanted` in what the log gained since the last touch, and
/// notes where it ends (`Run.answered_mark`).
fn wait_for_log(run: *Run, wanted: []const u8, ms: u32) Failure!void {
    assert(wanted.len > 0);
    assert(ms <= web_wait_ms_max);
    const deadline = now_us() + @as(u64, ms) * 1000;
    // Bounded by the deadline
    while (now_us() < deadline) {
        if (try log_find(run.log_path, run.log_mark, wanted)) |end| {
            run.answered_mark = @max(run.answered_mark, end);
            return;
        }
        sleep_ms(poll_ms * 10);
    }
    return error.Timeout;
}

var log_buffer: [log_read_max]u8 = undefined;

/// Where in the log the first `wanted` from byte `from` on ends, as a byte of the whole
/// log; null when it has none yet.
fn log_find(path: [*:0]const u8, from: u64, wanted: []const u8) Failure!?u64 {
    assert(wanted.len > 0);
    const start = if (core.file.size_of(path) < from) 0 else from;
    const at = std.mem.indexOf(u8, try read_log(path, start), wanted) orelse return null;
    return start + at + wanted.len;
}

/// Whether the log, from byte `from` on, says noface went idle having read a lift at
/// `lifted_us_min` or later.
fn idle_since(path: [*:0]const u8, from: u64, lifted_us_min: u64) Failure!bool {
    return core.idle.since(try log_since(path, from), lifted_us_min);
}

/// The log from byte `from` on; one started again since (shorter than `from`) from its
/// start.
fn log_since(path: [*:0]const u8, from: u64) Failure![]const u8 {
    const start = if (core.file.size_of(path) < from) 0 else from;
    return read_log(path, start);
}

/// The last `log_read_max` bytes of the log, or all of it when shorter: what was placed
/// on the page shown last is near its end.
fn log_tail(path: [*:0]const u8) Failure![]const u8 {
    const size = core.file.size_of(path);
    return read_log(path, size -| log_read_max);
}

/// The log from byte `from` on, as much as `log_buffer` holds. Read, not mapped: noface
/// writes it as it's read, and starts it over when it grows long, which would pull a
/// mapping out from under its reader.
fn read_log(path: [*:0]const u8, from: u64) Failure![]const u8 {
    assert(path[0] != 0);
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (core.os.failed(rc)) return error.NoLog;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd); // Ignored: only read from
    const read = linux.pread(fd, &log_buffer, log_buffer.len, @intCast(from));
    if (core.os.failed(read)) return error.NoLog;
    assert(read <= log_buffer.len);
    return log_buffer[0..read];
}

/// A touch's target: "placed <what>", or a point.
fn target(words: *Words) Failure!Target {
    if (words.peek()) |word| if (std.mem.eql(u8, word, "placed")) {
        _ = words.next(); // The word just looked at
        const name = words.next() orelse return error.Usage;
        assert(name.len > 0); // A word, from splitting on spaces
        const what = std.meta.stringToEnum(core.placed.What, name) orelse return error.UnknownPlace;
        return .{ .placed = what };
    };
    const at = try point(words);
    // On the screen: a control's place is, and a typed point is read as a u16
    assert(at.x >= 0);
    assert(at.y >= 0);
    return .{ .at = at };
}

/// The next point: a place by name (screens/places.zig), or "<x> <y>" for what isn't a
/// control, like a word on the page.
fn point(words: *Words) Failure!Point {
    const word = words.next() orelse return error.Usage;
    assert(word.len > 0);
    if (!std.ascii.isDigit(word[0])) return core.places.find(word) orelse error.UnknownPlace;
    const x = std.fmt.parseInt(u16, word, 10) catch return error.Usage;
    const y_word = words.next() orelse return error.Usage;
    const y = std.fmt.parseInt(u16, y_word, 10) catch return error.Usage;
    return .{ .x = x, .y = y };
}

/// The next word as a number.
fn number(words: *Words) Failure!u32 {
    const word = words.next() orelse return error.Usage;
    assert(word.len > 0);
    return std.fmt.parseInt(u32, word, 10) catch return error.Usage;
}

test "every script reads, each place it names found" {
    for (suite) |script| try std.testing.expect(script_reads(script.text));
    // The tour, played on its own folder rather than in `all`, and its marks
    try std.testing.expect(script_reads(@embedFile("e2e/tour.e2e")));
    try std.testing.expect(script_reads("mark Your books\nmark x4 Typing\nmark -\n"));
    try std.testing.expect(!script_reads("mark\n"));
    try std.testing.expect(!script_reads("tap toolbar.nothing\n"));
    try std.testing.expect(script_reads("tap 10 20 # A word\ntap page.forward\n"));
    try std.testing.expect(script_reads("tap placed note\nhold placed picture 700\n"));
    try std.testing.expect(!script_reads("tap placed nothing\n"));
    // Every kind of step is read before the first touch, not only touches
    try std.testing.expect(!script_reads("tpa 10 20\n"));
    try std.testing.expect(!script_reads("tap 10 20\ndrawn 0\n"));
    try std.testing.expect(!script_reads("drawn 500\ntap 10 20\n"));
    try std.testing.expect(!script_reads("tap 10 20\nlog x\ndrawn 500\n"));
    try std.testing.expect(!script_reads("tap 10 20\nlog\n"));
    try std.testing.expect(!script_reads("shot\n"));
    try std.testing.expect(script_reads("tap 10 20\ndrawn 500\nstill\nshot a\nwait 100\n"));
    // A timed step may name itself, for the tour's band
    try std.testing.expect(script_reads("tap 10 20\ndrawn 500 Page turn\n"));
    const named = try parse_step("drawn 500 Page turn");
    try std.testing.expectEqualStrings("Page turn", named.drawn.label);
    try std.testing.expectEqualStrings("", (try parse_step("drawn 500")).drawn.label);
    try std.testing.expect(script_reads("drag placed paragraph placed paragraph_end 400 700\n"));
}

test "a shelf's books are named as a reader's copies would be, the first by its title" {
    var buffer: [core.file.own_path_bytes_max]u8 = undefined;
    const first = try book_path(&buffer, "t/books", .books, 0);
    try std.testing.expectEqualStrings("t/books/documents/Scenario Book.epub", first);
    const second = try book_path(&buffer, "t/books", .books, 1);
    try std.testing.expectEqualStrings("t/books/documents/Scenario Book 02.epub", second);
    const last = try book_path(&buffer, "t/books", .books, scenario_copies - 1);
    var expected: [64]u8 = undefined;
    const fmt = "t/books/documents/Scenario Book {d:0>2}.epub";
    const named = try std.fmt.bufPrint(&expected, fmt, .{scenario_copies});
    try std.testing.expectEqualStrings(named, last);
    const notes = try book_path(&buffer, "t/notes", .notes, 0);
    try std.testing.expectEqualStrings("t/notes/documents/Notes and Pictures.epub", notes);
}

test "a test folder is a full path named after its shelf, outside the device's books" {
    var buffers: Folder.Buffers = undefined;
    const folder = try Folder.in(&buffers, "/t/books", .books);
    try std.testing.expectEqualStrings("/t/books/documents", folder.documents);
    const refused = error.NotTestFolder;
    try std.testing.expectError(refused, Folder.in(&buffers, "/t/books", .notes));
    try std.testing.expectError(refused, Folder.in(&buffers, "t/books", .books));
    // The device's own books, and any folder in them, are never emptied
    const drive = std.fs.path.dirname(core.storage.documents).?;
    try std.testing.expectError(refused, Folder.in(&buffers, drive, .books));
    var path: [core.file.own_path_bytes_max]u8 = undefined;
    const in_books = try core.path.path_in(&path, core.storage.documents, "books");
    try std.testing.expectError(refused, Folder.in(&buffers, in_books, .books));
    try std.testing.expect(!inside_or_is("/a/documents2", "/a/documents"));
}
