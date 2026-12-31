//! A book's picture on the whole screen, from holding it on the page. A tap zooms in,
//! centred where it lands, a double tap shows the whole picture again, a drag moves around
//! a zoomed one, and the round button closes it.
const std = @import("std");
const assert = std.debug.assert;
const decoded = @import("../../gfx/decoded.zig");
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.picture);
const book_model = @import("../../model/book.zig");
const memory = @import("../../base/memory.zig");
const image = @import("../../gfx/image.zig");
const picture_zoom = @import("../../gfx/picture_zoom.zig");
const book_picture = @import("../../render/book_picture.zig");
const device = @import("../../model/device.zig");
const Page = @import("../../gfx/page.zig").Page;
const formats = @import("../../formats.zig");
const touch_zones = @import("../../input/touch.zig");
const draw = @import("../../ui/draw.zig");
const style = @import("../../ui/style.zig");
const app = @import("../../app.zig");
const screen = @import("../screen.zig");
const input_mod = @import("../../input/action.zig");
const input_modes = @import("../../input/modes.zig");
const os = @import("../../sys/os.zig");

comptime {
    for (std.enums.values(device.Model)) |model| {
        const widest_view = device.screen(model).width_px;
        assert(widest_view <= picture_zoom.view_width_max);
    }
}

/// The most pixels a picture is decoded to: a page-sized scan is about a fifth of it.
const pixels_max = 24 * 1000 * 1000;
/// The most the viewer takes of the book's region: the page underneath, and the largest
/// picture's grays with room to spare.
const viewer_bytes_max = 64 << 20;
/// Zoom steps after fitting the screen: twice, then four times as close.
const steps = [_]f32{ 1, 2, 4 };
/// The close button, top right, a fingertip across.
const close_radius = style.fingertip / 2;
/// From the screen's top and right edges.
const close_inset = style.space.tiny + style.space.roomy;
const close_center_x = style.screen_width - close_inset - close_radius;
const close_center_y = close_inset + close_radius;
/// How far from the button's centre a tap still closes: a fingertip around it.
const close_reach_extra = style.space.roomy;
const close_reach = close_radius + close_reach_extra;
/// The hint along the bottom: its box's top over the screen's foot, its height, its room
/// either side of the words, and their baseline down from its top.
const hint_rise = style.space.tall;
const hint_height = style.space.wider;
const hint_pad = style.space.roomy;
const hint_baseline_drop = style.space.snug + style.space.medium;
/// How long after a tap a second one makes it a double tap, and how near it must land.
const double_tap_us = 300 * std.time.us_per_ms;
const double_tap_reach = style.space.tall;

comptime {
    assert(pixels_max <= std.math.maxInt(u32));
    assert(style.screen_width * style.screen_height + pixels_max < viewer_bytes_max);
    assert(steps[0] == 1);
    for (steps[1..], steps[0 .. steps.len - 1]) |step, previous| assert(step > previous);
    assert(close_center_x + close_reach <= style.screen_width);
    assert(close_center_y >= close_radius);
    assert(close_radius > style.border);
    assert(close_reach > close_radius);
    assert(double_tap_reach > 0);
}

/// Whether a picture's size is worth decoding, worked out in 64 bits, which a damaged
/// header's can't overflow.
fn decodable(width: u64, height: u64) bool {
    const ok = width > 0 and height > 0 and width * height <= pixels_max;
    return ok;
}

/// The picture's grays in `alloc`, or null when it can't be decoded or is too large.
fn decode(alloc: std.mem.Allocator, img: book_model.Image) ?decoded.Gray {
    if (!decodable(img.width, img.height)) return null;
    const g: decoded.Gray = if (formats.device_picture(img.data))
        formats.decode_device_picture(alloc, img.data, img.width, img.height) orelse return null
    else
        book_picture.whole(alloc, &img, pixels_max) catch return null;
    if (!decodable(g.width, g.height)) return null;
    return g;
}

const View = struct {
    picture: decoded.Gray,
    step: u32 = 0,
    center_x: f32,
    center_y: f32,
    /// Screen pixels per picture pixel when it just fits.
    fit: f32,

    fn zoom(v: *const View) f32 {
        assert(v.step < steps.len);
        assert(v.fit > 0);
        return v.fit * steps[v.step];
    }

    /// Keeps the view's centre where the picture still fills the screen.
    fn clamp(v: *View) void {
        const width: f32 = @floatFromInt(v.picture.width);
        const height: f32 = @floatFromInt(v.picture.height);
        v.center_x = picture_zoom.clamp_centre(v.center_x, width, style.screen_width, v.zoom());
        v.center_y = picture_zoom.clamp_centre(v.center_y, height, style.screen_height, v.zoom());
        assert(v.center_x >= 0);
        assert(v.center_x <= width);
        assert(v.center_y >= 0);
        assert(v.center_y <= height);
    }

    fn whole(v: *View) void {
        assert(v.picture.width > 0);
        assert(v.picture.height > 0);
        v.step = 0;
        v.center_x = @as(f32, @floatFromInt(v.picture.width)) / 2;
        v.center_y = @as(f32, @floatFromInt(v.picture.height)) / 2;
    }

    /// The picture point under a screen point.
    fn picture_at(v: *const View, x: i32, y: i32) struct { x: f32, y: f32 } {
        assert(v.center_x >= 0);
        assert(v.center_y >= 0);
        return .{
            .x = v.center_x + (@as(f32, @floatFromInt(x)) - style.screen_width / 2) / v.zoom(),
            .y = v.center_y + (@as(f32, @floatFromInt(y)) - style.screen_height / 2) / v.zoom(),
        };
    }
};

/// Draws the view settled and starts its update: smooth, in 16 grays, with how it works at
/// the bottom until the first zoom. Composed aside, as the screen's memory is slow to read.
fn draw_settled(a: *app.App, v: *const View) !void {
    assert(v.step < steps.len);
    const page = a.display.compose_whole();
    const t0 = os.now_us();
    picture_zoom.smooth(v.picture, page, view_on_screen(a, v));
    const stride = a.display.screen.stride;
    const pixels = page.buf[0 .. stride * a.display.screen.height];
    image.dither(a.alloc, pixels, stride) catch |err| {
        log.info("picture: shown without dithering: {s}", .{@errorName(err)});
    };
    draw_view_close_button(page);
    if (v.step == 0) try draw_view_hint(a, page);
    put_view(a, t0);
    try a.display.screen.show(.screen);
}

/// Draws the view as a finger moves it and starts its update, which the next move waits
/// for: the nearest picture pixels, in the black and white the fast update shows.
fn draw_moving(a: *app.App, v: *const View) !void {
    assert(v.step > 0);
    const page = a.display.compose_whole();
    const t0 = os.now_us();
    picture_zoom.nearest(v.picture, page, view_on_screen(a, v));
    page.threshold(0, a.display.screen.height);
    draw_view_close_button(page);
    put_view(a, t0);
    try a.display.screen.show(.quick);
}

/// The view `v` shows, over the whole screen.
fn view_on_screen(a: *const app.App, v: *const View) picture_zoom.View {
    assert(v.step < steps.len);
    assert(a.display.screen.width > 0);
    return .{
        .centre_x = v.center_x,
        .centre_y = v.center_y,
        .zoom = v.zoom(),
        .size = .{ .width = a.display.screen.width, .height = a.display.screen.height },
    };
}

/// The view drawn since `t0`, put on the screen, its time logged.
fn put_view(a: *app.App, t0: u64) void {
    assert(t0 <= os.now_us());
    a.display.put_composed();
    log.info("picture drawn in {d} ms", .{(os.now_us() - t0) / std.time.us_per_ms});
}

/// The close button: a white disc with a ring and a cross.
fn draw_view_close_button(page: Page) void {
    const center_x: f32 = close_center_x;
    const center_y: f32 = close_center_y;
    comptime assert(draw.cross_arm < close_radius - style.border);
    page.disc(close_center_x, close_center_y, close_radius, style.black);
    page.disc(close_center_x, close_center_y, close_radius - style.border, style.white);
    draw.cross(page, center_x, center_y);
}

/// How to zoom, move and go back, in a box at the bottom of the screen.
fn draw_view_hint(a: *app.App, page: Page) !void {
    const hint = "Tap to zoom in  \u{b7}  double-tap to zoom out" ++
        "  \u{b7}  drag to move";
    const width: u32 = @intFromFloat(try a.ui.caption.measure(hint) + 2 * hint_pad);
    assert(width <= a.display.screen.width);
    const top = a.display.screen.height - hint_rise;
    assert(top < a.display.screen.height);
    draw.box(page, (a.display.screen.width - width) / 2, top, width, hint_height);
    const center_x: f32 = @floatFromInt(a.display.screen.width / 2);
    try draw.centered(a.ui.caption, page, center_x, @intCast(top + hint_baseline_drop), hint);
}

fn render(a: *app.App, v: *const View) !void {
    assert(v.picture.width > 0);
    assert(v.picture.height > 0);
    try draw_settled(a, v);
    try a.display.screen.settle();
}

/// Follows one finger from touching to lifting: past the slop it pans a zoomed view.
const Follow = struct {
    a: *app.App,
    v: *View,
    start_x: i32,
    start_y: i32,
    start_center_x: f32,
    start_center_y: f32,
    /// Moved past the slop: a drag, not a tap.
    panned: bool = false,

    /// Pans the view to follow the finger to (`x`, `y`), its refresh left in flight, which
    /// the next move or the lift waits for. The whole picture has nowhere to go.
    fn moved(f: *Follow, x: i32, y: i32) !void {
        assert(f.v.step < steps.len);
        assert(f.a.display.screen.in_flight == null);
        if (!f.panned and !touch_zones.moved_off(f.start_x, f.start_y, x, y)) return;
        f.panned = true;
        if (f.v.step == 0) return;
        assert(f.v.zoom() > f.v.fit);
        f.v.center_x = f.start_center_x - @as(f32, @floatFromInt(x - f.start_x)) / f.v.zoom();
        f.v.center_y = f.start_center_y - @as(f32, @floatFromInt(y - f.start_y)) / f.v.zoom();
        f.v.clamp();
        try draw_moving(f.a, f.v);
    }
};

/// The middle of the close button's taps.
pub fn close_place() style.Point {
    const point: style.Point = .{ .x = close_center_x, .y = close_center_y };
    assert(on_close(point.x, point.y));
    return point;
}

fn on_close(x: i32, y: i32) bool {
    const distance_x = x - close_center_x;
    const distance_y = y - close_center_y;
    return distance_x * distance_x + distance_y * distance_y <= close_reach * close_reach;
}

/// Shows `img` full screen in `viewer`, or says in a notice it can't be decoded, null. What
/// it takes is on top of the open book's memory, and let go of as it ends (`ended`).
pub fn begin(viewer: *Viewer, a: *app.App, img: book_model.Image) !?screen.Frame {
    assert(a.regions.book.kind == .bump);
    assert(!a.regions.book.empty());
    viewer.* = .{
        .a = a,
        .budget = .{ .name = "picture", .region = &a.regions.book, .limit = viewer_bytes_max },
        .book_end = a.regions.book.end,
        .start = undefined,
        .saved = &.{},
        .v = undefined,
    };
    viewer.start = viewer.budget.mark();
    errdefer viewer.release();
    const alloc = viewer.budget.allocator();
    viewer.saved = try alloc.dupe(u8, a.display.screen.pixels);
    const picture = decode(alloc, img) orelse {
        app.show_notice(a, "This picture can't be shown larger.");
        try a.display.present(viewer.saved, .page);
        viewer.release();
        return null;
    };
    assert(decodable(picture.width, picture.height));
    log.info("picture: {d}x{d}", .{ picture.width, picture.height });
    const picture_width: f32 = @floatFromInt(picture.width);
    const picture_height: f32 = @floatFromInt(picture.height);
    const fit = @min(style.screen_width / picture_width, style.screen_height / picture_height);
    assert(fit > 0);
    viewer.v = .{
        .picture = picture,
        .center_x = picture_width / 2,
        .center_y = picture_height / 2,
        .fit = fit,
    };
    return screen.open(viewer, &viewer.ending);
}

/// The viewer closed: the page back as it was, and its memory let go of.
pub fn ended(viewer: *Viewer) !void {
    assert(viewer.ending != null);
    assert(viewer.saved.len == viewer.a.display.screen.pixels.len);
    defer viewer.release();
    try viewer.a.display.screen.settle();
    try viewer.a.display.present(viewer.saved, .flash);
}

/// The picture, full screen, until it's closed. Touches come at once, with no edge zones,
/// so a drag can follow the finger; a resting thumb is passed over in `touched`.
pub const Viewer = struct {
    pub const Result = void;
    a: *app.App,
    /// On top of the book's memory, in its region.
    budget: memory.Budget,
    /// Where the book's memory ended as the viewer opened.
    book_end: u32,
    /// Where the viewer's own memory began.
    start: memory.Budget.Mark,
    /// The page under it.
    saved: []u8,
    v: View,
    phase: Phase = .idle,
    ending: ?screen.Ending(void) = null,

    /// Waiting for a finger, following one, waiting the double tap's moment for a second tap,
    /// or following the second to its lift. `first` is the tap a second may make double.
    const Phase = union(enum) {
        idle,
        following: struct { first: input_mod.Tap, follow: Follow },
        waiting: input_mod.Tap,
        second: struct { first: input_mod.Tap, still: bool = true },
    };

    const touches = input_modes.Modes{ .grips = false, .deferred = false, .edge_zones = false };

    pub fn draw(viewer: *Viewer, _: screen.Part) !void {
        assert(viewer.v.step < steps.len);
        assert(viewer.v.fit > 0);
        try render(viewer.a, &viewer.v);
    }

    /// Ticks only for the double tap's moment, which ends with the tick.
    pub fn setting(viewer: *const Viewer) input_modes.Scope {
        assert(viewer.v.step < steps.len);
        const tick_us: ?u64 = if (viewer.phase == .waiting) double_tap_us else null;
        return .{ .modes = touches, .tick_us = tick_us };
    }

    /// A finger down. Another while one is followed closes the viewer.
    pub fn on_tap(viewer: *Viewer, t: screen.Tap) !screen.Step(void) {
        assert(viewer.v.step < steps.len);
        assert(viewer.saved.len == viewer.a.display.screen.pixels.len);
        return switch (viewer.phase) {
            .idle => viewer.touched(t),
            .following, .second => .close,
            .waiting => viewer.second_tap(t),
        };
    }

    /// The double tap's moment is over with no second tap: the first zooms in.
    pub fn on_tick(viewer: *Viewer) !screen.Step(void) {
        assert(viewer.v.step < steps.len);
        assert(viewer.v.fit > 0);
        const first = switch (viewer.phase) {
            .waiting => |first| first,
            .idle, .following, .second => return .stay,
        };
        viewer.phase = .idle;
        return viewer.zoom_in(first);
    }

    /// Follows the finger down, the only one that moves the picture. A second tap's is a
    /// double tap when it stayed put, and else a drag, the first tap zooming in.
    pub fn on_action(viewer: *Viewer, action: input_mod.Action) !screen.Step(void) {
        assert(viewer.v.step < steps.len);
        assert(viewer.v.fit > 0);
        switch (viewer.phase) {
            .idle, .waiting => return .stay,
            .following => |*f| switch (action) {
                .drag => |dragged| {
                    const a = viewer.a;
                    try a.display.screen.settle();
                    const at = a.input.latest_drag() orelse dragged;
                    try f.follow.moved(at.x, at.y);
                    return .stay;
                },
                .drag_end => return viewer.lifted(),
                .tap, .hold, .pull, .swipe, .page_key, .tick, .charger => return .stay,
                .lock, .unlock, .computer, .stop => return .stay,
            },
            .second => |*second| switch (action) {
                .drag => |at| {
                    const t = second.first;
                    if (touch_zones.moved_off(t.x, t.y, at.x, at.y)) second.still = false;
                    return .stay;
                },
                .drag_end => {
                    const lifted_second = second.*;
                    viewer.phase = .idle;
                    if (!lifted_second.still) return viewer.zoom_in(lifted_second.first);
                    if (viewer.v.step == 0) return .stay;
                    viewer.v.whole();
                    return viewer.zoomed();
                },
                .tap, .hold, .pull, .swipe, .page_key, .tick, .charger => return .stay,
                .lock, .unlock, .computer, .stop => return .stay,
            },
        }
    }

    /// A finger touched: it's followed to its lift, a thumb resting where the device is held
    /// passed over.
    fn touched(viewer: *Viewer, t: screen.Tap) screen.Step(void) {
        const a = viewer.a;
        const v = &viewer.v;
        assert(viewer.phase == .idle);
        if (touch_zones.is_grip(t.x, t.y, a.input.panel.width, a.input.panel.height)) return .stay;
        a.input.begin_drag();
        viewer.phase = .{ .following = .{ .first = t, .follow = .{
            .a = a,
            .v = v,
            .start_x = t.x,
            .start_y = t.y,
            .start_center_x = v.center_x,
            .start_center_y = v.center_y,
        } } };
        return .stay;
    }

    /// The finger lifted: a pan's grays drawn again, the viewer closed by its button, or the double
    /// tap's moment to wait, counted from here. Closing on the lift, the button pans too.
    fn lifted(viewer: *Viewer) !screen.Step(void) {
        const f = viewer.phase.following;
        assert(f.follow.v == &viewer.v);
        const a = viewer.a;
        try a.display.screen.settle();
        viewer.phase = .idle;
        if (f.follow.panned) return if (viewer.v.step > 0) .{ .redraw = .all } else .stay;
        if (on_close(f.first.x, f.first.y)) return .close;
        viewer.phase = .{ .waiting = f.first };
        return .stay;
    }

    /// A tap within the double tap's moment: near the first, its finger is followed to
    /// its lift; elsewhere, the first zooms in and this one is a tap of its own.
    fn second_tap(viewer: *Viewer, t: screen.Tap) !screen.Step(void) {
        const first = viewer.phase.waiting;
        const near_x = @abs(t.x - first.x) <= double_tap_reach;
        const near_y = @abs(t.y - first.y) <= double_tap_reach;
        if (near_x and near_y) {
            viewer.a.input.begin_drag();
            viewer.phase = .{ .second = .{ .first = first } };
            return .stay;
        }
        viewer.phase = .idle;
        const step = viewer.zoom_in(first);
        if (step == .redraw) try viewer.draw(.all);
        return viewer.touched(t);
    }

    /// A step closer, centred where `t` was, as far as the closest.
    fn zoom_in(viewer: *Viewer, t: screen.Tap) screen.Step(void) {
        const v = &viewer.v;
        assert(viewer.phase == .idle);
        assert(v.step < steps.len);
        if (v.step + 1 == steps.len) return .stay;
        const at = v.picture_at(t.x, t.y);
        v.step += 1;
        v.center_x = at.x;
        v.center_y = at.y;
        return viewer.zoomed();
    }

    fn zoomed(viewer: *Viewer) screen.Step(void) {
        const v = &viewer.v;
        v.clamp();
        assert(v.step < steps.len);
        assert(v.fit > 0);
        log.info("picture zoom {d}x", .{@as(u32, @intFromFloat(steps[v.step]))});
        return .{ .redraw = .all };
    }

    /// Lets go of what the viewer took, the book's memory left as it was.
    fn release(viewer: *Viewer) void {
        const region = &viewer.a.regions.book;
        assert(viewer.budget.live <= viewer.budget.limit);
        viewer.budget.report();
        viewer.budget.rewind(viewer.start);
        region.give_back_past_end();
        assert(region.end == viewer.book_end);
    }
};

test "taps on and near the close button close" {
    try std.testing.expect(on_close(close_center_x, close_center_y));
    try std.testing.expect(on_close(close_center_x - close_reach, close_center_y));
    try std.testing.expect(!on_close(close_center_x - close_reach - 1, close_center_y));
    try std.testing.expect(!on_close(style.screen_width / 2, style.screen_height / 2));
}

test "sizes too big to decode are refused without overflowing" {
    try std.testing.expect(decodable(2000, 3000));
    try std.testing.expect(!decodable(70000, 70000));
    try std.testing.expect(!decodable(0xffff_ffff, 0xffff_ffff));
    try std.testing.expect(!decodable(0, 10));
}
