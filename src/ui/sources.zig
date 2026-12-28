//! The Sources page: the reading lists followed, a page of rows at a time as Go To lays
//! them out, each with how many of its posts wait to be got, under a header with the
//! way back to the library and two buttons, Check now and Add, on the heading's line.
const std = @import("std");
const assert = std.debug.assert;
const Page = @import("../gfx/page.zig").Page;
const goto = @import("goto.zig");
const style = @import("style.zig");
const Fonts = @import("fonts.zig").Fonts;

/// The page's buttons, on the heading's line, right to left from the screen's edge.
pub const Button = enum { add, check };
const button_count: comptime_int = std.enums.values(Button).len;

const heading = "Sources";

fn label_of(b: Button) []const u8 {
    return switch (b) {
        .check => "Check now",
        .add => "Add",
    };
}

/// The button a tap at `x`, `y` is on, if it's on one.
pub fn hit(x: i32, y: i32) ?Button {
    const i = goto.heading_buttons.hit(x, y, button_count) orelse return null;
    assert(i < button_count);
    return @fromBackingInt(@intCast(i));
}

/// The middle of button `b`'s taps.
pub fn place(b: Button) style.Point {
    const point = goto.heading_buttons.place(@backingInt(b));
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
    var buttons: [button_count]goto.Button = undefined;
    for (std.enums.values(Button), &buttons) |b, *button| button.* = .{ .offered = label_of(b) };
    try goto.heading_buttons.render(fonts, page, heading, &buttons);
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
