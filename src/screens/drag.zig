//! Following a dragged finger as a screen of its own, over the one the drag began on.
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../app.zig");
const style = @import("../ui/style.zig");
const Page = @import("../gfx/page.zig").Page;
const Refresh = @import("../epd/screen.zig").Refresh;
const input_mod = @import("../input/action.zig");
const screen = @import("screen.zig");

/// Follows the dragged finger until it lifts, as a screen over the one the drag began
/// on (`screen.open`), made with the update that drew where it began perhaps still in
/// flight: the screen alone keeps it (epd/screen.zig), and each move waits for it.
/// `follow.moved(stage, x, y)` draws a new position into `stage`, a copy of the screen
/// (the display's overlay, the drag's while it's open), and returns what it changed,
/// or null when nothing did. Drawn while the last update still runs, then copied onto
/// the screen and shown once it's done: only one update runs at a time, as overlapping
/// ones smear on the panel, and the drawing never waits for it. Done when the finger
/// lifts; interrupted when the device locks. Once it has ended, `ended` waits for its
/// last update.
pub fn Drag(comptime Follow: type) type {
    // What the drag calls on each move: a function of the new place
    comptime assert(@hasDecl(Follow, "moved"));
    // And which refresh shows each move: `.quick`, or `.slide` for a slider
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
        pub fn on_tap(_: *D, _: screen.Tap) !screen.Step(void) {
            return .stay;
        }

        /// The finger moved or lifted. The screen loop may tick meanwhile, looking at a
        /// sync or downloads (screens/screen.zig `Stack.scope`): none of those come here.
        pub fn on_action(d: *D, action: input_mod.Action) !screen.Step(void) {
            assert(d.a.display.overlay.len == d.a.display.screen.pixels.len);
            switch (action) {
                .drag => |first| {
                    const display = &d.a.display;
                    const at = d.a.input.latest_drag() orelse first;
                    const stage = display.compose_whole(); // The screen, as `on_open` copied it
                    const changed = try d.follow.moved(stage, at.x, at.y) orelse return .stay;
                    try display.screen.settle(); // The last move's, or where it began
                    try show(d.a, stage, changed, Follow.refresh);
                    return .stay;
                },
                .drag_end => return .{ .done = {} },
                // A finger is followed until it lifts: nothing else it does counts
                .hold, .pull, .swipe, .page_key, .charger, .unlock => return .stay,
                // Taps and ticks have hooks of their own, and a lock or a leaving ends
                // the drag before it could come here (it takes neither)
                .tap, .tick, .lock, .computer, .stop => unreachable,
            }
        }
    };
}

/// What a follower drew in `stage` within `area`, onto the screen and shown: in flight
/// until the next move, or the drag's end, waits for it.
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
    assert(panel.in_flight == null); // The last move's waited for
    try panel.show_region(area.x, area.y, area.w, area.h, refresh);
}

/// A drag that has ended: its last update waited for, if the screen still has one in
/// flight. True when the finger lifted, false when the drag was cut short (the device
/// locking, say).
pub fn ended(d: anytype, ending: screen.Ending(void)) !bool {
    try d.a.display.screen.settle();
    assert(d.a.display.screen.in_flight == null);
    // A drag ends when the finger lifts, or the device locks or noface leaves
    assert(ending != .closed);
    return ending == .done;
}
