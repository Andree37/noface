//! The Kindle's input devices, as `sys/inputs.zig` finds them: what its own software
//! adds that isn't the button, and its touch panel's file when none is found.
const std = @import("std");
const assert = std.debug.assert;
const device = @import("../model/device.zig");
const inputs = @import("../sys/inputs.zig");

pub const Found = inputs.Found;
pub const InputPath = inputs.InputPath;
pub const input_path = inputs.input_path;

/// Input devices the Kindle's software adds that claim the power key but aren't the
/// button ("kindle-input-pt").
const ignored = [_][]const u8{"input-pt"};

comptime {
    for (ignored) |part| assert(part.len > 0);
}

/// The event numbers of the touch panel and the power button, on this Kindle.
pub fn find_inputs() Found {
    const found = inputs.find_inputs(&ignored);
    if (found.touch) |touch_number| assert(found.power != touch_number);
    return found;
}

/// The touch panel's device file, as found (`find_inputs`), or the Paperwhite's when
/// none is: what the app reads, and the test tools on the Kindle press.
pub fn touch_path(buffer: *InputPath) [:0]const u8 {
    return input_path(buffer, find_inputs().touch, device.input_fallback(device.target).touch);
}
