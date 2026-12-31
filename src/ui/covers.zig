//! The library's covers, made once at the size they're shown and kept in a pool of fixed
//! size however many books there are: a book's picture decoded and scaled, or its title and
//! author set in type. One not seen for a while gives its slot to the next, and is made again
//! if it comes back.
const std = @import("std");
const assert = std.debug.assert;
const digest = @import("../base/digest.zig");
const style = @import("style.zig");
const draw = @import("draw.zig");
const library = @import("library.zig");
const Fonts = @import("fonts.zig").Fonts;
const Font = @import("../gfx/font.zig").Font;
const catalog = @import("../model/catalog.zig");
const image = @import("../gfx/image.zig");
const Page = @import("../gfx/page.zig").Page;
const memory = @import("../base/memory.zig");
const page_cache = @import("../layout/page_cache.zig");

/// Covers of the grid kept at once: those of the pages made ready together, and a page's
/// more for paging back and forth.
pub const grid_slots: u32 = (pages_ready + 1) * library.page_books_max;
/// The page shown and the one either side (layout/page_cache.zig).
const pages_ready = page_cache.slots;
/// The covers of the hero's size a page shows: the first page's, the book to continue.
pub const hero_per_page: u32 = 1;
/// Covers of the hero's size kept: the first page's, and as many again as the pages made
/// ready beside it, for the books it was before.
pub const hero_slots: u32 = (pages_ready + 1) * hero_per_page;

/// What the pool takes, in the library's region.
pub const bytes: u64 = grid_slots * grid_cover_bytes + hero_slots * hero_cover_bytes;
const grid_cover_bytes: u32 = style.cover.width * style.cover.height;
const hero_cover_bytes: u32 = style.cover.hero_width * style.cover.hero_height;

/// A cover set in type, down from its top: the band of the library's badges, the title, a
/// short rule under it, and the author along the bottom, over the badges' other band.
const type_head = library.cover_head;
/// Between the head and the title's highest letters.
const type_title_gap = style.space.hair;
/// How high the title's letters reach over their baseline at most: the size of the cover
/// font (setup.zig), which `Font.init` scales a font to.
const type_title_reach = style.text.sample;
/// From the cover's top to the title's first baseline.
const type_title_top = type_head + type_title_gap + type_title_reach;
const type_title_step = style.line_step(style.text.sample);
/// From the title's last baseline to the rule's top, past its lowest letters.
const type_rule_drop = style.space.medium;
const type_rule_height = style.space.hair;
const type_rule_width = style.space.wide;
/// The title and author in from the cover's sides.
const type_inset = style.space.medium;
/// The outline of a cover set in type.
const type_edge = style.stroke;
/// The outline of a picture's (`framed`).
const picture_edge = style.fine_line;
const type_foot = library.cover_foot;
/// Between the author's lowest letters and the foot.
const type_author_gap = style.space.hair;
/// How far the author's letters reach, from the lowest to the highest: the size of the
/// caption font (setup.zig), which `Font.init` scales a font to.
const type_author_reach = style.text.caption;
/// The least between the rule and the author's letters.
const type_rule_gap = style.space.tiny;
/// From the cover's bottom up to the top of its author's letters.
const type_author_top = type_foot + type_author_gap + type_author_reach;
/// The lines a long title has at least, on a cover of either size.
const type_title_lines_least = 4;

comptime {
    assert(grid_slots > pages_ready * library.page_books_max);
    assert(hero_slots > hero_per_page);
}

comptime {
    for ([_]u32{ style.cover.height, style.cover.hero_height }) |h| {
        const lines = type_title_lines(h);
        assert(lines >= type_title_lines_least);
        assert(type_title_top > type_title_step);
        const last_baseline = type_title_top + (lines - 1) * type_title_step;
        const rule_bottom = last_baseline + type_rule_drop + type_rule_height;
        assert(rule_bottom + type_rule_gap <= h - type_author_top);
    }
    for ([_]u32{ style.cover.width, style.cover.hero_width }) |w| assert(w > 2 * type_inset);
}

/// What a book's cover is made from: its picture, or its title and author set in type.
/// Books alike in all of these share a cover.
pub const Source = struct {
    picture: ?[:0]const u8,
    /// Which version of the book's file the picture is of (`file_version`): 0 without one.
    picture_from: u64,
    title: []const u8,
    author: []const u8,

    /// The seeds of the hashes below, "noface" and "nofile" in ASCII, so neither feeds the
    /// other its numbers.
    const key_seed: u64 = 0x6e6f66616365;
    const file_version_seed: u64 = 0x6e6f66696c65;

    pub fn of(e: *const catalog.Entry) Source {
        const picture = e.cover_picture();
        const source: Source = .{
            .picture = picture,
            .picture_from = if (picture != null) file_version(e) else 0,
            .title = e.title,
            .author = e.author,
        };
        if (source.picture) |p| assert(p.len > 0);
        if (source.picture == null) assert(source.picture_from == 0);
        return source;
    }

    /// Which version of a book's file its picture is of, as one number of the file's size and
    /// change time.
    fn file_version(e: *const catalog.Entry) u64 {
        assert(e.cover_picture() != null);
        return digest.of_numbers(file_version_seed, &.{ e.file_size, @bitCast(e.file_modified) });
    }

    /// The source as a number, no two seen alike.
    fn key(s: Source) u64 {
        var h = std.hash.Wyhash.init(key_seed);
        const part_end = &.{0};
        h.update(s.picture orelse "");
        h.update(part_end);
        h.update(std.mem.asBytes(&s.picture_from));
        h.update(s.title);
        h.update(part_end);
        h.update(s.author);
        return h.final();
    }
};

pub const Pool = struct {
    grid: Shelf(grid_slots, style.cover.width, style.cover.height),
    hero: Shelf(hero_slots, style.cover.hero_width, style.cover.hero_height),

    /// A pool whose pixels come from `budget`, kept for good, memory only as covers are drawn
    /// into them.
    pub fn init(pool: *Pool, budget: *memory.Budget) !void {
        pool.grid = .{ .pixels = try budget.untouched_one(@TypeOf(pool.grid).Pixels) };
        pool.hero = .{ .pixels = try budget.untouched_one(@TypeOf(pool.hero).Pixels) };
        assert(pool.grid.hand == 0);
        assert(pool.hero.hand == 0);
    }

    /// Forgets every cover, for a library whose covers or fonts may have changed under the same
    /// names.
    pub fn clear(pool: *Pool) void {
        pool.grid.clear();
        pool.hero.clear();
        assert(pool.grid.keys[0] == null);
        assert(pool.hero.keys[0] == null);
    }

    /// The grid-sized cover made from `source`, made now, set in `fonts` if it's type, when it
    /// isn't kept.
    pub fn grid_cover(pool: *Pool, fonts: Fonts, source: Source) ![]const u8 {
        const cover = try pool.grid.get(fonts, source);
        assert(cover.len == grid_cover_bytes);
        return cover;
    }

    /// Makes the grid-sized cover of `source` ready for `grid_cover`: true when that took
    /// making it, false for one kept already, or one that can't be made.
    pub fn prepare_grid(pool: *Pool, fonts: Fonts, source: Source) bool {
        const kept = pool.grid.keep(fonts, source) catch return false;
        assert(pool.grid.keys[kept.slot] == source.key());
        return kept.made_now;
    }

    /// The hero-sized cover made from `source`, as `grid_cover`.
    pub fn hero_cover(pool: *Pool, fonts: Fonts, source: Source) ![]const u8 {
        const cover = try pool.hero.get(fonts, source);
        assert(cover.len == hero_cover_bytes);
        return cover;
    }

    /// Makes the hero-sized cover of `source` ready for `hero_cover`, as `prepare_grid`.
    pub fn prepare_hero(pool: *Pool, fonts: Fonts, source: Source) bool {
        const kept = pool.hero.keep(fonts, source) catch return false;
        assert(pool.hero.keys[kept.slot] == source.key());
        return kept.made_now;
    }

    /// Whether the grid keeps `source`'s cover: looked up only, nothing made or marked used.
    pub fn grid_keeps(pool: *const Pool, source: Source) bool {
        return pool.grid.slot_of(source.key()) != null;
    }

    /// Whether the hero's covers keep `source`'s, as `grid_keeps`.
    pub fn hero_keeps(pool: *const Pool, source: Source) bool {
        return pool.hero.slot_of(source.key()) != null;
    }
};

/// `slots` covers of `width` x `height`, each found by its source's key. A new one takes the
/// slot CLOCK gives: the first the hand comes to that wasn't used since it last came round.
fn Shelf(comptime slots: u32, comptime width: u32, comptime height: u32) type {
    comptime assert(slots > 0);
    comptime assert(width * height > 0);
    return struct {
        const S = @This();
        const Pixels = [slots][width * height]u8;

        pixels: *Pixels,
        /// The source each slot's cover is made from: null for a slot without one.
        keys: [slots]?u64 = @splat(null),
        used: [slots]bool = @splat(false),
        hand: u32 = 0,

        fn clear(s: *S) void {
            assert(s.hand < slots);
            s.keys = @splat(null);
            s.used = @splat(false);
            s.hand = 0;
        }

        /// The cover made from `source`, made now if no slot keeps it.
        fn get(s: *S, fonts: Fonts, source: Source) ![]const u8 {
            assert(s.hand < slots);
            const slot = (try s.keep(fonts, source)).slot;
            assert(s.keys[slot] != null);
            return &s.pixels[slot];
        }

        /// The slot of `source`'s cover, made into the one the hand gives if no slot has
        /// it yet (`made_now`), and marked used.
        fn keep(s: *S, fonts: Fonts, source: Source) !struct { slot: u32, made_now: bool } {
            assert(s.hand < slots);
            const key = source.key();
            const found = s.slot_of(key);
            const slot = found orelse try s.fill(fonts, key, source);
            assert(s.keys[slot] == key);
            s.used[slot] = true;
            return .{ .slot = slot, .made_now = found == null };
        }

        /// The slot keeping the cover of source `key`, if one does.
        fn slot_of(s: *const S, key: u64) ?u32 {
            assert(s.hand < slots);
            for (s.keys, 0..) |k, i| {
                if (k == key) return @intCast(i);
            }
            assert(std.mem.indexOfScalar(?u64, &s.keys, key) == null);
            return null;
        }

        /// Makes `source`'s cover in the slot the hand gives, which keeps nothing till it's made
        /// whole, and returns the slot.
        fn fill(s: *S, fonts: Fonts, key: u64, source: Source) !u32 {
            assert(s.hand < slots);
            const rounds_max = 2;
            const slot = for (0..rounds_max * slots) |_| {
                const at = s.hand;
                s.hand = (s.hand + 1) % slots;
                if (!s.used[at]) break at;
                s.used[at] = false;
            } else unreachable;
            assert(slot < slots);
            s.keys[slot] = null;
            try make(fonts, &s.pixels[slot], width, height, source);
            s.keys[slot] = key;
            return slot;
        }
    };
}

/// Makes `source`'s cover into `out`, a cover's `width` x `height` pixels: its picture
/// decoded, framed, else its title set in type.
fn make(fonts: Fonts, out: []u8, width: u32, height: u32, source: Source) !void {
    assert(width > 0);
    assert(out.len == @as(u64, width) * height);
    const own: Page = .{ .buf = out, .width = width, .height = height, .stride = width };
    if (source.picture) |path| {
        if (image.load_into(out, path, .{ .width = width, .height = height })) {
            framed(own);
            return;
        }
    }
    try set_in_type(fonts, own, source);
}

/// A picture's cover outlined with a fine rule, so a mostly white one stands apart from the
/// white round it.
fn framed(page: Page) void {
    assert(page.holds_rows());
    assert(page.width > 2 * picture_edge);
    const w = page.width;
    const h = page.height;
    page.fill_rect(0, 0, w, picture_edge, style.rule);
    page.fill_rect(0, h - picture_edge, w, picture_edge, style.rule);
    page.fill_rect(0, 0, picture_edge, h, style.rule);
    page.fill_rect(w - picture_edge, 0, picture_edge, h, style.rule);
}

/// The cover of a book with no picture: its title and author set in type, filling `page`.
fn set_in_type(fonts: Fonts, page: Page, source: Source) !void {
    assert(page.holds_rows());
    assert(page.width > 2 * type_inset);
    const w = page.width;
    const h = page.height;
    page.fill_rect(0, 0, w, h, style.type_paper);
    page.fill_rect(0, 0, w, type_edge, style.black);
    page.fill_rect(0, h - type_edge, w, type_edge, style.black);
    page.fill_rect(0, 0, type_edge, h, style.black);
    page.fill_rect(w - type_edge, 0, type_edge, h, style.black);
    const left: f32 = type_inset;
    const avail: f32 = @floatFromInt(w - 2 * type_inset);
    const step = type_title_step;
    const lines = type_title_lines(h);
    const top = type_title_top;
    const used = try draw.wrapped(fonts.cover, page, left, top, step, source.title, avail, lines);
    assert(used <= lines);
    assert(fonts.cover.descent < type_rule_drop);
    const last_baseline = type_title_top + used * type_title_step - type_title_step;
    const rule_y = last_baseline + type_rule_drop;
    page.fill_rect(type_inset, rule_y, type_rule_width, type_rule_height, style.black);
    const descent = fonts.caption.descent;
    assert(descent >= 0);
    assert(descent < type_author_reach);
    const author_y: i32 = @as(i32, @intCast(h - type_foot - type_author_gap)) - descent;
    try draw.clipped(fonts.caption, page, left, author_y, source.author, avail);
}

/// The most lines a cover `h` tall set in type has room for its title in, above its
/// rule and the author.
fn type_title_lines(h: u32) u32 {
    const below = type_rule_drop + type_rule_height + type_rule_gap + type_author_top;
    assert(h > type_title_top + below);
    const lines = (h - type_title_top - below) / type_title_step + 1;
    assert(lines > 0);
    return lines;
}

/// Fonts for the tests, one face at every size.
pub const TestFonts = struct {
    font: Font,

    pub fn init(t: *TestFonts) !void {
        const go_regular = @embedFile("../testdata/fonts/Go-Regular.ttf");
        t.font = try .init(go_regular, style.text.caption, style.leading);
    }

    pub fn fonts(t: *TestFonts) Fonts {
        const f = &t.font;
        return .{ .title = f, .small = f, .caption = f, .hero = f, .cover = f };
    }
};

/// A book whose picture is `path`, which doesn't decode: its cover is set in type.
fn test_source(path: [:0]const u8) Source {
    return .{ .picture = path, .picture_from = 1, .title = "A Title", .author = "An Author" };
}

/// A pool of covers and the fonts to set them in, for the tests.
pub const TestPool = struct {
    budget: memory.Budget,
    pool: Pool,
    face: TestFonts,

    pub fn init(t: *TestPool) !void {
        t.budget = .{ .name = "covers", .child = std.testing.allocator, .limit = 64 << 20 };
        try t.pool.init(&t.budget);
        errdefer t.deinit();
        try t.face.init();
    }

    pub fn deinit(t: *TestPool) void {
        t.budget.allocator().destroy(t.pool.grid.pixels);
        t.budget.allocator().destroy(t.pool.hero.pixels);
    }

    pub fn fonts(t: *TestPool) Fonts {
        return t.face.fonts();
    }
};

/// The sources of more covers than the grid's shelf holds, each its own.
const TestSources = struct {
    const count = grid_slots + 8;
    names: [count][32]u8 = undefined,
    all: [count]Source = undefined,

    fn init(t: *TestSources) !void {
        for (&t.names, &t.all, 0..) |*name, *source, i| {
            const path = try std.fmt.bufPrintSentinel(name, "/no/such/cover-{d}", .{i}, 0);
            source.* = test_source(path);
        }
    }
};

const typed_source: Source = .{
    .picture = null,
    .picture_from = 0,
    .title = "A Title",
    .author = "An Author",
};

test "the pool keeps every cover it has room for, one set in type for want of a picture too" {
    var kept: TestPool = undefined;
    try kept.init();
    defer kept.deinit();
    var sources: TestSources = .{};
    try sources.init();
    const fitting = sources.all[0..grid_slots];
    for (fitting) |source| _ = try kept.pool.grid_cover(kept.fonts(), source);
    for (fitting) |source| try std.testing.expect(kept.pool.grid_keeps(source));
}

test "new covers take the slots of older ones, and each has one" {
    var kept: TestPool = undefined;
    try kept.init();
    defer kept.deinit();
    var sources: TestSources = .{};
    try sources.init();
    for (sources.all) |source| _ = try kept.pool.grid_cover(kept.fonts(), source);
    const newest = sources.all[grid_slots..];
    for (newest) |source| try std.testing.expect(kept.pool.grid_keeps(source));
    for (sources.all[0..newest.len]) |source| {
        try std.testing.expect(!kept.pool.grid_keeps(source));
    }
    kept.pool.clear();
    for (sources.all) |source| try std.testing.expect(!kept.pool.grid_keeps(source));
}

test "a cover made ready is made once, whether its picture doesn't decode or it has none" {
    var kept: TestPool = undefined;
    try kept.init();
    defer kept.deinit();
    const fonts = kept.fonts();
    for ([_]Source{ test_source("/no/such/cover"), typed_source }) |source| {
        try std.testing.expect(kept.pool.prepare_grid(fonts, source));
        try std.testing.expect(!kept.pool.prepare_grid(fonts, source));
    }
}

test "the hero's covers are kept apart from the grid's" {
    var kept: TestPool = undefined;
    try kept.init();
    defer kept.deinit();
    const fonts = kept.fonts();
    const source = test_source("/no/such/cover");
    _ = try kept.pool.grid_cover(fonts, source);
    try std.testing.expect(!kept.pool.hero_keeps(source));
    try std.testing.expect(kept.pool.prepare_hero(fonts, source));
    try std.testing.expect(kept.pool.hero_keeps(source));
    try std.testing.expect(!kept.pool.prepare_hero(fonts, source));
    _ = try kept.pool.hero_cover(fonts, source);
    try std.testing.expect(kept.pool.hero_keeps(source));
}

test "a cover given back and made again has the same pixels" {
    var kept: TestPool = undefined;
    try kept.init();
    defer kept.deinit();
    const fonts = kept.fonts();
    var sources: TestSources = .{};
    try sources.init();
    const first = sources.all[0];
    var drawn: [grid_cover_bytes]u8 = undefined;
    @memcpy(&drawn, try kept.pool.grid_cover(fonts, first));
    try std.testing.expect(kept.pool.grid_keeps(first));
    for (sources.all[1..]) |source| _ = try kept.pool.grid_cover(fonts, source);
    try std.testing.expect(!kept.pool.grid_keeps(first));
    try std.testing.expectEqualSlices(u8, &drawn, try kept.pool.grid_cover(fonts, first));
}

test "a cover is another's by its title, where that ends, or its book's file replaced" {
    const source = test_source("/no/such/cover");
    var renamed = source;
    renamed.title = "Another Title";
    try std.testing.expect(source.key() != renamed.key());
    var replaced = source;
    replaced.picture_from += 1;
    try std.testing.expect(source.key() != replaced.key());
    var shorter = typed_source;
    shorter.title = "A";
    shorter.author = "B by C";
    var longer = typed_source;
    longer.title = "AB";
    longer.author = " by C";
    try std.testing.expect(shorter.key() != longer.key());
}
