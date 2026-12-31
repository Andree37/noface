//! The pretend reader's one control program, `pretend-ctl <what> <value>`, through which
//! noface asks the device anything it changes: a command each, given up on as soon as
//! a setting on a real device would be. What it answers says nothing.
const std = @import("std");
const assert = std.debug.assert;
const os = @import("../sys/os.zig");
const process = @import("../sys/process.zig");

const log = std.log.scoped(.control);

/// The program, where the pretend reader keeps it.
pub const program: [*:0]const u8 = "/opt/pretend/bin/pretend-ctl";

/// As long as a command waits for its answer, in µs.
pub const answer_us: u64 = 1 * std.time.us_per_s;

/// Room for any u32's ten digits and the closing zero, so formatting never fails.
const value_bytes_max = 16;

/// Runs `pretend-ctl <what> <value>`.
pub fn send(comptime what: [*:0]const u8, value: u32) void {
    comptime assert(std.mem.span(what).len > 0);
    var text: [value_bytes_max]u8 = undefined;
    const digits = std.fmt.printInt(text[0 .. text.len - 1], value, 10, .lower, .{});
    assert(digits > 0);
    assert(digits < text.len);
    text[digits] = 0;
    const argv = [_:null]?[*:0]const u8{ program, what, text[0..digits :0] };
    var out: [8]u8 = undefined;
    const ran = process.run_until(&argv, &out, os.now_us() + answer_us) != null;
    if (!ran) log.info("pretend-ctl {s} {d} didn't run", .{ what, value });
}
