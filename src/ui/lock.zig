//! What the lock screen (screens/lock.zig) keeps from one lock to the next, and the title it
//! draws for a book without a cover.
const std = @import("std");
const assert = std.debug.assert;
const Page = @import("../gfx/page.zig").Page;
const draw = @import("draw.zig");
const style = @import("style.zig");
const memory = @import("../base/memory.zig");
const Fonts = @import("fonts.zig").Fonts;

const log = std.log.scoped(.lock);

/// The title drawn for a book without a cover: this far in from either side, its first
/// line this far over the screen's middle, and the author this far under its last.
const title_side = style.space.tall;
const title_rise = style.space.band;
const title_top = style.screen_height / 2 - title_rise;
const title_lines_max = 4;
const author_gap = style.space.medium;

comptime {
    assert(title_lines_max > 0);
    assert(style.screen_width > 2 * title_side);
    assert(title_top > 0);
}

/// What the lock screen shows: the reader's own picture or a book, told apart by a hash of
/// which it is, or nothing but white.
pub const Shown = union(enum) { picture: u64, book: u64, no_book };

/// What the lock screen alone keeps from one lock to the next, in the App: two whole screens,
/// made as noface starts (setup.zig), and what's drawn in them.
pub const Kept = struct {
    /// The screen under it, to put back on waking.
    saved: []u8,
    /// What the lock screen last drew.
    cover: []u8,

    /// What's in `cover`, null till it's first drawn.
    shown: ?Shown = null,
    /// The hash of a picture of the reader's that didn't decode.
    picture_bad: ?u64 = null,
    /// How many times the device has locked, counting round: the library compares it to know
    /// whether it locked since the hidden books were unlocked.
    locks: u32 = 0,

    /// Whole screens it keeps, as setup.zig counts them: one a field that holds one.
    pub const screens_kept = screens: {
        var count = 0;
        for (@typeInfo(Kept).@"struct".field_types) |field_type| {
            if (field_type == []u8) count += 1;
        }
        break :screens count;
    };

    /// Two screens of `pixels` made in `alloc`, neither of them memory till the first lock
    /// writes it whole.
    pub fn init(alloc: std.mem.Allocator, pixels: u32) !Kept {
        assert(pixels > 0);
        const saved = try memory.untouched_in(alloc, u8, pixels);
        errdefer alloc.free(saved);
        const cover = try memory.untouched_in(alloc, u8, pixels);
        const kept: Kept = .{ .saved = saved, .cover = cover };
        assert(kept.saved.len == kept.cover.len);
        return kept;
    }

    /// Lets go of both screens, made in `alloc` by `init`.
    pub fn release(k: *Kept, alloc: std.mem.Allocator) void {
        assert(k.saved.len == k.cover.len);
        alloc.free(k.saved);
        alloc.free(k.cover);
        k.* = undefined;
    }
};

/// A book's title and author on white over the whole page, or white alone for no book.
pub fn render_title(fonts: Fonts, page: Page, title: ?[]const u8, author: []const u8) void {
    assert(page.width == style.screen_width);
    assert(page.height > title_top);
    @memset(page.buf, style.white);
    const named = title orelse return;
    draw_title(fonts, page, named, author) catch |err| {
        log.info("lock: the title drawn in part ({s})", .{@errorName(err)});
    };
}

/// The title, wrapped, and the author under its last line.
fn draw_title(fonts: Fonts, page: Page, title: []const u8, author: []const u8) !void {
    const avail: f32 = @floatFromInt(page.width - 2 * title_side);
    const font = fonts.hero;
    const step = font.line_height;
    const lines = try draw.wrapped(
        font,
        page,
        title_side,
        title_top,
        step,
        title,
        avail,
        title_lines_max,
    );
    assert(lines <= title_lines_max);
    if (author.len == 0) return;
    const author_top = title_top + @as(i32, @intCast(lines)) * step + author_gap;
    assert(author_top > title_top);
    try draw.clipped(fonts.small, page, title_side, author_top, author, avail);
}
