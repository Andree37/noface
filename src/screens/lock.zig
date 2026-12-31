//! The lock screen: the book's cover while the device sleeps.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.lock);
const catalog = @import("../model/catalog.zig");
const os = @import("../sys/os.zig");
const cover = @import("../gfx/image.zig");
const picture_header = @import("../gfx/picture_header.zig");
const png_format = @import("../gfx/png.zig");
const file = @import("../sys/file.zig");
const formats = @import("../formats.zig");
const now_us = os.now_us;
const app = @import("../app.zig");
const platform = @import("../platform.zig");
const lock_ui = @import("../ui/lock.zig");
const style = @import("../ui/style.zig");
const device = @import("../model/device.zig");
const screen = @import("screen.zig");
const online = @import("online.zig");
const input_mod = @import("../input/action.zig");
const input_modes = @import("../input/modes.zig");
const LockRepaints = @import("../input/input.zig").LockRepaints;

/// Pictures of the same proportions, within this many percent, count as one shape.
const shape_tolerance_percent = 4;

comptime {
    assert(shape_tolerance_percent < 100);
}

/// What waking does beside its cover.
pub const Options = struct {
    /// The screen from before is put back, when it was noface's own: false for a caller that
    /// draws everything again, sparing a whole-screen refresh.
    restore: bool = true,
    /// What's put back is a book's page, its clock drawn afresh into it, in the same refresh.
    page_clock: bool = false,
};

/// The lock screen, to open over the library or a book while the device sleeps: the cover
/// of `entry`, or none for a hidden book, as anyone who picks the device up sees it.
pub fn make(a: *app.App, entry: ?*const catalog.Entry, options: Options) Lock {
    assert(a.lock_kept.saved.len == a.display.screen.pixels.len);
    assert(a.lock_kept.cover.len == a.display.screen.pixels.len);
    a.lock_kept.locks +%= 1;
    const shown: ?*const catalog.Entry = if (entry) |e| (if (e.hidden) null else e) else null;
    return .{
        .a = a,
        .entry = shown,
        .options = options,
        .modes = a.input.modes(),
        .repaints = @TypeOf(a.input.*).lock_repaints,
    };
}

pub const Lock = struct {
    /// Done when the device wakes: whether the screen from before was put back. When it
    /// wasn't, the caller draws its own again.
    pub const Result = bool;
    /// Another lock while asleep changes nothing.
    pub const takes = screen.Takes{ .lock = true };
    a: *app.App,
    entry: ?*const catalog.Entry,
    options: Options,
    modes: input_modes.Modes,
    /// How many times, and how far apart, the cover is drawn again over what the
    /// device's own software paints as it locks: the device's (`Input.lock_repaints`).
    repaints: LockRepaints,
    redraws: u32 = 0,
    /// The screen from before is kept (`Kept.saved`), noface's own as the lock was heard.
    kept_own: bool = false,
    /// The cover was sent (`show`): what another program drew over is told by it.
    cover_shown: bool = false,

    /// Drawn once, as it opens; repainted on ticks after.
    pub fn draw(l: *Lock, part: screen.Part) !void {
        assert(part == .all);
        assert(l.redraws == 0);
        l.show();
    }

    /// Keeps the screen from before, if it's to be put back, and shows the cover, or none with
    /// its wake told already. A failed update is logged: the reader shouldn't wake to an error.
    fn show(l: *Lock) void {
        assert(l.redraws == 0);
        assert(!l.kept_own);
        assert(!l.cover_shown);
        const a = l.a;
        if (a.display.screen.shows_own()) {
            if (l.options.restore) @memcpy(a.lock_kept.saved, a.display.screen.pixels);
            l.kept_own = l.options.restore;
        } else settle_stock(a);
        if (a.input.panel.wake_queued()) {
            l.redraws = l.repaints.count;
            log.info("lock: woken already, no cover shown", .{});
            return;
        }
        draw_target(a, l.entry);
        assert(a.lock_kept.shown != null);
        a.display.present(a.lock_kept.cover, .flash) catch |err| {
            log.info("lock screen not shown: {s}", .{@errorName(err)});
        };
        l.cover_shown = true;
        l.sleep_once_drawn();
    }

    /// Ticks as often as the device says while its own software may paint a lock screen
    /// over the cover. Asleep, the input sleeps too, between events.
    pub fn setting(l: *const Lock) input_modes.Scope {
        assert(l.redraws <= l.repaints.count);
        if (l.repaints.count > 0) assert(l.repaints.gap_us > 0);
        const more = l.redraws < l.repaints.count;
        const tick_us: ?u64 = if (more) l.repaints.gap_us else null;
        return .{ .modes = l.modes, .tick_us = tick_us, .locked = true };
    }

    /// Lets the device sleep once the cover has been drawn for the last time.
    fn sleep_once_drawn(l: *const Lock) void {
        assert(l.redraws <= l.repaints.count);
        if (l.redraws == l.repaints.count) platform.power.sleep();
    }

    pub fn on_tick(l: *Lock) !screen.Step(bool) {
        assert(l.redraws < l.repaints.count);
        l.repaint();
        l.sleep_once_drawn();
        return .stay;
    }

    /// The cover again, if stock painted over it.
    fn repaint(l: *Lock) void {
        assert(l.redraws < l.repaints.count);
        l.redraws += 1;
        const a = l.a;
        if (!l.drawn_over()) return;
        log.info("lock cover repainted", .{});
        settle_stock(a);
        a.display.present(a.lock_kept.cover, .screen) catch |err| {
            log.info("lock cover not repainted: {s}", .{@errorName(err)});
        };
        assert(l.redraws <= l.repaints.count);
    }

    /// Waking: the screen from before back, if it was kept (`Result`).
    pub fn on_action(l: *Lock, action: input_mod.Action) !screen.Step(bool) {
        assert(l.a.input.panel.locked);
        if (action != .unlock) return .stay;
        return .{ .done = l.wake() };
    }

    /// Whether the screen from before was put back. Every wake wants the device's sync, and
    /// gives the downloads held their time anew; those watched before the sleep are over.
    fn wake(l: *Lock) bool {
        const a = l.a;
        assert(a.input.panel.locked);
        if (l.kept_own) assert(l.options.restore);
        a.input.panel.touched_now();
        defer assert(a.input.panel.last_input > 0);
        if (online.syncs) {
            const woke_us = now_us();
            a.wifi_pause.woke(woke_us);
            a.sync_wait.want(woke_us);
            online.wait_for_downloads(a, woke_us);
            a.health_watch = .{};
        }
        if (l.drawn_over()) settle_stock(a);
        if (!l.kept_own) return false;
        put_back(a, l.options.page_clock);
        return true;
    }

    /// Whether another program has drawn over what the lock left on the screen: the cover,
    /// once it's sent, or before that noface's screen as it last sent it (`shows_own`).
    fn drawn_over(l: *const Lock) bool {
        const a = l.a;
        assert(a.lock_kept.cover.len == a.display.screen.pixels.len);
        if (!l.cover_shown) return !a.display.screen.shows_own();
        return !std.mem.eql(u8, a.display.screen.pixels, a.lock_kept.cover);
    }

    pub fn on_tap(l: *Lock, _: screen.Tap) !screen.Step(bool) {
        assert(l.a.input.panel.locked);
        assert(l.redraws <= l.repaints.count);
        return .stay;
    }
};

/// The screen from before the lock back as the device wakes (`Options.restore`), a
/// book's page's clock drawn afresh into it when `page_clock`.
fn put_back(a: *app.App, page_clock: bool) void {
    const screen_now = a.display.screen;
    assert(a.lock_kept.saved.len == screen_now.pixels.len);
    assert(a.lock_kept.saved.ptr != screen_now.pixels.ptr);
    @memcpy(screen_now.pixels, a.lock_kept.saved);
    if (page_clock) a.stamp_clock();
    screen_now.show(.flash) catch |err| {
        log.info("screen not put back: {s}", .{@errorName(err)});
        return;
    };
    screen_now.settle() catch |err| {
        log.info("screen not put back: {s}", .{@errorName(err)});
    };
}

/// Waits, up to the longest full refresh, for stock's own refresh of what it painted: two at
/// once collide in the driver, which can wedge until a restart. Asked only where stock drew.
fn settle_stock(a: *app.App) void {
    assert(a.display.screen.pixels.len > 0);
    const started_us = os.now_us();
    a.display.screen.settle_driver() catch |err| {
        log.info("lock: noface's own refresh not waited for: {s}", .{@errorName(err)});
    };
    assert(a.display.screen.in_flight == null);
    const took_ms = (os.now_us() - started_us) / std.time.us_per_ms;
    log.info("lock: waited {d} ms for the device's own refresh", .{took_ms});
}

/// Draws what the lock screen shows into `a.lock_kept.cover`, if it isn't there already:
/// the reader's own picture, if they chose it and it decodes, or the book's cover.
fn draw_target(a: *app.App, entry: ?*const catalog.Entry) void {
    assert(a.lock_kept.cover.len == a.display.screen.pixels.len);
    if (entry) |e| assert(!e.hidden);
    assert(a.lock_kept.cover.ptr != a.display.screen.pixels.ptr);
    var picture_buffer: [file.own_path_bytes_max]u8 = undefined;
    const own = if (a.user.settings.lock_picture) picture_path(a, &picture_buffer) else null;
    const own_data: ?[]const u8 = if (own) |p| file.map(p) catch null else null;
    defer if (own_data) |d| file.unmap(d);
    const book: lock_ui.Shown = if (entry) |e| .{ .book = key_for(e) } else .no_book;
    const own_picture: ?Picture = if (own_data) |d| picture_to_try(a, d) else null;
    const wanted: lock_ui.Shown = if (own_picture) |p| .{ .picture = p.key } else book;
    if (!std.meta.eql(a.lock_kept.shown, @as(?lock_ui.Shown, wanted))) {
        lock_screen_draw(a, entry, own_picture, book);
    } else {
        log.info("locked, cover kept", .{});
    }
    assert(a.lock_kept.shown != null);
}

/// The reader's lock screen picture, mapped, and the key it's kept by.
const Picture = struct { data: []const u8, key: u64 };

/// The picture in `data`, or null for one that didn't decode before, not tried again until
/// its file changes.
fn picture_to_try(a: *const app.App, data: []const u8) ?Picture {
    const key = formats.file_print(data);
    if (a.lock_kept.picture_bad == key) return null;
    return .{ .data = data, .key = key };
}

/// Draws the lock screen into `a.lock_kept.cover`, and keeps which it really drew: `own_picture`
/// when it decodes, or what `book` says. One there was no room for may be tried again.
fn lock_screen_draw(
    a: *app.App,
    entry: ?*const catalog.Entry,
    own_picture: ?Picture,
    book: lock_ui.Shown,
) void {
    assert(book != .picture);
    assert(a.lock_kept.cover.len == a.display.screen.pixels.len);
    const target = a.lock_kept.cover;
    var picture_drawn: ?u64 = null;
    if (own_picture) |p| {
        if (cover.fill_screen(a.alloc, p.data, a.display.page(target))) |_| {
            picture_drawn = p.key;
        } else |err| switch (err) {
            error.Undecodable => {
                a.lock_kept.picture_bad = p.key;
                log.info("lock screen picture can't be read", .{});
            },
            error.OutOfMemory => log.info("no room for the lock screen picture", .{}),
        }
    }
    const drawn = picture_drawn != null or (if (entry) |e| draw_cover(a, e, target) else false);
    if (!drawn) draw_title(a, entry, target);
    a.lock_kept.shown = if (picture_drawn) |key| .{ .picture = key } else book;
    log.info("locked, cover drawn: {}", .{drawn});
}

/// The reader's lock screen picture, in the data folder: lockscreen.jpg or .png.
fn picture_path(a: *const app.App, buffer: []u8) ?[:0]const u8 {
    for ([_][]const u8{ "lockscreen.jpg", "lockscreen.jpeg", "lockscreen.png" }) |name| {
        const p = path_in(buffer, a.state_dir, name) catch continue;
        assert(std.mem.endsWith(u8, p, name));
        if (file.exists(p)) return p;
    }
    return null;
}

/// Whether the reader has put a lock screen picture in the data folder.
pub fn has_picture(a: *const app.App) bool {
    var buffer: [file.own_path_bytes_max]u8 = undefined;
    return picture_path(a, &buffer) != null;
}

/// Tells books apart for the kept lock screen, and one whose cover was saved since from
/// itself before: by its path and its picture as saved (`catalog.Entry.cover_picture`).
fn key_for(e: *const catalog.Entry) u64 {
    assert(e.path.len > 0);
    const saved = e.cover_picture() orelse "";
    if (e.cover != .saved) assert(saved.len == 0);
    var h = std.hash.Wyhash.init(0);
    h.update(e.path);
    const path_end = [_]u8{0};
    h.update(&path_end);
    h.update(saved);
    return h.final();
}

/// Draws the cover, filling the screen: the book's own picture, sharper than the library's
/// thumbnail, when it has the thumbnail's shape, or the thumbnail. False when neither draws.
fn draw_cover(a: *app.App, e: *const catalog.Entry, target: []u8) bool {
    assert(target.len == a.display.screen.pixels.len);
    assert(a.display.screen.stride >= a.display.screen.width);
    var thumbnail: ?[]const u8 = null;
    if (e.cover_picture()) |t| thumbnail = file.map(t) catch null;
    defer if (thumbnail) |t| file.unmap(t);
    const whole = a.display.page(target);
    if (e.is_local()) {
        var found = std.heap.ArenaAllocator.init(a.alloc);
        defer found.deinit();
        const book: ?[]const u8 = file.map(e.path) catch null;
        defer if (book) |data| file.unmap(data);
        const kind = if (book) |data| formats.kind(data) else null;
        if (kind) |k| {
            const book_cover = formats.cover(found.allocator(), book.?, k) catch null;
            if (book_cover) |own| {
                if (thumbnail == null or same_shape(own, thumbnail.?)) {
                    const drawn = if (cover.fill_screen(a.alloc, own, whole)) |_|
                        true
                    else |_|
                        false;
                    if (drawn) return true;
                }
            }
        }
    }
    const t = thumbnail orelse return false;
    cover.fill_screen(a.alloc, t, whole) catch return false;
    return true;
}

/// Whether two pictures have the same proportions, within a few percent. Unknown
/// sizes count as the same, so nothing is turned down for want of a header.
fn same_shape(first: []const u8, second: []const u8) bool {
    const first_size = picture_header.size(first) orelse return true;
    const second_size = picture_header.size(second) orelse return true;
    const lhs = @as(u64, first_size.width) * second_size.height;
    const rhs = @as(u64, second_size.width) * first_size.height;
    const difference = if (lhs > rhs) lhs - rhs else rhs - lhs;
    assert(difference <= @max(lhs, rhs));
    return difference * 100 <= @max(lhs, rhs) * shape_tolerance_percent;
}

/// No cover: the title, wrapped, and the author under it, on white.
fn draw_title(a: *app.App, entry: ?*const catalog.Entry, target: []u8) void {
    assert(target.len == a.display.screen.pixels.len);
    assert(target.ptr != a.display.screen.pixels.ptr);
    const page = a.display.page(target);
    if (entry) |e| {
        lock_ui.render_title(a.ui, page, e.title, e.author);
    } else {
        lock_ui.render_title(a.ui, page, null, "");
    }
}

/// The start of a gray PNG: its signature and its header.
fn png_start(width: u32, height: u32) [33]u8 {
    const header_bytes = 13;
    const bits_a_gray = 8;
    var bytes: [33]u8 = @splat(0);
    @memcpy(bytes[0..8], png_format.signature);
    std.mem.writeInt(u32, bytes[8..12], header_bytes, .big);
    bytes[12..16].* = "IHDR".*;
    std.mem.writeInt(u32, bytes[16..20], width, .big);
    std.mem.writeInt(u32, bytes[20..24], height, .big);
    bytes[24] = bits_a_gray;
    return bytes;
}

test "a cover twice the size has the same shape, a map lying on its side hasn't" {
    const cover_small = png_start(600, 800);
    const cover_big = png_start(1200, 1600);
    const map = png_start(800, 600);
    try std.testing.expect(same_shape(&cover_big, &cover_small));
    try std.testing.expect(!same_shape(&map, &cover_small));
}

test "a picture whose size can't be told is taken for the same shape" {
    try std.testing.expect(same_shape("not a picture", &png_start(600, 800)));
}

/// When the device's own software draws its screensaver into the framebuffer, as the
/// lock screen's test plays it: before noface hears the lock, or once its cover shows.
const StockPaints = enum { before_lock, after_cover };

/// What a lock and a wake came to, for the test below.
const Woken = struct { put_back: bool, screen: u8, cover_shown: bool };

/// Noface's page and the device's own screensaver, as that test tells them apart.
const noface_page_gray = style.white / 2;
const screensaver_gray = style.white / 4;

/// A lock and a wake asking for the screen back, on a screen in memory showing noface's
/// page all of one gray, the device's own software drawing over it when `paints` says.
fn lock_and_wake(paints: StockPaints) !Woken {
    const alloc = std.testing.allocator;
    const size = comptime device.screen(device.target);
    var eink = try platform.Screen.fake(alloc, size.width_px, size.height_px);
    defer alloc.free(eink.map);
    var input = platform.Input.scripted(.{
        .touch = -1,
        .width = size.width_px,
        .height = size.height_px,
        .x_max = size.width_px,
        .y_max = size.height_px,
    });
    var a: app.App = undefined;
    a.display.screen = &eink;
    a.input = &input;
    a.user.settings = .{};
    a.lock_kept = try .init(alloc, @intCast(eink.pixels.len));
    defer a.lock_kept.release(alloc);
    a.lock_kept.locks = 0;
    @memset(a.lock_kept.cover, style.white);
    a.lock_kept.shown = .no_book;
    @memset(eink.pixels, noface_page_gray);
    try eink.show(.page);
    try eink.settle();
    if (paints == .before_lock) @memset(eink.pixels, screensaver_gray);
    var l = make(&a, null, .{});
    try l.draw(.all);
    const cover_shown = std.mem.allEqual(u8, eink.pixels, style.white);
    if (paints == .after_cover) @memset(eink.pixels, screensaver_gray);
    input.apply(l.setting(), false);
    const step = try l.on_action(.unlock);
    return .{ .put_back = step.done, .screen = eink.pixels[0], .cover_shown = cover_shown };
}

test "a screensaver drawn before the lock was heard is never put back on waking" {
    const woken = try lock_and_wake(.before_lock);
    try std.testing.expect(woken.cover_shown);
    try std.testing.expect(!woken.put_back);
    try std.testing.expect(woken.screen != noface_page_gray);
}

test "noface's page is put back on waking, a screensaver drawn over the cover or not" {
    const woken = try lock_and_wake(.after_cover);
    try std.testing.expect(woken.cover_shown);
    try std.testing.expect(woken.put_back);
    try std.testing.expectEqual(@as(u8, noface_page_gray), woken.screen);
}

test "the cover is drawn again as often as the device says, and never on one that doesn't" {
    const none: Lock = .{
        .a = undefined,
        .entry = null,
        .options = .{},
        .modes = input_modes.Modes.sheet,
        .repaints = .{ .count = 0, .gap_us = 0 },
    };
    try std.testing.expectEqual(@as(?u64, null), none.setting().tick_us);
    var twice = none;
    twice.repaints = .{ .count = 2, .gap_us = 1000 };
    try std.testing.expectEqual(@as(?u64, 1000), twice.setting().tick_us);
    twice.redraws = 2;
    try std.testing.expectEqual(@as(?u64, null), twice.setting().tick_us);
}
