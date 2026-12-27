//! What the Kindle's status bar and quick panel show, as Amazon's services say it (lipc):
//! its Wi-Fi, lights, airplane mode, Bluetooth, battery and the time, all read at once.
//! Conforms to platform/contracts.zig `Status`.
const std = @import("std");
const assert = std.debug.assert;
const line_of = @import("../text/line.zig").of;
const unicode = @import("../text/unicode.zig");
const process = @import("../sys/process.zig");
const power_supply = @import("../sys/power_supply.zig");
const quick_model = @import("../model/quick.zig");
const clock = @import("../base/clock.zig");
const os = @import("../sys/os.zig");
const zone = @import("../sys/zone.zig");
const paths = @import("paths.zig");
const lipc = @import("lipc.zig");
const bluetooth = @import("bluetooth.zig");
const radio = @import("radio.zig");

/// As long as a reading waits for its answer, in µs: what a setting is given to take.
pub const answer_us: u64 = lipc.answer_us;

/// The most commands `process.run_all` runs at once.
const commands_at_once_max = 16;

/// The name of the Wi-Fi network the Kindle is connected to, into `out`: empty when it
/// isn't connected or wifid doesn't say. Never logged: it's the reader's own.
pub fn network_name(out: []u8) []const u8 {
    assert(out.len > 0);
    // The table is answered only when asked with one: an empty table, on the input
    const command = "echo '{}' | " ++ lipc.hash_program ++ " com.lab126.wifid currentEssid";
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", command };
    var answer: [network_answer_bytes_max]u8 = undefined;
    const length = process.run_until(&argv, &answer, lipc.deadline()) orelse return out[0..0];
    assert(length <= answer.len);
    return essid_of(answer[0..length], out);
}

/// The most of wifid's table read: a network's fields, each a short line.
const network_answer_bytes_max = 512;

/// The network's name in wifid's table (`\tessid = "Home"`, with `\tconnected =
/// "yes"`), into `out`, cut at a character's end where it doesn't fit; empty when it
/// isn't connected.
pub fn essid_of(answer: []const u8, out: []u8) []const u8 {
    assert(out.len > 0);
    var name: []const u8 = "";
    var connected = false;
    var lines = std.mem.splitScalar(u8, answer, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "connected = ")) {
            connected = std.mem.eql(u8, trimmed["connected = ".len..], "\"yes\"");
        }
        if (!std.mem.startsWith(u8, trimmed, "essid = \"")) continue;
        const quoted = trimmed["essid = ".len..];
        // Between its quotes: the last one on the line ends it
        const end = std.mem.lastIndexOfScalar(u8, quoted, '"') orelse continue;
        if (end > 0) name = quoted[1..end];
    }
    if (!connected) return out[0..0];
    // A name not in UTF-8 (an old router's Latin-1) can't be drawn: none, so "On" shows
    if (!unicode.is_utf8(name)) return out[0..0];
    return unicode.copy_cut(out, name); // Never inside a character
}

test "the network's name is read from wifid's table while it's connected" {
    const answer = "Hash Index: 0\n\tnetid = 0\n\tessid = \"Casa Nova\"\n" ++
        "\tbssid = \"aa:bb:cc:dd:ee:ff\"\n\tconnected = \"yes\"\n";
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Casa Nova", essid_of(answer, &out));
    // Not connected, or no name: none
    const off = "\tessid = \"Casa\"\n\tconnected = \"no\"\n";
    try std.testing.expectEqualStrings("", essid_of(off, &out));
    try std.testing.expectEqualStrings("", essid_of("\tconnected = \"yes\"\n", &out));
    try std.testing.expectEqualStrings("", essid_of("", &out));
    // Cut to fit, never inside a character
    var short: [5]u8 = undefined;
    const accented = "\tessid = \"Caf\u{e9}s\"\n\tconnected = \"yes\"\n";
    try std.testing.expectEqualStrings("Caf\u{e9}", essid_of(accented, &short));
    var shorter: [4]u8 = undefined;
    try std.testing.expectEqualStrings("Caf", essid_of(accented, &shorter));
    // Not UTF-8: no name, so the tile says On
    const latin1 = "\tessid = \"Caf\xe9\"\n\tconnected = \"yes\"\n";
    try std.testing.expectEqualStrings("", essid_of(latin1, &out));
}

/// The most the Wi-Fi daemon says the signal is.
const signal_max = 5;

/// Maps wifid's "5/5" to the arcs of the icon.
pub fn signal_bars(signal: []const u8) u32 {
    comptime assert(quick_model.Quick.wifi_bars_max * 2 - 1 == signal_max); // Two steps an arc
    const slash = std.mem.indexOfScalar(u8, signal, '/') orelse return 0;
    const value = std.fmt.parseInt(u32, signal[0..slash], 10) catch return 0;
    // Out of 5, rounded up to the arcs. wifid's number is outside data: clamped first,
    // so rounding it up can't overflow
    const bars = @divFloor(@min(value, signal_max) + 1, 2);
    assert(bars <= quick_model.Quick.wifi_bars_max);
    return bars;
}

/// Everything the panel and status bar show, waited for. All reads share one short
/// deadline, so a hung lipc costs one wait, not one per value. A value that can't be
/// read keeps what `previous` had, so the panel never acts on a made-up zero.
pub fn read(previous: quick_model.Quick) quick_model.Quick {
    var reading: Reading = undefined;
    begin(&reading, previous);
    // Bounded by the reading's deadline: each step waits for output till then
    while (reading.batch.step(reading.batch.deadline)) {}
    return reading.answered();
}

/// The same reading, begun now and looked at later (`ended`), so the event loop never
/// waits for the device's answers: every value at once, ten small programs side by
/// side taking about as long as one. Its buffers are its own, lent to the programs.
pub const Reading = struct {
    previous: quick_model.Quick,
    buffers: [readings.len][reading_bytes_max]u8,
    outs: [readings.len][]u8,
    lengths: [readings.len]?u32, // How much each printed, as `process.Batch` counts it
    batch: process.Batch,

    /// What the reading found, once every program is done or out of time, in the
    /// table's order: a value that couldn't be read keeps what `previous` had.
    fn answered(r: *Reading) quick_model.Quick {
        r.batch.finish();
        var quick = r.previous;
        for (readings, r.buffers, r.lengths) |reading, buffer, length| {
            if (length) |printed| assert(printed <= buffer.len);
            const text = std.mem.trim(u8, buffer[0 .. length orelse 0], " \n");
            if (text.len > 0) reading.apply(&quick, text);
        }
        assert(quick.wifi_bars <= 3);
        assert(quick.clock_len <= quick.clock.len);
        // Plugged in, whether or not it's charging: a computer's port can be too weak
        // to charge, and a full battery stops; the stock Kindle shows the bolt either
        // way. The usbState of powerd stays 1 after the cable is pulled, so the
        // charger's own file decides
        if (power_supply.power()) |power| quick.plugged = power.plugged;
        // The offset `read_offset` gives each minute, from the zone, so the two never
        // disagree; `date`'s where the zone can't be read here
        return read_offset(quick, os.unix_time());
    }
};

/// A reading of everything the panel and status bar show, begun into `r` (which must
/// stay where it is till it's ended), from `previous`.
pub fn begin(r: *Reading, previous: quick_model.Quick) void {
    var argvs: [readings.len][*:null]const ?[*:0]const u8 = undefined;
    for (readings, &argvs) |reading, *argv| argv.* = reading.argv;
    r.previous = previous;
    for (&r.outs, &r.buffers) |*out, *buffer| out.* = buffer;
    r.batch.start(&argvs, &r.outs, &r.lengths, lipc.deadline());
    assert(r.outs.len == readings.len);
}

/// What reading `r` found, once it's done: null while its programs may still answer,
/// looked at without waiting.
pub fn ended(r: *Reading) ?quick_model.Quick {
    assert(r.outs.len == readings.len);
    if (r.batch.step(os.now_us())) return null;
    return r.answered();
}

/// The offset from UTC alone at `unix_s`, from the zone the C library reads, without
/// running `date`: for the reader's page, which shows the clock and nothing else of the
/// status, each minute, so a change of offset (daylight saving, a time zone set) shows
/// by the next. A zone that can't be read keeps the offset `previous` had, which `read`
/// took from `date`.
pub fn read_offset(previous: quick_model.Quick, unix_s: u64) quick_model.Quick {
    var quick = previous;
    if (zone.offset_now(@intCast(unix_s), paths.zone_file)) |offset| quick.utc_offset_s = offset;
    assert(quick.clock_len == previous.clock_len); // The clock's text is `read`'s alone
    return quick;
}

/// The most a reading's answer is read of: one short value each, a number, "5/5", a
/// state's name, or the clock as `date` prints it ("23:59 - 31 Dec 2099 +1400", 25
/// bytes), with room to spare; one longer is cut, and read as what fits.
const reading_bytes_max = 40;

comptime {
    assert("23:59 - 31 Dec 2099 +1400".len < reading_bytes_max);
}

/// One value the status bar and quick panel show: the command that reads it, what a
/// healthy Kindle answers (for the scenario tests' pretend one), and where it goes.
/// Room for a property's key: its service's name and its own.
pub const Key = [key_bytes_max]u8;
const key_bytes_max = 96;

pub const Value = struct {
    argv: [*:null]const ?[*:0]const u8,
    healthy: []const u8,
    apply: *const fn (quick: *quick_model.Quick, text: []const u8) void,

    /// "service prop", as the pretend Kindle names a property. Empty for `date`.
    pub fn key(r: Value, buffer: *Key) []const u8 {
        const argv = r.argv;
        assert(argv[0] != null); // A command names its program
        if (argv[0] != lipc.get_program) return "";
        const at: u8 = if (std.mem.eql(u8, std.mem.span(argv[1].?), "-s")) 2 else 1;
        const service = argv[at].?;
        assert(std.mem.startsWith(u8, std.mem.span(service), lipc.service_prefix));
        const named = line_of(buffer, "{s} {s}", .{ service, argv[at + 1].? });
        assert(named.len <= buffer.len);
        return named;
    }
};

const Apply = *const fn (*quick_model.Quick, []const u8) void;

/// Sets a number in the Quick from the value read, at most `max`: what the Kindle says
/// is outside data, which the screens draw and step from as a level they know.
fn number(comptime field: []const u8, comptime max: u32) Apply {
    comptime assert(@FieldType(quick_model.Quick, field) == u32);
    comptime assert(field.len > 0);
    return struct {
        fn apply(quick: *quick_model.Quick, text: []const u8) void {
            assert(text.len > 0);
            if (lipc.parse_int(text)) |value| @field(quick, field) = @min(value, max);
            assert(@field(quick, field) <= max);
        }
    }.apply;
}

/// Which values of a number mean a switch is on.
const OnWhen = enum { one, zero, not_zero };

/// Sets a switch in the Quick from the number read: on when it's `on_when`.
fn flag(comptime field: []const u8, comptime on_when: OnWhen) Apply {
    comptime assert(@FieldType(quick_model.Quick, field) == bool);
    comptime assert(field.len > 0);
    return struct {
        // Assertions: `text` is the device's answer, outside data: any number is taken
        fn apply(quick: *quick_model.Quick, text: []const u8) void {
            assert(text.len > 0);
            const value = lipc.parse_int(text) orelse return;
            @field(quick, field) = switch (on_when) {
                .one => value == 1,
                .zero => value == 0,
                .not_zero => value != 0,
            };
        }
    }.apply;
}

fn apply_wifi_state(quick: *quick_model.Quick, text: []const u8) void {
    assert(text.len > 0);
    quick.wifi_on = std.mem.eql(u8, text, "CONNECTED");
}

fn apply_wifi_signal(quick: *quick_model.Quick, text: []const u8) void {
    assert(text.len > 0);
    quick.wifi_bars = signal_bars(text);
    assert(quick.wifi_bars <= 3);
}

/// The clock as `date` printed it, its offset from UTC last (`readings`): the offset
/// kept apart, the clock shown without it. Without one, the offset stays as it was.
fn apply_clock(quick: *quick_model.Quick, printed: []const u8) void {
    assert(printed.len > 0);
    const space = std.mem.lastIndexOfScalar(u8, printed, ' ') orelse printed.len;
    const date_offset = clock.parse_offset(printed[@min(space + 1, printed.len)..]);
    if (date_offset) |offset| quick.utc_offset_s = offset;
    const text = if (date_offset == null) printed else std.mem.trimEnd(u8, printed[0..space], " ");
    if (text.len == 0) return;
    const length: u32 = @intCast(@min(text.len, quick.clock.len));
    assert(length <= quick.clock.len);
    @memcpy(quick.clock[0..length], text[0..length]);
    quick.clock_len = length;
}

/// Everything `read` asks, each applied on its own: Wi-Fi's signal is kept whether or
/// not it's connected, and drawn only while it is (`Quick.wifi_shown`).
pub const readings = [_]Value{
    .{
        .argv = &.{ lipc.get_program, "-s", "com.lab126.wifid", "cmState" },
        .healthy = "CONNECTED",
        .apply = apply_wifi_state,
    },
    .{
        .argv = &.{ lipc.get_program, "-s", "com.lab126.wifid", "signalStrength" },
        .healthy = "5/5",
        .apply = apply_wifi_signal,
    },
    .{
        .argv = &.{ lipc.get_program, "com.lab126.powerd", "flIntensity" },
        .healthy = "12",
        .apply = number("brightness", quick_model.max_brightness),
    },
    .{
        .argv = &.{ lipc.get_program, "com.lab126.powerd", "currentAmberLevel" },
        .healthy = "0",
        .apply = number("warmth", quick_model.max_warmth),
    },
    .{
        .argv = &.{ lipc.get_program, "com.lab126.powerd", "amberSchedEnable" },
        .healthy = "0",
        .apply = flag("schedule", .one),
    },
    .{
        .argv = &.{ lipc.get_program, radio.service, radio.property },
        .healthy = "1",
        .apply = flag("airplane", .zero),
    },
    // 0 off, 1 on, 2 connected
    .{
        .argv = &.{ lipc.get_program, bluetooth.service, "BTstate" },
        .healthy = "0",
        .apply = flag("bluetooth", .not_zero),
    },
    .{
        .argv = &.{ lipc.get_program, "com.lab126.powerd", "battLevel" },
        .healthy = "80",
        .apply = number("battery", quick_model.battery_full),
    },
    .{
        .argv = &.{ lipc.get_program, "com.lab126.powerd", "usbState" },
        .healthy = "0",
        .apply = flag("plugged", .not_zero),
    },
    .{
        // Its offset kept where the zone can't be read here (`read_offset`)
        .argv = &.{ "/bin/date", "+%H:%M - %d %b %Y %z" },
        .healthy = "",
        .apply = apply_clock,
    },
};

comptime {
    // All at once, as `read` asks them
    assert(readings.len <= commands_at_once_max);
}

/// Whether Wi-Fi has a connection. Null when wifid can't be asked.
pub fn wifi_connected() ?bool {
    var buffer: [32]u8 = undefined;
    const state = lipc.get_text("com.lab126.wifid", "cmState", &buffer, lipc.deadline());
    assert(state.len <= buffer.len); // Read into `buffer`
    if (state.len == 0) return null;
    return std.mem.eql(u8, state, "CONNECTED");
}

test "a light or battery level past its end is read as its end" {
    var quick: quick_model.Quick = .{};
    number("brightness", quick_model.max_brightness)(&quick, "25\n");
    try std.testing.expectEqual(@as(u32, quick_model.max_brightness), quick.brightness);
    // Within its end on a model with a warm light, past it on one without
    number("warmth", quick_model.max_warmth)(&quick, "7\n");
    try std.testing.expectEqual(@as(u32, @min(7, quick_model.max_warmth)), quick.warmth);
    number("battery", quick_model.battery_full)(&quick, "101\n");
    try std.testing.expectEqual(@as(u32, quick_model.battery_full), quick.battery);
}

test "the clock is read with its offset from UTC, which follows a change of season" {
    var quick: quick_model.Quick = .{};
    apply_clock(&quick, "12:00 - 29 Mar 2026 +0000");
    try std.testing.expectEqualStrings("12:00 - 29 Mar 2026", quick.clock_text());
    try std.testing.expectEqual(@as(i64, 0), quick.utc_offset_s);
    // Summer time begun: the next reading moves it, the clock with it
    apply_clock(&quick, "13:01 - 29 Mar 2026 +0100");
    try std.testing.expectEqualStrings("13:01 - 29 Mar 2026", quick.clock_text());
    try std.testing.expectEqual(@as(i64, std.time.s_per_hour), quick.utc_offset_s);
    // A date without it: the clock taken whole, the offset as it was
    apply_clock(&quick, "13:02 - 29 Mar 2026");
    try std.testing.expectEqualStrings("13:02 - 29 Mar 2026", quick.clock_text());
    try std.testing.expectEqual(@as(i64, std.time.s_per_hour), quick.utc_offset_s);
}

test "signal maps to icon arcs" {
    try std.testing.expectEqual(@as(u32, 3), signal_bars("5/5"));
    try std.testing.expectEqual(@as(u32, 2), signal_bars("3/5"));
    try std.testing.expectEqual(@as(u32, 1), signal_bars("1/5"));
    try std.testing.expectEqual(@as(u32, 0), signal_bars("none"));
    try std.testing.expectEqual(@as(u32, 0), signal_bars("0/5"));
    try std.testing.expectEqual(@as(u32, 3), signal_bars("4294967295/5")); // Not an overflow
}
