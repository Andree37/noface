//! The quick panel: light, warmth, and what the device family offers of airplane mode,
//! Bluetooth, sync and the warmth's schedule, over a book or the library.
const std = @import("std");
const style = @import("../ui/style.zig");
const Page = @import("../gfx/page.zig").Page;
const Refresh = @import("../epd/screen.zig").Refresh;
const assert = std.debug.assert;
const drag = @import("drag.zig");
const menu = @import("../ui/menu.zig");
const platform = @import("../platform.zig");
const online = @import("online.zig");
const os = @import("../sys/os.zig");
const NotePath = @import("../sys/wifi_note.zig").NotePath;
const quick_model = @import("../model/quick.zig");
const app = @import("../app.zig");
const display = @import("../display.zig");
const screen = @import("screen.zig");
const sync_page = @import("sync_page.zig");
const input_mod = @import("../input/action.zig");
const input_modes = @import("../input/modes.zig");

/// The tiles of the panel open over `over`, on this device family: what it draws, where
/// its taps land, and where a script taps them.
fn tiles_over(comptime over: menu.Over) menu.Set {
    return .{ .offers = platform.offers, .over = over };
}
pub const over_library = tiles_over(.library);
pub const over_book = tiles_over(.book);
const wifi_saver = platform.wifi_saver;

/// How often the panel looks whether a sync it shows as under way is over, and how many
/// times at most once it's asked for: the device's own Sync button turns back within a
/// couple of seconds of a tap, so one not over by then is left to show "Sync" again,
/// tapped or not.
pub const sync_check_us = std.time.us_per_s;
pub const sync_checks_max = 10;

comptime {
    // Each slider's band, redrawn on its own, is inside the panel, and a row is told
    // apart from the other by its place alone
    assert(menu.band_top(menu.brightness_row) + menu.band_height <= menu.height);
    if (menu.warmth_row) |warmth| {
        assert(warmth.y != menu.brightness_row.y);
        assert(menu.band_top(warmth) + menu.band_height <= menu.height);
    }
}

/// Reads the status again (the device's own calls, which may take a quarter second),
/// and redraws the panel only if something changed.
fn refresh_status(comptime set: menu.Set, a: *app.App, background: display.Backdrop) !void {
    var fresh = platform.status.read(a.quick);
    fresh.wifi_paused = paused_by_noface(fresh.airplane, &a.wifi_note);
    // Asked only while connected: off, or with the device's Wi-Fi service not
    // answering (its state read timed out), there's no name, and no second wait for one
    fresh.network_len = 0;
    if (fresh.wifi_on and !fresh.airplane) {
        fresh.network_len = @intCast(platform.status.network_name(&fresh.network).len);
    }
    if (fresh.wifi_paused) assert(fresh.airplane); // A pause is airplane mode, noface's
    if (fresh.same(&a.quick)) return;
    a.quick = fresh;
    try draw_menu(set, a, background, null);
    assert(fresh.same(&a.quick));
}

/// Draws the quick panel over `background` and shows it, `notice` in its header if
/// there's one.
fn draw_menu(
    comptime set: menu.Set,
    a: *app.App,
    background: display.Backdrop,
    notice: ?[]const u8,
) !void {
    assert(background.holds(&a.display));
    assert(menu.height <= a.display.screen.height);
    const page = a.display.compose(background);
    try menu.render(set, a.ui, page, &a.quick, notice);
    a.display.put_composed();
    try a.display.show_band(0, menu.height);
}

fn close_menu(a: *app.App, background: display.Backdrop) !void {
    assert(menu.height <= a.display.screen.height);
    a.display.put_back(background);
    try a.display.show_band(0, menu.height);
}

fn row_value(a: *app.App, row: menu.Row) u32 {
    const value = switch (row.light) {
        .warmth => a.quick.warmth,
        .brightness => a.quick.brightness,
    };
    assert(value <= row.max); // Read and set as one of its steps
    return value;
}

fn set_row_value(a: *app.App, row: menu.Row, level: u32) void {
    assert(level <= row.max);
    switch (row.light) {
        .warmth => {
            a.quick.warmth = level;
            platform.lights.set_warmth(level, a.quick.schedule);
        },
        .brightness => {
            a.quick.brightness = level;
            platform.lights.set_brightness(level);
        },
    }
    assert(row_value(a, row) == level);
}

/// Shows a slider row at rest after a step, without a flash.
fn show_row(a: *app.App, row: menu.Row, level: u32) !void {
    assert(menu.band_top(row) + menu.band_height <= menu.height);
    try menu.draw_slider(a.ui, a.display.on_screen(), row, level, false);
    try a.display.show_band(menu.band_top(row), menu.band_height);
}

/// Following a finger along a panel slider from where it landed until it lifts, kept
/// while it's open over the panel. The knob slides under the finger; the light
/// changes a step at a time, after each frame is on its way, so setting it on the
/// device never holds the knob back.
const SliderDrag = struct {
    row: menu.Row = undefined,
    knob: u32 = 0,
    path: [2]u32 = .{ 0, 0 }, // Leftmost and rightmost knob positions shown
    drag: drag.Drag(SliderFollow) = undefined,
    ending: ?screen.Ending(void) = null,
};

const SliderFollow = struct {
    pub const refresh: Refresh = .slide;
    a: *app.App,
    row: menu.Row,
    knob: *u32,
    path: *[2]u32,

    pub fn moved(f: SliderFollow, stage: Page, x: i32, _: i32) !?style.Rect {
        assert(f.path[0] <= f.path[1]);
        const knob = menu.knob_under(x);
        if (knob == f.knob.*) return null;
        const level = menu.level_at(f.row, x);
        assert(level <= f.row.max);
        try menu.draw_slider_at(f.a.ui, stage, f.row, level, knob, true);
        const span = menu.knob_span(f.knob.*, knob);
        f.knob.* = knob;
        f.path.* = .{ @min(f.path[0], knob), @max(f.path[1], knob) };
        assert(f.path[0] <= knob);
        assert(knob <= f.path[1]);
        if (level != row_value(f.a, f.row)) set_row_value(f.a, f.row, level);
        const changed: style.Rect = .{
            .x = span.left,
            .y = menu.band_top(f.row),
            .w = span.width,
            .h = menu.band_height,
        };
        return changed;
    }
};

/// Starts following a finger along slider `row`, from where it landed: the screen to
/// open over the panel.
fn drag_row(a: *app.App, sd: *SliderDrag, row: menu.Row, first_x: i32) !screen.Frame {
    assert(row.max > 0); // A slider has steps
    sd.row = row;
    sd.knob = menu.knob_at(row, row_value(a, row));
    sd.path = .{ sd.knob, sd.knob };
    const follow = SliderFollow{ .a = a, .row = row, .knob = &sd.knob, .path = &sd.path };
    // Its whole strip in pure black and white first, where it landed, with a refresh
    // that leaves no ghost of the grays it takes away: the quick ones that follow the
    // finger then only ever move black and white, which they do cleanly
    const page = a.display.on_screen();
    try menu.draw_slider(a.ui, page, row, row_value(a, row), true);
    _ = try follow.moved(page, first_x, 0);
    const top = menu.band_top(row);
    // In flight as the drag opens: its first move waits for it (`drag.Drag`)
    try a.display.screen.show_region(0, top, page.width, menu.band_height, .quick);
    sd.drag = .{ .a = a, .follow = follow };
    assert(sd.path[0] <= sd.path[1]);
    return screen.open(&sd.drag, &sd.ending);
}

/// The finger lifted from a slider (or the device locked): settles its strip back to
/// smooth edges.
fn slider_ended(a: *app.App, sd: *SliderDrag) !void {
    assert(sd.ending != null); // Called once the drag has ended
    _ = try drag.ended(&sd.drag, sd.ending.?);
    const row = sd.row;
    assert(sd.path[0] <= sd.path[1]);
    try menu.draw_slider(a.ui, a.display.on_screen(), row, row_value(a, row), false);
    try a.display.clean_band(menu.band_top(row), menu.band_height);
}

/// What a tap on the panel's controls did: ran a control, which drew itself, or nothing
/// (it wasn't on one); or began a slider's drag, to open over the panel.
const Control = union(enum) { stay, drag: screen.Frame };

/// Runs a panel control. Each control redraws only its own part of the panel, before
/// telling the device, so the tap answers at once. A slider follows the finger in
/// `slider`, opened over the panel.
fn panel_control(
    comptime set: menu.Set,
    a: *app.App,
    background: display.Backdrop,
    choice: menu.Hit,
    x: i32,
    slider: *SliderDrag,
) !Control {
    assert(menu.exit_of(choice) == null); // A way out is the panel's own (`on_tap`)
    switch (choice) {
        .slider => return .{ .drag = try drag_row(a, slider, menu.brightness_row, x) },
        // The warmth's controls are hit only on a model with a warm light (menu.hit)
        .warmth => return .{ .drag = try drag_row(a, slider, menu.warmth_row.?, x) },
        .dimmer, .brighter, .cooler, .warmer => {
            const brightness = choice == .dimmer or choice == .brighter;
            const row = if (brightness) menu.brightness_row else menu.warmth_row.?;
            const up = choice == .brighter or choice == .warmer;
            const level = quick_model.step_level(row_value(a, row), up, row.max);
            try show_row(a, row, level);
            set_row_value(a, row, level);
        },
        .airplane, .wifi, .bluetooth, .sync => try panel_control_shortcut(set, a, choice),
        .schedule => {
            a.quick.schedule = !a.quick.schedule;
            try draw_menu(set, a, background, null);
            platform.warmth_schedule.set(a.quick.schedule);
        },
        .none => {}, // Not on a control
        // Ways out (`menu.exit_of`), the caller's. Every Hit is named, so a new tile
        // doesn't compile until it's handled here or there
        .close, .home, .sources => unreachable,
    }
    return .stay;
}

/// A round shortcut at the top of the panel: airplane mode, Wi-Fi (airplane mode's
/// other side), Bluetooth or sync. Its tile is redrawn first, and the device told
/// while the screen shows it. A sync that can't be asked now isn't left shown.
fn panel_control_shortcut(comptime set: menu.Set, a: *app.App, choice: menu.Hit) !void {
    assert(menu.tile_of(set, choice) != null); // One of the round tiles
    a.quick = tapped(a.quick, choice);
    const box = menu.shortcut_box(set, choice).?;
    assert(box.y + box.h <= menu.height);
    try menu.draw_shortcut(set, a.ui, a.display.on_screen(), choice, &a.quick);
    // The device told while the tile's refresh runs, which then is waited for
    try a.display.screen.show_region(box.x, box.y, box.w, box.h, .page);
    var refused = false;
    switch (choice) {
        .airplane, .wifi => {
            // The reader's choice now: noface neither undoes nor redoes it
            wifi_saver.forget(&a.wifi_note);
            a.wifi_pause.reader_took_charge();
            platform.radio.set_off(a.quick.airplane);
        },
        .bluetooth => platform.bluetooth.set(a.quick.bluetooth),
        .sync => refused = online.reader_sync(a, os.now_us()) != null,
        .none,
        .close,
        .dimmer,
        .brighter,
        .slider,
        .cooler,
        .warmer,
        .warmth,
        .schedule,
        .home,
        .sources,
        => unreachable, // Not a shortcut: `panel_control` runs those
    }
    try a.display.screen.settle();
    if (refused) try sync_over(set, a); // Airplane mode is on, as its own tile shows
    // Airplane mode and Wi-Fi are one switch shown on two tiles: the other follows
    if (choice == .airplane) try redraw_tile(set, a, .wifi);
    if (choice == .wifi) try redraw_tile(set, a, .airplane);
    if (menu.is_radio(choice) and platform.radio.cuts_bluetooth) {
        // Airplane mode takes Bluetooth with it: shown as the device has it now
        const bluetooth = platform.bluetooth.on() orelse a.quick.bluetooth;
        if (bluetooth != a.quick.bluetooth) {
            a.quick.bluetooth = bluetooth;
            try redraw_tile(set, a, .bluetooth);
        }
    }
    if (choice == .sync and a.quick.airplane and wifi_saver.airplane(&a.wifi_note) == .off) {
        // The tiles said airplane mode on, or Wi-Fi paused: show it on now
        a.quick.airplane = false;
        a.quick.wifi_paused = false;
        try redraw_tile(set, a, .airplane);
        try redraw_tile(set, a, .wifi);
    }
}

/// The header without the warning, drawn and shown alone.
fn put_warning_away(a: *app.App) !void {
    const box = menu.header_box;
    try menu.draw_header(a.ui, a.display.on_screen(), &a.quick, null);
    try a.display.show_rect(box.x, box.y, box.w, box.h);
}

/// What the header says when the radio is to go off with Bluetooth on.
const bluetooth_warning = "Bluetooth goes off too. Tap again to confirm.";

/// Whether tapping `choice` would turn the radio off (Wi-Fi off, airplane mode on)
/// while Bluetooth is on, where airplane mode cuts it too: warned of first.
fn warns_first(quick: *const quick_model.Quick, choice: menu.Hit) bool {
    if (!platform.radio.cuts_bluetooth) return false;
    if (!menu.is_radio(choice)) return false;
    if (!quick.bluetooth) return false;
    const after = tapped(quick.*, choice);
    return after.airplane and !quick.airplane;
}

/// The warning's part in a tap on `choice`, `confirming` the tile it was last shown for:
/// whether the tap stops at it, newly shown. The radio off cuts Bluetooth too: said
/// first, done on a second tap.
fn stops_at_warning(
    comptime set: menu.Set,
    a: *app.App,
    background: display.Backdrop,
    confirming: *?menu.Hit,
    choice: menu.Hit,
) !bool {
    const warned = confirming.*;
    if (warned) |tile| assert(menu.is_radio(tile)); // Warned of for the radio alone
    confirming.* = null;
    if (warned != choice and warns_first(&a.quick, choice)) {
        confirming.* = choice;
        try draw_menu(set, a, background, bluetooth_warning);
        return true;
    }
    // Any other tap puts the warning away: only the header drawn again, as the control
    // draws its own part, and a tap that leaves the panel needs neither
    if (warned != null and menu.exit_of(choice) == null) try put_warning_away(a);
    assert(confirming.* == null);
    return false;
}

/// What the panel shows once shortcut `choice` is tapped, from `quick` before it.
fn tapped(quick: quick_model.Quick, choice: menu.Hit) quick_model.Quick {
    var next = quick;
    switch (choice) {
        // Paused by noface, airplane mode showed off: on now, as the reader's own
        .airplane => if (quick.wifi_paused) {
            next.wifi_paused = false;
        } else {
            next.airplane = !quick.airplane;
        },
        .wifi => {
            next.wifi_paused = false; // Paused or not, the reader's choice from now
            next.airplane = !quick.airplane;
        },
        .bluetooth => next.bluetooth = !quick.bluetooth,
        .sync => next.syncing = true,
        .none,
        .close,
        .dimmer,
        .brighter,
        .slider,
        .cooler,
        .warmer,
        .warmth,
        .schedule,
        .home,
        .sources,
        => unreachable, // Not a shortcut: `panel_control` runs those
    }
    // The radio switched: connected to nothing yet, whatever was read before
    if (menu.is_radio(choice)) {
        next.wifi_on = false;
        next.network_len = 0;
    }
    // Airplane mode is noface's pause only until the reader touches either tile
    if (menu.is_radio(choice)) assert(!next.wifi_paused);
    if (next.wifi_paused) assert(quick.wifi_paused); // A tap never starts a pause
    return next;
}

/// Draws a shortcut's tile again as `a.quick` has it now, and shows it: nothing for a
/// tile the family doesn't show.
fn redraw_tile(comptime set: menu.Set, a: *app.App, tile: menu.Hit) !void {
    assert(tile != .none);
    const box = menu.shortcut_box(set, tile) orelse return;
    assert(box.y + box.h <= menu.height);
    try menu.draw_shortcut(set, a.ui, a.display.on_screen(), tile, &a.quick);
    try a.display.show_rect(box.x, box.y, box.w, box.h);
}

/// Where a touch took the reader out of the panel open over `over`: a tap, to the
/// device's own screens, or, over the library alone (`menu.tiles`), to the reading lists
/// followed; or Sync held, to the page of its syncs and downloads (sync_page.zig).
fn Left(comptime over: menu.Over) type {
    const L = switch (over) {
        .library => enum { home, sources, sync_page },
        .book => enum { home, sync_page },
    };
    // Each but the hold's a way out of the panel by a tap, and Sources one wherever its
    // tile is shown
    for (std.meta.fieldNames(L)) |name| {
        assert(@hasField(menu.Exit, name) != std.mem.eql(u8, name, "sync_page"));
    }
    assert(@hasField(L, "sources") == (menu.place(tiles_over(over), .sources) != null));
    return L;
}

/// The panel open over `over` left by a tap on `way` out of it. Home leaves noface, as its
/// tile says: the device's own screens come back.
fn left_by(comptime over: menu.Over, way: menu.Exit) screen.Step(Left(over)) {
    comptime assert(@hasField(Left(over), "home"));
    if (way == .sources) assert(over == .library); // Its tile is over the library alone
    return switch (way) {
        .close => .close,
        .home => .{ .done = .home },
        .sources => if (over == .library) .{ .done = .sources } else unreachable,
    };
}

/// Whether airplane mode, `on` as last read, is noface's own pause while reading: its
/// note says so (src/wifi_saver.zig).
fn paused_by_noface(on: bool, note: *const NotePath) bool {
    return on and wifi_saver.marked(note);
}

/// The quick panel, to open over the library or a book (`over`) drawn in `background`.
pub fn open(comptime over: menu.Over, a: *app.App, background: display.Backdrop) Panel(over) {
    assert(background.holds(&a.display));
    a.quick.wifi_paused = paused_by_noface(a.quick.airplane, &a.wifi_note);
    return .{ .a = a, .background = background };
}

/// Once a panel has ended: where a tap took the reader out of it, if one did, what was
/// under it not put back; null when it closed, what was under it back.
pub fn ended(
    comptime Result: type,
    a: *app.App,
    background: display.Backdrop,
    ending: screen.Ending(Result),
) !?Result {
    // "Syncing" shows only while this panel watches it: the next offers Sync again
    a.quick.syncing = false;
    switch (ending) {
        .done => |left| return left,
        // Closed, or the device locking: what was under it comes back
        .closed => try close_menu(a, background),
        .interrupted => |action| {
            // Leaving noface: it needn't
            if (action == .lock) try close_menu(a, background);
        },
    }
    assert(ending != .done);
    return null;
}

/// Watching a sync tapped on the panel: what's on the device may change, for whatever
/// it's open over.
const SyncWatch = struct {
    asked: bool = false, // Sync was tapped, and one asked for, or to be
    /// The device has said a sync is under way since the tap: only then does its saying
    /// it isn't mean it's over, not that it hasn't begun.
    seen: bool = false,
    checks: u32 = 0, // Looks at the sync so far, up to `sync_checks_max`

    /// Sync tapped, and shown as under way or refused: watched afresh for this tap.
    fn tapped_now(w: *SyncWatch, under_way: bool) void {
        w.* = .{ .asked = w.asked or under_way };
        assert(w.checks == 0);
        assert(!w.seen);
    }

    /// Looks once more whether the sync shown as under way is over: not before it's asked
    /// of the device, unless Wi-Fi never connected for it; then once the device says so
    /// after saying it began. Not saying (an answer that can't be read), or not done after
    /// as long as its own button takes, it's left to show Sync again, never watched
    /// without end.
    fn over_now(w: *SyncWatch, a: *const app.App) bool {
        assert(w.asked);
        switch (sync_page.syncing(a, os.boot_s())) {
            .after_restart, .waiting => return false,
            .last => |last| if (last == .unconnected) return true,
        }
        assert(w.checks < sync_checks_max);
        w.checks += 1;
        const under_way = platform.cloud_sync.syncing() orelse return true;
        if (under_way) w.seen = true;
        return (!under_way and w.seen) or w.checks == sync_checks_max;
    }
};

/// The sync the panel showed as under way is over, or couldn't be asked: its tile offers
/// another.
fn sync_over(comptime set: menu.Set, a: *app.App) !void {
    assert(menu.place(set, .sync) != null); // Its tile was tapped
    assert(a.quick.syncing); // Shown as under way till now
    a.quick.syncing = false;
    try redraw_tile(set, a, .sync);
}

/// Whether `action` is Sync held, on the panel of `set`: not a stroke begun on it, nor the
/// lift after a hold, nor a hold a script makes elsewhere.
fn holds_sync(comptime set: menu.Set, action: input_mod.Action) bool {
    const held_zone = comptime menu.held_zone(set);
    const zone = held_zone orelse return false; // No tile held on this family
    assert(zone.w >= style.fingertip);
    if (action != .hold) return false;
    const held = zone.contains(action.hold.x, action.hold.y);
    if (held) assert(menu.hit(set, action.hold.x, action.hold.y) == .sync);
    return held;
}

/// The panel open over `over`. Touches as they land, as in the reader: a slider follows
/// the finger from there, and a tap that only arrived on the lift would leave it
/// waiting for a drag. But on the tile that is held too, Sync, where the lift tells the
/// tap (`menu.held_zone`). Done when a touch takes the reader out of it (`Left`).
// Assertions: a type, its own body only declarations; each of its functions has its own.
pub fn Panel(comptime over: menu.Over) type {
    return struct {
        const P = @This();
        const set = tiles_over(over);
        pub const Result = Left(over);
        a: *app.App,
        background: display.Backdrop,
        slider: SliderDrag = .{}, // A slider followed, over it
        /// The status read again since it opened: drawn at once with the last one read,
        /// it's read on its first tick, as a tap touched before a screen is drawn is
        /// dropped, and a read while drawing lost a reader's who saw the panel and went on.
        status_read: bool = false,
        /// The radio tile (Wi-Fi or airplane mode) tapped to turn the radio off while
        /// Bluetooth is on: warned of in the header, it goes ahead only when tapped again.
        confirming: ?menu.Hit = null,
        sync: SyncWatch = .{},

        /// Touches as a sheet takes them, one tick at once, to read the status, and
        /// while a sync shows as under way, a tick a second to see whether it's over.
        pub fn setting(p: *const P) input_modes.Scope {
            var tick_us: ?u64 = if (p.a.quick.syncing) sync_check_us else null;
            if (!p.status_read) tick_us = screen.after_shown_us;
            const held = comptime menu.held_zone(set);
            return .{ .modes = .sheet, .tick_us = tick_us, .held_zone = held };
        }

        pub fn draw(p: *P, _: screen.Part) !void {
            const notice: ?[]const u8 = if (p.confirming != null) bluetooth_warning else null;
            try draw_menu(set, p.a, p.background, notice);
        }

        pub fn on_tick(p: *P) !screen.Step(Result) {
            if (!p.status_read) {
                p.status_read = true;
                try refresh_status(set, p.a, p.background);
                return .stay;
            }
            assert(p.a.quick.syncing); // The only tick asked for after the first
            if (p.sync.over_now(p.a)) try sync_over(set, p.a);
            return .stay;
        }

        pub fn on_tap(p: *P, t: screen.Tap) !screen.Step(Result) {
            assert(p.background.holds(&p.a.display)); // What the panel is drawn over
            const choice = menu.hit(set, t.x, t.y);
            if (try stops_at_warning(set, p.a, p.background, &p.confirming, choice)) return .stay;
            if (menu.exit_of(choice)) |way| return left_by(over, way);
            const did = try panel_control(set, p.a, p.background, choice, t.x, &p.slider);
            if (choice == .sync) p.sync.tapped_now(p.a.quick.syncing);
            return switch (did) {
                .stay => .stay, // Drew itself
                .drag => |f| .{ .push = f },
            };
        }

        /// Sync held opens the page of the device's syncs and downloads.
        pub fn on_action(p: *P, action: input_mod.Action) !screen.Step(Result) {
            assert(p.background.holds(&p.a.display));
            return if (holds_sync(set, action)) .{ .done = .sync_page } else .stay;
        }

        /// The slider's drag ended.
        pub fn on_resume(p: *P) !screen.Step(Result) {
            assert(p.slider.ending != null);
            try slider_ended(p.a, &p.slider);
            return .stay;
        }
    };
}

test "a tap on either radio tile ends noface's pause, and only Wi-Fi's turns the radio on" {
    const paused = quick_model.Quick{ .airplane = true, .wifi_paused = true };
    const wifi = tapped(paused, .wifi);
    try std.testing.expect(!wifi.airplane);
    try std.testing.expect(!wifi.wifi_paused);
    const plane = tapped(paused, .airplane);
    try std.testing.expect(plane.airplane); // Kept off, now the reader's airplane mode
    try std.testing.expect(!plane.wifi_paused);
    // Not paused: each is the switch it shows
    const on = quick_model.Quick{};
    try std.testing.expect(tapped(on, .airplane).airplane);
    try std.testing.expect(tapped(on, .wifi).airplane);
    try std.testing.expect(!tapped(tapped(on, .wifi), .wifi).airplane);
}

test "the radio off with Bluetooth on warns first where it cuts it; on, or without it, not" {
    const listening = quick_model.Quick{ .bluetooth = true };
    const cuts = platform.radio.cuts_bluetooth;
    try std.testing.expectEqual(cuts, warns_first(&listening, .wifi)); // Wi-Fi off
    // Airplane mode on
    try std.testing.expectEqual(cuts, warns_first(&listening, .airplane));
    const flying = quick_model.Quick{ .bluetooth = true, .airplane = true };
    try std.testing.expect(!warns_first(&flying, .wifi)); // Wi-Fi back on
    try std.testing.expect(!warns_first(&quick_model.Quick{}, .wifi)); // No Bluetooth
    try std.testing.expect(!warns_first(&listening, .bluetooth));
}
