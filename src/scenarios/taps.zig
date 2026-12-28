//! The scenarios' touches, by what they're on: a page's turns and top, the toolbar's
//! tools, a card's rows, the keyboard's keys, running's taps. Each is worked out from
//! where its screen says its control is (screens/places.zig), so the scenarios follow
//! the layout.
const std = @import("std");
const assert = std.debug.assert;
const input_mod = @import("../input/action.zig");
const library_ui = @import("../ui/library.zig");
const card = @import("../ui/card.zig");
const draw = @import("../ui/draw.zig");
const menu_ui = @import("../ui/menu.zig");
const style = @import("../ui/style.zig");
const toolbar = @import("../ui/toolbar.zig");
const aa = @import("../ui/aa.zig");
const book_model = @import("../model/book.zig");
const goto_ui = @import("../ui/goto.zig");
const run_mode = @import("../screens/reader/run.zig");
const reader = @import("../screens/reader.zig");
const places = @import("../screens/places.zig");
const panel = @import("../screens/panel.zig");
const run_view = @import("../screens/reader/run_view.zig");
const definition_ui = @import("../ui/definition.zig");
const keyboard = @import("../ui/keyboard.zig");
const platform = @import("../platform.zig");
const wifi_pause = @import("../model/wifi_pause.zig");
const device = @import("../model/device.zig");

const offers = platform.offers;

pub const Step = input_mod.Step;
pub const width = style.screen_width;
pub const height = style.screen_height;

/// Row `i` of a card of `rows`.
pub fn card_row(rows: u32, i: u32) Step {
    assert(rows > 0);
    assert(i < rows);
    return tap_on(card.place(rows, i));
}
/// A control, tapped in the middle of its taps (screens/places.zig).
pub fn tap_on(p: style.Point) Step {
    return tap(p.x, p.y);
}
/// A tool of the toolbar's top row.
pub fn tool(h: toolbar.Hit) Step {
    return tap_on(toolbar.place(h).?);
}
pub const highlight_button = tap_on(definition_ui.place(.highlight)); // On the definition sheet
pub const above_sheet = tap_on(card.place_above());
/// A tap on the Aa sheet's text size slider, on step `step`; the Font tab's open.
pub fn size_step(comptime step: u32) Step {
    return tap_on(aa.step_place(aa.size_row, step));
}
pub const largest_size = size_step(aa.size_row.steps - 1);

pub fn tap(x: i32, y: i32) Step {
    // A tap the script makes lands on the screen
    assert(x >= 0);
    assert(x < width);
    assert(y >= 0);
    assert(y < height);
    return .{ .act = .{ .tap = .{ .x = x, .y = y, .us = 0 } } };
}
pub fn hold(x: i32, y: i32) Step {
    // A hold the script makes lands on the screen
    assert(x >= 0);
    assert(x < width);
    assert(y >= 0);
    assert(y < height);
    return .{ .act = .{ .hold = .{ .x = x, .y = y, .us = 0 } } };
}
/// Finger `slot` landing on `p`, moving to it, or lifting from it (action.zig `Finger`).
pub fn finger(slot: u8, how: @FieldType(input_mod.Finger, "how"), p: style.Point) Step {
    assert(p.x >= 0);
    assert(p.y >= 0);
    return .{ .finger = .{ .slot = slot, .how = how, .x = p.x, .y = p.y } };
}
/// The finger leaving the glass, as it does after a hold.
pub const lift: Step = .{ .act = .drag_end };
pub fn swipe(direction: i32) Step {
    assert(direction != 0); // Forward or back, never neither
    assert(direction >= -1);
    assert(direction <= 1);
    return .{ .act = .{ .swipe = .{ .direction = direction, .us = 0, .held_us = 0 } } };
}
/// `step`'s touch made at the same moment as the one before: waiting on the panel while
/// noface was still answering that one.
pub fn queued(step: Step) Step {
    assert(step == .act); // A touch, not a wait
    return .{ .act_queued = step.act };
}
pub fn wait(ms: u64) Step {
    assert(ms > 0);
    assert(ms <= 3_600_000); // A scenario spans minutes, not hours
    return .{ .wait_ms = ms };
}

/// How long a scenario waits after a touch for what it set going to end: a full
/// refresh (under half a second on any panel), the screen's work after it's shown
/// (screens/screen.zig `after_shown_us`) and the pages either side drawn ahead, with
/// room to spare, so a check never reads a screen still on its way.
pub const settle_ms = 2_000;
pub const settle = wait(settle_ms);

/// The lock screen shown and settled, and drawn again each time the device's own
/// software paints over it as it locks (`Input.lock_repaints`).
pub const lock_shown = wait(lock_shown_ms);
pub const lock_shown_ms = settle_ms + lock_repaints_ms;
const lock_repaints_ms = platform.Input.lock_repaints.count *
    platform.Input.lock_repaints.gap_us / std.time.us_per_ms;

/// A minute: reading time counted, a page looked at that long.
pub const a_minute = wait(std.time.ms_per_min);

/// Past when noface pauses Wi-Fi in a book (`wifi_pause.after_us`), at the book's next
/// look at it, the device's answer to its ask looked at (`wifi_saver.check_us`), and the
/// screen settled.
pub const past_wifi_pause = wait(past_wifi_pause_ms);
pub const past_wifi_pause_ms = wifi_pause_ms + book_look_ms + wifi_answer_ms + settle_ms;
/// The longest till a book next looks at the pause (screens/reader.zig `clock_check_us`).
const book_look_ms = reader.clock_check_us / std.time.us_per_ms;
/// A quick look into a book: half the time before noface pauses Wi-Fi.
pub const quick_look = wait(wifi_pause_ms / 2);
pub const wifi_pause_ms = wifi_pause.after_us / std.time.us_per_ms;
const wifi_answer_ms = platform.wifi_saver.check_us / std.time.us_per_ms;
/// Past when noface pauses Wi-Fi again in a book after a sync asked on waking: the time
/// its downloads are given (`wifi_pause.download_watch_us`), a pause's retry
/// (`wifi_pause.retry_us`), the book's next look, the device's answer looked at, and the
/// screen settled.
pub const past_sync_downloads = wait(past_sync_downloads_ms);
pub const past_sync_downloads_ms = sync_downloads_ms + retry_ms + book_look_ms +
    wifi_answer_ms + settle_ms;
const sync_downloads_ms = wifi_pause.download_watch_us / std.time.us_per_ms;
const retry_ms = wifi_pause.retry_us / std.time.us_per_ms;

comptime {
    assert(lock_repaints_ms < std.time.ms_per_min); // A lock screen's paints are seconds
    assert(settle_ms < wifi_pause_ms / 2); // A quick look still settles the book
}
pub const lock_it: Step = .{ .act = .lock };

/// Taps on the keyboard typing `word`: its letters' keys, and the space bar for a space.
pub fn typed(comptime word: []const u8) [word.len]Step {
    var steps: [word.len]Step = undefined;
    for (word, &steps) |char, *step| {
        const key: keyboard.Key = if (char == ' ') .space else .{ .char = char };
        step.* = tap_on(keyboard.place(key));
    }
    return steps;
}
pub const backspace = tap_on(keyboard.place(.backspace));
pub const enter = tap_on(keyboard.place(.enter));
pub const wake: Step = .{ .act = .unlock };
/// The device woken, heard in the same read as the lock just played: a lock and its
/// wake told at once, as one whose lock went unheard is (kindle/events.zig `power_told`).
pub const woken_at_once: Step = .{ .act_queued = .unlock };
/// The longest a wake may take to be shown where nothing of the device's own was drawn
/// over noface's screen: less than its longest full refresh, which a wait for the
/// driver takes (harness.zig `panel_driver_us`), so no such wait comes before it.
pub const woke_shown_ms_max = device.refreshes(device.target).full_ms_max;
/// The quick panel pulled down from the top, and its way out to the device's own
/// screens, which leaves noface: only where the family offers one (`.home`).
pub const pull_down: Step = .{ .act = .pull };
pub const panel_home: ?Step = if (menu_ui.place(panel.over_book, .home)) |p| tap_on(p) else null;
/// The quick panel over a book closed, below it, as every family's panel closes.
pub const panel_close = tap_on(menu_ui.place(panel.over_book, .close).?);
/// The Sources page, from the library's panel: the menu's corner, then its tile, each
/// seen first.
pub const open_sources = [_]Step{
    tap_on(library_ui.place(.menu)),
    settle,
    tap_on(menu_ui.place(panel.over_library, .sources).?),
    settle,
};
/// The Sources page's first list's row.
pub const sources_first = tap_on(goto_ui.lines.place(.{ .row = 0 }));
/// Series… on a book's card, held in the library: the row over its last, Hide, after
/// Mark as read (and Remove, for a store's book, above it). Then the series lists'
/// second row, "Not in a series", and "Library" along their top.
pub const book_series = card_row(3, 1);
pub const not_in_a_series = tap_on(goto_ui.lines.place(.{ .row = 1 }));
pub const list_back_to_library = tap_on(goto_ui.lines.place(.close));
/// Between the arrows of the library's pager, where a finger does nothing.
pub const pager_count: style.Point = .{
    .x = width / 2,
    .y = (draw.bottom_pager.top + draw.bottom_pager.bottom) / 2,
};
pub const forward = tap_on(places.page.forward);
pub const back = tap_on(places.page.back);
pub const top = tap_on(places.page.top);
pub const page_middle = tap_on(places.page.middle);
/// A tap on the page clear of a held word near its top and the handles of its
/// highlight, which lets the highlight go: the page's middle (checked by `word_held`).
pub const away_from_word = page_middle;
/// The middle column while running, which pauses and carries on.
pub const running_middle = tap_on(places.running_mode.middle);
/// Running mode on, from the page: the toolbar, its Aa sheet, the Themes tab, and the
/// Running button under its tiles. Then, while running, a tap in the pause band and the
/// pause card's rows.
pub const text_settings_button = tool(.text);
pub const themes_tab = tap_on(aa.place(offers, .themes, .{ .tab = .themes }));
pub const font_tab = tap_on(aa.place(offers, .themes, .{ .tab = .font }));
pub const running_button = tap_on(aa.place(offers, .themes, .running));
pub const start_running = [_]Step{ top, text_settings_button, themes_tab, running_button };
pub const pause_tap = tap_on(places.running_mode.top);
/// The pause button, at the left of running's footer (screens/reader/run.zig).
pub const pause_button = tap_on(run_view.pause_place(height));
pub const pause_resume = pause_row(.resume_running);
pub const pause_text_settings = pause_row(.text_settings);
pub const pause_stop = pause_row(.stop);

/// Every control of the reader's toolbar a book offers, each closed again, then a lock
/// and reading on: what any book, however odd, takes without stopping.
pub const every_control = [_]Step{
    forward,                                         back,
    swipe(1),                                        swipe(-1),
    top,                                             tool(.bookmark),
    tool(.bookmark),                                 tool(.chapter_next),
    tool(.chapter_prev),                             tool(.goto),
    tap_on(goto_ui.lines.place(.{ .tab = .notes })), tap_on(goto_ui.lines.place(.close)),
    page_middle,                                     lock_it,
    lock_shown,                                      wake,
    forward,
};
/// Running through a book: a minute of it, a phrase on and back, paused and carried
/// on, then stopped.
pub const running_through = start_running ++ [_]Step{
    wait(std.time.ms_per_min), forward,                       back,      pause_tap,
    pause_resume,              wait(std.time.ms_per_min / 2), pause_tap, pause_stop,
};

/// The pause card's row for `choice`, its rows in the order of its choices.
fn pause_row(choice: run_mode.Paused) Step {
    const rows: u32 = std.enums.values(run_mode.Paused).len;
    return card_row(rows, @backingInt(choice));
}

/// A finger moved, still down, to the middle of `word`.
pub fn drag_to(word: book_model.Word) Step {
    assert(word.w > 0);
    assert(word.h > 0);
    const x = word.x + @divTrunc(word.w, 2);
    const y = word.y + @divTrunc(word.h, 2);
    return .{ .act = .{ .drag = .{ .x = x, .y = y } } };
}

/// A tap in the middle of `r`.
pub fn tap_in(r: library_ui.Rect) Step {
    assert(r.w > 0);
    assert(r.h > 0);
    return tap(@intCast(r.x + r.w / 2), @intCast(r.y + r.h / 2));
}

/// A hold in the middle of `r`.
pub fn hold_in(r: library_ui.Rect) Step {
    assert(r.w > 0);
    assert(r.h > 0);
    return hold(@intCast(r.x + r.w / 2), @intCast(r.y + r.h / 2));
}

comptime {
    // A tap on the left third of a page goes back, the rest forward
    assert(back.act.tap.x < width / 3);
    assert(forward.act.tap.x >= width / 3);
    // `top` opens the toolbar; the middle of the page is outside it, and closes it
    assert(top.act.tap.y < toolbar.top_height);
    assert(page_middle.act.tap.y > toolbar.top_height);
    assert(page_middle.act.tap.y < toolbar.bottom_top);
    // A tap above a card of up to two rows closes it
    assert(above_sheet.act.tap.y < card.top(2));
    // The panel's way out, where there is one, is where the scenarios tap it
    if (panel_home) |home| {
        assert(menu_ui.hit(panel.over_book, home.act.tap.x, home.act.tap.y) == .home);
    }
    // The series lists' rows and their way back are where the scenarios tap them
    const none = not_in_a_series.act.tap;
    assert(goto_ui.lines.hit(none.x, none.y, 0, 2).row == 1);
    const back_to_library = list_back_to_library.act.tap;
    assert(goto_ui.lines.hit(back_to_library.x, back_to_library.y, 0, 2) == .close);
    // Aa's Themes tab, and the Running button on it
    const text = text_settings_button.act.tap;
    assert(toolbar.hit(text.x, text.y, null) == .text);
    const tab = themes_tab.act.tap;
    const on_tab = aa.hit(offers, .themes, .{}, tab.x, tab.y, false);
    assert(std.meta.eql(on_tab, aa.Hit{ .tab = .themes }));
    const font = font_tab.act.tap;
    const on_font = aa.hit(offers, .themes, .{}, font.x, font.y, false);
    assert(std.meta.eql(on_font, aa.Hit{ .tab = .font }));
    const run = running_button.act.tap;
    assert(aa.hit(offers, .themes, .{}, run.x, run.y, false) == .running);
    // While running, taps in the top band pause, as `forward` and `back` turn
    assert(pause_tap.act.tap.y < run_mode.pause_band_px);
    assert(forward.act.tap.y >= run_mode.pause_band_px);
}
