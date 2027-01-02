//! What's drawn and shown: the screen, the open book's pages as last drawn (the page
//! cache), and the overlay a sheet is composed in before it's put on screen. Every
//! draw onto the screen and every refresh of the panel goes through here.
const std = @import("std");
const assert = std.debug.assert;
const page_mod = @import("gfx/page.zig");
const Page = page_mod.Page;
const platform = @import("platform.zig");
const epd = @import("epd/screen.zig");
const hits_mod = @import("layout/hits.zig");
const library = @import("ui/library.zig");
const style = @import("ui/style.zig");
const page_cache = @import("layout/page_cache.zig");
const memory = @import("base/memory.zig");

const log = std.log.scoped(.display);

/// How many pages the cache keeps drawn (layout/page_cache.zig picks which).
pub const slots_count = page_cache.slots;
/// Whole screens a display keeps for good: its page slots, and its overlay.
pub const screens_kept = slots_count + 1;

/// The outline `flash` draws round a book, its bars this thick.
const flash_bar_px = style.flash_bar;

/// A cached page: which it is (null: none), its pixels and where its words are.
pub const Slot = struct {
    page: ?u32 = null,
    buf: []u8,
    hits: hits_mod.Hits = .{},
    /// How many times a page has been drawn into it, so pixels lent from it are known
    /// stale once another is (`Backdrop`).
    drawn: u32 = 0,
};

/// What a sheet is drawn over, and what comes back when it closes: a whole screen of
/// pixels the sheet only borrows, every use checking they're still what was lent.
pub const Backdrop = struct {
    pixels: []const u8,
    /// Null for pixels owned by whoever opened the sheet, and kept still for it.
    lent: ?Lent = null,

    /// The slot of the page cache pixels are lent from, and how many times it had been
    /// drawn into by then.
    pub const Lent = struct { slot: u32, drawn: u32 };

    /// Whether it's a whole screen kept apart from what's shown, and, if lent, still
    /// the screen it was then: no other page drawn into its slot since.
    pub fn holds(b: Backdrop, d: *const Display) bool {
        if (b.pixels.len != d.screen.pixels.len) return false;
        if (b.pixels.ptr == d.screen.pixels.ptr) return false;
        const l = b.lent orelse return true;
        if (l.slot >= d.slots.len) return false;
        const slot = &d.slots[l.slot];
        return slot.buf.ptr == b.pixels.ptr and slot.drawn == l.drawn;
    }

    /// The pixels, checked still the screen they were when lent.
    pub fn get(b: Backdrop, d: *const Display) []const u8 {
        assert(b.holds(d));
        assert(b.pixels.len == d.screen.pixels.len);
        return b.pixels;
    }
};

pub const Display = struct {
    screen: *platform.Screen,
    /// The open book's pages as last drawn, a page each (screens/reader/session.zig owns
    /// what's in them: only it draws into them and reads their words).
    slots: [slots_count]Slot,
    /// A whole screen of scratch, for composing one draw before it's copied to the screen
    /// (`compose`, `put_composed`): nothing in it is kept after.
    overlay: []u8,
    /// What the interface's shapes are filled with, lent with every page handed out
    /// (`page`), and counted with the rest (setup.zig `app_shapes`).
    shapes: *page_mod.Shapes,
    /// How many times every page drawn was dropped (`forget_pages`).
    forgets: u32 = 0,

    /// A page being drawn into a slot (`begin_draw`), and how many times the pages had been
    /// dropped by then: more by its end, as when drawn beside the event loop, isn't kept.
    pub const Drawing = struct { slot: *Slot, forgets: u32 };

    /// A display for `screen`, which must be the one every layout is worked out for, made in
    /// `alloc`: each of its whole screens is memory only once drawn, as it is before it's read.
    pub fn init(alloc: std.mem.Allocator, screen: *platform.Screen) !Display {
        assert(screen.width == style.screen_width);
        assert(screen.height == style.screen_height);
        const pixels: u32 = @intCast(screen.pixels.len);
        assert(pixels > 0);
        var slots: [slots_count]Slot = undefined;
        for (&slots) |*s| s.* = .{ .buf = try memory.untouched_in(alloc, u8, pixels) };
        const overlay = try memory.untouched_in(alloc, u8, pixels);
        const shapes = try alloc.create(page_mod.Shapes);
        shapes.* = try .init(alloc);
        const d: Display = .{
            .screen = screen,
            .slots = slots,
            .overlay = overlay,
            .shapes = shapes,
        };
        assert(d.overlay.len == pixels);
        assert(d.slots.len * pixels + d.overlay.len == screens_kept * pixels);
        return d;
    }

    /// Lets go of the page cache and the overlay, made in `alloc` by `init`.
    pub fn release(d: *Display, alloc: std.mem.Allocator) void {
        for (&d.slots) |*slot| {
            assert(slot.buf.len == d.screen.pixels.len);
            alloc.free(slot.buf);
        }
        assert(d.overlay.len == d.screen.pixels.len);
        alloc.free(d.overlay);
        d.shapes.deinit(alloc);
        alloc.destroy(d.shapes);
        d.* = undefined;
    }

    /// A whole screen's pixels in `buf`, as a page to draw on.
    pub fn page(d: *const Display, buf: []u8) Page {
        assert(d.screen.width > 0);
        assert(d.screen.stride >= d.screen.width);
        return .{
            .buf = buf,
            .width = d.screen.width,
            .height = d.screen.height,
            .stride = d.screen.stride,
            .shapes = d.shapes,
        };
    }

    /// The screen's own pixels, as a page to draw on before a part of it is shown.
    pub fn on_screen(d: *const Display) Page {
        return d.page(d.screen.pixels);
    }

    /// The overlay, holding `under`, for a sheet to be drawn over it before
    /// `put_composed` puts the whole on screen.
    pub fn compose(d: *Display, under: Backdrop) Page {
        assert(d.overlay.len == d.screen.pixels.len);
        @memcpy(d.overlay, under.get(d));
        return d.page(d.overlay);
    }

    /// The overlay as it is, for a draw that sets every pixel itself before
    /// `put_composed` puts it on screen.
    pub fn compose_whole(d: *Display) Page {
        assert(d.overlay.len == d.screen.pixels.len);
        return d.page(d.overlay);
    }

    /// What was composed in the overlay, onto the screen; shown by the caller, over
    /// what it changed.
    pub fn put_composed(d: *Display) void {
        assert(d.overlay.len == d.screen.pixels.len);
        @memcpy(d.screen.pixels, d.overlay);
    }

    /// What was composed in the overlay, onto the screen, and only the part of it that
    /// looks different from what was there refreshed, without a flash: whether any does.
    pub fn show_composed(d: *Display) !bool {
        const changed = d.differing(d.overlay) orelse return false;
        d.put_composed();
        try d.show_rect(changed.x, changed.y, changed.w, changed.h);
        return true;
    }

    /// `under` back on the whole screen, as it was before a sheet went over it; shown by
    /// the caller, over what the sheet covered.
    pub fn put_back(d: *Display, under: Backdrop) void {
        @memcpy(d.screen.pixels, under.get(d));
    }

    /// A whole screen drawn elsewhere, onto the screen and shown with `refresh`.
    pub fn present(d: *Display, buf: []const u8, refresh: epd.Refresh) !void {
        assert(buf.len == d.screen.pixels.len);
        assert(buf.ptr != d.screen.pixels.ptr);
        @memcpy(d.screen.pixels, buf);
        try d.screen.show(refresh);
        try d.screen.settle();
    }

    /// The part of the screen where `buf`, a whole screen drawn elsewhere, differs from
    /// what's on it: the smallest that holds every pixel that does; null for none.
    pub fn differing(d: *const Display, buf: []const u8) ?epd.Area {
        const on = d.screen.pixels;
        const width = d.screen.width;
        assert(buf.len == on.len);
        assert(buf.ptr != on.ptr);
        var result: ?epd.Area = null;
        for (0..d.screen.height) |y| {
            const start = y * d.screen.stride;
            const was = on[start..][0..width];
            const now = buf[start..][0..width];
            const first = std.mem.indexOfDiff(u8, was, now) orelse continue;
            assert(was[first] != now[first]);
            var end: u32 = width;
            while (was[end - 1] == now[end - 1]) end -= 1;
            assert(end > first);
            const row: epd.Area = .{
                .x = @intCast(first),
                .y = @intCast(y),
                .w = end - @as(u32, @intCast(first)),
                .h = 1,
            };
            result = if (result) |area| area.joined(row) else row;
        }
        if (result) |area| assert(area.within(d.screen.width, d.screen.height));
        return result;
    }

    /// Outlines a book at once, using the fastest waveform, and waits so it can't collide
    /// with what's drawn next. An outline that can't be shown is only logged.
    pub fn flash(d: *Display, r: library.Rect) void {
        const target = d.on_screen();
        const t = flash_bar_px;
        assert(r.w >= t);
        assert(r.h >= t);
        assert(r.within(d.screen.width, d.screen.height));
        target.fill_rect(r.x, r.y, r.w, t, 0x00);
        target.fill_rect(r.x, r.y + r.h - t, r.w, t, 0x00);
        target.fill_rect(r.x, r.y, t, r.h, 0x00);
        target.fill_rect(r.x + r.w - t, r.y, t, r.h, 0x00);
        d.show_outline(r) catch |err| log.info("outline not shown: {s}", .{@errorName(err)});
    }

    fn show_outline(d: *Display, r: library.Rect) !void {
        assert(r.w >= flash_bar_px);
        assert(r.h >= flash_bar_px);
        try d.screen.show_region(r.x, r.y, r.w, r.h, .quick);
        try d.screen.settle();
    }

    /// Refreshes part of the screen, drawn already, with the page waveform as soon as the
    /// panel is free (epd/screen.zig `show_soon`): what changes as a screen is used.
    pub fn show_rect(d: *Display, left: u32, top: u32, width: u32, height: u32) !void {
        assert(width > 0);
        assert(height > 0);
        assert(left + width <= d.screen.width);
        assert(top + height <= d.screen.height);
        try d.screen.show_soon(left, top, width, height, .page);
    }

    /// Refreshes a full-width band of the screen as soon as the panel is free (`show_rect`).
    pub fn show_band(d: *Display, top: u32, height: u32) !void {
        assert(height > 0);
        assert(top + height <= d.screen.height);
        try d.show_rect(0, top, d.screen.width, height);
    }

    /// Settles a band after a drag: its smooth edges come back, without the flash the
    /// panel's full mode always makes.
    pub fn clean_band(d: *Display, top: u32, height: u32) !void {
        assert(height > 0);
        assert(top + height <= d.screen.height);
        try d.clean_rect(0, top, d.screen.width, height);
    }

    pub fn clean_rect(d: *Display, left: u32, top: u32, width: u32, height: u32) !void {
        assert(width > 0);
        assert(height > 0);
        assert(left + width <= d.screen.width);
        assert(top + height <= d.screen.height);
        try d.screen.show_region(left, top, width, height, .clean);
        try d.screen.settle();
    }

    /// The cached page buffer holding `page`, if any.
    pub fn slot_for(d: *Display, page_index: u32) ?*Slot {
        assert(d.slots.len > 0);
        for (&d.slots) |*slot| {
            assert(slot.buf.len == d.screen.pixels.len);
            const held = slot.page orelse continue;
            if (held == page_index) return slot;
        }
        return null;
    }

    /// The slot to draw page `page_index`, not cached, into, a page around `center` given up
    /// for it if none is free. It holds none until `end_draw`, so none if the draw fails.
    pub fn begin_draw(d: *Display, page_index: u32, center: u32) Drawing {
        assert(d.slot_for(page_index) == null);
        var cached: [slots_count]?u32 = undefined;
        for (&d.slots, &cached) |*slot, *c| c.* = slot.page;
        const victim = page_cache.victim(cached, center);
        assert(victim < d.slots.len);
        const slot = &d.slots[victim];
        slot.page = null;
        slot.drawn +%= 1;
        slot.hits.clear();
        return .{ .slot = slot, .forgets = d.forgets };
    }

    /// The slot `begin_draw` gave, drawn whole, holds page `page_index` from now on, if no
    /// page was dropped since the draw began. Whether it does.
    pub fn end_draw(d: *Display, drawing: Drawing, page_index: u32) bool {
        const slot = drawing.slot;
        assert(slot.page == null);
        assert(d.slot_for(page_index) == null);
        const drawn_from_what_was_dropped = drawing.forgets != d.forgets;
        if (drawn_from_what_was_dropped) return false;
        slot.page = page_index;
        assert(d.slot_for(page_index).? == slot);
        return true;
    }

    /// The screen as it is now, lent as a backdrop from a page slot given up for it, for a card
    /// over a screen nobody else keeps: none is being drawn into (screens/reader.zig `after`).
    pub fn keep_screen(d: *Display) Backdrop {
        const slot = &d.slots[0];
        assert(slot.buf.len == d.screen.pixels.len);
        slot.page = null;
        slot.drawn +%= 1;
        slot.hits.clear();
        @memcpy(slot.buf, d.screen.pixels);
        const kept: Backdrop = .{ .pixels = slot.buf, .lent = .{ .slot = 0, .drawn = slot.drawn } };
        assert(kept.holds(d));
        return kept;
    }

    /// Drops every cached page, after anything that changes how pages look.
    pub fn forget_pages(d: *Display) void {
        for (&d.slots) |*slot| {
            assert(slot.buf.len == d.screen.pixels.len);
            slot.page = null;
        }
        d.forgets +%= 1;
    }
};

test "a page drawn into the cache is cached once drawn whole; pixels lent before are stale" {
    const alloc = std.testing.allocator;
    var screen = try platform.Screen.fake(alloc, style.screen_width, style.screen_height);
    defer alloc.free(screen.map);
    var d = try Display.init(alloc, &screen);
    defer d.release(alloc);
    const five = d.begin_draw(5, 5);
    try std.testing.expect(d.end_draw(five, 5));
    const lent: Backdrop = .{
        .pixels = five.slot.buf,
        .lent = .{ .slot = @intCast(five.slot - &d.slots[0]), .drawn = five.slot.drawn },
    };
    try std.testing.expect(lent.holds(&d));
    for ([_]u32{ 4, 6 }) |beside_five| {
        try std.testing.expect(d.end_draw(d.begin_draw(beside_five, 5), beside_five));
    }
    const failed_before_its_end = d.begin_draw(9, 9);
    try std.testing.expect(failed_before_its_end.slot == five.slot);
    try std.testing.expect(d.slot_for(5) == null);
    try std.testing.expect(d.slot_for(9) == null);
    try std.testing.expect(!lent.holds(&d));
    const again = d.begin_draw(9, 9);
    try std.testing.expect(d.end_draw(again, 9));
    try std.testing.expect(d.slot_for(9).? == again.slot);
}

test "a page whose draw began before every page was dropped isn't kept" {
    const alloc = std.testing.allocator;
    var screen = try platform.Screen.fake(alloc, style.screen_width, style.screen_height);
    defer alloc.free(screen.map);
    var d = try Display.init(alloc, &screen);
    defer d.release(alloc);
    const five = d.begin_draw(5, 5);
    d.forget_pages();
    try std.testing.expect(!d.end_draw(five, 5));
    try std.testing.expect(d.slot_for(5) == null);
    try std.testing.expect(d.end_draw(d.begin_draw(5, 5), 5));
    try std.testing.expect(d.slot_for(5) != null);
}

test "the part of the screen that differs holds every pixel that does, and no more" {
    const alloc = std.testing.allocator;
    var screen = try platform.Screen.fake(alloc, style.screen_width, style.screen_height);
    defer alloc.free(screen.map);
    var d: Display = undefined;
    d.screen = &screen;
    const buf = try alloc.dupe(u8, screen.pixels);
    defer alloc.free(buf);
    try std.testing.expectEqual(@as(?epd.Area, null), d.differing(buf));
    const at = struct {
        fn pixel(on: *const platform.Screen, x: u32, y: u32) u32 {
            return y * on.stride + x;
        }
    };
    const right = screen.width - 1;
    buf[at.pixel(&screen, right, 7)] ^= 0xff;
    const one: epd.Area = .{ .x = right, .y = 7, .w = 1, .h = 1 };
    try std.testing.expectEqual(one, d.differing(buf).?);
    buf[at.pixel(&screen, 3, 9)] ^= 0xff;
    const both: epd.Area = .{ .x = 3, .y = 7, .w = right - 2, .h = 3 };
    try std.testing.expectEqual(both, d.differing(buf).?);
}
