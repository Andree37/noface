//! Amazon's lipc services, as the Kindle's own parts ask them: a property read or set with
//! the lipc command line tools, given up on after one short wait, and the watchers of its
//! events.
const std = @import("std");
const assert = std.debug.assert;
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const process = @import("../sys/process.zig");
const log = std.log.scoped(.lipc);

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
    tell(&argv);
}

/// Runs a command that changes something, given up on as every call is, so a hung lipc
/// can't hold a screen. Its answer says nothing: whoever needs to know reads the value back.
pub fn tell(argv: [*:null]const ?[*:0]const u8) void {
    assert(argv[0] != null);
    var buffer: [32]u8 = undefined;
    const answered = process.run_until(argv, &buffer, deadline()) != null;
    if (!answered) log.info("not told:{f}", .{Told{ .argv = argv }});
}

/// A command as noface's log says it: what was told to which service, past the program.
const Told = struct {
    argv: [*:null]const ?[*:0]const u8,

    pub fn format(t: Told, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(t.argv[0] != null);
        for (std.mem.span(t.argv)[1..]) |argument| try w.print(" {s}", .{argument.?});
    }
};

test "a command not answered is logged by its service, property and value" {
    const told: Told = .{ .argv = &.{ set_program, "-s", "com.lab126.x", "sync", "1" } };
    try std.testing.expectFmt("not told: -s com.lab126.x sync 1", "not told:{f}", .{told});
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
    const digits_max = comptime std.fmt.count("{d}", .{std.math.maxInt(u32)});
    comptime assert(value_bytes_max >= digits_max + 1);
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

/// Starts a child that prints the named events of one lipc publisher, one per line, its
/// `out` pipe non-blocking, as the loop that polls it reads without waiting.
fn watch_events(comptime publisher: [*:0]const u8, comptime events: [*:0]const u8) ?process.Child {
    comptime assert(std.mem.startsWith(u8, std.mem.span(publisher), service_prefix));
    comptime assert(std.mem.span(events).len > 0);
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/lipc-wait-event", "-m", publisher, events };
    const child = process.spawn(&argv) orelse return null;
    assert(child.pid > 0);
    assert(child.out >= 0);
    if (!linux.set_nonblocking(child.out)) {
        process.stop(child.pid);
        os.close(child.out);
        return null;
    }
    return child;
}

/// What noface watches: a publisher, and its events, comma-separated as lipc-wait-event
/// takes them. The launcher finds these watchers by them too (home.zig).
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
    return watch_events(power_watched.publisher, power_watched.events);
}

/// A computer setting up the USB connection, from the volume manager.
pub fn watch_usb_events() ?process.Child {
    return watch_events(usb_watched.publisher, usb_watched.events);
}

/// True while USB carries a network (as Jobman's SSH does) rather than file transfer.
pub fn usb_for_network() bool {
    return (get("com.lab126.volumd", "useUsbForNetwork", deadline()) orelse 0) == 1;
}

test "tool output parses" {
    try std.testing.expectEqual(@as(u32, 21), parse_int("21\n").?);
    try std.testing.expect(parse_int("failed\n") == null);
}
