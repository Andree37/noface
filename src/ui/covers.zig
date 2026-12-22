//! The library's covers, made once at the size they're shown and kept in a pool of
//! fixed size: a book's picture decoded and scaled, or, for a book without one, its
//! title and author set in type (about 1 ms each). A cover not seen for a while gives
//! its slot to the next, and is made again if it comes back. However many books the
//! library has, and however far it's paged through, every book shows its own cover, in
//! the same memory, and a page whose covers are kept costs their copies alone.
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

/// Covers of the grid kept at once: the page shown and those either side are ready
/// together, and a page's more stay for paging back and forth.
pub const grid_slots: u32 = (pages_ready + 1) * library.page_books_max;
/// The page shown and the one either side (layout/page_cache.zig).
const pages_ready = page_cache.slots;
/// The covers of the hero's size a page shows: the first page's, the book to continue.
pub const hero_per_page: u32 = 1;
/// Covers of the hero's size kept, as the grid's are: the first page's, and as many
/// again as the pages made ready beside it, for the books it was before (a book read
/// on another device, or the last one finished, coming back to lead).
pub const hero_slots: u32 = (pages_ready + 1) * hero_per_page;

/// What the pool takes, in the library's region.
pub const bytes: u64 = grid_slots * grid_cover_bytes + hero_slots * hero_cover_bytes;
const grid_cover_bytes: u32 = style.cover.width * style.cover.height;
const hero_cover_bytes: u32 = style.cover.hero_width * style.cover.hero_height;

// A cover set in type, for a book with no picture: its title from under the head the
// library's badges take down, a short rule under it, and the author along the bottom,
// over the foot they take.
/// The band at the cover's head the library draws its badges in, the title kept under
/// it, so a badge is never drawn over the title (ui/library.zig `cover_head`).
const type_head = library.cover_head;
const type_title_gap = style.space.hair; // Between the head and the title's highest letters
/// How high the title's letters reach over their baseline, at most: the size of the
/// cover font it's set in (setup.zig), which a font is scaled to (gfx/font.zig
/// `Font.init`).
const type_title_reach = style.text.sample;
/// From the cover's top to the title's first baseline.
const type_title_top = type_head + type_title_gap + type_title_reach;
const type_title_step = style.line_step(style.text.sample); // The cover type's lines
/// From the title's last baseline to the rule's top: past its lowest letters, which
/// reach under it far less than a line's step, so a long title keeps its lines.
const type_rule_drop = style.space.medium;
const type_rule_height = style.space.hair;
const type_rule_width = style.space.wide;
const type_inset = style.space.medium; // The title and author in from the cover's sides
const type_edge = style.stroke; // Its outline
const picture_edge = style.fine_line; // A picture's outline (`framed`)
/// The band at the cover's foot the library draws its badges in, the author kept above
/// it, so a badge is never drawn over the author (ui/library.zig `cover_foot`).
const type_foot = library.cover_foot;
const type_author_gap = style.space.hair; // Between the author's lowest letters and the foot
/// How far the author's letters reach, from the lowest under their baseline to the
/// highest over it: the size of the caption font it's set in (setup.zig), which a font
/// is scaled to (gfx/font.zig `Font.init`).
const type_author_reach = style.text.caption;
const type_rule_gap = style.space.tiny; // At least this between the rule and the author's letters
/// From the cover's bottom up to the top of its author's letters.
const type_author_top = type_foot + type_author_gap + type_author_reach;

comptime {
    // The page shown and both sides fit, with room to spare; what the pool takes is
    // counted in the library's region (setup.zig), which checks it all fits
    assert(grid_slots > pages_ready * library.page_books_max);
    assert(hero_slots > hero_per_page);
    // On a cover set in type, the head's badges, the title's lines, its rule and the
    // author never meet, a long title's four lines kept, on the grid's covers and the
    // hero's
    for ([_]u32{ style.cover.height, style.cover.hero_height }) |h| {
        const lines = type_title_lines(h);
        assert(lines >= 4);
        assert(type_title_top > type_title_step); // A line's place over the first
        const last_baseline = type_title_top + (lines - 1) * type_title_step;
        const rule_bottom = last_baseline + type_rule_drop + type_rule_height;
        assert(rule_bottom + type_rule_gap <= h - type_author_top);
    }
    for ([_]u32{ style.cover.width, style.cover.hero_width }) |w| assert(w > 2 * type_inset);
}

/// What a book's cover is made from: its picture, and the book's file it was made from,
/// or, for a book without one or whose picture doesn't decode, its title and author set
/// in type. Books alike in all of them show the same cover, so they share it.
pub const Source = struct {
    picture: ?[:0]const u8,
    /// The book's file the picture was made from, as its size and change time say it
    /// (`catalog.Entry.file_size`): a book replaced under the same name has its picture
    /// made again at the same path, and is another cover. 0 without a picture.
    picture_from: u64,
    title: []const u8,
    author: []const u8,

    /// The seeds of the hashes below, each its own: "noface" and "nofile" in ASCII, so
    /// the two never feed one another's numbers.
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
        if (source.picture) |p| assert(p.len > 0); // The index keeps none empty
        if (source.picture == null) assert(source.picture_from == 0);
        return source;
    }

    /// Which version of the book's file it is, as one number of its size and change time:
    /// a picture from a file copied over again is told apart from the old one's.
    fn file_version(e: *const catalog.Entry) u64 {
        assert(e.cover_picture() != null); // Only a picture is told apart by its file
        return digest.of_numbers(file_version_seed, &.{ e.file_size, @bitCast(e.file_modified) });
    }

    /// The source as a number: two different ones giving one is about 2^-64.
    fn key(s: Source) u64 {
        var h = std.hash.Wyhash.init(key_seed);
        // Each part ended, so where one stops and the next starts counts
        h.update(s.picture orelse "");
        h.update(&.{0});
        h.update(std.mem.asBytes(&s.picture_from));
        h.update(s.title);
        h.update(&.{0});
        h.update(s.author);
        return h.final();
    }
};

pub const Pool = struct {
    grid: Shelf(grid_slots, style.cover.width, style.cover.height),
    hero: Shelf(hero_slots, style.cover.hero_width, style.cover.hero_height),

    /// A pool whose pixels come from `budget`, kept for good, and memory only once a
    /// cover is drawn into them.
    pub fn init(pool: *Pool, budget: *memory.Budget) !void {
        pool.grid = .{ .pixels = try budget.untouched_one(@TypeOf(pool.grid).Pixels) };
        pool.hero = .{ .pixels = try budget.untouched_one(@TypeOf(pool.hero).Pixels) };
        assert(pool.grid.hand == 0);
        assert(pool.hero.hand == 0);
    }

    /// Forgets every cover, for a library whose covers may have changed under the same
    /// names, or whose fonts did (a new scenario in the tests).
    pub fn clear(pool: *Pool) void {
        pool.grid.clear();
        pool.hero.clear();
        assert(pool.grid.keys[0] == null);
        assert(pool.hero.keys[0] == null);
    }

    /// The grid-sized cover made from `source`, made now, set in `fonts` if it's type,
    /// when it isn't kept.
    pub fn grid_cover(pool: *Pool, fonts: Fonts, source: Source) ![]const u8 {
        const cover = try pool.grid.get(fonts, source);
        assert(cover.len == grid_cover_bytes);
        return cover;
    }

    /// Makes the grid-sized cover of `source` ready for `grid_cover`, kept as if just
    /// shown. True when that took making it, the work a caller paces; false for one
    /// kept already, or one whose type couldn't be set, which drawing it says.
    pub fn prepare_grid(pool: *Pool, fonts: Fonts, source: Source) bool {
        // Ignored: as said above, drawing it tries again and fails with the reason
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

    /// Makes the hero-sized cover of `source` ready for `hero_cover`, as `prepare_grid`:
    /// a making of its own, larger than a grid cover's, paced apart.
    pub fn prepare_hero(pool: *Pool, fonts: Fonts, source: Source) bool {
        // Ignored: as `prepare_grid` says
        const kept = pool.hero.keep(fonts, source) catch return false;
        assert(pool.hero.keys[kept.slot] == source.key());
        return kept.made_now;
    }

    /// Whether the grid keeps `source`'s cover: looked up only, nothing made or marked
    /// used. What a cover shows is its source's alone (`Source`), kept or made again:
    /// whether it's kept says only whether showing it takes making it.
    pub fn grid_keeps(pool: *const Pool, source: Source) bool {
        return pool.grid.slot_of(source.key()) != null;
    }

    /// Whether the hero's covers keep `source`'s, as `grid_keeps`.
    pub fn hero_keeps(pool: *const Pool, source: Source) bool {
        return pool.hero.slot_of(source.key()) != null;
    }
};

/// `slots` covers of `width` x `height`, each found by its source's key, given back by
/// CLOCK: the hand passes over slots used since it last came round (clearing that),
/// and takes the first that wasn't.
fn Shelf(comptime slots: u32, comptime width: u32, comptime height: u32) type {
    comptime assert(slots > 0);
    comptime assert(width * height > 0);
    return struct {
        const S = @This();
        const Pixels = [slots][width * height]u8;

        pixels: *Pixels,
        keys: [slots]?u64 = @splat(null), // Null: no cover in it
        used: [slots]bool = @splat(false),
        hand: u32 = 0,

        fn clear(s: *S) void {
            assert(s.hand < slots);
            s.keys = @splat(null); // Nothing kept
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

        /// Makes `source`'s cover in the slot the hand gives, and returns it: its picture
        /// decoded, else its title set in type. A slot whose type couldn't be set keeps
        /// nothing, so it's never taken for a cover.
        fn fill(s: *S, fonts: Fonts, key: u64, source: Source) !u32 {
            assert(s.hand < slots);
            // Twice round at most: the first pass clears every slot's use
            const slot = for (0..2 * slots) |_| {
                const at = s.hand;
                s.hand = (s.hand + 1) % slots;
                if (!s.used[at]) break at;
                s.used[at] = false;
            } else unreachable;
            assert(slot < slots);
            s.keys[slot] = null; // Made whole below, or nothing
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

/// A picture's cover outlined with a fine rule, as a card's cover is (ui/card.zig), so
/// one that's mostly white, as a page of a PDF, stands apart from the white round it.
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

/// A book with no picture still gets a real cover: its title set in type, filling
/// `page`, the cover's own.
fn set_in_type(fonts: Fonts, page: Page, source: Source) !void {
    assert(page.holds_rows());
    // Room inside for the title, its rule and the author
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
    // The rule under the last line's baseline, its lowest letters over it; a step over
    // the first, the line before it, for a title of none
    assert(fonts.cover.descent < type_rule_drop);
    const last_baseline = type_title_top + used * type_title_step - type_title_step;
    const rule_y = last_baseline + type_rule_drop;
    page.fill_rect(type_inset, rule_y, type_rule_width, type_rule_height, style.black);
    // Its lowest letters just over the foot: its highest, then, under `type_author_top`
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

/// Fonts for the tests, one face at every size: the type covers' look isn't what they
/// check, only that each is made once and kept.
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

test "a cover set in type has room for its title's lines above the author" {
    // A long title's four lines at least, on a grid cover and the hero's
    try std.testing.expect(type_title_lines(style.cover.height) >= 4);
    try std.testing.expect(type_title_lines(style.cover.hero_height) >= 4);
}

/// A book whose picture is `path`, which doesn't decode: its cover is set in type.
fn test_source(path: [:0]const u8) Source {
    return .{ .picture = path, .picture_from = 1, .title = "A Title", .author = "An Author" };
}

test "the pool keeps every cover it can and gives back the least lately used" {
    const alloc = std.testing.allocator;
    var budget = memory.Budget{ .name = "covers", .child = alloc, .limit = 64 << 20 };
    var pool: Pool = undefined;
    try pool.init(&budget);
    defer budget.allocator().destroy(pool.grid.pixels);
    defer budget.allocator().destroy(pool.hero.pixels);
    var test_fonts: TestFonts = undefined;
    try test_fonts.init();
    const fonts = test_fonts.fonts();
    var names: [grid_slots + 8][32]u8 = undefined;
    var paths: [grid_slots + 8][:0]const u8 = undefined;
    for (&names, &paths, 0..) |*name, *path, i| {
        path.* = try std.fmt.bufPrintSentinel(name, "/no/such/cover-{d}", .{i}, 0);
    }
    // Pictures that don't decode are set in type, and kept, so they aren't tried again
    for (paths[0..grid_slots]) |path| _ = try pool.grid_cover(fonts, test_source(path));
    for (paths[0..grid_slots]) |path| {
        const key = test_source(path).key();
        try std.testing.expect(std.mem.indexOfScalar(?u64, &pool.grid.keys, key) != null);
    }
    // More than fit: older ones give way, and every new one has a slot
    for (paths[grid_slots..]) |path| _ = try pool.grid_cover(fonts, test_source(path));
    for (paths[grid_slots..]) |path| {
        const key = test_source(path).key();
        try std.testing.expect(std.mem.indexOfScalar(?u64, &pool.grid.keys, key) != null);
    }
    pool.clear();
    const first = test_source(paths[0]);
    try std.testing.expect(std.mem.indexOfScalar(?u64, &pool.grid.keys, first.key()) == null);
    // Made ready ahead: made once, then kept
    try std.testing.expect(pool.prepare_grid(fonts, first));
    try std.testing.expect(!pool.prepare_grid(fonts, first));
    // A book without a picture, the same: set in type once
    const typed: Source = .{
        .picture = null,
        .picture_from = 0,
        .title = "A Title",
        .author = "An Author",
    };
    try std.testing.expect(pool.prepare_grid(fonts, typed));
    try std.testing.expect(!pool.prepare_grid(fonts, typed));
    // The hero's, the same, on a shelf of its own: kept as `hero_cover` then finds it
    try std.testing.expect(!pool.hero_keeps(first));
    try std.testing.expect(pool.prepare_hero(fonts, first));
    try std.testing.expect(pool.hero_keeps(first));
    try std.testing.expect(!pool.prepare_hero(fonts, first));
    _ = try pool.hero_cover(fonts, first);
    try std.testing.expect(pool.hero_keeps(first));
}

test "a cover given back and made again is the same cover, made from the same source" {
    const alloc = std.testing.allocator;
    var budget = memory.Budget{ .name = "covers", .child = alloc, .limit = 64 << 20 };
    var pool: Pool = undefined;
    try pool.init(&budget);
    defer budget.allocator().destroy(pool.grid.pixels);
    defer budget.allocator().destroy(pool.hero.pixels);
    var test_fonts: TestFonts = undefined;
    try test_fonts.init();
    const fonts = test_fonts.fonts();
    var names: [grid_slots + 1][32]u8 = undefined;
    var paths: [grid_slots + 1][:0]const u8 = undefined;
    for (&names, &paths, 0..) |*name, *path, i| {
        path.* = try std.fmt.bufPrintSentinel(name, "/no/such/cover-{d}", .{i}, 0);
    }
    const first = test_source(paths[0]);
    try std.testing.expect(!pool.grid_keeps(first));
    var drawn: [grid_cover_bytes]u8 = undefined;
    @memcpy(&drawn, try pool.grid_cover(fonts, first));
    try std.testing.expect(pool.grid_keeps(first));
    // Every slot taken by others, it's given back, then made again: the same pixels,
    // so a page drawn with it before is still as it would be drawn now
    for (paths[1..]) |path| _ = try pool.grid_cover(fonts, test_source(path));
    try std.testing.expect(!pool.grid_keeps(first));
    try std.testing.expectEqualSlices(u8, &drawn, try pool.grid_cover(fonts, first));
    // Another title on the same picture is another cover
    var renamed = first;
    renamed.title = "Another Title";
    try std.testing.expect(!pool.grid_keeps(renamed));
    // So is its picture made again from the book's file replaced under the same name
    var replaced = first;
    replaced.picture_from += 1;
    try std.testing.expect(!pool.grid_keeps(replaced));
    // The hero's covers are kept apart from the grid's
    try std.testing.expect(!pool.hero_keeps(first));
}
