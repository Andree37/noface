//! The README's tour of noface: a GIF of the real noface on a Kindle, recorded from the
//! screen's memory as tools/e2e/tour.e2e plays the tour (docs/DEVELOPING.md, How the
//! tour was recorded).
//! Usage: tour seed <folder>/tour
//!        tour gif <recording> <marks> <out.gif>
//! `seed` makes the test folder the tour plays on: demo books from Project Gutenberg, a
//! reading history, and the script (tour/seed.zig). `gif` makes the GIF from what
//! tools/fbrec.zig recorded and the marks tools/e2e.zig wrote as it played the script
//! (tour/film.zig). Built for this computer by `zig build host-tools`, into zig-out/bin.
const std = @import("std");
const seed = @import("tour/seed.zig");
const film = @import("tour/film.zig");

const usage =
    \\usage: tour seed <folder>/tour
    \\       tour gif <recording> <marks> <out.gif>
    \\
;

// Assertions: it reads only its arguments, outside data; each command asserts its own.
pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const command = if (args.len > 1) args[1] else "";
    if (std.mem.eql(u8, command, "seed") and args.len == 3) {
        return seed.run(gpa, init.io, args[2]);
    }
    if (std.mem.eql(u8, command, "gif") and args.len == 5) {
        return film.run(gpa, init.io, args[2], args[3], args[4]);
    }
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
