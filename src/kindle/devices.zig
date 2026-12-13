//! The Kindle's input devices, as `sys/inputs.zig` finds them: what its own software
//! adds that isn't the button.
const std = @import("std");
const assert = std.debug.assert;
const inputs = @import("../sys/inputs.zig");

/// Input devices the Kindle's software adds that claim the power key but aren't the
/// button ("kindle-input-pt").
const ignored = [_][]const u8{"input-pt"};

comptime {
    for (ignored) |part| assert(part.len > 0);
}

/// The event numbers of the touch panel and the power button, on this Kindle.
pub fn find_inputs() inputs.Found {
    const found = inputs.find_inputs(&ignored);
    if (found.touch) |touch_number| assert(found.power != touch_number);
    return found;
}
