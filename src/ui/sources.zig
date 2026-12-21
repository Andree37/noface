//! The Sources page: the reading lists followed, a page of rows at a time as Go To lays
//! them out, each with how many of its posts wait to be got, under a header with the
//! way back to the library and two buttons, Check now and Add, on the heading's line.
const std = @import("std");
const assert = std.debug.assert;
const Page = @import("../gfx/page.zig").Page;
const draw = @import("draw.zig");
const goto = @import("goto.zig");
const style = @import("style.zig");
const Fonts = @import("fonts.zig").Fonts;

/// The page's buttons, right to left from the screen's edge: Add, then Check now.
pub const Button = enum { check, add };

const heading = "Sources";
const button_height = style.fingertip;
const button_width = style.button_width;
const button_gap = style.space.small;
/// The buttons' bottom, a gap over the band under the heading, which holds the line
/// about the lists.
const buttons_bottom = goto.top - style.space.small;
const buttons_top = buttons_bottom - button_height;
const add_left = style.screen_width - style.margin - button_width;
const check_left = add_left - button_gap - button_width;

comptime {
    // Fingertips apart, inside the screen and over the list; clear of the heading's
    // word on their line as it's drawn (`render`)
    assert(button_height >= style.fingertip);
    assert(check_left + button_width < add_left);
    assert(add_left + button_width <= style.screen_width);
    assert(buttons_bottom < goto.list_top);
    assert(check_left > style.margin);
}

fn left_of(b: Button) u32 {
    return switch (b) {
        .check => check_left,
        .add => add_left,
    };
}

fn label_of(b: Button) []const u8 {
    return switch (b) {
        .check => "Check now",
        .add => "Add",
    };
}

/// The button a tap at `x`, `y` is on, if it's on one.
pub fn hit(x: i32, y: i32) ?Button {
    if (y < buttons_top or y >= buttons_bottom) return null;
    for (std.enums.values(Button)) |b| {
        const left: i32 = @intCast(left_of(b));
        if (x >= left and x < left + button_width) return b;
    }
    return null;
}

/// The middle of button `b`'s taps.
pub fn place(b: Button) style.Point {
    const point: style.Point = .{
        .x = @intCast(left_of(b) + button_width / 2),
        .y = @intCast(buttons_top + button_height / 2),
    };
    assert(hit(point.x, point.y) == b);
    return point;
}

/// The page: the header saying `about`, the buttons, and `shown`, page `list_page` of
/// the `count` lists followed.
pub fn render(
    fonts: Fonts,
    page: Page,
    about: []const u8,
    shown: []const goto.Row,
    count: u32,
    list_page: u32,
) !void {
    assert(about.len > 0);
    assert(shown.len <= goto.lines.rows);
    try goto.render_header(fonts, page, "Library", heading, about);
    // The heading, short, ends well before the buttons on its line
    assert(style.margin + try fonts.hero.measure(heading) < check_left);
    const baseline = fonts.small.centred_baseline(buttons_top, button_height);
    for (std.enums.values(Button)) |b| {
        const left = left_of(b);
        draw.box(page, left, buttons_top, button_width, button_height);
        const middle: f32 = @floatFromInt(left + button_width / 2);
        try draw.centered(fonts.small, page, middle, baseline, label_of(b));
    }
    const empty = "None yet. Tap Add, then type a site's name or a catalog's address.";
    try goto.render_list(fonts, page, shown, count, null, list_page, empty);
}

test "each button's place is a tap on it, and the list's rows and back link are not" {
    for (std.enums.values(Button)) |b| {
        const p = place(b);
        try std.testing.expectEqual(b, hit(p.x, p.y).?);
        try std.testing.expect(goto.lines.hit(p.x, p.y, 0, 1) == .close); // Over the list
    }
    const row = goto.lines.place(.{ .row = 0 });
    try std.testing.expect(hit(row.x, row.y) == null);
    const back = goto.lines.place(.close);
    try std.testing.expect(hit(style.margin, back.y) == null);
}
