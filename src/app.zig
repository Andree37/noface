//! What every screen shares: the screen, input, fonts, settings and page buffers.
const std = @import("std");
const assert = std.debug.assert;
const rows = @import("gfx/rows.zig");
const wifi_pause_policy = @import("model/wifi_pause.zig");
const sync_health = @import("model/sync_health.zig");
const sync_repair = @import("model/sync_repair.zig");
const sync_notice = @import("model/sync_notice.zig");
const book_downloads = @import("model/book_downloads.zig");
const Looks = @import("model/looks.zig").Looks;
const memory = @import("base/memory.zig");
const Worker = @import("sys/worker.zig").Worker;
const typefaces = @import("typefaces.zig");
const Typefaces = typefaces.Typefaces;
const settings_model = @import("model/settings.zig");
const Page = @import("gfx/page.zig").Page;
const Font = @import("gfx/font.zig").Font;
const book_model = @import("model/book.zig");
const cover = @import("gfx/image.zig");
const picture_cache = @import("gfx/picture_cache.zig");
const book_picture = @import("render/book_picture.zig");
const stand_in_faces = @import("render/stand_in.zig");
const draw = @import("ui/draw.zig");
const style = @import("ui/style.zig");
const state = @import("sys/state.zig");
const user_data = @import("user_data.zig");
const Fonts = @import("ui/fonts.zig").Fonts;
const aa = @import("ui/aa.zig");
const lock = @import("ui/lock.zig");
const display_mod = @import("display.zig");
const Display = display_mod.Display;
const Regions = @import("regions.zig").Regions;
const Languages = @import("languages.zig").Languages;
const clock = @import("base/clock.zig");
const formats = @import("formats.zig");
const quick_model = @import("model/quick.zig");
const text = @import("layout/text.zig");
const journal_model = @import("model/journal.zig");
const hidden_pin = @import("model/hidden_pin.zig");
const os = @import("sys/os.zig");
const battery_model = @import("model/battery.zig");
const battery_log = @import("battery_log.zig");
const dict_download = @import("dict_download.zig");
const NotePath = @import("sys/wifi_note.zig").NotePath;
const platform = @import("platform.zig");
const Input = platform.Input;
const unix_time = os.unix_time;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.app);

/// The clock over the page: its band's top, height and width, its text inside.
pub const clock_top_px = style.page_clock.top;
pub const clock_height_px = style.page_clock.height;
pub const clock_width_px = style.button_width / 2;

pub const notice_ms = 1800;
/// The notice's box over the page, its text centred in it: its size, and its top from
/// the screen's bottom.
const notice_width_px = style.screen_width - 2 * style.space.band - 2 * style.margin;
const notice_height_px = style.fingertip;
const notice_above_bottom_px = 2 * style.space.tall;

comptime {
    // The clock's text is drawn inside the band its partial refresh covers.
    assert(clock_height_px < clock_width_px);
    assert(notice_height_px < notice_above_bottom_px);
    assert(notice_width_px < style.screen.width_px);
    // A face's book size and the reader's size each fit a byte of a font's key
    assert(book_model.size_scales.len <= std.math.maxInt(u8));
    assert(settings_model.sizes.len <= std.math.maxInt(u8));
    // The interface's own family is the first, and always offered.
    assert(settings_model.builtin_families.len >= 1);
    // A face's book size starts at its normal step.
    assert(book_model.normal_size < book_model.size_scales.len);
}

pub const App = struct {
    alloc: std.mem.Allocator, // Lives as long as the app, counted by app_budget
    app_budget: *memory.Budget,
    /// The memory it reads in, reserved at startup like the app's (regions.zig).
    regions: *Regions,
    /// What does work beside the event loop, a cover made at a time (sys/worker.zig):
    /// started at startup, as long as the app lives.
    work: *Worker,
    /// The screen, the page cache and the overlay (display.zig).
    display: Display,
    input: *Input,
    body: *Font,
    // The reading face's fonts by family, face (bold, italic), reader size and book
    // size, and each family's name in itself for Aa: made on first use, the least used
    // given up past a fixed number
    typefaces: Typefaces = .{},
    aa_kept: aa.Kept = .{},
    note_font: *Font,
    footer: *Font,
    ui: Fonts,
    /// What the lock screen keeps between locks (ui/lock.zig).
    lock_kept: lock.Kept,
    /// The hidden books' wrong PINs in a row, one count for every screen that asks for
    /// it (screens/pin.zig), so asking again elsewhere never starts it over.
    pin_tries: hidden_pin.Tries = .{},
    state_dir: []const u8,
    library_path: [*:0]const u8,
    battery_path: [*:0]const u8,
    documents: []const u8, // Where EPUBs copied over USB are found (setup.zig)
    /// A test run, on a test folder's books: where what moves with the text was drawn
    /// goes in the log for its tests to tap (screens/placed.zig). Never the reader's own.
    logs_placed: bool = false,
    /// A test run of the scenarios: a library page shown as a copy of one drawn ahead is
    /// drawn again fresh and compared, the log saying whether they're the same.
    checks_copies: bool = false,
    battery_last: ?battery_model.Sample = null, // Last level noted, so only changes are logged
    dictionary_base: []const u8 = dict_download.default_base, // Where dictionaries download from
    /// When Wi-Fi goes off while a book is read (src/wifi_saver.zig).
    wifi_pause: wifi_pause_policy.Pause = .{},
    /// The device's sync, wanted on waking and as a book closes, waiting for Wi-Fi to
    /// connect: looked at by the screen loop (screens/online.zig `look_to_sync`).
    sync_wait: wifi_pause_policy.WifiWait = .{},
    /// How the device's own downloads and syncs are doing, as last heard; when what it
    /// says of them is looked at, while downloads asked for are given to come down
    /// (screens/online.zig `watch_downloads`); and where reading it has got to.
    health: sync_health.Health = .{},
    health_watch: Looks = .{},
    health_reader: platform.sync_health.Reader = .{},
    /// The device's sync services restarted by noface: when it last did, the restart under
    /// way, and when that's next looked at, null for none (screens/online.zig `repair`).
    repairs: sync_repair.Repairs = .{},
    restart: platform.sync_services.Restart = .{},
    restart_look_us: ?u64 = null,
    /// The downloads the reader asked for, held till the store can be asked.
    downloads_held: sync_repair.Held = .{},
    /// They wait for Wi-Fi to connect, the services not being restarted: looked at by the
    /// screen loop (screens/online.zig `look_to_downloads`).
    download_wait: wifi_pause_policy.WifiWait = .{},
    /// When the library says what `health` finds wrong, and what the reader has put away of
    /// it (screens/online.zig `heard_notice`).
    sync_notice: sync_notice.Notice = .{},
    /// The books noface asked the store for, with which `health` says how each book's
    /// download is getting on (`Downloads.of`).
    downloads: book_downloads.Downloads = .{},
    /// Where noface notes that it has the radio off while reading: in its data folder.
    wifi_note: NotePath,
    pictures: picture_cache.Pictures = .{}, // Pictures of the open book, ready to copy onto pages
    /// The faces a PDF's text is drawn in where its fonts aren't embedded, the CJK one
    /// and the symbols one among them when their files were found (setup.zig
    /// `stand_in_faces`).
    stand_in: stand_in_faces.Faces = .{},
    /// The reader's settings, speed and journal, and their files (user_data.zig).
    user: user_data.UserData,
    /// The status as last read, with the offset from UTC every local time is read with.
    quick: quick_model.Quick = .{},
    clock_minute: u64 = 0,
    layout: text.Layout,
    /// Hyphenation and dictionaries, by language (languages.zig).
    languages: Languages,

    /// Lets go of everything the App holds for its whole life: the buffers
    /// `setup.assemble` made, the hyphenation and pictures in `alloc`, and the font and
    /// dictionary files mapped. On the device noface exits instead; the scenarios
    /// assemble an App for each, in turn, on the device's own budget, so each gives
    /// all of it back for the next. Its book and library are closed by then.
    pub fn release(a: *App) void {
        assert(a.regions.book.empty()); // The book let go of its own first
        a.typefaces.release();
        a.languages.release();
        a.pictures.clear(a.alloc);
        a.display.release(a.alloc);
        a.lock_kept.release(a.alloc);
        a.* = undefined;
    }

    /// The typefaces on offer: the device's, then the reader's own.
    pub fn families(a: *const App) settings_model.Families {
        return a.typefaces.offered.families;
    }

    /// Today, as the journal counts days: the local calendar day.
    pub fn today(a: *const App) i32 {
        return journal_model.day_of(unix_time(), a.quick.utc_offset_s);
    }

    /// Fonts are kept per size, so stepping through sizes doesn't reload them.
    pub fn apply_settings(a: *App) !void {
        // Parsing clamps every setting to its steps: one past them is a bug of ours
        assert(a.user.settings.margin < settings_model.margins.len);
        a.body = try a.face(false, false, book_model.normal_size);
        a.layout.faces = .{ .ctx = a, .pick = pick_face };
        a.layout.images = .{ .ctx = a, .draw = draw_image };
        a.layout.margin_x = settings_model.margins[a.user.settings.margin];
        a.layout.justify = !a.user.settings.left_align;
        a.layout.bold_starts = a.user.settings.bold_starts;
        assert(a.layout.margin_x > 0);
        assert(a.body.line_height > 0);
    }

    /// The typefaces on the Aa sheet's page of them, from `family_first`, at interface
    /// size, to show their names in themselves. One that can't be loaded is null, and
    /// its name shows in the interface font.
    pub fn load_family_samples(a: *App) []const ?*Font {
        const offered = a.families();
        const first = a.aa_kept.family_first;
        assert(first < offered.count());
        const shown = @min(aa.families_per_page(offered), offered.count() - first);
        assert(shown <= a.aa_kept.family_sample_ptrs.len);
        for (a.aa_kept.family_sample_ptrs[0..shown], a.aa_kept.family_first..) |*sample, family| {
            sample.* = a.typefaces.sample(@intCast(family));
        }
        return a.aa_kept.family_sample_ptrs[0..shown];
    }

    /// The body font for a weight, slant and book size, in the reader's family and size.
    /// The reader's Bold setting makes everything bold.
    pub fn face(a: *App, bold_text: bool, italic: bool, size: u8) !*Font {
        assert(size < book_model.size_scales.len);
        // Parsing clamps every setting to its steps: one past them is a bug of ours
        assert(a.user.settings.size < settings_model.sizes.len);
        const bold = bold_text or a.user.settings.bold;
        const which: u2 = @as(u2, @intFromBool(bold)) | @as(u2, @intFromBool(italic)) << 1;
        const scale = book_model.size_scales[size];
        const key: typefaces.FaceKey = .{
            .family = a.user.settings.family_index(a.families()),
            .which = which,
            .size = @intCast(a.user.settings.size),
            .scale = size,
        };
        // The body font is in use between pages too, so it's never the one given up
        const font = try a.typefaces.face(key, a.user.settings.px() * scale, a.body);
        // Spacing can change without the font changing, so set it every time.
        const line_height_px: f32 = @floatFromInt(a.user.settings.line_height());
        font.line_height = @intFromFloat(line_height_px * scale);
        assert(font.line_height > 0);
        return font;
    }

    fn draw_image(
        ctx: *anyopaque,
        page_buf: Page,
        image: book_model.Image,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
    ) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        // Only apply_settings installs this, with the App as its context
        assert(a.layout.images != null);
        assert(a.layout.images.?.ctx == ctx);
        const box: style.Rect = .{ .x = x, .y = y, .w = w, .h = h };
        const ready = a.pictures.get(image.data.ptr, w, h) orelse blk: {
            var made: ?[]u8 = null;
            if (image.inflate_to == null and formats.device_picture(image.data)) {
                made = prepared_device_picture(a.alloc, image.data, w, h);
            } else {
                const size = rows.Size{ .width = w, .height = h };
                made = book_picture.prepare(a.alloc, &image, size) catch |err| failed: {
                    log.info("picture not drawn: {s}", .{@errorName(err)});
                    break :failed null;
                };
            }
            const pixels = made orelse {
                // Not kept, so a picture that fails for want of memory is tried again
                log.info("picture not drawn: {d}x{d}", .{ image.width, image.height });
                cover.placeholder(page_buf, box, style.button_corner);
                return;
            };
            assert(pixels.len == @as(u64, w) * h); // Prepared at the size asked for
            a.pictures.put(a.alloc, image.data.ptr, w, h, pixels);
            break :blk pixels;
        };
        cover.blit(page_buf, ready, box);
    }

    fn prepared_device_picture(alloc: std.mem.Allocator, data: []const u8, w: u32, h: u32) ?[]u8 {
        assert(formats.device_picture(data)); // Only called for one, by draw_image
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const gray = formats.decode_device_picture(arena.allocator(), data, w, h) orelse
            return null;
        // No room to make it: drawn as a placeholder, as one that won't decode
        const pixels = cover.prepare(alloc, gray, .{ .width = w, .height = h }) catch return null;
        assert(pixels.len == @as(u64, w) * h);
        return pixels;
    }

    fn pick_face(ctx: *anyopaque, bold: bool, italic: bool, size: u8) anyerror!*Font {
        const a: *App = @ptrCast(@alignCast(ctx));
        // Only apply_settings installs this, with the App as its context
        assert(a.layout.faces != null);
        assert(a.layout.faces.?.ctx == ctx);
        return a.face(bold, italic, size) catch a.face(false, false, size);
    }

    /// Writes the time into the page on screen, without refreshing the panel.
    pub fn stamp_clock(a: *App) void {
        a.stamp_clock_at(unix_time()); // Once: the minute drawn is the minute kept
    }

    /// Writes the time `now_s` (seconds since 1970) into the page on screen, without
    /// refreshing the panel: for a decision that read the clock once.
    pub fn stamp_clock_at(a: *App, now_s: u64) void {
        if (!a.user.settings.clock) return;
        assert(a.display.screen.width >= clock_width_px);
        assert(a.display.screen.height >= clock_top_px + clock_height_px);
        const target = a.display.on_screen();
        const left = (a.display.screen.width - clock_width_px) / 2;
        target.fill_rect(left, clock_top_px, clock_width_px, clock_height_px, 0xff);
        var buf: ["HH:MM".len]u8 = undefined; // What `format_clock` writes
        const time = clock.format_clock(&buf, @intCast(now_s), a.quick.utc_offset_s);
        const center_x: f32 = @floatFromInt(a.display.screen.width / 2);
        const font = a.ui.caption;
        const baseline_y = font.centred_baseline(clock_top_px, clock_height_px);
        draw.centered(font, target, center_x, baseline_y, time) catch {}; // Ignored: a blank clock.
        a.clock_minute = now_s / std.time.s_per_min;
    }

    /// Now by both clocks (base/clock.zig `Now`), to show moments by, local as the status was
    /// last read.
    pub fn clock_now(a: *const App) clock.Now {
        const offset_s = a.quick.utc_offset_s;
        return .{ .boot_s = os.boot_s(), .unix_s = unix_time(), .utc_offset_s = offset_s };
    }

    /// Notes the battery level if it changed, for how long it will last.
    pub fn note_battery(a: *App) void {
        battery_log.note(a.battery_path, &a.battery_last);
    }

    /// Redraws just the clock, which is too small to need a flash.
    pub fn update_clock(a: *App) !void {
        try a.update_clock_at(unix_time());
    }

    /// Redraws just the clock, at `now_s`, as `stamp_clock_at`.
    pub fn update_clock_at(a: *App, now_s: u64) !void {
        if (!a.user.settings.clock) return;
        a.stamp_clock_at(now_s);
        const left = (a.display.screen.width - clock_width_px) / 2;
        assert(left + clock_width_px <= a.display.screen.width);
        const eink = a.display.screen;
        try eink.show_region(left, clock_top_px, clock_width_px, clock_height_px, .clock);
        try eink.settle();
    }

    /// Where a book's reading position is kept.
    pub fn state_path(a: *const App, buf: []u8, book_path: []const u8) ![:0]u8 {
        const path = try state.path_for(buf, a.state_dir, book_path);
        assert(std.mem.startsWith(u8, path, a.state_dir)); // Inside the data folder
        assert(path.len > a.state_dir.len);
        return path;
    }
};

/// Says something went wrong, over the page, for a moment. One that can't be drawn is
/// only missed, never an error of the screen that said it.
pub fn show_notice(a: *App, message: []const u8) void {
    show_notice_drawn(a, message) catch |err| {
        log.info("notice not shown: {s}", .{@errorName(err)});
    };
}

fn show_notice_drawn(a: *App, message: []const u8) !void {
    const d = &a.display;
    const screen_page = d.page(d.screen.pixels);
    assert(message.len > 0);
    assert(d.screen.width >= notice_width_px);
    assert(d.screen.height >= notice_above_bottom_px);
    const left = (d.screen.width - notice_width_px) / 2;
    const top = d.screen.height - notice_above_bottom_px;
    draw.box(screen_page, left, top, notice_width_px, notice_height_px);
    const center_x: f32 = @floatFromInt(left + notice_width_px / 2);
    const baseline = a.ui.small.centred_baseline(@intCast(top), notice_height_px);
    try draw.centered(a.ui.small, screen_page, center_x, baseline, message);
    try d.show_rect(left, top, notice_width_px, notice_height_px);
    try d.screen.settle(); // On the panel, for the moment it's said for
    os.sleep_ms(notice_ms);
}
