//! Times decoding pictures as noface does it, on this computer or on the device: each
//! file given made into a library cover, decoded and scaled as its rows come into the
//! cover's pixels (ui/covers.zig `make`, through gfx/image.zig `load_into`), and decoded
//! whole at its own size, and its file mapped and read alone, so a cover's time reads
//! as its file's, its decoding's and its scaling's.
//! Prints a table of milliseconds, the least of `rounds` runs each, as the device's
//! other work only ever adds to a run.
//!
//! Usage: picture_bench <picture>...
//! Built by `zig build picture-bench`: zig-out/bin/picture_bench_host for this computer
//! and zig-out/bin/picture_bench for the device. Reads the pictures and writes nothing.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;

const image = core.cover;
const style = core.style;
const decoder_memory = core.decoder_memory;
const decoded = core.decoded;
const file = core.file;
const now_us = core.os.now_us;

/// Runs of each timing, the least kept.
const rounds = 5;

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.page_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    assert(rounds > 0);
    if (args.len < 2) {
        std.debug.print("usage: picture_bench <picture>...\n", .{});
        std.process.exit(2);
    }
    // Pictures decoded in the device's own decoders' region, as the app decodes them
    decoder_memory.use(try core.setup.decoders());
    const size: image.Size = .{ .width = style.cover.width, .height = style.cover.height };
    const cover = try gpa.alloc(u8, @as(u32, size.width) * size.height);
    defer gpa.free(cover);
    assert(cover.len > 0);
    const head = .{ "cover ms", "whole ms", "map ms", "own size" };
    std.debug.print("{s:>9} {s:>9} {s:>9} {s:>11}  picture\n", head);
    var totals: [3]u64 = .{ 0, 0, 0 };
    for (args[1..]) |path| {
        const timed = time_picture(gpa, path, cover, size) orelse {
            const unread = .{ "-", "-", "-", "unread", path };
            std.debug.print("{s:>9} {s:>9} {s:>9} {s:>11}  {s}\n", unread);
            continue;
        };
        totals[0] += timed.cover_us;
        totals[1] += timed.whole_us;
        totals[2] += timed.map_us;
        std.debug.print("{d:>9.2} {d:>9.2} {d:>9.2} {d:>5}x{d:<5}  {s}\n", .{
            ms(timed.cover_us),
            ms(timed.whole_us),
            ms(timed.map_us),
            timed.width,
            timed.height,
            path,
        });
    }
    const all = .{ ms(totals[0]), ms(totals[1]), ms(totals[2]), "" };
    std.debug.print("{d:>9.2} {d:>9.2} {d:>9.2} {s:>11}  all\n", all);
}

/// What one picture took: made into a cover, decoded whole, its file mapped and read,
/// and its own size.
const Timed = struct { cover_us: u64, whole_us: u64, map_us: u64, width: u32, height: u32 };

/// The least of `rounds` runs of making `path` a cover in `cover`, `size` big, and of
/// decoding it whole: null when it isn't a picture noface reads.
fn time_picture(
    gpa: std.mem.Allocator,
    path: [*:0]const u8,
    cover: []u8,
    size: image.Size,
) ?Timed {
    assert(size.width > 0);
    assert(cover.len == @as(u64, size.width) * size.height);
    const data = file.map(path) catch return null;
    defer file.unmap(data);
    const never = std.math.maxInt(u64);
    var timed: Timed = .{
        .cover_us = never,
        .whole_us = never,
        .map_us = never,
        .width = 0,
        .height = 0,
    };
    for (0..rounds) |_| {
        const t0 = now_us();
        if (!image.load_into(cover, path, size)) return null;
        const t1 = now_us();
        timed.cover_us = @min(timed.cover_us, t1 - t0);
        const memory_in = decoder_memory.lent();
        const source: image.Encoded = .{ .bytes = data };
        const gray = image.decode_gray_from(gpa, memory_in, source, decoded.pixels_max) catch {
            return null;
        };
        timed.whole_us = @min(timed.whole_us, now_us() - t1);
        timed.map_us = @min(timed.map_us, time_map(path) orelse return null);
        timed.width = gray.width;
        timed.height = gray.height;
        gpa.free(gray.pixels);
    }
    return timed;
}

/// How long the file at `path` takes to map, read through and let go of, as a cover's
/// decoding does (gfx/image.zig `load`): null when it can't be mapped.
// Assertions: it reads a file of any size, and a clock that only goes forward.
fn time_map(path: [*:0]const u8) ?u64 {
    const t0 = now_us();
    const data = file.map(path) catch return null;
    var sum: u8 = 0;
    for (data) |byte| sum +%= byte;
    std.mem.doNotOptimizeAway(sum);
    file.unmap(data);
    return now_us() - t0;
}

fn ms(us: u64) f64 {
    return @as(f64, @floatFromInt(us)) / std.time.us_per_ms;
}
