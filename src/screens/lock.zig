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

/// `restore` puts the screen from before back on waking, when it was noface's own as
/// the device locked (`Lock.Result` says whether it was); a caller that redraws
/// everything anyway passes false, saving a whole-screen refresh. `page_clock`: what's
/// put back is a book's page, whose clock is drawn afresh into it, in the same refresh.
pub const Options = struct { restore: bool = true, page_clock: bool = false };

/// The lock screen, to open over the library or a book while the device sleeps: the
/// book's cover, drawn again when stock paints over it, until the device wakes (done)
/// or noface leaves (interrupted: a computer, or a stop, goes to the screen under it).
/// A screen update that fails is logged, never fatal: the device is asleep, and the
/// reader shouldn't wake to an error. Opened with its wake told already (a lock and
/// its wake heard in one read, or a wake whose lock went unheard), it shows no cover:
/// what a lock does is done (the screens over the one taking it closed, the lock
/// counted, the place saved), and the wake next draws the screen under it once. A
/// hidden book shows only behind its PIN
/// (model/hidden.zig), never on the lock, which anyone who picks the device up sees:
/// its lock shows no book.
pub fn make(a: *app.App, entry: ?*const catalog.Entry, options: Options) Lock {
    assert(a.lock_kept.saved.len == a.display.screen.pixels.len);
    assert(a.lock_kept.cover.len == a.display.screen.pixels.len);
    a.lock_kept.locks +%= 1; // Every lock opens this screen, the library's or a book's
    const shown: ?*const catalog.Entry = if (entry) |e| (if (e.hidden) null else e) else null;
    // Touches are taken as they were, though none counts while it's up
    return .{
        .a = a,
        .entry = shown,
        .options = options,
        .modes = a.input.modes(),
        .repaints = @TypeOf(a.input.*).lock_repaints,
    };
}

pub const Lock = struct {
    /// Done when the device wakes: whether the screen from before was put back. Not, for
    /// a caller that didn't ask (`Options.restore`), or when the device's own software
    /// had drawn over noface's screen before the lock was heard: that's never kept, so
    /// the caller draws its screen again.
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

    /// Keeps the screen from before, if it's to be put back and is noface's own, waits
    /// out the device's own refresh where it drew over noface's screen (`settle_stock`),
    /// and shows the cover with a flash: none with its wake told already, which comes
    /// next.
    fn show(l: *Lock) void {
        assert(l.redraws == 0);
        assert(!l.kept_own);
        assert(!l.cover_shown);
        const a = l.a;
        // Never the device's own pixels: a lock heard late, its screensaver drawn, and
        // its refresh, which may still run, done before noface sends anything. Noface's
        // own screen still: nothing of another's to wait for, the lock shown at once
        if (a.display.screen.shows_own()) {
            if (l.options.restore) @memcpy(a.lock_kept.saved, a.display.screen.pixels);
            l.kept_own = l.options.restore;
        } else settle_stock(a);
        if (a.input.panel.wake_queued()) {
            l.redraws = l.repaints.count; // No cover, so none to draw again
            log.info("lock: woken already, no cover shown", .{});
            return;
        }
        draw_target(a, l.entry);
        assert(a.lock_kept.shown != null); // Drawn now, or kept from the last lock
        a.display.present(a.lock_kept.cover, .flash) catch |err| {
            log.info("lock screen not shown: {s}", .{@errorName(err)});
        };
        l.cover_shown = true; // In the framebuffer, whether or not it was refreshed
        // Its last drawing, with no repaint to come: the device may sleep (the
        // family's `Power.sleep`, which waits for the panel where it suspends it)
        if (l.repaints.count == 0) platform.power.sleep();
    }

    /// The device's software may paint its own lock screen just after this, so it ticks
    /// as often as the device says to draw over it again. Asleep: the input sleeps too,
    /// between events.
    pub fn setting(l: *const Lock) input_modes.Scope {
        assert(l.redraws <= l.repaints.count);
        if (l.repaints.count > 0) assert(l.repaints.gap_us > 0);
        const more = l.redraws < l.repaints.count;
        const tick_us: ?u64 = if (more) l.repaints.gap_us else null;
        return .{ .modes = l.modes, .tick_us = tick_us, .locked = true };
    }

    pub fn on_tick(l: *Lock) !screen.Step(bool) {
        assert(l.redraws < l.repaints.count); // No more ticks after the last redraw
        l.repaint();
        assert(l.redraws <= l.repaints.count);
        // The last repaint sent: the device may sleep, as after `show` with none
        if (l.redraws == l.repaints.count) platform.power.sleep();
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
        if (action != .unlock) return .stay; // Touches and the rest, while asleep
        return .{ .done = l.wake() };
    }

    /// Whether the screen from before was put back. Every wake comes here: on a family
    /// with a sync of its own (screens/online.zig `syncs`), it's wanted, so what was sent
    /// to the device comes down, once the screen is shown and Wi-Fi has connected
    /// (`look_to_sync`), and in a book Wi-Fi goes off again a couple of minutes from now
    /// (model/wifi_pause.zig).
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
            online.wait_for_downloads(a, woke_us); // Held still, given the time anew
            // Downloads watched before are over: they slept too, and Wi-Fi with them
            a.health_watch = .{};
        }
        // Drawn over as it woke, as when it locked (`repaint`): its refresh done first,
        // whoever draws next, this or the screen under it. Not drawn over: nothing of
        // another's to wait for, and the wake drawn at once
        if (l.drawn_over()) settle_stock(a);
        if (!l.kept_own) return false;
        put_back(a, l.options.page_clock);
        return true;
    }

    /// Whether another program (the device's own, locking or waking) has drawn over
    /// what the lock left on the screen: the cover, compared whole, once it's sent;
    /// before, noface's screen as it last sent it (`shows_own`).
    fn drawn_over(l: *const Lock) bool {
        const a = l.a;
        assert(a.lock_kept.cover.len == a.display.screen.pixels.len);
        if (!l.cover_shown) return !a.display.screen.shows_own();
        return !std.mem.eql(u8, a.display.screen.pixels, a.lock_kept.cover);
    }

    pub fn on_tap(l: *Lock, _: screen.Tap) !screen.Step(bool) {
        assert(l.a.input.panel.locked);
        assert(l.redraws <= l.repaints.count);
        return .stay; // A touch while asleep does nothing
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

/// Waits, bounded, for stock's own refresh of what it painted, which may still be
/// running: sent over it, the two collide in the driver, which can wedge until a
/// restart. Noface's own kept to show soon is sent only after (`settle_driver`). Only
/// where stock drew: the driver can't say it's idle, so the wait takes up to its
/// longest full refresh (panels/kindle_hwtcon.zig `wait_idle`), too long to make every
/// wake wait. How long it took is logged. A failure is logged, never fatal: the driver's
/// wait has run whatever noface's own said.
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

/// Draws what the lock screen shows into `a.lock_kept.cover`, unless it's there already:
/// the reader's own picture, if they chose it, it's there and it decodes; else the
/// book's cover.
fn draw_target(a: *app.App, entry: ?*const catalog.Entry) void {
    // Drawn into the kept cover, a whole screen apart from the one shown
    assert(a.lock_kept.cover.len == a.display.screen.pixels.len);
    if (entry) |e| assert(!e.hidden); // Never shown on the lock (`make`)
    assert(a.lock_kept.cover.ptr != a.display.screen.pixels.ptr);
    var picture_buffer: [file.own_path_bytes_max]u8 = undefined;
    const own = if (a.user.settings.lock_picture) picture_path(a, &picture_buffer) else null;
    const own_data: ?[]const u8 = if (own) |p| file.map(p) catch null else null;
    defer if (own_data) |d| file.unmap(d);
    const book: lock_ui.Shown = if (entry) |e| .{ .book = key_for(e) } else .no_book;
    const own_picture: ?Picture = if (own_data) |d| picture_to_try(a, d) else null;
    // A picture that didn't decode wants the book, as was drawn in its place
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

/// The picture in `data`, unless it's one that didn't decode: that isn't tried again
/// until the file changes.
fn picture_to_try(a: *const app.App, data: []const u8) ?Picture {
    // Told apart from another picture and from itself replaced, so a new one is drawn
    const key = formats.file_print(data);
    if (a.lock_kept.picture_bad == key) return null;
    return .{ .data = data, .key = key };
}

/// Draws the lock screen into `a.lock_kept.cover`: `own_picture` when it decodes, else the
/// book's cover, else its title on white (`book` says which book). Keeps what it drew.
fn lock_screen_draw(
    a: *app.App,
    entry: ?*const catalog.Entry,
    own_picture: ?Picture,
    book: lock_ui.Shown,
) void {
    assert(book != .picture);
    assert(a.lock_kept.cover.len == a.display.screen.pixels.len);
    const target = a.lock_kept.cover;
    // What's kept is what was really drawn: a picture that won't decode leaves the
    // book's cover, which mustn't be kept as if it were the picture
    var drew: ?u64 = null; // The picture drawn, by its key
    if (own_picture) |p| {
        if (cover.fill_screen(a.alloc, p.data, a.display.page(target))) |_| {
            drew = p.key;
        } else |err| switch (err) {
            // Kept as bad, not read again: a picture that had no room may next time
            error.Undecodable => {
                a.lock_kept.picture_bad = p.key;
                log.info("lock screen picture can't be read", .{});
            },
            error.OutOfMemory => log.info("no room for the lock screen picture", .{}),
        }
    }
    const drawn = drew != null or (if (entry) |e| draw_cover(a, e, target) else false);
    if (!drawn) draw_title(a, entry, target);
    a.lock_kept.shown = if (drew) |key| .{ .picture = key } else book;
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

/// Tells books apart for the kept lock screen, and a book's cover picture saved since
/// from none: by its picture as saved (`catalog.Entry.cover_picture`), never by where
/// one is to be, which names a file only once it's made.
fn key_for(e: *const catalog.Entry) u64 {
    assert(e.path.len > 0); // A book on the device, as only those are read or locked on
    const saved = e.cover_picture() orelse "";
    if (e.cover != .saved) assert(saved.len == 0); // None shown till it's made
    var h = std.hash.Wyhash.init(0);
    h.update(e.path);
    h.update(&.{0}); // Where the path ends, so a picture's path can't run on from it
    h.update(saved);
    return h.final();
}

/// The cover, filling the screen. The thumbnail is the cover the library shows, at its
/// size: the book's own picture is sharper at the screen's, so it's used instead when
/// it has the thumbnail's shape, and so is the cover rather than a map or picture
/// inside. Read from the book only as the lock screen is drawn for another book: a lock
/// for the same one keeps what it drew (`draw_target`).
fn draw_cover(a: *app.App, e: *const catalog.Entry, target: []u8) bool {
    assert(target.len == a.display.screen.pixels.len);
    assert(a.display.screen.stride >= a.display.screen.width);
    var thumbnail: ?[]const u8 = null;
    if (e.cover_picture()) |t| thumbnail = file.map(t) catch null;
    defer if (thumbnail) |t| file.unmap(t);
    const whole = a.display.page(target);
    if (e.is_local()) {
        // A book that can't be read has no cover of its own to give: its thumbnail's
        // is tried next. What's read to find it (an EPUB's list of files) goes with it
        var found = std.heap.ArenaAllocator.init(a.alloc);
        defer found.deinit();
        const book: ?[]const u8 = file.map(e.path) catch null;
        defer if (book) |data| file.unmap(data);
        const kind = if (book) |data| formats.kind(data) else null;
        if (kind) |k| {
            // No room to read the book for its cover: its thumbnail is drawn instead
            const book_cover = formats.cover(found.allocator(), book.?, k) catch null;
            if (book_cover) |own| {
                if (thumbnail == null or same_shape(own, thumbnail.?)) {
                    // One that won't draw leaves its thumbnail to try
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
    assert(target.ptr != a.display.screen.pixels.ptr); // Drawn apart, shown whole after
    const page = a.display.page(target);
    if (entry) |e| {
        lock_ui.render_title(a.ui, page, e.title, e.author);
    } else {
        lock_ui.render_title(a.ui, page, null, "");
    }
}

test "a cover and a picture of another shape tell apart" {
    // PNG starts, their signature and 8-bit gray IHDR alone: 600x800 and 1200x1600
    // match, 800x600 doesn't
    const png = struct {
        fn of(width: u32, height: u32) [33]u8 {
            var bytes: [33]u8 = @splat(0);
            @memcpy(bytes[0..8], png_format.signature);
            std.mem.writeInt(u32, bytes[8..12], 13, .big); // IHDR's length
            bytes[12..16].* = "IHDR".*;
            std.mem.writeInt(u32, bytes[16..20], width, .big);
            std.mem.writeInt(u32, bytes[20..24], height, .big);
            bytes[24] = 8; // Bit depth
            return bytes;
        }
    }.of;
    const cover_small = png(600, 800);
    const cover_big = png(1200, 1600);
    const map = png(800, 600);
    try std.testing.expect(same_shape(&cover_big, &cover_small));
    try std.testing.expect(!same_shape(&map, &cover_small));
    try std.testing.expect(same_shape("not a picture", &cover_small));
}

/// When the device's own software draws its screensaver into the framebuffer, as the
/// lock screen's test plays it: before noface hears the lock, or once its cover shows.
const StockPaints = enum { before_lock, after_cover };

/// What a lock and a wake came to, for the test below.
const Woken = struct { put_back: bool, screen: u8, cover_shown: bool };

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
    a.user.settings = .{}; // No picture of the reader's: the book's lock screen
    a.lock_kept = try .init(alloc, @intCast(eink.pixels.len));
    defer a.lock_kept.release(alloc);
    a.lock_kept.locks = 0;
    // No book's lock screen drawn already, kept from the last lock: drawn as it is
    @memset(a.lock_kept.cover, style.white);
    a.lock_kept.shown = .no_book;
    const page = style.white / 2; // Noface's page, sent and shown
    const screensaver = style.white / 4; // The device's own, never sent by noface
    @memset(eink.pixels, page);
    try eink.show(.page);
    try eink.settle();
    if (paints == .before_lock) @memset(eink.pixels, screensaver);
    var l = make(&a, null, .{});
    try l.draw(.all);
    const cover_shown = std.mem.allEqual(u8, eink.pixels, style.white);
    if (paints == .after_cover) @memset(eink.pixels, screensaver);
    input.apply(l.setting(), false); // As the stack sets it, locked
    const step = try l.on_action(.unlock);
    return .{ .put_back = step.done, .screen = eink.pixels[0], .cover_shown = cover_shown };
}

test "the screen put back on waking is noface's own, never the device's screensaver" {
    // Drawn over before the lock was heard: nothing kept, the caller draws again
    const late = try lock_and_wake(.before_lock);
    try std.testing.expect(late.cover_shown);
    try std.testing.expect(!late.put_back);
    try std.testing.expect(late.screen != style.white / 2);
    // Drawn over the cover: noface's page back, stock's refresh waited for first
    const early = try lock_and_wake(.after_cover);
    try std.testing.expect(early.cover_shown);
    try std.testing.expect(early.put_back);
    try std.testing.expectEqual(@as(u8, style.white / 2), early.screen);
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
