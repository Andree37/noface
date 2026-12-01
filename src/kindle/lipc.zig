//! Amazon's lipc services, as the Kindle's own parts ask them (status.zig, power.zig,
//! lights.zig): a property read or set with the lipc command line tools, given up on
//! after one short wait, and the watchers of its events. Wireless, Bluetooth and sync
//! are asked here too.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const process = @import("../sys/process.zig");
const archive = @import("archive.zig");

/// Reads a property.
pub const get_program: [*:0]const u8 = "/usr/bin/lipc-get-prop";
/// Reads a property that's a table of fields, given a table (an empty one) on its input.
pub const hash_program = "/usr/bin/lipc-hash-prop";
/// Sets a property.
pub const set_program: [*:0]const u8 = "/usr/bin/lipc-set-prop";

/// Every lipc service is Amazon's, named under this.
pub const service_prefix = "com.lab126.";

pub fn parse_int(output: []const u8) ?u32 {
    return std.fmt.parseInt(u32, std.mem.trim(u8, output, " \n"), 10) catch null;
}

/// Settings calls answer at once when lipc is healthy; when it isn't, give up fast.
const timeout_ms = 3000;
/// As long as a call waits for its answer, in µs: what a setting is given to take.
pub const answer_us: u64 = timeout_ms * std.time.us_per_ms;

/// When a call asked now is given up on.
pub fn deadline() u64 {
    const now = os.now_us();
    const at = now + answer_us;
    assert(at > now);
    return at;
}

/// The number property `prop` of `service` holds, or null when it can't be asked by
/// `by` or isn't a number.
pub fn get(comptime service: [*:0]const u8, comptime prop: [*:0]const u8, by: u64) ?u32 {
    comptime assert(std.mem.startsWith(u8, std.mem.span(service), service_prefix));
    comptime assert(std.mem.span(prop).len > 0);
    const argv = [_:null]?[*:0]const u8{ get_program, service, prop };
    var buffer: [32]u8 = undefined;
    const length = process.run_until(&argv, &buffer, by) orelse return null;
    assert(length <= buffer.len);
    return parse_int(buffer[0..length]);
}

/// Sets number property `prop` of `service` to `value`.
pub fn set(comptime service: [*:0]const u8, comptime prop: [*:0]const u8, value: u32) void {
    var text: [value_bytes_max]u8 = undefined;
    const argv = set_command(&text, service, prop, value);
    var buffer: [32]u8 = undefined;
    // Ignored: a set answers nothing worth reading: whoever needs to know reads the value back
    _ = process.run_until(&argv, &buffer, deadline());
}

/// Room for any u32's ten digits and the closing zero, so formatting never fails.
pub const value_bytes_max = 16;

/// The command that sets `prop` of `service` to `value`, its value written in `text`.
pub fn set_command(
    text: *[value_bytes_max]u8,
    comptime service: [*:0]const u8,
    comptime prop: [*:0]const u8,
    value: u32,
) [4:null]?[*:0]const u8 {
    comptime assert(std.mem.startsWith(u8, std.mem.span(service), service_prefix));
    comptime assert(std.mem.span(prop).len > 0);
    comptime assert(value_bytes_max >= 10 + 1);
    // Ten digits at most, with room after for the closing zero
    const digits = std.fmt.printInt(text[0 .. text.len - 1], value, 10, .lower, .{});
    assert(digits > 0);
    assert(digits < text.len);
    text[digits] = 0;
    const argument: [:0]const u8 = text[0..digits :0];
    return .{ set_program, service, prop, argument };
}

/// The text property `prop` of `service` holds, into `buffer`, trimmed: empty when it
/// can't be asked by `by`.
pub fn get_text(
    comptime service: [*:0]const u8,
    comptime prop: [*:0]const u8,
    buffer: []u8,
    by: u64,
) []const u8 {
    comptime assert(std.mem.startsWith(u8, std.mem.span(service), service_prefix));
    comptime assert(std.mem.span(prop).len > 0);
    assert(buffer.len > 0);
    const argv = [_:null]?[*:0]const u8{ get_program, "-s", service, prop };
    const length = process.run_until(&argv, buffer, by) orelse return "";
    assert(length <= buffer.len);
    return std.mem.trim(u8, buffer[0..length], " \n");
}

/// Starts a child that prints the named events of one lipc publisher, one per line.
/// Its `out` pipe is non-blocking.
fn watch_events(comptime publisher: [*:0]const u8, comptime events: [*:0]const u8) ?process.Child {
    comptime assert(std.mem.startsWith(u8, std.mem.span(publisher), service_prefix));
    comptime assert(std.mem.span(events).len > 0);
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/lipc-wait-event", "-m", publisher, events };
    const child = process.spawn(&argv) orelse return null;
    assert(child.pid > 0);
    assert(child.out >= 0);
    // Read without waiting by the loop that polls it: one that would block is stopped
    if (!linux.set_nonblocking(child.out)) {
        process.stop(child.pid);
        _ = linux.close(child.out); // Ignored: our end of a pipe now unused
        return null;
    }
    return child;
}

/// What noface watches: a publisher, and its events, comma-separated as
/// lipc-wait-event takes them. The launcher finds these watchers by them too
/// (src/kindle/stock_ui.zig `is_noface_watcher`).
pub const Watched = struct { publisher: [:0]const u8, events: [:0]const u8 };
/// Locking and waking, and the charger's coming and going too, so the status bar's
/// bolt follows at once.
pub const power_watched: Watched = .{
    .publisher = "com.lab126.powerd",
    .events = "goingToScreenSaver,outOfScreenSaver,charging,notCharging",
};
/// A computer setting up the USB connection.
pub const usb_watched: Watched = .{ .publisher = "com.lab126.volumd", .events = "usbConfigured" };

/// Locking and waking, from powerd.
pub fn watch_power_events() ?process.Child {
    const child = watch_events(power_watched.publisher, power_watched.events);
    if (child) |c| assert(c.pid > 0); // Its whole group is killed on the way out
    return child;
}

/// A computer setting up the USB connection, from the volume manager.
pub fn watch_usb_events() ?process.Child {
    const child = watch_events(usb_watched.publisher, usb_watched.events);
    if (child) |c| assert(c.pid > 0); // Its whole group is killed on the way out
    return child;
}

/// True while USB carries a network (as Jobman's SSH does) rather than file transfer.
pub fn usb_for_network() bool {
    return (get("com.lab126.volumd", "useUsbForNetwork", deadline()) orelse 0) == 1;
}

/// Same as the Sync button in the stock panel, with the service that lists new books
/// started again first if it had stopped (kindle/archive.zig).
pub fn sync_now() void {
    archive.ensure_running();
    const service = "com.lab126.quickactions";
    comptime assert(std.mem.startsWith(u8, service, service_prefix));
    const argv = [_:null]?[*:0]const u8{ set_program, "-s", service, "syncAndCheck", "1" };
    var out: [32]u8 = undefined;
    // Given up on as fast as every other setting, so a hung lipc can't hold the panel.
    // Ignored: the sync runs on its own; what the command prints says nothing of it
    _ = process.run_until(&argv, &out, deadline());
}

/// Whether a sync asked for is still under way, as the Kindle's own Sync button shows
/// it: null when it can't be asked.
pub fn syncing() ?bool {
    var buffer: [8]u8 = undefined;
    const state = get_text("com.lab126.quickactions", "getSyncState", &buffer, deadline());
    assert(state.len <= buffer.len); // Read into `buffer`
    if (std.mem.eql(u8, state, "0")) return false;
    if (std.mem.eql(u8, state, "1")) return true;
    return null;
}

pub fn set_schedule(on: bool) void {
    set("com.lab126.powerd", "amberSchedEnable", if (on) 1 else 0);
}

pub fn set_airplane(on: bool) void {
    set("com.lab126.cmd", "wirelessEnable", if (on) 0 else 1);
}

pub fn airplane_on() ?bool {
    const value = get("com.lab126.cmd", "wirelessEnable", deadline()) orelse return null;
    return value == 0;
}

pub const bluetooth_service: [*:0]const u8 = "com.lab126.btfd";

/// Null when btfd can't be asked. Its state is 0 off, 1 on, 2 connected.
pub fn bluetooth_on() ?bool {
    const value = get(bluetooth_service, "BTstate", deadline()) orelse return null;
    return value != 0;
}

/// The Bluetooth daemon takes "<on>:<mode>". Mode 2 is the user's own switch, which
/// it remembers across reboots; mode 1 belongs to VoiceView, and other modes are refused.
pub fn set_bluetooth(on: bool) void {
    const value: [*:0]const u8 = if (on) "1:2" else "0:2";
    const argv = [_:null]?[*:0]const u8{ set_program, "-s", bluetooth_service, "BTenable", value };
    var buffer: [32]u8 = undefined;
    // Ignored: whether it took is read back with `bluetooth_on`, as the panel does
    _ = process.run_until(&argv, &buffer, deadline());
}

test "tool output parses" {
    try std.testing.expectEqual(@as(u32, 21), parse_int("21\n").?);
    try std.testing.expect(parse_int("failed\n") == null);
}
