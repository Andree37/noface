//! Following a dragged finger as a screen of its own, over the one the drag began on.
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../app.zig");
const style = @import("../ui/style.zig");
const Page = @import("../gfx/page.zig").Page;
const Refresh = @import("../epd/screen.zig").Refresh;
const input_mod = @import("../input/action.zig");
const screen = @import("screen.zig");

/// Follows the dragged finger until it lifts, as a screen over the one the drag began on:
/// `follow.moved(stage, x, y)` draws a new place into a copy of the screen, and says what changed.
pub fn Drag(comptime Follow: type) type {
    comptime assert(@hasDecl(Follow, "moved"));
    comptime assert(@hasDecl(Follow, "refresh"));
    comptime assert(@typeInfo(@TypeOf(Follow.moved)) == .@"fn");
    return struct {
        const D = @This();
        pub const Result = void;
        a: *app.App,
        follow: Follow,

        /// The finger of the touch that opened it is the one followed from now on, drawn
        /// on a copy of the screen as it is.
        pub fn on_open(d: *D) !screen.Step(void) {
            d.a.input.begin_drag();
            const display = &d.a.display;
            assert(display.overlay.len == display.screen.pixels.len);
            @memcpy(display.overlay, display.screen.pixels);
            return .stay;
        }

        /// Where it began is drawn as it begins.
        pub fn draw(d: *D, part: screen.Part) !void {
            assert(part == .all);
            assert(d.a.display.overlay.len == d.a.display.screen.pixels.len);
        }

        /// A tap while a finger is followed: nothing to do.
        pub fn on_tap(d: *D, _: screen.Tap) !screen.Step(void) {
            assert(d.a.input.panel.tick_us == null);
            return .stay;
        }

        /// Follows each move until the finger lifts. Taps and ticks have hooks of their own,
        /// and a lock or noface leaving ends the drag before it could come here.
        pub fn on_action(d: *D, action: input_mod.Action) !screen.Step(void) {
            assert(d.a.input.panel.tick_us == null);
            switch (action) {
                .drag => |first| {
                    const display = &d.a.display;
                    const at = d.a.input.latest_drag() orelse first;
                    const stage = display.compose_whole();
                    const changed = try d.follow.moved(stage, at.x, at.y) orelse return .stay;
                    try display.screen.settle();
                    try show(d.a, stage, changed, Follow.refresh);
                    return .stay;
                },
                .drag_end => return .{ .done = {} },
                .hold, .pull, .swipe, .page_key, .charger, .unlock => return .stay,
                .tap, .tick, .lock, .computer, .stop => unreachable,
            }
        }
    };
}

/// Copies what a follower drew in `stage` within `area` onto the screen and shows it, the last
/// update over: two running at a time smear on the panel.
fn show(a: *app.App, stage: Page, area: style.Rect, refresh: Refresh) !void {
    const panel = a.display.screen;
    assert(area.w > 0);
    assert(area.h > 0);
    assert(area.within(panel.width, panel.height));
    assert(stage.buf.len == panel.pixels.len);
    for (area.y..area.y + area.h) |y| {
        const row = y * panel.stride + area.x;
        @memcpy(panel.pixels[row..][0..area.w], stage.buf[row..][0..area.w]);
    }
    assert(panel.in_flight == null);
    try panel.show_region(area.x, area.y, area.w, area.h, refresh);
}

/// Waits for the last update of a drag that has ended: true when the finger lifted, false when
/// the drag was cut short (the device locking, say).
pub fn ended(d: anytype, ending: screen.Ending(void)) !bool {
    try d.a.display.screen.settle();
    assert(d.a.display.screen.in_flight == null);
    assert(ending != .closed);
    return ending == .done;
}
