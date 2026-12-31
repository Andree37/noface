//! A card of rows over a dimmed screen, opened over another (`screen.open`): it ends with
//! the row tapped, or closes with a tap above it.
const std = @import("std");
const assert = std.debug.assert;
const app = @import("../app.zig");
const display = @import("../display.zig");
const card = @import("../ui/card.zig");
const input_modes = @import("../input/modes.zig");
const screen = @import("screen.zig");

/// A card of rows over `background`, to open over a screen (`screen.open`). Once it has ended,
/// whatever way, `closed` puts back what was under it.
pub fn over(
    a: *app.App,
    background: display.Backdrop,
    title: []const u8,
    subtitle: []const u8,
    rows: []const card.Row,
    head: card.Head,
) Card {
    assert(background.holds(&a.display));
    assert(rows.len <= card.rows_longest);
    return .{
        .a = a,
        .background = background,
        .title = title,
        .subtitle = subtitle,
        .rows = rows,
        .head = head,
    };
}

/// What was under a card, back on the whole screen.
pub fn closed(a: *app.App, background: display.Backdrop) !void {
    assert(background.holds(&a.display));
    a.display.put_back(background);
    try a.display.show_band(0, a.display.screen.height);
}

/// Puts back what was under a closed card without showing it, so the screen refreshes once, for
/// what's drawn next.
pub fn closed_quietly(a: *app.App, background: display.Backdrop) void {
    assert(background.holds(&a.display));
    a.display.put_back(background);
}

/// The option a card of `options`, a row each, ended with (`Card`'s ending): the row
/// tapped, or null when it closed without one, by a tap above it or interrupted.
pub fn picked(comptime Option: type, ending: screen.Ending(u32), options: []const Option) ?Option {
    assert(options.len <= card.rows_longest);
    const index = switch (ending) {
        .done => |index| index,
        .closed, .interrupted => return null,
    };
    assert(index < options.len);
    return options[index];
}

/// A card over a dimmed screen: the row tapped, or closed by a tap above it. One with no rows
/// only says something, as of a book downloading.
pub const Card = struct {
    a: *app.App,
    background: display.Backdrop,
    title: []const u8,
    subtitle: []const u8,
    rows: []const card.Row,
    head: card.Head,

    pub const Result = u32;
    pub const touches = input_modes.Modes.sheet;

    pub fn draw(c: *Card, _: screen.Part) !void {
        const a = c.a;
        assert(c.background.holds(&a.display));
        assert(c.rows.len <= card.rows_longest);
        const page = a.display.compose(c.background);
        try card.render_with(a.ui, page, c.title, c.subtitle, c.rows, c.head);
        a.display.put_composed();
        try a.display.show_band(0, a.display.screen.height);
    }

    pub fn on_tap(c: *Card, t: screen.Tap) !screen.Step(Result) {
        const rows: u32 = @intCast(c.rows.len);
        const index = card.hit_with(t.y, rows, c.head) orelse return .close;
        return if (index < c.rows.len) .{ .done = index } else .stay;
    }
};
