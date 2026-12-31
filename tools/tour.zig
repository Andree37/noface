//! The README's tour of noface: a GIF of the real noface on a Kindle, recorded as
//! tools/e2e/tour.e2e plays (docs/DEVELOPING.md, "How the tour was recorded").
//! Usage: tour seed <folder>/tour, which makes the test folder the tour plays on, or
//! tour gif <recording> <marks> <out.gif>, which makes the GIF from what was recorded.
const std = @import("std");
const assert = std.debug.assert;
const seed = @import("tour/seed.zig");
const film = @import("tour/film.zig");

const usage =
    \\usage: tour seed <folder>/tour
    \\       tour gif <recording> <marks> <out.gif>
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 3) fail_usage();
    const command = args[1];
    const paths = args[2..];
    assert(paths.len > 0);
    if (std.mem.eql(u8, command, "seed") and paths.len == 1) {
        return seed.run(gpa, init.io, paths[0]);
    }
    if (std.mem.eql(u8, command, "gif") and paths.len == 3) {
        const made_path = paths[paths.len - 1];
        assert(made_path.ptr == args[4].ptr);
        return film.run(gpa, init.io, paths[0], paths[1], made_path);
    }
    fail_usage();
}

fn fail_usage() noreturn {
    std.debug.print(usage, .{});
    std.process.exit(2);
}

test {
    _ = @import("tour/gif.zig");
    _ = @import("tour/caption.zig");
    _ = @import("tour/recording.zig");
    _ = @import("tour/film.zig");
    _ = @import("tour/seed.zig");
}
