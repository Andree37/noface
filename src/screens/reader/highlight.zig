//! Making, extending and deleting highlights on the page.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.highlight);
const drag = @import("../drag.zig");
const book_model = @import("../../model/book.zig");
const draw = @import("../../ui/draw.zig");
const style = @import("../../ui/style.zig");
const Page = @import("../../gfx/page.zig").Page;
const Refresh = @import("../../epd/screen.zig").Refresh;
const highlights = @import("../../model/highlights.zig");
const selection = @import("../../ui/selection.zig");
const app = @import("../../app.zig");
const platform = @import("../../platform.zig");
const placed = @import("../placed.zig");
const screen = @import("../screen.zig");
const sess = @import("session.zig");
const records = @import("records.zig");

pub const bubble_width = style.space.band + style.space.tall;
pub const bubble_height = style.space.band;
/// Between the selection and the Delete bubble.
const bubble_gap = style.space.small;
/// The white edge cleared around the bubble, so it stands off the text under it.
const bubble_border = style.space.hair;
/// How far a glyph may reach past its word's box, at either side.
const glyph_overhang = style.space.hair;
/// Kept clear at the bottom of the screen: a bubble that would reach into it goes
/// above the selection instead.
const bubble_bottom_clear = style.space.tall;

comptime {
    assert(bubble_width + 2 * bubble_border <= style.screen_width);
    assert(bubble_height + bubble_gap + bubble_bottom_clear < style.screen_height);
}

pub fn save_highlight(
    s: *sess.Session,
    id: []const u8,
    span: highlights.Span,
) bool {
    assert(span.first_para < s.paragraphs.len);
    assert(span.last_para < s.paragraphs.len);
    const start = records.point_for(s, span.first_para, span.first_byte) orelse return false;
    const end = records.point_for(s, span.last_para, span.last_byte) orelse return false;
    return s.notes.store.put(.highlight, id, start, end);
}

/// Rebuilds the marks drawn on pages, after highlights change.
pub fn refresh_marks(a: *app.App, s: *sess.Session, alloc: std.mem.Allocator) !void {
    try s.notes.rebuild_marks(alloc);
    assert(s.notes.marks.items.len == s.notes.highlights.items.len);
    a.display.forget_pages(); // Drawn again with the marks as they are now
}

/// Shows the page, with handles on a highlight when one is active.
pub fn show_page(a: *app.App, s: *sess.Session, active: ?[]const u8) !?u32 {
    assert(s.current < s.paging.pages.len);
    @memcpy(a.display.screen.pixels, try s.ensure(s.current, s.current));
    a.stamp_clock();
    var delete_top: ?u32 = null;
    if (active) |id| {
        const words = s.page_words();
        if (highlights.word_range(words, s.notes.highlights.items, id)) |range| {
            assert(range.lo <= range.hi);
            assert(range.hi < words.len);
            const screen_page = a.display.on_screen();
            const chosen = words[range.lo .. range.hi + 1];
            selection.draw(screen_page, chosen);
            const band = selection.band(chosen);
            delete_top = try draw_delete_bubble(a, band, words);
            if (a.logs_placed) placed.note(.delete, delete_place(a, delete_top.?));
        }
    }
    try a.display.screen.show(.page);
    try a.display.screen.settle();
    if (delete_top) |top| assert(top < a.display.screen.height);
    return delete_top;
}

/// Takes a failed selection back off the page and says so.
pub fn highlight_not_saved(a: *app.App, s: *sess.Session) !void {
    assert(s.current < s.paging.pages.len);
    _ = try show_page(a, s, null);
    app.show_notice(a, "This highlight couldn't be saved.");
    _ = try show_page(a, s, null);
}

/// Draws the Delete bubble under the selection, or above it when there's no room
/// below, over `words`, the page's. Returns its top, for in_delete_bubble.
pub fn draw_delete_bubble(
    a: *app.App,
    band: selection.Band,
    words: []const book_model.Word,
) !u32 {
    assert(a.display.screen.width >= bubble_width + 2 * bubble_border);
    assert(band.height > 0);
    const screen_page = a.display.on_screen();
    const top = bubble_top(band, words, a.display.screen.height);
    assert(top + bubble_height <= a.display.screen.height);
    const left = (a.display.screen.width - bubble_width) / 2;
    const border_width = bubble_width + 2 * bubble_border;
    const border_height = bubble_height + 2 * bubble_border;
    // Saturating: a highlight from the page's first line to near its last puts the
    // bubble at the very top, where `top - bubble_border` would overflow and stop noface
    const border_top = top -| bubble_border;
    const clear: style.Rect = .{
        .x = left - bubble_border,
        .y = border_top,
        .w = border_width,
        .h = border_height,
    };
    // The bubble's: never empty, so a word touching it is found
    assert(clear.w > 0);
    assert(clear.h > 0);
    assert(clear.within(screen_page.width, screen_page.height));
    // Words it would cut across go whole, so no line shows through half its height
    for (words) |w| {
        const word_box = word_rect(w);
        if (!word_box.overlaps(clear)) continue;
        // A glyph may reach a pixel or two past its word's box: cleared too, inside the
        // space between words; and up and down as far as its letters may reach
        const left_wide = word_box.x -| glyph_overhang;
        const width_wide = word_box.w + (word_box.x - left_wide) + glyph_overhang;
        const room = letters_room(w, words);
        screen_page.fill_rect(left_wide, room.y, width_wide, room.h, style.white);
    }
    screen_page.fill_rect(clear.x, clear.y, clear.w, clear.h, style.white);
    draw.box(screen_page, left, top, bubble_width, bubble_height);
    const center_x: f32 = @floatFromInt(a.display.screen.width / 2);
    const label_y = a.ui.small.centred_baseline(@intCast(top), bubble_height);
    try draw.centered(a.ui.small, screen_page, center_x, label_y, "Delete");
    return top;
}

/// Where the Delete bubble's top goes: on the line grid, so its edges fall between
/// lines rather than through one. Below the selection and its handles, at the first
/// line clear of them; else above, ending with the last line clear of them.
fn bubble_top(band: selection.Band, words: []const book_model.Word, screen_height: u32) u32 {
    assert(band.height > 0);
    assert(screen_height > bubble_height + bubble_gap + bubble_bottom_clear);
    const band_bottom = band.top + band.height;
    var line_below: ?u32 = null; // The top of the first line under the band
    var line_above: ?u32 = null; // The bottom of the last line over it
    for (words) |w| {
        const box = word_rect(w);
        const bottom = box.y + box.h;
        if (box.y >= band_bottom) line_below = @min(line_below orelse box.y, box.y);
        if (bottom <= band.top) line_above = @max(line_above orelse bottom, bottom);
    }
    // No line there (a picture, the page's edge): a gap's distance from the band
    const below = (line_below orelse band_bottom + bubble_gap) + bubble_border;
    if (below + bubble_height + bubble_border < screen_height - bubble_bottom_clear) return below;
    const above = (line_above orelse band.top -| bubble_gap) -| (bubble_height + bubble_border);
    assert(above + bubble_height <= screen_height);
    return above;
}

/// The part of the screen word `word`'s letters may take, what the Delete bubble
/// clears of it: its box, where that's its whole line (`Word.box_is_line`); else its
/// box and its share of the space its line spacing leaves, half the gap to the line
/// over it and half to the one under it, in its column, where a letter's tail or
/// accent reaches. A line further than the word's own height isn't the next line of
/// its text, as across a picture, a rule or a paragraph's gap: that side keeps to the
/// box, so nothing but the text's own room is cleared.
fn letters_room(word: book_model.Word, words: []const book_model.Word) style.Rect {
    const box = word_rect(word);
    assert(box.h > 0);
    if (word.box_is_line) return box;
    const bottom = box.y + box.h;
    var over: ?u32 = null; // Where the nearest line over it ends
    var under: ?u32 = null; // Where the nearest line under it starts
    for (words) |w| {
        const other = word_rect(w);
        // Only lines over or under it: another column's are no limit
        if (other.x >= box.x + box.w or box.x >= other.x + other.w) continue;
        const other_bottom = other.y + other.h;
        if (other.y >= bottom) under = @min(under orelse other.y, other.y);
        if (other_bottom <= box.y) over = @max(over orelse other_bottom, other_bottom);
    }
    // The next line's within a line's height, else none is
    const over_gap = if (over) |foot| box.y - foot else 0;
    const under_gap = if (under) |top| top - bottom else 0;
    const top_room = box.y - if (over_gap < box.h) over_gap / 2 else 0;
    const bottom_room = bottom + if (under_gap < box.h) under_gap / 2 else 0;
    assert(top_room <= box.y);
    assert(bottom_room >= bottom);
    return .{ .x = box.x, .y = top_room, .w = box.w, .h = bottom_room - top_room };
}

/// Word `w`'s part of the screen, for what the Delete bubble clears.
fn word_rect(w: book_model.Word) style.Rect {
    assert(w.w >= 0);
    assert(w.h >= 0);
    return .{
        .x = @intCast(@max(w.x, 0)),
        .y = @intCast(@max(w.y, 0)),
        .w = @intCast(w.w),
        .h = @intCast(w.h),
    };
}

/// The middle of the Delete bubble's taps, drawn with its top at `top`.
fn delete_place(a: *app.App, top: u32) style.Point {
    const point: style.Point = .{
        .x = @intCast(a.display.screen.width / 2),
        .y = @intCast(top + bubble_height / 2),
    };
    assert(in_delete_bubble(a, top, point.x, point.y));
    return point;
}

pub fn in_delete_bubble(a: *app.App, top: u32, x: i32, y: i32) bool {
    // Where draw_delete_bubble put it: across the middle, inside the screen
    assert(a.display.screen.width >= bubble_width);
    assert(top + bubble_height <= a.display.screen.height);
    const left: i32 = @intCast((a.display.screen.width - bubble_width) / 2);
    const t: i32 = @intCast(top);
    return x >= left and x < left + bubble_width and y >= t and y < t + bubble_height;
}

/// A selection following a finger, kept while it's open over the page: `fixed` stays
/// in place, and `head` is the word the finger is on.
pub const Selecting = struct {
    /// The page under a selection, in pure black and white for quick refreshes: the
    /// book's own, taken as it opens (`Reader.open`).
    clean: []u8 = &.{},
    words: []const book_model.Word = &.{},
    fixed: u32 = 0,
    moving: u32 = 0, // Where the head began
    head: u32 = 0,
    previous: selection.Band = .{ .top = 0, .height = 0 },
    drag: drag.Drag(SelectionFollow) = undefined,
    ending: ?screen.Ending(void) = null,
    /// While a highlight's end is dragged: which highlight, all of it, and which end.
    extending: ?struct { id: []const u8, whole: highlights.Span, grab_start: bool } = null,
};

const SelectionFollow = struct {
    pub const refresh: Refresh = .quick;
    a: *app.App,
    clean: []const u8,
    words: []const book_model.Word,
    fixed: u32,
    head: *u32,
    previous: *selection.Band,

    pub fn moved(f: SelectionFollow, stage: Page, x: i32, y: i32) !?style.Rect {
        assert(f.fixed < f.words.len);
        const next = selection.word_at(f.words, x, y) orelse return null;
        assert(next < f.words.len);
        if (next == f.head.*) return null;
        f.head.* = next;
        const old = f.previous.*;
        f.previous.* = paint_selection(stage, f.clean, f.words, f.fixed, f.head.*, old);
        return covered(stage, old, f.previous.*);
    }
};

/// Starts following a finger, keeping `fixed` in place: the screen to open over the
/// page. `drag_selection_ended` says where it stopped.
fn drag_selection(
    sel: *Selecting,
    a: *app.App,
    words: []const book_model.Word,
    fixed: u32,
    moving: u32,
) !screen.Frame {
    assert(fixed < words.len);
    assert(moving < words.len);
    sel.words = words;
    sel.fixed = fixed;
    sel.moving = moving;
    sel.head = moving;
    assert(sel.clean.len == a.display.screen.pixels.len); // The book's, taken as it opened
    @memcpy(sel.clean, a.display.screen.pixels);
    a.display.page(sel.clean).threshold(0, a.display.screen.height); // Pure black and white for A2
    const none = selection.Band{ .top = 0, .height = 0 };
    const page = a.display.on_screen();
    sel.previous = paint_selection(page, sel.clean, words, fixed, sel.head, none);
    const first = covered(page, none, sel.previous);
    // In flight as the drag opens: its first move waits for it (`drag.Drag`)
    try a.display.screen.show_region(first.x, first.y, first.w, first.h, .quick);
    const follow = SelectionFollow{
        .a = a,
        .clean = sel.clean,
        .words = words,
        .fixed = fixed,
        .head = &sel.head,
        .previous = &sel.previous,
    };
    sel.drag = .{ .a = a, .follow = follow };
    return screen.open(&sel.drag, &sel.ending);
}

/// Where the selection stopped; null when it was cut short, by the device locking
/// say, and isn't one.
fn drag_selection_ended(sel: *Selecting) !?u32 {
    if (!try drag.ended(&sel.drag, sel.ending.?)) return null;
    assert(sel.head < sel.words.len);
    assert(sel.fixed < sel.words.len);
    return sel.head;
}
/// Underlines from `first` to `last` on `target`, the band the `old` selection and the
/// new one cover first put back as the page is under any selection (`clean`): the new
/// band, and what changed (`covered`).
fn paint_selection(
    target: Page,
    clean: []const u8,
    words: []const book_model.Word,
    first: u32,
    last: u32,
    old: selection.Band,
) selection.Band {
    assert(first < words.len);
    assert(last < words.len);
    assert(clean.len == target.buf.len);
    const chosen = words[@min(first, last) .. @max(first, last) + 1];
    const now = selection.band(chosen);
    const changed = covered(target, old, now);
    const start = changed.y * target.stride;
    const end = (changed.y + changed.h) * target.stride;
    @memcpy(target.buf[start..end], clean[start..end]);
    selection.draw(target, chosen);
    return now;
}

/// The rows going from selection band `old` to `now` changes: both bands, across the
/// page. A first selection has no old band (its height 0).
fn covered(target: Page, old: selection.Band, now: selection.Band) style.Rect {
    const top = if (old.height == 0) now.top else @min(old.top, now.top);
    const bottom = @min(@max(old.top + old.height, now.top + now.height), target.height);
    assert(top < bottom);
    const r: style.Rect = .{ .x = 0, .y = top, .w = target.width, .h = bottom - top };
    assert(r.within(target.width, target.height));
    return r;
}

/// The words a press and hold covered: the one held, and the one it reached.
pub const Held = struct { fixed: u32, head: u32 };

/// Press and hold: follows the finger from the word held, the screen to open over the
/// page; null when the hold wasn't on a word. `hold_ended` says which words it covered.
pub fn select_from_hold(
    sel: *Selecting,
    a: *app.App,
    s: *sess.Session,
    hold_x: i32,
    hold_y: i32,
) !?screen.Frame {
    const words = s.page_words();
    const fixed = selection.word_at(words, hold_x, hold_y) orelse return null;
    assert(fixed < words.len);
    return try drag_selection(sel, a, words, fixed, fixed);
}

/// The words a hold covered when it lifted; null when it was cut short.
pub fn hold_ended(sel: *Selecting, a: *app.App, s: *sess.Session) !?Held {
    const head = try drag_selection_ended(sel) orelse {
        _ = try show_page(a, s, null); // Takes the unfinished selection off
        return null;
    };
    assert(head < sel.words.len);
    assert(sel.fixed == sel.moving); // A hold starts and stays from one word
    return .{ .fixed = sel.fixed, .head = head };
}

/// Makes a new highlight of the page's words from `fixed` to `head`, either way round.
pub fn new_highlight(
    a: *app.App,
    s: *sess.Session,
    alloc: std.mem.Allocator,
    fixed: u32,
    head: u32,
) !?[]const u8 {
    const words = s.page_words();
    assert(fixed < words.len);
    assert(head < words.len);
    const lo = words[@min(fixed, head)];
    const hi = words[@max(fixed, head)];
    const start = records.point_for(s, lo.para, lo.start) orelse {
        try highlight_not_saved(a, s);
        return null;
    };
    const taken = s.notes.stored_highlight_ids;
    const prefix = platform.notes.highlight_prefix;
    const marked = s.notes.highlights.items;
    const id = highlights.free_id(alloc, prefix, marked, taken, start.short) catch |err| {
        if (err != error.PositionTooLarge) return err;
        try highlight_not_saved(a, s);
        return null;
    };
    const span = highlights.Span.of(lo, hi); // As saved, so as shown
    const saved = save_highlight(s, id, span);
    if (saved) s.notes.store.sync(a);
    const word_count = @max(fixed, head) - @min(fixed, head) + 1;
    log.info("highlight {s}: {d} words, saved {}", .{ id, word_count, saved });
    if (!saved) {
        try highlight_not_saved(a, s);
        return null;
    }
    try highlights.add(&s.notes.highlights, alloc, s.paragraphs, id, span);
    try refresh_marks(a, s, alloc);
    assert(highlights.extent(s.notes.highlights.items, id) != null);
    return id;
}

/// Drags one end of a highlight: the screen to open over the page, or null when it
/// isn't on the page. The record keeps its ID, so it extends in place
/// (`extend_ended`).
pub fn extend_highlight(
    sel: *Selecting,
    a: *app.App,
    s: *sess.Session,
    id: []const u8,
    grab_start: bool,
) !?screen.Frame {
    const words = s.page_words();
    const range = highlights.word_range(words, s.notes.highlights.items, id) orelse return null;
    const whole = highlights.extent(s.notes.highlights.items, id) orelse return null;
    assert(range.lo <= range.hi);
    assert(range.hi < words.len);
    sel.extending = .{ .id = id, .whole = whole, .grab_start = grab_start };
    const fixed = if (grab_start) range.hi else range.lo;
    const moving = if (grab_start) range.lo else range.hi;
    return try drag_selection(sel, a, words, fixed, moving);
}

/// A highlight's end dragged, saved where it stopped.
pub fn extend_ended(
    sel: *Selecting,
    a: *app.App,
    s: *sess.Session,
    alloc: std.mem.Allocator,
) !void {
    const extending = sel.extending.?; // Set as the drag began, by `extend_highlight`
    sel.extending = null;
    const id = extending.id;
    assert(id.len > 0);
    const head = try drag_selection_ended(sel) orelse {
        _ = try show_page(a, s, id); // Back to the highlight as it was
        return;
    };
    if (head == sel.moving) return; // Touched without moving, so nothing changed
    const fixed = sel.fixed;
    const words = sel.words;
    const grab_start = extending.grab_start;
    const crossed = if (grab_start) head > fixed else head < fixed;
    const whole = extending.whole;
    const span = highlights.dragged(whole, words[fixed], words[head], grab_start, crossed);
    const saved = save_highlight(s, id, span);
    if (saved) s.notes.store.sync(a);
    log.info("highlight extended: saved {}", .{saved});
    if (!saved) return app.show_notice(a, "This highlight couldn't be changed.");
    highlights.remove(&s.notes.highlights, id);
    try highlights.add(&s.notes.highlights, alloc, s.paragraphs, id, span);
    try refresh_marks(a, s, alloc);
    assert(highlights.extent(s.notes.highlights.items, id) != null);
}

/// Deletes a highlight here and, through sync, everywhere.
pub fn remove_highlight(
    a: *app.App,
    s: *sess.Session,
    alloc: std.mem.Allocator,
    id: []const u8,
) !void {
    // Only a highlight on the page has a Delete bubble to tap
    assert(highlights.extent(s.notes.highlights.items, id) != null);
    const removed = s.notes.store.remove(.highlight, id);
    log.info("highlight removed: {}", .{removed});
    if (!removed) return app.show_notice(a, "This highlight couldn't be deleted.");
    s.notes.store.sync(a);
    highlights.remove(&s.notes.highlights, id);
    try refresh_marks(a, s, alloc);
    assert(highlights.extent(s.notes.highlights.items, id) == null);
}
