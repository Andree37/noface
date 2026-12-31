//! The noface app: a fast reader with its own home screen.
//! Usage: noface <library.tsv> <data-dir> (sys/paths.zig `ReaderArg`)
//! `noface doctor` says what this device has, and whether noface can run on it, and
//! `noface selftest` runs noface's own checks, changing nothing.
const std = @import("std");
const log = std.log.scoped(.main);
const crash = @import("sys/crash.zig");
const assert = std.debug.assert;
const scenarios = @import("scenarios.zig");
const own_paths = @import("sys/paths.zig");
const setup = @import("setup.zig");
const font_files = @import("font_files.zig");
const memory = @import("base/memory.zig");
const worker = @import("sys/worker.zig");
const device = @import("model/device.zig");
const decoder_memory = @import("gfx/decoder_memory.zig");
const Font = @import("gfx/font.zig").Font;
const Page = @import("gfx/page.zig").Page;
const file = @import("sys/file.zig");
const platform = @import("platform.zig");
const input_mod = @import("input/input.zig");
const heartbeat = @import("sys/heartbeat.zig");
const zone = @import("sys/zone.zig");
const app = @import("app.zig");
const library_screen = @import("screens/library.zig");
const doctor = @import("doctor.zig");
const dict_download = @import("dict_download.zig");
const logging = @import("logging.zig");

/// Lines go to noface.log plain (logging.zig). It walks its own stack (sys/crash.zig): Zig's
/// tracing would add 200 KB, and tell the build with symbols from its stripped copy.
pub const std_options: std.Options = .{
    .logFn = logging.plain,
    .log_level = logging.level,
    .allow_stack_tracing = false,
};

/// A crash says why, during `noface selftest` too, though the scenarios hide the app's own
/// messages, and where: the calls' addresses, turned into lines by the build with symbols.
pub const panic = std.debug.FullPanic(struct {
    fn on_panic(msg: []const u8, first: ?usize) noreturn {
        scenarios.show_crashes();
        crash.on_panic(msg, first);
    }
}.on_panic);

/// A bad read, a bus error (a mapped file changed under it), an illegal instruction: said as
/// a panic is, from the registers it came with, where Zig's handler gives the address alone.
pub const debug = struct {
    pub fn handleSegfault(
        addr: ?usize,
        name: []const u8,
        registers: ?std.debug.CpuContextPtr,
    ) noreturn {
        scenarios.show_crashes();
        crash.on_signal(addr, name, registers);
    }
};

/// Whether a font of the reader's own can set text: it opens, measures and draws some, read
/// here in find_own's child process, where a damaged one crashes only that.
fn sets_text(data: []const u8) bool {
    if (!Font.usable(data)) return false;
    assert(Font.tables_inside(data));
    var font = Font.init(data, 30, 1.2) catch return false;
    assert(font.line_height > 0);
    const sample = "Aa Bb Gg Qq yj 0123 .,;!?";
    _ = font.measure(sample) catch return false;
    var pixels: [64 * 48]u8 = @splat(0xff);
    const page: Page = .{ .buf = &pixels, .width = 64, .height = 48, .stride = 64 };
    font.draw(page, 0, 40, sample) catch return false;
    return true;
}

pub fn main(init: std.process.Init.Minimal) !void {
    crash.mark_stack_top(@frameAddress());
    const argv = init.args.vector;
    assert(argv.len >= 1);
    assert(!memory.sealed);
    if (argv.len == 2 and std.mem.eql(u8, std.mem.sliceTo(argv[1], 0), "doctor")) {
        std.process.exit(if (doctor.write(1)) 0 else 1);
    }
    if (argv.len == 2 and std.mem.eql(u8, std.mem.sliceTo(argv[1], 0), "selftest")) {
        std.process.exit(if (scenarios.selftest()) 0 else 1);
    }
    if (argv.len != own_paths.reader_args_count) return error.Usage;
    try main_reader(init);
}

/// Reads: the library, then books, until noface quits. The watchdog's time counts from here,
/// not from a beat an earlier run left; what runs long before the loop turns beats itself.
fn main_reader(init: std.process.Init.Minimal) !void {
    const argv = init.args.vector;
    assert(argv.len == own_paths.reader_args_count);
    heartbeat.beat_to(heartbeat.path);
    var app_region = try memory.Region.reserve("app", .heap, setup.region_bytes.app);
    var app_budget = memory.Budget{
        .name = "app",
        .region = &app_region,
        .limit = setup.region_bytes.app,
    };
    const alloc = app_budget.allocator();
    const decoders_budget = try setup.decoders();
    decoder_memory.use(decoders_budget);
    try setup.use_glyph_cache();
    main_reader_fallback();

    const state_dir = std.mem.sliceTo(argv[@backingInt(own_paths.ReaderArg.data)], 0);

    const startup_fonts = try main_reader_fonts();
    var screen = platform.Screen.open() catch |err| {
        log.info("noface can't start: {s}", .{@errorName(err)});
        _ = doctor.write(2);
        return err;
    };
    var kit = try setup.Kit.init(startup_fonts);

    var input = try platform.Input.open(screen.width, screen.height);
    defer input.release();

    input_mod.install_signals();

    var files: setup.DataFiles = .{};
    try files.init(state_dir);
    assert(files.settings.len > state_dir.len);
    const offered = main_reader_offered(init, alloc);
    var work: worker.Worker = .{ .runs = main_reader_runs() };
    try start_worker(&work);
    defer work.stop();
    log.info("work: {s}", .{@tagName(work.runs)});
    var shared = try setup.assemble(.{
        .alloc = alloc,
        .app_budget = &app_budget,
        .work = &work,
        .screen = &screen,
        .input = &input,
        .kit = &kit,
        .data_dir = state_dir,
        .files = &files,
        .library_path = argv[@backingInt(own_paths.ReaderArg.library)],
        .offered = offered,
        .stand_in = setup.stand_in_faces(setup.stand_in_paths),
    });
    platform.wifi_saver.restore(&shared.wifi_note);
    try main_reader_configure(&shared, init, &files);
    memory.seal();
    try library_screen.run_library(&shared);
    log.info("quit", .{});
}

/// Starts the worker, before memory is sealed: its thread's stack is asked of the system.
fn start_worker(work: *worker.Worker) worker.StartError!void {
    assert(!memory.sealed);
    try work.start();
    assert(!work.busy());
}

/// Where work is done beside the event loop: on another core where the model has one and the
/// device has it online (sys/worker.zig `runs_on`), one alone where that isn't known.
fn main_reader_runs() worker.Runs {
    const online: u32 = @intCast(std.Thread.getCpuCount() catch 1);
    return worker.runs_on(device.cores(device.target), @max(online, 1));
}

/// Gives the fonts the device's typeface for characters they haven't got, a Chinese name in
/// an English book: a device without one draws those as the fonts' empty boxes.
fn main_reader_fallback() void {
    const fallback = platform.system_fonts.fallback orelse return;
    assert(fallback[0] == '/');
    const data = file.map(fallback) catch |err| {
        log.info("no fallback font: {s}", .{@errorName(err)});
        return;
    };
    assert(data.len > 0);
    const opened = Font.use_fallback(data) catch |err| {
        log.info("no fallback font: {s}", .{@errorName(err)});
        return;
    };
    if (!opened) log.info("no fallback font: not a font", .{});
}

/// The four fonts noface starts with, mapped: a device without them doesn't start it.
fn main_reader_fonts() !setup.FontFiles {
    const files: setup.FontFiles = .{
        .book = try file.map(font_files.startup.book),
        .book_bold = try file.map(font_files.startup.book_bold),
        .ui = try file.map(font_files.startup.ui),
        .ui_bold = try file.map(font_files.startup.ui_bold),
    };
    assert(files.book.len > 0);
    assert(files.book_bold.len > 0);
    assert(files.ui.len > 0);
    assert(files.ui_bold.len > 0);
    return files;
}

/// The typefaces offered: the device's, then the reader's own, but none of those in a test
/// run, whose taps are placed for the device's alone (screens/places.zig).
fn main_reader_offered(
    init: std.process.Init.Minimal,
    alloc: std.mem.Allocator,
) font_files.Offered {
    if (test_run(init)) return .{};
    return font_files.find_own(alloc, sets_text);
}

/// Whether noface runs on a test folder's books rather than the reader's own: it then
/// keeps to what its tests expect (the device's typefaces alone) and logs what they tap.
fn test_run(init: std.process.Init.Minimal) bool {
    return init.environ.getPosix(own_paths.test_documents_env) != null;
}

/// What differs on the device from an App as assembled: where books and dictionaries
/// come from, and the settings brought up to date.
fn main_reader_configure(
    shared: *app.App,
    init: std.process.Init.Minimal,
    files: *const setup.DataFiles,
) !void {
    assert(shared.user.files.settings.path == files.settings.ptr);
    if (init.environ.getPosix(own_paths.test_documents_env)) |beside_the_real_library| {
        shared.documents = beside_the_real_library;
    }
    shared.logs_placed = test_run(init);
    shared.input.panel.says_idle_in_log(test_run(init));
    shared.dictionary_base = init.environ.getPosix("NOFACE_DICT_URL") orelse
        dict_download.default_base;
    zone.named_by_environment = init.environ.getPosix("TZ");
    shared.apply_settings() catch {
        shared.user.settings = .{};
        try shared.apply_settings();
    };
    assert(shared.layout.faces != null);
    assert(shared.body.line_height > 0);
    if (shared.user.settings.autostart) platform.start_at_boot.keep_current();
}
