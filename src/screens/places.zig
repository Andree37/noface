//! Every control a script taps, by name: "toolbar.bookmark", "key.s", "card.3.0". Each
//! point comes from the place its screen publishes (`place` in each of ui/), worked out
//! from the same layout its taps are, so a script tapping a name follows the control
//! wherever layout moves it, and never taps where it isn't. The scenarios tap these
//! points, and the device tests' scripts (tools/e2e.zig) their names.
const std = @import("std");
const assert = std.debug.assert;
const style = @import("../ui/style.zig");
const aa = @import("../ui/aa.zig");
const card = @import("../ui/card.zig");
const definition = @import("../ui/definition.zig");
const goto = @import("../ui/goto.zig");
const sources_ui = @import("../ui/sources.zig");
const sync_page_ui = @import("../ui/sync_page.zig");
const stats_ui = @import("../ui/stats.zig");
const keyboard = @import("../ui/keyboard.zig");
const library = @import("../ui/library.zig");
const menu = @import("../ui/menu.zig");
const search_sheet = @import("../ui/search_sheet.zig");
const pin_pad = @import("../ui/pin_pad.zig");
const toolbar = @import("../ui/toolbar.zig");
const settings_model = @import("../model/settings.zig");
const running = @import("../model/running.zig");
const catalog = @import("../model/catalog.zig");
const touch = @import("../input/touch.zig");
const run = @import("reader/run.zig");
const run_view = @import("reader/run_view.zig");
const back_button = @import("reader/back_button.zig");
const more = @import("reader/more.zig");
const picture = @import("reader/picture.zig");
const panel = @import("panel.zig");
const platform = @import("../platform.zig");

pub const Point = style.Point;
pub const Place = struct { name: []const u8, point: Point };

const width = style.screen_width;
const height = style.screen_height;

/// Taps on a page of the book: turning on and back, a third of the width either side,
/// the top, which opens the toolbar, and the middle, which closes what's over the page.
/// Each halfway down, clear of the thumbs' strip along the bottom.
pub const page = struct {
    pub const forward: Point = .{ .x = width - width / 6, .y = height / 2 };
    pub const back: Point = .{ .x = width / 6, .y = height / 2 };
    pub const top: Point = .{ .x = width / 2, .y = touch.top_zone / 2 };
    pub const middle: Point = .{ .x = width / 2, .y = height / 2 };
};

/// Taps while running mode is on: its top band, which pauses with the card, and its
/// three columns, back, pause or resume, and on (model/running.zig).
pub const running_mode = struct {
    pub const top: Point = .{ .x = width / 2, .y = run.pause_band_px / 2 };
    pub const back: Point = .{ .x = width / 6, .y = height / 2 };
    pub const middle: Point = .{ .x = width / 2, .y = height / 2 };
    pub const next: Point = .{ .x = width - width / 6, .y = height / 2 };
};

/// Every place by name, worked out as noface is built.
pub const all = places: {
    @setEvalBranchQuota(200_000);
    var list: []const Place = &.{
        .{ .name = "page.forward", .point = page.forward },
        .{ .name = "page.back", .point = page.back },
        .{ .name = "page.top", .point = page.top },
        .{ .name = "page.middle", .point = page.middle },
        // A tap anywhere, as on the battery's bubble, which any tap closes
        .{ .name = "screen.middle", .point = .{ .x = width / 2, .y = height / 2 } },
        .{ .name = "running.top", .point = running_mode.top },
        .{ .name = "running.back", .point = running_mode.back },
        .{ .name = "running.middle", .point = running_mode.middle },
        .{ .name = "running.next", .point = running_mode.next },
        .{ .name = "running.pause", .point = run_view.pause_place(height) },
        .{ .name = "reader.back", .point = back_button.place(height) },
        .{ .name = "picture.close", .point = picture.close_place() },
        .{ .name = "card.above", .point = card.place_above() },
        .{ .name = "define.highlight", .point = definition.place(.highlight) },
        .{ .name = "define.get_dictionary", .point = definition.place(.get_dictionary) },
        .{ .name = "define.close", .point = definition.place(.close) },
        .{ .name = "aa.running", .point = aa.place(platform.offers, .themes, .running) },
        .{ .name = "aa.close", .point = toolbar.close_under_sheet() },
        .{ .name = "goto.close", .point = goto.lines.place(.close) },
        .{ .name = "goto.prev", .point = goto.lines.place(.prev) },
        .{ .name = "goto.next", .point = goto.lines.place(.next) },
        .{ .name = "scrub.start", .point = toolbar.scrub_place(0, 1) },
        .{ .name = "scrub.end", .point = toolbar.scrub_place(1, 1) },
        .{ .name = "key.backspace", .point = keyboard.place(.backspace) },
        .{ .name = "key.space", .point = keyboard.place(.space) },
        .{ .name = "key.search", .point = keyboard.place(.enter) },
    };
    // Every control the toolbar has, as its `place` says: none listed here by hand
    for (std.enums.values(toolbar.Hit)) |h| {
        const point = toolbar.place(h) orelse continue;
        list = list ++ .{Place{ .name = "toolbar." ++ @tagName(h), .point = point }};
    }
    for ([_]library.Hit{
        .menu,   .battery,        .hero,    .hero_dots,     .search, .stats, .prev, .next,
        .filter, .heading_button, .problem, .problem_close,
    }) |h| {
        list = list ++ .{Place{ .name = "library." ++ @tagName(h), .point = library.place(h) }};
    }
    // Each filter the family offers, and each order, in the list the filter's button
    // drops on the first page: "library.filter.unread", "library.sort.author"
    for (library.filters_offered(platform.offers)) |f| {
        const point = library.list_place(platform.offers, .{ .filter = f }).?; // Offered
        list = list ++ .{Place{ .name = "library.filter." ++ @tagName(f), .point = point }};
    }
    for (std.enums.values(catalog.Order)) |o| {
        const point = library.list_place(platform.offers, .{ .order = o }).?; // Every one
        list = list ++ .{Place{ .name = "library.sort." ++ @tagName(o), .point = point }};
    }
    // The list's tabs, each showing its part: "library.list.sort" before a sort's row
    for (std.enums.values(library.Part)) |part| {
        const point = library.tab_place(platform.offers, part);
        list = list ++ .{Place{ .name = "library.list." ++ @tagName(part), .point = point }};
    }
    // The grid's first book on the first page, under the hero
    list = list ++ .{Place{ .name = "library.book.first", .point = library.place(.{ .book = 0 }) }};
    for (std.enums.values(aa.Tab)) |t| {
        const point = aa.place(platform.offers, .themes, .{ .tab = t });
        list = list ++ .{Place{ .name = "aa.tab." ++ @tagName(t), .point = point }};
    }
    for (0..aa.themes.len) |i| {
        const name = std.fmt.comptimePrint("aa.theme.{d}", .{i});
        const point = aa.place(platform.offers, .themes, .{ .theme = i });
        list = list ++ .{Place{ .name = name, .point = point }};
    }
    // Each switch the family shows by the setting it flips: "aa.switch.bold"
    for (aa.switches, 0..) |sw, i| {
        if (!aa.switch_shown(platform.offers, i)) continue;
        const point = aa.place(platform.offers, sw.tab, .{ .toggle = i });
        list = list ++ .{Place{ .name = "aa.switch." ++ @tagName(sw.field), .point = point }};
    }
    // Each of the device's typefaces by its name, "aa.family.bookerly": where the grid
    // puts them with no typefaces of the reader's own, as the tests' devices have none
    for (settings_model.builtin_families, 0..) |family, i| {
        const name = "aa.family." ++ lower(family);
        list = list ++ .{Place{ .name = name, .point = aa.family_place(.{}, i) }};
    }
    // Each step of each slider, from the first: "aa.size.0", "aa.margins.3"
    for ([_]struct { []const u8, aa.Row }{
        .{ "size", aa.size_row },
        .{ "spacing", aa.spacing_row },
        .{ "margins", aa.margin_row },
    }) |named| for (0..named[1].steps) |step| {
        const name = std.fmt.comptimePrint("aa.{s}.{d}", .{ named[0], step });
        list = list ++ .{Place{ .name = name, .point = aa.step_place(named[1], step) }};
    };
    for (std.enums.values(more.Option)) |o| {
        if (o == .cancel) continue; // Not on the menu: a tap above the card is
        if (o == .unread) continue; // Where Finished is, for a finished book
        list = list ++ .{Place{ .name = "more." ++ @tagName(o), .point = more.place(o) }};
    }
    // Every control the panel has, as its `place` says, for what the family offers:
    // over the library by its name alone, over a book with "book." before it, as the
    // tiles sit apart where Sources is offered and where it isn't
    for (std.enums.values(menu.Hit)) |h| {
        if (menu.place(panel.over_library, h)) |point| {
            list = list ++ .{Place{ .name = "panel." ++ @tagName(h), .point = point }};
        }
        if (menu.place(panel.over_book, h)) |point| {
            list = list ++ .{Place{ .name = "panel.book." ++ @tagName(h), .point = point }};
        }
    }
    list = list ++ .{Place{ .name = "stats.back", .point = stats_ui.place(.back) }};
    for (std.enums.values(stats_ui.Tab)) |t| {
        const name = "stats.tab." ++ @tagName(t);
        list = list ++ .{Place{ .name = name, .point = stats_ui.place(.{ .tab = t }) }};
    }
    for (std.enums.values(sources_ui.Button)) |b| {
        const name = "sources." ++ @tagName(b);
        list = list ++ .{Place{ .name = name, .point = sources_ui.place(b) }};
    }
    for (std.enums.values(sync_page_ui.Button)) |b| {
        const name = "sync_page." ++ @tagName(b);
        list = list ++ .{Place{ .name = name, .point = sync_page_ui.place(b) }};
    }
    for (std.enums.values(goto.Tab)) |t| {
        const point = goto.lines.place(.{ .tab = t });
        list = list ++ .{Place{ .name = "goto.tab." ++ @tagName(t), .point = point }};
    }
    for (0..goto.lines.rows) |r| {
        const name = std.fmt.comptimePrint("goto.row.{d}", .{r});
        list = list ++ .{Place{ .name = name, .point = goto.lines.place(.{ .row = r }) }};
    }
    // A catalog's page's rows of two lines, and their Download buttons
    for (0..goto.two_lines.rows) |r| {
        const name = std.fmt.comptimePrint("catalog.row.{d}", .{r});
        list = list ++ .{Place{ .name = name, .point = goto.two_lines.place(.{ .row = r }) }};
        const button = std.fmt.comptimePrint("catalog.download.{d}", .{r});
        list = list ++ .{Place{ .name = button, .point = goto.row_button.place(r) }};
    }
    const cancel_point = search_sheet.place_cancel();
    list = list ++ .{Place{ .name = "library.search.cancel", .point = cancel_point }};
    // The books the library's search lists as it's typed into
    for (0..search_sheet.max_rows) |r| {
        const name = std.fmt.comptimePrint("library.found.{d}", .{r});
        list = list ++ .{Place{ .name = name, .point = search_sheet.place_row(r) }};
    }
    // The PIN's pad: "pin.key.4", "pin.delete", "pin.cancel"
    for (0..10) |d| {
        const name = std.fmt.comptimePrint("pin.key.{d}", .{d});
        list = list ++ .{Place{ .name = name, .point = pin_pad.place(.{ .digit = d }) }};
    }
    list = list ++ .{
        Place{ .name = "pin.delete", .point = pin_pad.place(.delete) },
        Place{ .name = "pin.cancel", .point = pin_pad.place(.cancel) },
    };
    // The letters as the keyboard shows them first; the digits on its 123 keys
    // ("key.123" to show them, "key.abc" back), as Go to page shows them first
    for ("qwertyuiopasdfghjklzxcvbnm") |char| {
        const point = keyboard.place(.{ .char = char });
        list = list ++ .{Place{ .name = "key." ++ .{char}, .point = point }};
    }
    for ("1234567890") |char| {
        const point = keyboard.place(.{ .char = char });
        list = list ++ .{Place{ .name = "key.123." ++ .{char}, .point = point }};
    }
    // The symbols a web address is typed with, on the 123 keys, by name
    const address_symbols = [_]struct { []const u8, u21 }{
        .{ "dot", '.' }, .{ "slash", '/' }, .{ "colon", ':' }, .{ "dash", '-' },
    };
    for (address_symbols) |symbol| {
        const point = keyboard.place(.{ .char = symbol[1] });
        list = list ++ .{Place{ .name = "key.123." ++ symbol[0], .point = point }};
    }
    list = list ++ .{
        Place{ .name = "key.123", .point = keyboard.place(.{ .layer = .symbols }) },
        Place{ .name = "key.abc", .point = keyboard.place(.{ .layer = .letters }) },
        Place{ .name = "key.shift", .point = keyboard.place(.shift) },
    };
    // A card's rows, for cards of every length: "card.<rows>.<row>"
    for (1..card.rows_longest + 1) |rows| for (0..rows) |i| {
        const name = std.fmt.comptimePrint("card.{d}.{d}", .{ rows, i });
        list = list ++ .{Place{ .name = name, .point = card.place(rows, i) }};
    };
    var placed: [list.len]Place = undefined;
    @memcpy(&placed, list);
    break :places placed;
};

comptime {
    @setEvalBranchQuota(200_000);
    // Each name once, so a name taps one place, and every place on the screen
    for (all, 0..) |p, i| {
        for (all[i + 1 ..]) |other| assert(!std.mem.eql(u8, p.name, other.name));
        assert(p.point.x >= 0);
        assert(p.point.x < width);
        assert(p.point.y >= 0);
        assert(p.point.y < height);
    }
}

/// `name` in lower case, as names are: "Bookerly" is "bookerly".
fn lower(comptime name: []const u8) []const u8 {
    comptime {
        var buf: [name.len]u8 = undefined;
        _ = std.ascii.lowerString(&buf, name);
        const result = buf;
        return &result;
    }
}

/// The point named `name`, or null for a name no place has.
pub fn find(name: []const u8) ?Point {
    assert(name.len > 0);
    for (all) |p| {
        if (std.mem.eql(u8, p.name, name)) return p.point;
    }
    return null;
}

test "the page's places turn, open the toolbar and close, clear of the thumbs" {
    try std.testing.expectEqual(@as(i32, 1), touch.turn_direction(page.forward.x, width));
    try std.testing.expectEqual(@as(i32, -1), touch.turn_direction(page.back.x, width));
    try std.testing.expect(page.top.y < touch.top_zone);
    for ([_]Point{ page.forward, page.back, page.middle }) |p| {
        try std.testing.expect(p.y >= touch.top_zone);
        try std.testing.expect(!touch.is_grip(p.x, p.y, width, height));
    }
}

test "running's places are its zones" {
    const zone = struct {
        fn of(p: Point) running.Zone {
            return running.zone(p.x, p.y, width, run.pause_band_px);
        }
    }.of;
    try std.testing.expectEqual(running.Zone.card, zone(running_mode.top));
    try std.testing.expectEqual(running.Zone.back, zone(running_mode.back));
    try std.testing.expectEqual(running.Zone.toggle, zone(running_mode.middle));
    try std.testing.expectEqual(running.Zone.next, zone(running_mode.next));
    for ([_]Point{ running_mode.back, running_mode.middle, running_mode.next }) |p| {
        try std.testing.expect(!touch.is_grip(p.x, p.y, width, height));
    }
}

test "names find their places, and no other name finds one" {
    try std.testing.expectEqual(toolbar.place(.bookmark).?, find("toolbar.bookmark").?);
    try std.testing.expectEqual(card.place(3, 0), find("card.3.0").?);
    try std.testing.expectEqual(keyboard.place(.{ .char = 's' }), find("key.s").?);
    const second_typeface = comptime lower(settings_model.builtin_families[1]);
    try std.testing.expectEqual(aa.family_place(.{}, 1), find("aa.family." ++ second_typeface).?);
    try std.testing.expectEqual(aa.step_place(aa.margin_row, 3), find("aa.margins.3").?);
    try std.testing.expectEqual(@as(?Point, null), find("toolbar.nothing"));
}
