//! The Aa sheet: reading settings, in four tabs.
const std = @import("std");
const assert = std.debug.assert;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const line_of = @import("../text/line.zig").of;
const settings_model = @import("../model/settings.zig");
const offers_model = @import("../model/offers.zig");
const Families = settings_model.Families;
const Page = @import("../gfx/page.zig").Page;
const Font = @import("../gfx/font.zig").Font;
const draw = @import("draw.zig");
const style = @import("style.zig");
const toolbar = @import("toolbar.zig");
const Fonts = @import("fonts.zig").Fonts;
const slider = @import("slider.zig");
const icons = @import("icons.zig");

/// The sheet hangs under the toolbar: its tabs, then, a gap under them, its controls.
const top = toolbar.top_height;
const tabs_height = style.fingertip;
const tabs_gap = style.space.snug;
/// A tab's label, centred in the tabs' row.
const tab_label = struct {
    /// The line under the open tab, below its label's baseline.
    const underline_below = style.space.snug;
    /// The others' fading, in from each side of their cell.
    const tint_inset = style.space.tiny;
};
/// Under a tab's last control, before the sheet's edge.
const foot_pad = style.space.roomy;

/// Where the sheet ends on screen: a padding under its tab's last control.
pub fn height_for(tab: Tab) u32 {
    const result = content_foot(tab) + foot_pad;
    assert(result > content_top);
    return result;
}

/// Where a tab's last control ends: its last switch's taps, or below what's under them.
fn content_foot(tab: Tab) u32 {
    const result: u32 = switch (tab) {
        .themes => running_top + running_height,
        .font => size_row.top + row_height,
        .layout, .more => last_switch_foot(tab),
    };
    assert(result > content_top);
    return result;
}

/// The foot of the last switch's taps on `tab`, with every switch any family shows there, so
/// the sheet is one height on every family's.
fn last_switch_foot(tab: Tab) u32 {
    var count: u32 = 0;
    for (switches) |sw| count += @intFromBool(sw.tab == tab);
    if (count == 0) return switches_top(tab);
    const foot = slot_top(tab, count - 1) + toggle_height + toggle_reach;
    assert(foot > switches_top(tab));
    return foot;
}

/// The tallest any tab's sheet reaches.
pub const max_height = max: {
    var most: u32 = 0;
    for (std.enums.values(Tab)) |tab| most = @max(most, height_for(tab));
    break :max most;
};
const margin = style.margin;
const screen_width = style.screen_width;
const content_top = top + tabs_height + tabs_gap;

pub const Tab = enum { themes, font, layout, more };
const tab_labels = [_][]const u8{ "Themes", "Font", "Layout", "More" };

const Offers = offers_model.Offers;
const Feature = offers_model.Feature;

pub const Hit = union(enum) {
    none,
    tab: Tab,
    theme: u32,
    /// Which typeface, of all offered.
    family: u32,
    /// The cell that turns the typefaces' grid to its next page.
    more_families,
    text_size,
    spacing,
    margins,
    /// Which of `switches`.
    toggle: u32,
    /// Running mode on or off (screens/reader/run.zig).
    running,
};

/// What else a switch changes when flipped: the pages, laid out again; the footer
/// drawn into each page; or nothing on the page.
pub const Effect = enum { relayout, footer, nothing };

/// What must be agreed, or ready, before a switch can turn on.
pub const Guard = enum { none, start_at_boot, lock_picture };

/// A setting by its field of Settings.
pub const Setting = std.meta.FieldEnum(settings_model.Settings);

/// An on/off setting: its tab, the field of Settings it flips, and what it says.
pub const Switch = struct {
    tab: Tab,
    field: Setting,
    label: []const u8,
    /// Whether the switch is on while the field is false, as "Justify text" is `left_align`'s.
    inverted: bool = false,
    effect: Effect,
    guard: Guard = .none,
    /// The feature the switch is for, shown only where the family offers it: null for none.
    needs: ?Feature = null,
};

/// The switch that opens noface as the device starts, and the card asking first, by its
/// name (model/offers.zig `worded`).
pub const start_at_boot_label = "Open noface when the {device} starts";

/// Every switch, in the order shown on each tab, its label naming the device as `worded`
/// puts it in. Placing, taps and drawing follow from its line here.
pub const switches = [_]Switch{
    .{ .tab = .font, .field = .bold, .label = "Bold", .effect = .relayout },
    .{ .tab = .font, .field = .bold_starts, .label = "Bold word starts", .effect = .relayout },
    .{
        .tab = .layout,
        .field = .left_align,
        .label = "Justify text",
        .inverted = true,
        .effect = .relayout,
    },
    .{ .tab = .more, .field = .clock, .label = "Show clock while reading", .effect = .nothing },
    .{
        .tab = .more,
        .field = .refresh,
        .label = std.fmt.comptimePrint(
            "Page refresh every {d} pages",
            .{settings_model.clean_every_pages},
        ),
        .effect = .nothing,
    },
    .{ .tab = .more, .field = .time_left, .label = "Show time left", .effect = .footer },
    .{
        .tab = .more,
        .field = .autostart,
        .label = start_at_boot_label,
        .effect = .nothing,
        .guard = .start_at_boot,
        .needs = .start_at_boot,
    },
    .{
        .tab = .more,
        .field = .lock_picture,
        .label = "Your picture when locked",
        .effect = .nothing,
        .guard = .lock_picture,
    },
};

comptime {
    for (switches, 0..) |sw, i| {
        assert(@FieldType(settings_model.Settings, @tagName(sw.field)) == bool);
        for (switches[i + 1 ..]) |other| assert(other.field != sw.field);
        const moves = settings_model.moves_breaks(@tagName(sw.field));
        assert(moves == (sw.effect == .relayout));
    }
}

/// Whether switch `i` is shown by a family with `offers`: one every family has, or one
/// for a feature it offers.
pub fn switch_shown(comptime offers: Offers, i: u32) bool {
    assert(i < switches.len);
    const feature = switches[i].needs orelse return true;
    return offers.has.contains(feature);
}

/// Whether switch `i` shows as on for these settings.
pub fn is_on(i: u32, s: settings_model.Settings) bool {
    assert(i < switches.len);
    inline for (switches, 0..) |sw, j| {
        if (i == j) return @field(s, @tagName(sw.field)) != sw.inverted;
    }
    unreachable;
}

/// Flips switch `i`'s setting.
pub fn flip(i: u32, s: *settings_model.Settings) void {
    assert(i < switches.len);
    const was_on = is_on(i, s.*);
    inline for (switches, 0..) |sw, j| {
        if (i == j) @field(s, @tagName(sw.field)) = !@field(s, @tagName(sw.field));
    }
    assert(is_on(i, s.*) != was_on);
}

/// The index of the switch for a setting, for tests and callers that name one.
pub fn switch_for(comptime field: Setting) u32 {
    inline for (switches, 0..) |sw, i| {
        if (sw.field == field) return i;
    }
    @compileError("aa: no switch for " ++ @tagName(field));
}

/// Where a tab's switches start: under its other controls, its first's taps where theirs
/// end.
fn switches_top(tab: Tab) u32 {
    const result: u32 = switch (tab) {
        .themes => content_top,
        .font => family_top + family_rows * family_height + family_gap,
        .layout => margin_row.top + row_height + toggle_reach,
        .more => content_top + more_gap,
    };
    assert(result >= content_top);
    return result;
}

/// From a switch to the next: its taps' height.
const switch_step = style.fingertip;
/// Between the typefaces' grid and the first switch under it: that one's reach.
const family_gap = toggle_reach;
/// Above More's switches.
const more_gap = style.space.tiny;

/// Where the switch in place `slot` of `tab` sits: a step under the one before.
fn slot_top(tab: Tab, slot: u32) u32 {
    assert(slot < switches.len);
    const result = switches_top(tab) + slot * switch_step;
    assert(result >= switches_top(tab));
    return result;
}

/// Where switch `i`, shown by a family with `offers`, sits: a step under the switches
/// before it on its tab that the family shows.
pub fn switch_top(comptime offers: Offers, i: u32) u32 {
    assert(switch_shown(offers, i));
    var before: u32 = 0;
    for (switches[0..i], 0..) |sw, j| {
        before += @intFromBool(sw.tab == switches[i].tab and switch_shown(offers, @intCast(j)));
    }
    assert(before < i + 1);
    return slot_top(switches[i].tab, before);
}

/// The setting an Aa slider row changes.
pub const Slider = enum { text_size, spacing, margins };

pub const Row = struct { slider: Slider, label: []const u8, top: u32, steps: u32 };
pub const size_row = Row{
    .slider = .text_size,
    .label = "Text size",
    .top = last_switch_foot(.font),
    .steps = settings_model.sizes.len,
};
/// The middle of a slider row's taps, down the screen; along it, a tap is a value.
pub fn row_middle(r: Row) i32 {
    assert(r.top + row_height <= max_height);
    return @intCast(r.top + row_height / 2);
}

pub const spacing_row = Row{
    .slider = .spacing,
    .label = "Line spacing",
    .top = content_top,
    .steps = settings_model.spacings.len,
};
pub const margin_row = Row{
    .slider = .margins,
    .label = "Margins",
    .top = content_top + row_height,
    .steps = settings_model.margins.len,
};
pub const row_height = style.space.tall;

/// The tab a slider row is on.
fn slider_tab(s: Slider) Tab {
    return switch (s) {
        .text_size => .font,
        .spacing, .margins => .layout,
    };
}
/// From a slider row's top to its label's baseline.
const row_baseline = style.space.wide;
/// From a slider row's top to its bar.
const row_bar = style.space.band;

const family_top = content_top;
const family_height = style.fingertip;
/// The first row's taps reach up this far into the gap under the tabs.
const family_reach_above = style.space.small;
/// The line under the chosen typeface's name, below its baseline.
const family_underline_below = style.space.small;
/// The least room right of a typeface's name, before the next cell.
const family_name_gap = style.space.medium;
/// From the pager's label to the middle of its arrow.
const pager_arrow_gap = style.space.roomy;
/// How far each way from its middle the arrow reaches across, and twice that down.
const pager_arrow_half = style.space.tiny;
const pager_arrow_stroke = style.space.hair;
const family_columns_builtin = 2;
const family_columns_with_own = family_columns_builtin + 1;
/// As many rows as the device's typefaces fill, `family_columns_builtin` to a row.
const family_rows: u32 =
    div_ceil(u32, settings_model.builtin_families.len, family_columns_builtin);

/// Two columns for the device's typefaces; three once the reader's own join them.
fn family_columns(families: Families) u32 {
    const own = families.count() > settings_model.builtin_families.len;
    const result: u32 = if (own) family_columns_with_own else family_columns_builtin;
    assert(families.count() >= settings_model.builtin_families.len);
    assert(result * family_rows <= family_cells_max);
    return result;
}

/// The most cells the typefaces' grid has.
pub const family_cells_max = family_columns_with_own * family_rows;

/// What the Aa sheet keeps from one book to the next, in the App: the tab open, and the page
/// of typefaces turned to.
pub const Kept = struct {
    tab: Tab = .font,
    /// The first typeface on the sheet's page of them.
    family_first: u32 = 0,
    family_sample_ptrs: [family_cells_max]?*Font = @splat(null),
};

/// Whether there are more typefaces than the grid has cells, its last cell then turning it to
/// the next page of them.
fn families_paged(families: Families) bool {
    const cells = family_columns(families) * family_rows;
    assert(cells <= family_cells_max);
    assert(cells >= settings_model.builtin_families.len);
    return families.count() > cells;
}

/// How many typefaces a page of the grid shows: all, or one fewer than its cells.
pub fn families_per_page(families: Families) u32 {
    const cells = family_columns(families) * family_rows;
    const result = if (families_paged(families)) cells - 1 else cells;
    assert(result > 0);
    assert(result <= family_cells_max);
    return result;
}

/// The first typeface of the page after the one starting at `first`, back to the
/// first page after the last.
pub fn next_family_page(families: Families, first: u32) u32 {
    const per_page = families_per_page(families);
    assert(first % per_page == 0);
    const next = first + per_page;
    const result: u32 = if (next < families.count()) next else 0;
    assert(result < families.count());
    return result;
}

/// The first typeface of the page that shows typeface `family`.
pub fn family_page_of(families: Families, family: u32) u32 {
    assert(family < families.count());
    const per_page = families_per_page(families);
    const result = family - family % per_page;
    assert(result <= family);
    return result;
}

fn family_width(families: Families) u32 {
    const result = (screen_width - 2 * margin) / family_columns(families);
    assert(result > 0);
    assert(result * family_columns(families) <= screen_width - 2 * margin);
    return result;
}
/// A switch's drawn height, a fingertip with its reach either side.
const toggle_height = style.fingertip - 2 * toggle_reach;
/// A switch's pill, its middle down from the switch's top, where its label is centred too.
const toggle = struct {
    const middle_drop = toggle_height / 2;
    const width = style.space.band;
    const radius = style.space.medium;
};
/// A switch's taps reach this far above and below its drawn height.
const toggle_reach = style.space.snug;

/// The tiles share the width between the margins, a gap between each two.
const theme_count: comptime_int = themes.len;
const theme_width = (screen_width - 2 * margin - (theme_count - 1) * theme_gap) / theme_count;
const theme_gap = style.space.roomy;
/// A theme's tile, down from its top: its sample lines, then its label's baseline, with a
/// tick in its corner.
const tile = struct {
    const lines_top = style.space.wide;
    const lines_bottom = 2 * style.space.band;
    const label_drop = theme_height - style.space.roomy;
    /// The tick's middle, in from the corner.
    const tick_inset = style.space.small + style.space.medium;
    /// Between the lines, in from the sides, and their thickness, each with what a step of
    /// spacing or margins adds.
    const line_gap = style.space.snug;
    const line_gap_step = style.space.tiny;
    const lines_inset = style.space.medium;
    const lines_inset_step = style.space.snug;
    const line_thick = style.space.hair;
    /// The largest theme's text size, whose lines are twice as thick as `line_thick`: each other
    /// grows them by its share of it.
    const size_largest = themes[themes.len - 1].size;
};
const theme_top = content_top + theme_gap_above;
/// Between the tabs and the tiles.
const theme_gap_above = style.space.snug;
const theme_height = 2 * style.space.tall + style.space.roomy;
/// From the tiles' foot to the baseline of the note shown when none is in use.
const theme_note_drop = style.space.wide;
const theme_note_baseline = theme_top + theme_height + theme_note_drop;
/// The Running button, across the sheet under the tiles and their note.
const running_top = theme_note_baseline + running_gap;
/// Between the note's baseline and the Running button.
const running_gap = style.space.medium;
/// The tiles side by side, from the left margin.
const themes_width = themes.len * theme_width + (themes.len - 1) * theme_gap;
/// Its two lines, and as much room under the second as its text has from its left.
const running_height = running_note_drop + running_text_inset;
/// The edge of a tile, or of the Running button, that's in use.
const chosen_edge = 2 * style.border;
/// The sheet's black edge along its foot.
const sheet_edge = style.space.hair;
/// The Running button's label and the line under it: in from its left, and their baselines
/// down from its top.
const running_text_inset = style.space.roomy;
const running_label_drop = style.space.wide;
const running_note_drop = style.space.band;

/// A theme, as steps of the reader's own scales (model/settings.zig).
pub const Theme = struct { label: []const u8, size: u32, spacing: u32, margin: u32 };
/// The themes, from the smallest text to the largest.
pub const themes = [_]Theme{
    .{ .label = "Compact", .size = 1, .spacing = 0, .margin = 0 },
    .{ .label = "Standard", .size = 2, .spacing = 1, .margin = 1 },
    .{ .label = "Large", .size = 4, .spacing = 2, .margin = 2 },
};

const margin_names = [_][]const u8{ "Narrow", "Medium", "Wide", "Widest" };

comptime {
    assert(tab_labels.len == std.enums.values(Tab).len);
    assert(row_height >= style.fingertip);
    assert(row_baseline < row_bar);
    assert(row_bar < row_height);
}

comptime {
    assert(toggle_height + 2 * toggle_reach >= style.fingertip);
    assert(2 * toggle.radius <= toggle_height);
    assert(toggle_height + 2 * toggle_reach <= switch_step);
}

comptime {
    assert(tabs_height >= style.fingertip);
    assert(family_height >= style.fingertip);
    assert(family_reach_above <= tabs_gap);
    assert(family_top + family_rows * family_height <= switches_top(.font) - toggle_reach);
    assert(spacing_row.top + row_height <= margin_row.top);
    assert(margin_row.top + row_height <= switches_top(.layout));
    assert(size_row.top + row_height <= height_for(.font));
    assert(theme_note_baseline < height_for(.themes));
    assert(running_height >= style.fingertip);
    assert(running_top + running_height + sheet_edge <= height_for(.themes));
}

comptime {
    for (switches, 0..) |sw, i| {
        var slot: u32 = 0;
        for (switches[0..i]) |before| slot += @intFromBool(before.tab == sw.tab);
        const at = slot_top(sw.tab, slot);
        assert(at + toggle_height + toggle_reach <= height_for(sw.tab));
        const taps_top = at - toggle_reach;
        const taps_end = at + toggle_height + toggle_reach;
        for ([_]Row{ size_row, spacing_row, margin_row }) |row| {
            const apart = taps_end <= row.top or row.top + row_height <= taps_top;
            if (sw.tab == slider_tab(row.slider)) assert(apart);
        }
    }
    for (std.enums.values(Tab)) |tab| assert(height_for(tab) <= max_height);
}

comptime {
    assert(margin + themes_width <= screen_width - margin);
    for (themes) |t| {
        assert(t.size < settings_model.sizes.len);
        assert(t.spacing < settings_model.spacings.len);
        assert(t.margin < settings_model.margins.len);
    }
    for (themes[0 .. themes.len - 1], themes[1..]) |smaller, larger| {
        assert(smaller.size < larger.size);
    }
    assert(margin_names.len == settings_model.margins.len);
}

comptime {
    assert(family_columns_builtin * family_rows >= settings_model.builtin_families.len);
    assert(family_columns_builtin * (family_rows - 1) < settings_model.builtin_families.len);
    assert(family_cells_max - 1 > settings_model.builtin_families.len);
}

fn row_slider(r: Row) slider.Slider {
    assert(r.steps >= 2);
    assert(r.top >= content_top);
    const inset = style.slider_inset;
    return .{ .left = inset, .right = screen_width - inset, .y = r.top + row_bar };
}

/// Where a tap sets a row's slider to `step`: on its tick, down the row's middle.
pub fn step_place(r: Row, step: u32) style.Point {
    assert(step < r.steps);
    const x = slider.knob_at(row_slider(r), step, r.steps - 1);
    const point: style.Point = .{ .x = @intCast(x), .y = row_middle(r) };
    assert(step_at(r, point.x) == step);
    const at = control_hit(slider_tab(r.slider), .{}, point.x, point.y).?;
    assert(std.meta.eql(at, slider_hit(r.slider)));
    return point;
}

fn slider_hit(s: Slider) Hit {
    return switch (s) {
        .text_size => .text_size,
        .spacing => .spacing,
        .margins => .margins,
    };
}

/// The middle of the typefaces' grid's cell `cell`, counted from its page's first, on the
/// Font tab, with `families` on it.
pub fn family_place(families: Families, cell: u32) style.Point {
    const grid: Grid = .{ .families = families };
    const cols = family_columns(families);
    assert(cell < cols * family_rows);
    const width: i32 = @intCast(family_width(families));
    const col: i32 = @intCast(cell % cols);
    const row: i32 = @intCast(cell / cols);
    const point: style.Point = .{
        .x = margin + col * width + @divTrunc(width, 2),
        .y = family_top + row * family_height + family_height / 2,
    };
    const expected: Hit = if (families_paged(families) and cell == families_per_page(families))
        .more_families
    else
        .{ .family = cell };
    assert(std.meta.eql(control_hit(.font, grid, point.x, point.y).?, expected));
    return point;
}

/// Step for a finger at `x` on a row's slider.
pub fn step_at(r: Row, x: i32) u32 {
    const step = slider.value_at(row_slider(r), x, r.steps - 1);
    assert(step < r.steps);
    return step;
}

fn within(y: i32, from: i32, size: i32) bool {
    assert(size > 0);
    return y >= from and y < from + size;
}

/// Whether `y` is in the taps of the switch drawn from `toggle_top`: a fingertip about it.
fn on_toggle(y: i32, toggle_top: i32) bool {
    assert(toggle_top >= content_top);
    return within(y, toggle_top - toggle_reach, toggle_height + 2 * toggle_reach);
}

/// The middle of a tab's taps, a theme's, a switch's or Running's, on tab `tab` as a family
/// with `offers` shows it. `family_place` and `step_place` place the rest.
pub fn place(comptime offers: Offers, tab: Tab, h: Hit) style.Point {
    const point: style.Point = switch (h) {
        .tab => |t| tab: {
            const cell: i32 = screen_width / tab_labels.len;
            const index: i32 = @intCast(@backingInt(t));
            break :tab .{ .x = index * cell + @divTrunc(cell, 2), .y = top + tabs_height / 2 };
        },
        .running => running: {
            assert(tab == .themes);
            const y = running_top + running_height / 2;
            break :running .{ .x = margin + themes_width / 2, .y = y };
        },
        .theme => |i| theme: {
            assert(tab == .themes);
            assert(i < themes.len);
            const left: i32 = margin + @as(i32, @intCast(i)) * (theme_width + theme_gap);
            break :theme .{ .x = left + theme_width / 2, .y = theme_top + theme_height / 2 };
        },
        .toggle => |i| toggle_place: {
            assert(switch_shown(offers, i));
            assert(switches[i].tab == tab);
            const y: i32 = @intCast(switch_top(offers, i) + toggle_height / 2);
            break :toggle_place .{ .x = screen_width / 2, .y = y };
        },
        .none, .family, .more_families, .text_size, .spacing, .margins => unreachable,
    };
    assert(std.meta.eql(hit(offers, tab, .{}, point.x, point.y, false), h));
    return point;
}

/// The typefaces offered, and the first of them the grid's page shows.
pub const Grid = struct {
    families: Families = .{},
    first: u32 = 0,
};

/// What a tap at `x`, `y` on tab `tab` is on, as a family with `offers` shows the sheet for
/// a book laid out by its file (`fixed`), or one that isn't.
pub fn hit(comptime offers: Offers, tab: Tab, grid: Grid, x: i32, y: i32, fixed: bool) Hit {
    if (y >= top + tabs_height and kept_by_file(tab, fixed)) return .none;
    if (control_hit(tab, grid, x, y)) |h| return h;
    for (switches, 0..) |sw, i| {
        if (sw.tab != tab or !switch_shown(offers, @intCast(i))) continue;
        if (on_toggle(y, @intCast(switch_top(offers, @intCast(i))))) {
            return .{ .toggle = @intCast(i) };
        }
    }
    return .none;
}

/// What a tap at `x`, `y` on tab `tab` is on besides a switch: null for one left to the
/// switches, under every other control.
fn control_hit(tab: Tab, grid: Grid, x: i32, y: i32) ?Hit {
    if (y < top + tabs_height) {
        const cell: i32 = screen_width / tab_labels.len;
        const at = @divTrunc(std.math.clamp(x, @as(i32, 0), screen_width - 1), cell);
        assert(at >= 0);
        assert(at < tab_labels.len);
        return .{ .tab = @fromBackingInt(@intCast(at)) };
    }
    switch (tab) {
        .themes => {
            if (within(y, running_top, running_height)) {
                if (x >= margin and x < margin + themes_width) return .running;
                return .none;
            }
            if (!within(y, theme_top, theme_height)) return .none;
            for (0..themes.len) |i| {
                const left: i32 = margin + @as(i32, @intCast(i)) * (theme_width + theme_gap);
                if (x >= left and x < left + theme_width) return .{ .theme = @intCast(i) };
            }
        },
        .font => {
            const reach = family_reach_above;
            if (within(y, family_top - reach, family_rows * family_height + reach)) {
                return hit_family(grid, x, y);
            }
            if (within(y, size_row.top, row_height)) return .text_size;
        },
        .layout => {
            if (within(y, spacing_row.top, row_height)) return .spacing;
            if (within(y, margin_row.top, row_height)) return .margins;
        },
        .more => {},
    }
    return null;
}

/// Which typeface a tap on the grid is on, or the cell that turns it to the next page: none
/// for a cell left empty.
fn hit_family(grid: Grid, x: i32, y: i32) Hit {
    const families = grid.families;
    assert(grid.first < families.count());
    assert(grid.first % families_per_page(families) == 0);
    const below_top: i32 = @max(y - family_top, 0);
    const row_reached: u32 = @intCast(@divTrunc(below_top, family_height));
    const row = @min(row_reached, family_rows - 1);
    const cols = family_columns(families);
    const in_from_margin: i32 = @max(x - margin, 0);
    const col = @min(@as(u32, @intCast(in_from_margin)) / family_width(families), cols - 1);
    assert(row < family_rows);
    assert(col < cols);
    const i = row * cols + col;
    if (families_paged(families) and i == families_per_page(families)) return .more_families;
    const shown = @min(families_per_page(families), families.count() - grid.first);
    return if (i < shown) .{ .family = grid.first + i } else .none;
}

/// A switch, drawn from `y` down: its pill filled, a white knob at its right, while `on`,
/// or outlined, a black knob at its left.
fn draw_toggle(fonts: Fonts, page: Page, y: u32, label: []const u8, on: bool) !void {
    assert(y >= content_top);
    assert(y + toggle_height <= max_height);
    const baseline = fonts.small.centred_on(@intCast(y + toggle.middle_drop));
    try fonts.small.draw(page, margin, baseline, label);
    const w: f32 = toggle.width;
    const r: f32 = toggle.radius;
    const right: f32 = @floatFromInt(page.width - margin);
    const ends = [2]f32{ right - w + r, right - r };
    const cy: f32 = @floatFromInt(y + toggle.middle_drop);
    const knob_edge_slack = style.stroke;
    const clear_top = y + toggle.middle_drop - @as(u32, @intFromFloat(r)) - knob_edge_slack;
    const clear_height: u32 = @intFromFloat(2 * r + 2 * knob_edge_slack);
    const clear_left: u32 = @intFromFloat(ends[0] - r - knob_edge_slack);
    const clear_width: u32 = @intFromFloat(w + 2 * knob_edge_slack);
    page.fill_rect(clear_left, clear_top, clear_width, clear_height, style.white);
    page.pill(ends[0], ends[1], cy, r, style.black);
    const outline: f32 = style.border;
    const knob_gap: f32 = 2 * style.border;
    if (on) {
        page.pill(ends[1], ends[1], cy, r - knob_gap, style.white);
    } else {
        page.pill(ends[0], ends[1], cy, r - outline, style.white);
        page.pill(ends[0], ends[0], cy, r - outline - knob_gap, style.black);
    }
}

/// Room for what a slider says: a step's number of all of them, or a spacing.
pub const ValueLabel = [std.fmt.count("{d} of {d}", .{ step_most, step_most })]u8;
const step_most = std.math.maxInt(u32);

/// What a slider is set to, in words or numbers a reader knows.
pub fn value_label(buf: *ValueLabel, r: Row, value: u32) []const u8 {
    assert(r.steps >= 2);
    assert(value < r.steps);
    return switch (r.slider) {
        .text_size => line_of(buf, "{d} of {d}", .{ value + 1, r.steps }),
        .spacing => line_of(buf, "{d:.2}", .{settings_model.spacings[value]}),
        .margins => margin_names[value],
    };
}

/// One slider row, redrawn alone while dragging.
pub fn draw_row(fonts: Fonts, page: Page, r: Row, value: u32, mono: bool) !void {
    assert(r.top >= content_top);
    assert(r.top + row_height <= max_height);
    page.fill_rect(0, r.top, page.width, row_height, style.white);
    try fonts.small.draw(page, margin, @intCast(r.top + row_baseline), r.label);
    var buf: ValueLabel = undefined;
    const shown = value_label(&buf, r, value);
    const right: f32 = @floatFromInt(page.width - margin);
    const shown_left = right - try fonts.small.measure(shown);
    try fonts.small.draw(page, shown_left, @intCast(r.top + row_baseline), shown);
    const bar = row_slider(r);
    const max: u32 = r.steps - 1;
    const knob = slider.knob_at(bar, value, max);
    slider.draw(page, bar, knob);
    slider.draw_ticks(page, bar, max, knob);
    if (mono) page.threshold(r.top, row_height);
}

fn draw_tabs(fonts: Fonts, page: Page, tab: Tab) !void {
    assert(@backingInt(tab) < tab_labels.len);
    const cell: u32 = page.width / @as(u32, tab_labels.len);
    assert(cell * tab_labels.len <= page.width);
    for (tab_labels, 0..) |label, i| {
        const left: u32 = @as(u32, @intCast(i)) * cell;
        const active = i == @backingInt(tab);
        const centre: f32 = @floatFromInt(left + cell / 2);
        const baseline = fonts.small.centred_baseline(top, tabs_height);
        const underline: u32 = @intCast(baseline + tab_label.underline_below);
        try draw.choice(fonts, page, centre, .center, baseline, label, active, underline);
        const inset = tab_label.tint_inset;
        if (!active) fonts.small.fade(page, left + inset, baseline, cell - 2 * inset, style.faded);
    }
    page.fill_rect(0, top + tabs_height - style.stroke, page.width, style.fine_line, style.rule);
}

fn draw_themes(fonts: Fonts, page: Page, chosen: settings_model.Settings) !void {
    var active_count: u32 = 0;
    for (themes, 0..) |t, i| {
        const left: u32 = margin + @as(u32, @intCast(i)) * (theme_width + theme_gap);
        const active = chosen.size == t.size and
            chosen.spacing == t.spacing and
            chosen.margin == t.margin;
        active_count += @intFromBool(active);
        try draw_themes_tile(fonts, page, t, left, active);
    }
    assert(active_count <= 1);
    if (active_count == 0) {
        const own_sizes_note = "Using your own settings. Pick a theme to switch to it.";
        try fonts.caption.draw(page, margin, theme_note_baseline, own_sizes_note);
        assert(theme_note_baseline + fonts.caption.descent <= running_top);
        fonts.caption.fade(page, margin, theme_note_baseline, page.width - 2 * margin, style.faded);
    }
}

/// The Running button: running mode on, or, while it's on, off again.
fn draw_running(fonts: Fonts, page: Page, running: bool) !void {
    const width = themes_width;
    const edge: u32 = if (running) chosen_edge else style.stroke;
    draw.box_with(page, margin, running_top, width, running_height, edge, style.button_corner);
    const label = if (running) "Stop running" else "Running";
    const note = if (running)
        "Back to the page"
    else
        "A sentence at a time, large and still, at your pace, for a treadmill";
    const text_left = margin + running_text_inset;
    const label_baseline = running_top + running_label_drop;
    const note_baseline = running_top + running_note_drop;
    const text_room: f32 = @floatFromInt(width - 2 * running_text_inset);
    assert(@as(i64, label_baseline) - fonts.title.ascent >= running_top + edge);
    const label_foot = @as(i64, label_baseline) + fonts.title.descent;
    assert(label_foot <= @as(i64, note_baseline) - fonts.caption.cap_height);
    const note_foot = @as(i64, note_baseline) + fonts.caption.descent + edge;
    assert(note_foot <= running_top + running_height);
    assert(try fonts.title.measure(label) <= text_room);
    assert(try fonts.caption.measure(note) <= text_room);
    try fonts.title.draw(page, text_left, label_baseline, label);
    try fonts.caption.draw(page, text_left, note_baseline, note);
}

/// One theme's tile: rounded, with a thick edge and a tick in its corner when in use.
fn draw_themes_tile(fonts: Fonts, page: Page, t: Theme, left: u32, active: bool) !void {
    assert(left >= margin);
    assert(left + theme_width <= screen_width - margin);
    const edge: u32 = if (active) chosen_edge else style.stroke;
    draw.box_with(page, left, theme_top, theme_width, theme_height, edge, style.button_corner);
    const gap: u32 = tile.line_gap + t.spacing * tile.line_gap_step;
    const inset: u32 = tile.lines_inset + t.margin * tile.lines_inset_step;
    const thick: u32 = tile.line_thick + t.size * tile.line_thick / tile.size_largest;
    var y: u32 = theme_top + tile.lines_top;
    while (y < theme_top + tile.lines_bottom) : (y += gap + thick) {
        page.fill_rect(left + inset, y, theme_width - 2 * inset, thick, style.quiet);
    }
    const tick = tile.tick_inset;
    if (active) icons.check(page, @floatFromInt(left + theme_width - tick), theme_top + tick);
    const centre: f32 = @floatFromInt(left + theme_width / 2);
    try draw.centered(fonts.small, page, centre, theme_top + tile.label_drop, t.label);
}

/// The page of the typefaces' grid from `fonts.family_first`, and the size row.
fn draw_font(fonts: Fonts, page: Page, chosen: settings_model.Settings) !void {
    const families = fonts.family_names;
    const first = fonts.family_first;
    const per_page = families_per_page(families);
    assert(first % per_page == 0);
    assert(first < families.count());
    const shown = @min(per_page, families.count() - first);
    for (0..shown) |cell| {
        const index: u32 = first + @as(u32, @intCast(cell));
        const own = if (cell < fonts.families.len) fonts.families[cell] else null;
        const name = families.names[index];
        const is_chosen = index == chosen.family_index(families);
        try draw_family(fonts, page, @intCast(cell), name, own, is_chosen);
    }
    if (families_paged(families)) try draw_family_pager(fonts, page, first);
    try draw_row(fonts, page, size_row, chosen.size, false);
}

/// The grid's last cell, when it turns the page: "2 of 3" and an arrow, as every list shown a
/// page at a time has.
fn draw_family_pager(fonts: Fonts, page: Page, first: u32) !void {
    const families = fonts.family_names;
    const per_page = families_per_page(families);
    assert(families_paged(families));
    assert(first % per_page == 0);
    const count: u32 = @intCast(families.count());
    const pages = div_ceil(u32, count, per_page);
    assert(pages > 1);
    var buffer: [32]u8 = undefined;
    const label = try std.fmt.bufPrint(&buffer, "{d} of {d}", .{ first / per_page + 1, pages });
    try draw_family(fonts, page, per_page, label, null, false);
    const cols = family_columns(families);
    const left: f32 = @floatFromInt(margin + per_page % cols * family_width(families));
    const cell_top = family_top + per_page / cols * family_height;
    const mid: f32 = @floatFromInt(cell_top + family_height / 2);
    const x = left + try fonts.small.measure(label) + pager_arrow_gap;
    const h = pager_arrow_half;
    page.stroke(x - h, mid - 2 * h, x + h, mid, pager_arrow_stroke);
    page.stroke(x + h, mid, x - h, mid + 2 * h, pager_arrow_stroke);
}

/// A typeface's name in cell `cell` of the grid, in `own` when it's loaded, else in the
/// interface's; underlined when chosen.
fn draw_family(
    fonts: Fonts,
    page: Page,
    cell: u32,
    name: []const u8,
    own: ?*Font,
    chosen: bool,
) !void {
    const families = fonts.family_names;
    const cols = family_columns(families);
    const row: u32 = cell / cols;
    const left: u32 = margin + cell % cols * family_width(families);
    const y = family_top + row * family_height;
    assert(row < family_rows);
    assert(name.len > 0);
    if (own) |font| {
        const avail: f32 = @floatFromInt(family_width(families) - family_name_gap);
        const baseline = font.centred_baseline(@intCast(y), family_height);
        try draw.clipped(font, page, @floatFromInt(left), baseline, name, avail);
        if (chosen) {
            const width: u32 = @intFromFloat(@min(try font.measure(name), avail));
            const underline: u32 = @intCast(baseline + family_underline_below);
            page.fill_rect(left, underline, width, style.underline, style.black);
        }
    } else {
        const x: f32 = @floatFromInt(left);
        const baseline = fonts.small.centred_baseline(@intCast(y), family_height);
        const underline: u32 = @intCast(baseline + family_underline_below);
        try draw.choice(fonts, page, x, .left, baseline, name, chosen, underline);
    }
}

/// Whether tab `tab` sets what a book laid out by its file (`fixed`, a PDF) keeps itself: its
/// typefaces and its layout.
pub fn kept_by_file(tab: Tab, fixed: bool) bool {
    return fixed and (tab == .font or tab == .layout);
}

/// What a tab the file keeps says, in place of its controls.
pub const kept_note = "A PDF keeps its own fonts and layout.";

/// The sheet open on tab `tab`, as a family with `offers` shows it: for a book laid out by its
/// file (`fixed`), `kept_note` on the tabs its file keeps.
pub fn render(
    comptime offers: Offers,
    fonts: Fonts,
    page: Page,
    tab: Tab,
    chosen: settings_model.Settings,
    running: bool,
    fixed: bool,
) !void {
    const height = height_for(tab);
    assert(height > top);
    page.fill_rect(0, top, page.width, height - top, style.white);
    page.fill_rect(0, height - sheet_edge, page.width, sheet_edge, style.black);
    try draw_tabs(fonts, page, tab);
    if (kept_by_file(tab, fixed)) {
        const baseline = fonts.small.centred_on(@intCast(content_top + toggle.middle_drop));
        try fonts.small.draw(page, margin, baseline, kept_note);
        return;
    }
    switch (tab) {
        .themes => {
            try draw_themes(fonts, page, chosen);
            try draw_running(fonts, page, running);
        },
        .font => try draw_font(fonts, page, chosen),
        .layout => {
            try draw_row(fonts, page, spacing_row, chosen.spacing, false);
            try draw_row(fonts, page, margin_row, chosen.margin, false);
        },
        .more => {},
    }
    inline for (switches, 0..) |sw, i| {
        if (sw.tab == tab and switch_shown(offers, i)) {
            const on = is_on(i, chosen);
            const label = comptime offers_model.worded(offers, sw.label);
            try draw_toggle(fonts, page, switch_top(offers, i), label, on);
        }
    }
}

/// A family that offers everything, for the tests.
const every: Offers = .{
    .has = .full,
    .device_word = "reader",
    .store_library = "shop",
    .home_name = "Home",
};

/// The middle of switch `i`, as a family that offers everything shows it.
fn test_switch_middle(i: u32) i32 {
    return @intCast(switch_top(every, i) + toggle_height / 2);
}

const test_x = screen_width / 2;
/// The device's typefaces alone.
const device_families: Families = .{};

test "with the reader's own typefaces, three to a row, a cell past the last is none" {
    const families = Families.offer(&(settings_model.builtin_families ++ .{"Literata"}));
    const grid: Grid = .{ .families = families };
    comptime assert(settings_model.builtin_families.len + 1 < family_cells_max);
    try std.testing.expectEqual(@as(u32, family_cells_max), families_per_page(families));
    for (0..family_cells_max) |index| {
        const cell: u32 = @intCast(index);
        const shown = cell < families.count();
        const column = family_place(families, cell % family_columns_with_own);
        const row = family_place(families, cell - cell % family_columns_with_own);
        const want: Hit = if (shown) .{ .family = cell } else .none;
        try std.testing.expectEqual(want, hit(every, .font, grid, column.x, row.y, false));
    }
    const first = family_place(families, 0);
    const fourth = family_place(families, family_columns_with_own);
    try std.testing.expectEqual(first.x, fourth.x);
    try std.testing.expect(fourth.y > first.y);
}

/// Names for the reader's own typefaces in the tests, as many as they offer.
const test_own_names = [_][]const u8{ "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K" };

test "with more typefaces than cells, the last cell turns the page, round to the first" {
    const families = Families.offer(&(settings_model.builtin_families ++ test_own_names));
    const grid: Grid = .{ .families = families };
    const per_page: u32 = family_cells_max - 1;
    comptime assert(settings_model.builtin_families.len + test_own_names.len > 2 * per_page);
    const last = family_place(families, per_page);
    try std.testing.expectEqual(Hit.more_families, hit(every, .font, grid, last.x, last.y, false));
    const before = family_place(families, per_page - 1);
    const before_hit: Hit = .{ .family = per_page - 1 };
    try std.testing.expectEqual(before_hit, hit(every, .font, grid, before.x, before.y, false));
    try std.testing.expectEqual(per_page, families_per_page(families));
    var first: u32 = 0;
    while (first + per_page < families.count()) : (first += per_page) {
        try std.testing.expectEqual(first + per_page, next_family_page(families, first));
        try std.testing.expectEqual(first, family_page_of(families, first + per_page - 1));
    }
    try std.testing.expectEqual(@as(u32, 0), next_family_page(families, first));
    try std.testing.expectEqual(first, family_page_of(families, families.count() - 1));
}

test "a cell of the second page of typefaces counts on from that page's first" {
    const families = Families.offer(&(settings_model.builtin_families ++ test_own_names));
    const per_page: u32 = family_cells_max - 1;
    const on_second: Grid = .{ .families = families, .first = per_page };
    const second = family_place(families, 1);
    const want: Hit = .{ .family = per_page + 1 };
    try std.testing.expectEqual(want, hit(every, .font, on_second, second.x, second.y, false));
}

test "a cell the last page leaves empty is no typeface" {
    const own_count = family_cells_max + 1 - settings_model.builtin_families.len;
    comptime assert(own_count <= test_own_names.len);
    const own = test_own_names[0..own_count].*;
    const families = Families.offer(&(settings_model.builtin_families ++ own));
    const per_page: u32 = family_cells_max - 1;
    try std.testing.expectEqual(@as(u32, family_cells_max + 1), families.count());
    try std.testing.expectEqual(per_page, families_per_page(families));
    const last_page: Grid = .{ .families = families, .first = per_page };
    const shown = family_place(families, 1);
    const want: Hit = .{ .family = per_page + 1 };
    try std.testing.expectEqual(want, hit(every, .font, last_page, shown.x, shown.y, false));
    const empty = family_place(families, 2);
    try std.testing.expectEqual(Hit.none, hit(every, .font, last_page, empty.x, empty.y, false));
}

test "the tabs' and the Running button's places are taps on them" {
    for (std.enums.values(Tab)) |open| {
        for (std.enums.values(Tab)) |t| {
            const p = place(every, open, .{ .tab = t });
            try std.testing.expectEqual(Hit{ .tab = t }, hit(every, open, .{}, p.x, p.y, false));
        }
    }
    const run = place(every, .themes, .running);
    try std.testing.expectEqual(Hit.running, hit(every, .themes, .{}, run.x, run.y, false));
}

test "tabs split the top row evenly" {
    const families = device_families;
    const cell = screen_width / tab_labels.len;
    const grid: Grid = .{ .families = families };
    const y = top + tabs_height / 2;
    for (std.enums.values(Tab), 0..) |t, i| {
        const x: i32 = @intCast(i * cell + cell / 2);
        try std.testing.expectEqual(Hit{ .tab = t }, hit(every, .font, grid, x, y, false));
    }
}

test "each tab maps its own controls" {
    const families = device_families;
    const grid: Grid = .{ .families = families };
    for (0..themes.len) |i| {
        const x: i32 = @intCast(margin + i * (theme_width + theme_gap) + theme_width / 2);
        const y = theme_top + theme_height / 2;
        const on_theme = hit(every, .themes, grid, x, y, false);
        try std.testing.expectEqual(Hit{ .theme = @intCast(i) }, on_theme);
    }
    for (0..settings_model.builtin_families.len) |cell| {
        const at = family_place(families, @intCast(cell));
        try std.testing.expectEqual(
            Hit{ .family = @intCast(cell) },
            hit(every, .font, grid, at.x, at.y, false),
        );
    }
    try std.testing.expectEqual(
        Hit.text_size,
        hit(every, .font, grid, test_x, row_middle(size_row), false),
    );
    try std.testing.expectEqual(
        Hit.spacing,
        hit(every, .layout, grid, test_x, row_middle(spacing_row), false),
    );
    try std.testing.expectEqual(
        Hit.margins,
        hit(every, .layout, grid, test_x, row_middle(margin_row), false),
    );
    for (switches, 0..) |sw, i| {
        const y = test_switch_middle(@intCast(i));
        const want: Hit = .{ .toggle = @intCast(i) };
        try std.testing.expectEqual(want, hit(every, sw.tab, grid, test_x, y, false));
    }
    const running_y = running_top + running_height / 2;
    try std.testing.expectEqual(Hit.running, hit(every, .themes, grid, test_x, running_y, false));
}

test "the sheet stays inside itself" {
    try std.testing.expect(size_row.top + row_height <= height_for(.font));
    for (switches, 0..) |sw, i| {
        const bottom = switch_top(every, @intCast(i)) + toggle_height + toggle_reach;
        try std.testing.expect(bottom <= height_for(sw.tab));
    }
    try std.testing.expect(theme_top + theme_height <= height_for(.themes));
}

test "a switch for a feature not offered isn't shown, and the one under it moves up" {
    const none: Offers = .{
        .has = .empty,
        .device_word = "reader",
        .store_library = "",
        .home_name = "",
    };
    const start = switch_for(.autostart);
    const picture = switch_for(.lock_picture);
    try std.testing.expectEqual(start + 1, picture);
    try std.testing.expect(!switch_shown(none, start));
    try std.testing.expect(switch_shown(none, picture));
    try std.testing.expectEqual(switch_top(every, start), switch_top(none, picture));
    const y = test_switch_middle(start);
    try std.testing.expectEqual(Hit{ .toggle = picture }, hit(none, .more, .{}, test_x, y, false));
}

test "switches and fonts take a fingertip of height" {
    const families = device_families;
    const bold = switch_for(.bold);
    const grid: Grid = .{ .families = families };
    const bold_top: i32 = @intCast(switch_top(every, bold));
    const reach: i32 = toggle_reach;
    const up_to_grid = bold_top - family_gap;
    const up = hit(every, .font, grid, test_x, up_to_grid, false);
    try std.testing.expectEqual(Hit{ .toggle = bold }, up);
    const bold_foot = bold_top + toggle_height + reach - 1;
    const foot = hit(every, .font, grid, test_x, bold_foot, false);
    try std.testing.expectEqual(Hit{ .toggle = bold }, foot);
    const clock = switch_for(.clock);
    const clock_top: i32 = @intCast(switch_top(every, clock));
    const clock_reach = clock_top - reach + 1;
    const clock_hit = hit(every, .more, grid, test_x, clock_reach, false);
    try std.testing.expectEqual(Hit{ .toggle = clock }, clock_hit);
    const first = family_place(families, 0);
    const above: i32 = family_top - family_reach_above + 1;
    try std.testing.expectEqual(Hit{ .family = 0 }, hit(every, .font, grid, first.x, above, false));
}

test "sliders say what they're set to" {
    var buf: ValueLabel = undefined;
    try std.testing.expectEqualStrings("1.35", value_label(&buf, spacing_row, 1));
    try std.testing.expectEqualStrings("Narrow", value_label(&buf, margin_row, 0));
    try std.testing.expectEqualStrings("3 of 6", value_label(&buf, size_row, 2));
}

test "every control on every tab takes a fingertip of taps, top to bottom" {
    const families = device_families;
    const first_column_x: i32 = @intCast(margin + family_width(families) / 2);
    const grid: Grid = .{ .families = families };
    for (std.enums.values(Tab)) |tab| {
        var run_start: i32 = 0;
        var run_hit: Hit = .none;
        const foot: i32 = @intCast(height_for(tab));
        var y: i32 = 0;
        while (y <= foot) : (y += 1) {
            const h = if (y < foot) hit(every, tab, grid, first_column_x, y, false) else Hit.none;
            if (std.meta.eql(h, run_hit)) continue;
            if (run_hit != .none) {
                try std.testing.expect(y - run_start >= style.fingertip);
            }
            run_start = y;
            run_hit = h;
        }
    }
}

test "a switch and the slider row next to it each take all their own taps" {
    const families = device_families;
    const bold_starts = switch_for(.bold_starts);
    const grid: Grid = .{ .families = families };
    const bold_starts_top = switch_top(every, bold_starts);
    const bold_starts_end: i32 = @intCast(bold_starts_top + toggle_height + toggle_reach);
    const last_tap = bold_starts_end - 1;
    try std.testing.expectEqual(
        Hit{ .toggle = bold_starts },
        hit(every, .font, grid, test_x, last_tap, false),
    );
    const past = hit(every, .font, grid, test_x, bold_starts_end, false);
    try std.testing.expectEqual(Hit.text_size, past);
    const left_align = switch_for(.left_align);
    const left_align_top: i32 = @intCast(switch_top(every, left_align) - toggle_reach);
    try std.testing.expectEqual(
        Hit{ .toggle = left_align },
        hit(every, .layout, grid, test_x, left_align_top, false),
    );
    const above = hit(every, .layout, grid, test_x, left_align_top - 1, false);
    try std.testing.expectEqual(Hit.margins, above);
}

test "a book laid out by its file keeps its font and layout tabs to itself, the rest as ever" {
    const grid: Grid = .{ .families = Families.offer(&settings_model.builtin_families) };
    const size_tap = row_middle(size_row);
    try std.testing.expectEqual(Hit.text_size, hit(every, .font, grid, test_x, size_tap, false));
    try std.testing.expectEqual(Hit.none, hit(every, .font, grid, test_x, size_tap, true));
    const margins_tap = row_middle(margin_row);
    try std.testing.expectEqual(Hit.none, hit(every, .layout, grid, test_x, margins_tap, true));
    const tab = place(every, .font, .{ .tab = .themes });
    try std.testing.expectEqual(Hit{ .tab = .themes }, hit(every, .font, grid, tab.x, tab.y, true));
    try std.testing.expect(kept_by_file(.font, true));
    try std.testing.expect(!kept_by_file(.themes, true));
    try std.testing.expect(!kept_by_file(.font, false));
}
