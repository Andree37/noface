//! The library's covers, decoded and scaled once and kept in a pool of fixed size: a
//! cover not seen for a while gives its slot to the next, and is decoded again (about
//! 10 ms) if it comes back. However many books the library has, and however far it's
//! paged through, every book shows its own cover, in the same memory.
const std = @import("std");
const assert = std.debug.assert;
const style = @import("style.zig");
const library = @import("library.zig");
const image = @import("../gfx/image.zig");
const memory = @import("../base/memory.zig");

/// Covers of the grid kept at once: the page shown and those either side are ready
/// together, and a page's more stay for paging back and forth.
pub const grid_slots: u32 = (pages_ready + 1) * library.page_books_max;
/// The page shown and the one either side.
const pages_ready = 3;
/// Covers of the hero's size: the book to continue, and the few it was before.
pub const hero_slots: u32 = 4;

/// What the pool takes, in the library's region.
pub const bytes: u64 = grid_slots * grid_cover_bytes + hero_slots * hero_cover_bytes;
const grid_cover_bytes: u32 = style.cover.width * style.cover.height;
const hero_cover_bytes: u32 = style.cover.hero_width * style.cover.hero_height;

comptime {
    // The page shown and both sides fit, with room to spare; what the pool takes is
    // counted in the library's region (setup.zig), which checks it all fits
    assert(grid_slots > pages_ready * library.page_books_max);
    assert(hero_slots >= 1);
}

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
    /// names (a new scenario in the tests).
    pub fn clear(pool: *Pool) void {
        pool.grid.clear();
        pool.hero.clear();
        assert(pool.grid.keys[0] == null);
        assert(pool.hero.keys[0] == null);
    }

    /// The grid-sized cover of the picture at `path`, or null for none (no path, or a
    /// picture that won't decode, which isn't tried again while it's kept).
    pub fn grid_cover(pool: *Pool, path: ?[:0]const u8) ?[]const u8 {
        const cover = pool.grid.get(path) orelse return null;
        assert(cover.len == grid_cover_bytes);
        return cover;
    }

    /// Makes the grid-sized cover of the picture at `path` ready for `grid_cover`, kept
    /// as if just shown. True when that took decoding it, the work a caller paces; false
    /// for one kept already, or no path.
    pub fn prepare_grid(pool: *Pool, path: ?[:0]const u8) bool {
        const p = path orelse return false;
        const kept = pool.grid.keep(p);
        assert(pool.grid.keys[kept.slot] == key_of(p));
        return kept.decoded_now;
    }

    /// The hero-sized cover of the picture at `path`, as `grid_cover`.
    pub fn hero_cover(pool: *Pool, path: ?[:0]const u8) ?[]const u8 {
        const cover = pool.hero.get(path) orelse return null;
        assert(cover.len == hero_cover_bytes);
        return cover;
    }

    /// Makes the hero-sized cover of the picture at `path` ready for `hero_cover`, as
    /// `prepare_grid`: a decoding of its own, larger than a grid cover's, paced apart.
    pub fn prepare_hero(pool: *Pool, path: ?[:0]const u8) bool {
        const p = path orelse return false;
        const kept = pool.hero.keep(p);
        assert(pool.hero.keys[kept.slot] == key_of(p));
        return kept.decoded_now;
    }

    /// Which decoding of the picture at `path` the grid keeps, as `Held` says: looked
    /// up only, nothing decoded or marked used.
    pub fn grid_held(pool: *const Pool, path: ?[:0]const u8) Held {
        return held_in(&pool.grid.keys, &pool.grid.made, path);
    }

    /// Which decoding of the picture at `path` the hero's covers keep, as `grid_held`.
    pub fn hero_held(pool: *const Pool, path: ?[:0]const u8) Held {
        return held_in(&pool.hero.keys, &pool.hero.made, path);
    }
};

/// What a cover drawn now would be drawn from: no picture (the cover set in type), a
/// picture not kept (drawing it decodes it), or the decoding kept, by when it was made.
/// A cover drawn while one was kept is the same while the same one is: the pixels of a
/// slot change only as another decoding is made into it.
pub const Held = union(enum) { no_picture, not_kept, kept: u32 };

/// `slots` covers of `width` x `height`, each found by its picture's path, given back
/// by CLOCK: the hand passes over slots used since it last came round (clearing that),
/// and takes the first that wasn't.
fn Shelf(comptime slots: u32, comptime width: u32, comptime height: u32) type {
    comptime assert(slots > 0);
    comptime assert(width * height > 0);
    return struct {
        const S = @This();
        const Pixels = [slots][width * height]u8;

        pixels: *Pixels,
        keys: [slots]?u64 = @splat(null), // Null: no cover in it
        decoded: [slots]bool = @splat(false), // False: tried, and no picture
        used: [slots]bool = @splat(false),
        hand: u32 = 0,
        /// When each slot's decoding was made, counted in `made_count`: a slot made
        /// again is told apart from the one it was, even under the same picture's path.
        made: [slots]u32 = @splat(0),
        made_count: u32 = 0,

        fn clear(s: *S) void {
            assert(s.hand < slots);
            s.keys = @splat(null); // Nothing kept: `made` says nothing till made again
            s.used = @splat(false);
            s.hand = 0;
        }

        /// The cover of the picture at `path`, or null for none: no path (a book without
        /// a thumbnail), or a picture that doesn't decode.
        fn get(s: *S, path: ?[:0]const u8) ?[]const u8 {
            assert(s.hand < slots);
            const p = path orelse return null;
            const slot = s.keep(p).slot;
            return if (s.decoded[slot]) &s.pixels[slot] else null;
        }

        /// The slot of the picture at `path`, decoded into the one the hand gives if no
        /// slot has it yet (`decoded_now`), and marked used.
        fn keep(s: *S, path: [:0]const u8) struct { slot: u32, decoded_now: bool } {
            assert(path.len > 0);
            const key = key_of(path);
            const found: ?u32 = for (s.keys, 0..) |k, i| {
                if (k == key) break @intCast(i);
            } else null;
            const slot = found orelse s.fill(key, path);
            assert(s.keys[slot] == key);
            s.used[slot] = true;
            return .{ .slot = slot, .decoded_now = found == null };
        }

        /// Decodes the picture at `path` into the slot the hand gives, and returns it.
        fn fill(s: *S, key: u64, path: [:0]const u8) u32 {
            assert(path.len > 0);
            // Twice round at most: the first pass clears every slot's use
            const slot = for (0..2 * slots) |_| {
                const at = s.hand;
                s.hand = (s.hand + 1) % slots;
                if (!s.used[at]) break at;
                s.used[at] = false;
            } else unreachable;
            assert(slot < slots);
            s.keys[slot] = key;
            s.decoded[slot] = image.load_into(&s.pixels[slot], path, width, height);
            s.made_count +%= 1; // Told apart from the last 2^32 made, more than ever kept
            s.made[slot] = s.made_count;
            return slot;
        }
    };
}

/// Which decoding of the picture at `path` a shelf keeps (`Held`), by its slots' `keys`
/// and when each was `made`: looked up only.
fn held_in(keys: []const ?u64, made: []const u32, path: ?[:0]const u8) Held {
    assert(keys.len == made.len); // A slot's each
    const p = path orelse return .no_picture;
    const key = key_of(p);
    for (keys, made) |k, when| {
        if (k == key) return .{ .kept = when };
    }
    assert(std.mem.indexOfScalar(?u64, keys, key) == null);
    return .not_kept;
}

/// A picture's path as a number: two different paths giving one is about 2^-64.
fn key_of(path: []const u8) u64 {
    assert(path.len > 0);
    return std.hash.Wyhash.hash(0x6e6f66616365, path);
}

test "the pool keeps every cover it can and gives back the least lately used" {
    const alloc = std.testing.allocator;
    var budget = memory.Budget{ .name = "covers", .child = alloc, .limit = 64 << 20 };
    var pool: Pool = undefined;
    try pool.init(&budget);
    defer budget.allocator().destroy(pool.grid.pixels);
    defer budget.allocator().destroy(pool.hero.pixels);
    var names: [grid_slots + 8][32]u8 = undefined;
    var paths: [grid_slots + 8][:0]const u8 = undefined;
    for (&names, &paths, 0..) |*name, *path, i| {
        path.* = try std.fmt.bufPrintSentinel(name, "/no/such/cover-{d}", .{i}, 0);
    }
    // Pictures that don't decode are kept as "none", so they aren't tried again
    for (paths[0..grid_slots]) |path| try std.testing.expect(pool.grid_cover(path) == null);
    for (paths[0..grid_slots]) |path| {
        const key = key_of(path);
        try std.testing.expect(std.mem.indexOfScalar(?u64, &pool.grid.keys, key) != null);
    }
    // More than fit: older ones give way, and every new one has a slot
    for (paths[grid_slots..]) |path| _ = pool.grid_cover(path);
    for (paths[grid_slots..]) |path| {
        const key = key_of(path);
        try std.testing.expect(std.mem.indexOfScalar(?u64, &pool.grid.keys, key) != null);
    }
    try std.testing.expect(pool.grid_cover(null) == null); // No picture, no cover
    pool.clear();
    try std.testing.expect(std.mem.indexOfScalar(?u64, &pool.grid.keys, key_of(paths[0])) == null);
    // Made ready ahead: decoded once, then kept, as a picture that didn't decode is
    try std.testing.expect(pool.prepare_grid(paths[0]));
    try std.testing.expect(!pool.prepare_grid(paths[0]));
    try std.testing.expect(!pool.prepare_grid(null));
    // The hero's, the same, on a shelf of its own: kept as `hero_cover` then finds it
    try std.testing.expect(pool.hero_held(paths[0]) == .not_kept);
    try std.testing.expect(pool.prepare_hero(paths[0]));
    const prepared = pool.hero_held(paths[0]);
    try std.testing.expect(prepared == .kept);
    try std.testing.expect(!pool.prepare_hero(paths[0]));
    try std.testing.expect(pool.hero_cover(paths[0]) == null); // Doesn't decode
    try std.testing.expectEqual(prepared, pool.hero_held(paths[0]));
    try std.testing.expect(!pool.prepare_hero(null));
}

test "a cover given back and decoded again is told apart from the one drawn before" {
    const alloc = std.testing.allocator;
    var budget = memory.Budget{ .name = "covers", .child = alloc, .limit = 64 << 20 };
    var pool: Pool = undefined;
    try pool.init(&budget);
    defer budget.allocator().destroy(pool.grid.pixels);
    defer budget.allocator().destroy(pool.hero.pixels);
    var names: [grid_slots + 1][32]u8 = undefined;
    var paths: [grid_slots + 1][:0]const u8 = undefined;
    for (&names, &paths, 0..) |*name, *path, i| {
        path.* = try std.fmt.bufPrintSentinel(name, "/no/such/cover-{d}", .{i}, 0);
    }
    try std.testing.expect(pool.grid_held(null) == .no_picture);
    try std.testing.expect(pool.grid_held(paths[0]) == .not_kept);
    _ = pool.grid_cover(paths[0]);
    const drawn = pool.grid_held(paths[0]);
    try std.testing.expect(drawn == .kept);
    // Looking leaves it as it is, and showing it again draws from the same decoding
    _ = pool.grid_cover(paths[0]);
    try std.testing.expectEqual(drawn, pool.grid_held(paths[0]));
    // Every slot taken by others, it's given back, then decoded again: another decoding
    for (paths[1..]) |path| _ = pool.grid_cover(path);
    try std.testing.expect(pool.grid_held(paths[0]) == .not_kept);
    _ = pool.grid_cover(paths[0]);
    try std.testing.expect(pool.grid_held(paths[0]) == .kept);
    try std.testing.expect(pool.grid_held(paths[0]).kept != drawn.kept);
    // The hero's covers are kept apart from the grid's
    try std.testing.expect(pool.hero_held(paths[0]) == .not_kept);
}
