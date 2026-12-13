//! Whether the pretend reader is awake: it can't say. Kept awake through its control
//! program. Conforms to platform/contracts.zig `Power`.
const power = @import("../model/power.zig");
const control = @import("control.zig");

/// What asks whether it's awake: its control program, whose answer `state_of` reads.
pub const awake_argv: [*:null]const ?[*:0]const u8 = &[_:null]?[*:0]const u8{
    control.program, "awake",
};

/// Never awake nor asleep by what it says: unknown, which no caller takes as locked.
pub fn state_of(text: []const u8) ?power.PowerState {
    _ = text; // Its control program says nothing of it
    return null;
}

/// It can't be asked.
pub fn state() ?power.PowerState {
    return null;
}

/// Nothing: its own software, were there any, would suspend it.
pub fn sleep() void {}

/// `pretend-ctl wake 1`.
pub fn wake() void {
    control.send("wake", 1);
}

/// `pretend-ctl awake <0|1>`.
pub fn hold_awake(on: bool) void {
    control.send("awake", @intFromBool(on));
}
