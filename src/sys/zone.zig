//! The local time zone, read as the C library reads it, without running a program: from
//! the zone file (TZif, RFC 8536, versions 1 to 4) that `TZ` names, the device's own when
//! it names none, or the POSIX rule `TZ` gives itself. Under the scenario tests' fake
//! (process.zig `Fake`) it's the pretend device's, never the computer's own.
const std = @import("std");
const assert = std.debug.assert;
const calendar = @import("../base/calendar.zig");
const file = @import("file.zig");
const process = @import("process.zig");

/// Where a zone `TZ` names by its name (`Europe/Lisbon`) is found.
const zone_folder = "/usr/share/zoneinfo/";

/// The most of a zone file read. The largest the time zone database makes, with the
/// 32-bit data before the 64-bit, is under 8 KB; one longer is cut short and refused.
pub const zone_bytes_max = 16 * 1024;

/// The furthest from UTC an offset is taken: past a day, the file is refused. The
/// database's own are within 26 hours (RFC 8536 suggests -89999 to 93599 seconds).
const offset_s_max = std.time.s_per_day + 2 * std.time.s_per_hour;

/// The furthest a rule's time of change is from its day's midnight: 167 hours, as
/// version 3 allows, and any minutes and seconds past them.
const change_s_max = 7 * std.time.s_per_day - 1;
/// The years before a moment's own whose changes may be its last: one a week past the end
/// of the last year may not have come yet, in the first days of this one.
const years_before = 2;
/// The years after it: a change of the next may come a week before that one starts.
const years_after = 1;

comptime {
    assert(zone_bytes_max > header_bytes);
    assert(offset_s_max < change_s_max);
    assert(change_s_max + offset_s_max < 365 * std.time.s_per_day);
}

/// The zone noface's environment names (`TZ`), null when it names none: set once as noface
/// starts (main.zig), as noface has no C library to read it everywhere it runs.
pub var named_by_environment: ?[]const u8 = null;

/// Seconds east of UTC at `unix_s`, as the C library would say them now, from the device's
/// `unset_file` when `TZ` names none; null when its zone can't be read.
pub fn offset_now(unix_s: i64, unset_file: [:0]const u8) ?i64 {
    var buffer: [zone_bytes_max]u8 = undefined;
    const named = if (process.fake == null) named_by_environment else null;
    const offset = offset_named(named, unset_file, unix_s, &buffer) orelse return null;
    assert(@abs(offset) <= offset_s_max);
    return offset;
}

/// As `offset_now`, for the zone `TZ` set to `named` (null: unset), a file read into
/// `buffer`, as glibc does.
fn offset_named(
    named: ?[]const u8,
    unset_file: [:0]const u8,
    unix_s: i64,
    buffer: *[zone_bytes_max]u8,
) ?i64 {
    assert(unset_file[0] == '/');
    const utc_s = 0;
    const value = named orelse return offset_in_file(unset_file, unix_s, buffer);
    if (value.len == 0) return utc_s;
    const names_only_a_file = value[0] == ':';
    if (names_only_a_file) return offset_in_named_file(value[1..], unix_s, buffer);
    if (offset_in_named_file(value, unix_s, buffer)) |offset| return offset;
    return rule_offset_at(value, unix_s);
}

/// The offset in the zone file `name` names: a path when it starts with a slash, else
/// a name in `zone_folder`.
fn offset_in_named_file(name: []const u8, unix_s: i64, buffer: *[zone_bytes_max]u8) ?i64 {
    if (name.len == 0) return null;
    var path: [file.path_bytes_max]u8 = undefined;
    const folder: []const u8 = if (name[0] == '/') "" else zone_folder;
    if (folder.len + name.len >= path.len) return null;
    @memcpy(path[0..folder.len], folder);
    @memcpy(path[folder.len..][0..name.len], name);
    path[folder.len + name.len] = 0;
    assert(path[0] == '/');
    return offset_in_file(path[0 .. folder.len + name.len :0], unix_s, buffer);
}

fn offset_in_file(path: [*:0]const u8, unix_s: i64, buffer: *[zone_bytes_max]u8) ?i64 {
    assert(path[0] == '/');
    const data = if (process.fake) |f|
        buffer[0..(f.read(f.ctx, std.mem.span(path), buffer) orelse 0)]
    else
        file.read_system(path, buffer);
    assert(data.len <= buffer.len);
    const maybe_cut_short = data.len == buffer.len;
    if (maybe_cut_short) return null;
    return offset_at(data, unix_s);
}

/// A TZif header's size: "TZif", its version, 15 bytes kept, and six counts.
const header_bytes = 44;

/// What a header of version 1 has where a later one has its digit.
const version_1 = 0;

/// A TZif header's counts, as RFC 8536 names them.
const Header = struct {
    version: u8,
    isutcnt: u32,
    isstdcnt: u32,
    leapcnt: u32,
    timecnt: u32,
    typecnt: u32,
    charcnt: u32,

    /// The size of the data after the header, its times `time_bytes` each.
    fn data_bytes(h: *const Header, time_bytes: u32) u64 {
        assert(time_bytes == 4 or time_bytes == 8);
        const transitions = @as(u64, h.timecnt) * (time_bytes + 1);
        const types = @as(u64, h.typecnt) * type_bytes;
        const leaps = @as(u64, h.leapcnt) * (time_bytes + 4);
        const bytes = transitions + types + h.charcnt + leaps + h.isstdcnt + h.isutcnt;
        assert(bytes >= types);
        return bytes;
    }
};

/// A local time type's size: its offset (4 bytes), whether it's daylight saving, and
/// where its name starts.
const type_bytes = 6;

/// The header at `data`'s start, or null when it isn't one.
fn header_of(data: []const u8) ?Header {
    if (data.len < header_bytes) return null;
    if (!std.mem.eql(u8, data[0..4], "TZif")) return null;
    const version = data[4];
    const known_or_later = version == version_1 or version >= '2';
    if (!known_or_later) return null;
    const counts = data[20..header_bytes];
    const header: Header = .{
        .version = version,
        .isutcnt = std.mem.readInt(u32, counts[0..4], .big),
        .isstdcnt = std.mem.readInt(u32, counts[4..8], .big),
        .leapcnt = std.mem.readInt(u32, counts[8..12], .big),
        .timecnt = std.mem.readInt(u32, counts[12..16], .big),
        .typecnt = std.mem.readInt(u32, counts[16..20], .big),
        .charcnt = std.mem.readInt(u32, counts[20..24], .big),
    };
    // RFC 8536, 3.1
    if (header.typecnt == 0) return null;
    if (header.isstdcnt != 0 and header.isstdcnt != header.typecnt) return null;
    if (header.isutcnt != 0 and header.isutcnt != header.typecnt) return null;
    return header;
}

/// Seconds east of UTC at `unix_s` by the zone file `data`; null when it isn't one or
/// says something impossible. A version after 1 is read for its 64-bit times and footer.
pub fn offset_at(data: []const u8, unix_s: i64) ?i64 {
    const first = header_of(data) orelse return null;
    if (first.version == version_1) {
        const bytes = first.data_bytes(4);
        if (bytes > data.len - header_bytes) return null;
        const block = data[header_bytes..][0..@intCast(bytes)];
        const no_footer = "";
        return offset_in_block(&first, block, 4, no_footer, unix_s);
    }
    const past_32_bit_data = header_bytes + first.data_bytes(4);
    if (past_32_bit_data > data.len) return null;
    const rest = data[@intCast(past_32_bit_data)..];
    const second = header_of(rest) orelse return null;
    const bytes = second.data_bytes(8);
    if (bytes > rest.len - header_bytes) return null;
    const block = rest[header_bytes..][0..@intCast(bytes)];
    const footer = footer_of(rest[header_bytes + block.len ..]) orelse return null;
    return offset_in_block(&second, block, 8, footer, unix_s);
}

/// The rule between the footer's two newlines; empty when it gives none.
fn footer_of(after: []const u8) ?[]const u8 {
    if (after.len < 2) return null;
    if (after[0] != '\n') return null;
    const end = std.mem.indexOfScalarPos(u8, after, 1, '\n') orelse return null;
    assert(end >= 1);
    assert(end < after.len);
    return after[1..end];
}

/// The offset at `unix_s` by a data block's changes, in time order (RFC 8536), of
/// `time_bytes` each; after the last, by `footer`'s rule when there is one.
fn offset_in_block(
    h: *const Header,
    block: []const u8,
    comptime time_bytes: u32,
    footer: []const u8,
    unix_s: i64,
) ?i64 {
    assert(block.len == h.data_bytes(time_bytes));
    const Time = if (time_bytes == 4) i32 else i64;
    const times = block[0 .. h.timecnt * time_bytes];
    const indexes = block[times.len..][0..h.timecnt];
    const types = block[times.len + indexes.len ..][0 .. h.typecnt * type_bytes];
    var passed: u32 = 0;
    for (0..h.timecnt) |change| {
        const at = std.mem.readInt(Time, times[change * time_bytes ..][0..time_bytes], .big);
        if (at > unix_s) break;
        passed += 1;
    }
    assert(passed <= h.timecnt);
    if (passed == h.timecnt and footer.len > 0) return rule_offset_at(footer, unix_s);
    const first_type = 0;
    const type_index: u32 = if (passed == 0) first_type else indexes[passed - 1];
    if (type_index >= h.typecnt) return null;
    const entry = types[type_index * type_bytes ..][0..4];
    const offset: i64 = std.mem.readInt(i32, entry, .big);
    if (@abs(offset) > offset_s_max) return null;
    return offset;
}

/// A day a rule changes on.
const Day = union(enum) {
    /// `Jn`: the `n`th day of the year from 1, 29 February never counted.
    julian: u32,
    /// `n`: the `n`th day of the year from 0, 29 February counted.
    zero_based: u32,
    /// `Mm.w.d`: a weekday, 0 Sunday, of a week of a month, week 5 the last.
    month_week: struct { month: u32, week: u32, weekday: u32 },
};

/// A change of a rule: its day, and its time on it in the local time it ends.
const Change = struct { day: Day, time_s: i64 };

/// A POSIX rule: standard time's offset east of UTC, and daylight saving's with its
/// start and end each year, if it has any.
const Rule = struct {
    standard_s: i64,
    saving: ?struct { offset_s: i64, start: Change, end: Change },
};

/// Seconds east of UTC at `unix_s` by POSIX rule `text` ("CET-1CEST,M3.5.0,M10.5.0/3");
/// null when it isn't one.
pub fn rule_offset_at(text: []const u8, unix_s: i64) ?i64 {
    const rule = parse_rule(text) orelse return null;
    const offset = offset_by_rule(&rule, unix_s);
    assert(@abs(offset) <= offset_s_max);
    return offset;
}

/// The offset `rule` gives at `unix_s`: by the last of its changes at or before it, of the
/// years around it too, as a change's time may cross into another.
fn offset_by_rule(rule: *const Rule, unix_s: i64) i64 {
    const saving = rule.saving orelse return rule.standard_s;
    assert(@abs(rule.standard_s) <= offset_s_max);
    assert(@abs(saving.offset_s) <= offset_s_max);
    const year = year_of_day(@divFloor(unix_s + rule.standard_s, std.time.s_per_day));
    var latest_s: ?i64 = null;
    var on_saving = false;
    for (0..years_before + 1 + years_after) |step| {
        const in_year = year - years_before + @as(i64, @intCast(step));
        const end_s = change_unix_s(saving.end, in_year, saving.offset_s);
        const start_s = change_unix_s(saving.start, in_year, rule.standard_s);
        const end_then_start_so_start_wins_a_tie = [2]i64{ end_s, start_s };
        for (end_then_start_so_start_wins_a_tie, [2]bool{ false, true }) |at_s, starts| {
            if (at_s > unix_s) continue;
            if (latest_s) |latest| {
                if (at_s < latest) continue;
            }
            latest_s = at_s;
            on_saving = starts;
        }
    }
    assert(latest_s != null);
    return if (on_saving) saving.offset_s else rule.standard_s;
}

/// The moment of `change` in `year`, its time in the local time of `offset_s`.
fn change_unix_s(change: Change, year: i64, offset_s: i64) i64 {
    assert(@abs(change.time_s) <= change_s_max);
    assert(@abs(offset_s) <= offset_s_max);
    const day = day_in_year(change.day, year);
    return day * std.time.s_per_day + change.time_s - offset_s;
}

/// Days since 1970 of `day` in `year`.
fn day_in_year(day: Day, year: i64) i64 {
    const leap = is_leap(year);
    const result = switch (day) {
        .julian => |n| julian: {
            assert(n >= 1);
            assert(n <= 365);
            const leap_day_passed: i64 = if (leap and n > 31 + 28) 1 else 0;
            break :julian days_from_civil(year, 1, 1) + n - 1 + leap_day_passed;
        },
        .zero_based => |n| zero_based: {
            assert(n <= 365);
            break :zero_based days_from_civil(year, 1, 1) + n;
        },
        .month_week => |m| days_of_weekday(year, m.month, m.week, m.weekday),
    };
    const next_new_year = days_from_civil(year + 1, 1, 1);
    assert(result >= days_from_civil(year, 1, 1));
    assert(result <= next_new_year);
    return result;
}

/// Days since 1970 of the `week`th `weekday` (0 Sunday) of `month` in `year`; week 5
/// the last.
fn days_of_weekday(year: i64, month: u32, week: u32, weekday: u32) i64 {
    assert(month >= 1);
    assert(month <= 12);
    assert(week >= 1);
    assert(week <= 5);
    assert(weekday < 7);
    const first = days_from_civil(year, month, 1);
    const first_weekday = calendar.weekday_of(first);
    var day = first + @mod(@as(i64, weekday) - first_weekday, 7) + (week - 1) * 7;
    const length = days_in_month(year, month);
    if (day >= first + length) day -= 7;
    assert(day >= first);
    assert(day < first + length);
    return day;
}

fn is_leap(year: i64) bool {
    if (@mod(year, 4) != 0) return false;
    if (@mod(year, 100) != 0) return true;
    return @mod(year, 400) == 0;
}

fn days_in_month(year: i64, month: u32) i64 {
    assert(month >= 1);
    assert(month <= 12);
    const lengths = [12]i64{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const leap_day: i64 = if (month == 2 and is_leap(year)) 1 else 0;
    return lengths[month - 1] + leap_day;
}

/// Days since 1970 of a date of the proleptic Gregorian calendar, by Howard Hinnant's
/// method: years counted from March, so the leap day ends one.
pub fn days_from_civil(year: i64, month: u32, day: u32) i64 {
    assert(month >= 1);
    assert(month <= 12);
    assert(day >= 1);
    assert(day <= 31);
    const from_march_year = if (month <= 2) year - 1 else year;
    const era = @divFloor(from_march_year, 400);
    const year_of_era = from_march_year - era * 400;
    const month_from_march: i64 = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * month_from_march + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    assert(day_of_era < days_per_era);
    return era * days_per_era + day_of_era - days_1970_from_march_0000;
}

/// The year of the day `days` since 1970, by the same method.
fn year_of_day(days: i64) i64 {
    const shifted = days + days_1970_from_march_0000;
    const era = @divFloor(shifted, days_per_era);
    const day_of_era = shifted - era * days_per_era;
    assert(day_of_era >= 0);
    assert(day_of_era < days_per_era);
    const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) +
        @divFloor(day_of_era, 36524) - @divFloor(day_of_era, days_per_era - 1), 365);
    const day_of_year = day_of_era -
        (365 * year_of_era + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100));
    const month_from_march = @divFloor(5 * day_of_year + 2, 153);
    const january_from_march = 10;
    const after_new_year: i64 = if (month_from_march >= january_from_march) 1 else 0;
    return year_of_era + era * 400 + after_new_year;
}

/// The days in 400 Gregorian years.
const days_per_era = 146097;
/// Days from 1 March of year 0 to 1 January 1970.
const days_1970_from_march_0000 = 719468;

/// A rule read from its text, one field after another.
const RuleReader = struct {
    text: []const u8,
    at: u32 = 0,

    fn peek(r: *const RuleReader) ?u8 {
        return if (r.at < r.text.len) r.text[r.at] else null;
    }

    fn take(r: *RuleReader, byte: u8) bool {
        if (r.peek() != byte) return false;
        r.at += 1;
        return true;
    }

    /// A zone's name: letters, at least three, or anything but `>` between `<` and `>`.
    fn name(r: *RuleReader) bool {
        defer assert(r.at <= r.text.len);
        const name_bytes_min = 3;
        const start = r.at;
        defer assert(r.at >= start);
        if (r.take('<')) {
            const end = std.mem.indexOfScalarPos(u8, r.text, r.at, '>') orelse return false;
            const between = end - r.at;
            r.at = @intCast(end + 1);
            return between >= name_bytes_min;
        }
        while (r.peek()) |byte| {
            if (!std.ascii.isAlphabetic(byte)) break;
            r.at += 1;
        }
        return r.at - start >= name_bytes_min;
    }

    /// A number of at most `digits_max` digits, as long as it fits `max`.
    fn number(r: *RuleReader, digits_max: u32, max: u32) ?u32 {
        assert(digits_max > 0);
        defer assert(r.at <= r.text.len);
        var value: u32 = 0;
        var digits: u32 = 0;
        while (digits < digits_max) : (digits += 1) {
            const byte = r.peek() orelse break;
            if (!std.ascii.isDigit(byte)) break;
            value = value * 10 + (byte - '0');
            r.at += 1;
        }
        if (digits == 0) return null;
        if (value > max) return null;
        return value;
    }

    /// `[+-]hh[:mm[:ss]]` in seconds, at most `s_max` either way.
    fn time(r: *RuleReader, s_max: u32) ?i64 {
        assert(s_max <= change_s_max);
        defer assert(r.at <= r.text.len);
        const negative = r.take('-');
        if (!negative) _ = r.take('+');
        const hours = r.number(3, s_max / std.time.s_per_hour) orelse return null;
        var seconds: i64 = @as(i64, hours) * std.time.s_per_hour;
        if (r.take(':')) {
            seconds += @as(i64, r.number(2, 59) orelse return null) * std.time.s_per_min;
            if (r.take(':')) seconds += r.number(2, 59) orelse return null;
        }
        if (seconds > s_max) return null;
        return if (negative) -seconds else seconds;
    }

    /// `,` then a day, and `/` and its time when it has one (else 02:00).
    fn change(r: *RuleReader) ?Change {
        const from = r.at;
        defer assert(r.at >= from);
        defer assert(r.at <= r.text.len);
        if (!r.take(',')) return null;
        const on_day = r.day() orelse return null;
        const posix_default_s = 2 * std.time.s_per_hour;
        const time_s = if (r.take('/'))
            r.time(change_s_max) orelse return null
        else
            posix_default_s;
        return .{ .day = on_day, .time_s = time_s };
    }

    /// A day of a change: `Jn` (1 to 365), `n` (0 to 365) or `Mm.w.d`.
    fn day(r: *RuleReader) ?Day {
        const from = r.at;
        defer assert(r.at >= from);
        defer assert(r.at <= r.text.len);
        if (r.take('J')) {
            const n = r.number(3, 365) orelse return null;
            if (n == 0) return null;
            return .{ .julian = n };
        }
        if (!r.take('M')) return .{ .zero_based = r.number(3, 365) orelse return null };
        const month = r.number(2, 12) orelse return null;
        if (!r.take('.')) return null;
        const week = r.number(1, 5) orelse return null;
        if (!r.take('.')) return null;
        const weekday = r.number(1, 6) orelse return null;
        if (month == 0) return null;
        if (week == 0) return null;
        return .{ .month_week = .{ .month = month, .week = week, .weekday = weekday } };
    }
};

/// The rule in `text`, or null when it isn't one, or has daylight saving without the
/// days it changes on (left by POSIX to each system, never in a zone file's footer).
fn parse_rule(text: []const u8) ?Rule {
    var r: RuleReader = .{ .text = text };
    if (!r.name()) return null;
    const standard_west_s = r.time(offset_s_max) orelse return null;
    const standard_s = -standard_west_s;
    if (r.peek() == null) return .{ .standard_s = standard_s, .saving = null };
    if (!r.name()) return null;
    const saving_unsaid_s = standard_s + std.time.s_per_hour;
    const saving_s = if (r.peek() != ',')
        -(r.time(offset_s_max) orelse return null)
    else
        saving_unsaid_s;
    const start = r.change() orelse return null;
    const end = r.change() orelse return null;
    if (r.peek() != null) return null;
    if (@abs(saving_s) > offset_s_max) return null;
    return .{
        .standard_s = standard_s,
        .saving = .{ .offset_s = saving_s, .start = start, .end = end },
    };
}

/// A zone file for the tests, as zic writes one.
const TestZone = struct {
    /// Its digit, or `version_1`, for one without the 64-bit data and footer.
    version: u8,
    /// Its changes, each to the type at its index in `type_indexes`.
    times: []const i64,
    type_indexes: []const u8,
    offsets_s: []const i32,
    footer: []const u8 = "",
};

/// `zone` written into `buffer`, as a zone file.
fn test_zone_file(buffer: []u8, zone: TestZone) ![]const u8 {
    assert(zone.times.len == zone.type_indexes.len);
    assert(zone.offsets_s.len > 0);
    var w: std.Io.Writer = .fixed(buffer);
    try test_zone_block(&w, zone, i32);
    if (zone.version != version_1) {
        try test_zone_block(&w, zone, i64);
        try w.print("\n{s}\n", .{zone.footer});
    }
    return w.buffered();
}

/// A header and its data, times as `Time`.
fn test_zone_block(w: *std.Io.Writer, zone: TestZone, comptime Time: type) !void {
    assert(Time == i32 or Time == i64);
    assert(zone.offsets_s.len > 0);
    try w.writeAll("TZif");
    try w.writeByte(zone.version);
    try w.splatByteAll(0, 15);
    const names = "ZZZ\x00";
    const counts = [6]u32{
        0, 0, 0, @intCast(zone.times.len), @intCast(zone.offsets_s.len), names.len,
    };
    for (counts) |count| try w.writeInt(u32, count, .big);
    for (zone.times) |at| try w.writeInt(Time, @intCast(at), .big);
    try w.writeAll(zone.type_indexes);
    for (zone.offsets_s) |offset| {
        try w.writeInt(i32, offset, .big);
        const daylight_saving = 0;
        const name_at = 0;
        try w.writeAll(&.{ daylight_saving, name_at });
    }
    try w.writeAll(names);
}

/// Central Europe's change to summer time on 29 March 2026, 01:00 UTC.
const europe_summer_2026 = 1774746000;
/// Its change back on 25 October 2026, 01:00 UTC.
const europe_winter_2026 = 1792890000;
const europe_rule = "CET-1CEST,M3.5.0,M10.5.0/3";
const chatham = "<+1245>-12:45<+1345>,M9.5.0/2:45,M4.1.0/3:45";
/// Greenland's, which changes at an hour before the day's first, as version 3 allows.
const nuuk = "<-02>2<-01>,M3.5.0/-1,M10.5.0/0";
/// Israel's, which changes at an hour past the day's last, as version 3 allows.
const israel = "IST-2IDT,M3.4.4/26,M10.5.0";

test "a version 1 zone file gives the offset of the last change before the moment" {
    var buffer: [512]u8 = undefined;
    const data = try test_zone_file(&buffer, .{
        .version = version_1,
        .times = &.{ europe_summer_2026, europe_winter_2026 },
        .type_indexes = &.{ 1, 0 },
        .offsets_s = &.{ 3600, 7200 },
    });
    const long_before = 0;
    try std.testing.expectEqual(@as(?i64, 3600), offset_at(data, long_before));
    try std.testing.expectEqual(@as(?i64, 3600), offset_at(data, europe_summer_2026 - 1));
    try std.testing.expectEqual(@as(?i64, 7200), offset_at(data, europe_summer_2026));
    try std.testing.expectEqual(@as(?i64, 7200), offset_at(data, europe_winter_2026 - 1));
    try std.testing.expectEqual(@as(?i64, 3600), offset_at(data, europe_winter_2026));
    const long_after = europe_winter_2026 * 2;
    try std.testing.expectEqual(@as(?i64, 3600), offset_at(data, long_after));
}

test "a version 2 or 3 zone file's footer gives the offset after its last change" {
    const summer_2030 = 1901149200;
    const winter_2030 = 1919293200;
    for ([_]u8{ '2', '3', '4' }) |version| {
        var buffer: [512]u8 = undefined;
        const data = try test_zone_file(&buffer, .{
            .version = version,
            .times = &.{ europe_summer_2026, europe_winter_2026 },
            .type_indexes = &.{ 1, 0 },
            .offsets_s = &.{ 3600, 7200 },
            .footer = europe_rule,
        });
        try std.testing.expectEqual(@as(?i64, 7200), offset_at(data, europe_summer_2026));
        try std.testing.expectEqual(@as(?i64, 3600), offset_at(data, europe_winter_2026));
        try std.testing.expectEqual(@as(?i64, 3600), offset_at(data, summer_2030 - 1));
        try std.testing.expectEqual(@as(?i64, 7200), offset_at(data, summer_2030));
        try std.testing.expectEqual(@as(?i64, 7200), offset_at(data, winter_2030 - 1));
        try std.testing.expectEqual(@as(?i64, 3600), offset_at(data, winter_2030));
    }
}

test "a zone file with no changes gives its footer's offsets, one with no footer its last" {
    var buffer: [512]u8 = undefined;
    const slim = try test_zone_file(&buffer, .{
        .version = '2',
        .times = &.{},
        .type_indexes = &.{},
        .offsets_s = &.{3600},
        .footer = europe_rule,
    });
    try std.testing.expectEqual(@as(?i64, 7200), offset_at(slim, europe_summer_2026));
    try std.testing.expectEqual(@as(?i64, 3600), offset_at(slim, europe_winter_2026));
    const bare = try test_zone_file(&buffer, .{
        .version = '2',
        .times = &.{europe_summer_2026},
        .type_indexes = &.{1},
        .offsets_s = &.{ 3600, 7200 },
    });
    try std.testing.expectEqual(@as(?i64, 7200), offset_at(bare, europe_winter_2026));
}

test "a zone file cut short anywhere, or not one, gives no offset" {
    var buffer: [512]u8 = undefined;
    const whole = try test_zone_file(&buffer, .{
        .version = '3',
        .times = &.{ europe_summer_2026, europe_winter_2026 },
        .type_indexes = &.{ 1, 0 },
        .offsets_s = &.{ 3600, 7200 },
        .footer = europe_rule,
    });
    try std.testing.expect(offset_at(whole, 0) != null);
    for (0..whole.len) |length| {
        try std.testing.expectEqual(@as(?i64, null), offset_at(whole[0..length], 0));
    }
    var copy: [512]u8 = undefined;
    @memcpy(copy[0..whole.len], whole);
    copy[0] = 'X';
    try std.testing.expectEqual(@as(?i64, null), offset_at(copy[0..whole.len], 0));
}

test "a zone file with a type missing, an offset past a day or no rule gives no offset" {
    var other: [512]u8 = undefined;
    const missing = try test_zone_file(&other, .{
        .version = version_1,
        .times = &.{europe_summer_2026},
        .type_indexes = &.{2},
        .offsets_s = &.{ 3600, 7200 },
    });
    try std.testing.expectEqual(@as(?i64, null), offset_at(missing, europe_summer_2026));
    const far = try test_zone_file(&other, .{
        .version = version_1,
        .times = &.{},
        .type_indexes = &.{},
        .offsets_s = &.{std.time.s_per_day * 2},
    });
    try std.testing.expectEqual(@as(?i64, null), offset_at(far, 0));
    const garbled = try test_zone_file(&other, .{
        .version = '2',
        .times = &.{},
        .type_indexes = &.{},
        .offsets_s = &.{3600},
        .footer = "CET-1CEST,M13.5.0,M10.5.0",
    });
    try std.testing.expectEqual(@as(?i64, null), offset_at(garbled, 0));
}

test "a rule's daylight saving starts and ends on its days, wherever its summer falls" {
    const Case = struct { rule: []const u8, at: i64, offset: i64 };
    const us = "EST5EDT,M3.2.0,M11.1.0";
    const sydney = "AEST-10AEDT,M10.1.0,M4.1.0/3";
    const saving_all_year = "EST5EDT,0/0,J365/25";
    const new_year_2026 = 1767225600;
    const cases = [_]Case{
        .{ .rule = europe_rule, .at = europe_summer_2026 - 1, .offset = 3600 },
        .{ .rule = europe_rule, .at = europe_summer_2026, .offset = 7200 },
        .{ .rule = europe_rule, .at = europe_winter_2026 - 1, .offset = 7200 },
        .{ .rule = europe_rule, .at = europe_winter_2026, .offset = 3600 },
        .{ .rule = us, .at = 1772953200 - 1, .offset = -18000 },
        .{ .rule = us, .at = 1772953200, .offset = -14400 },
        .{ .rule = us, .at = 1793512800 - 1, .offset = -14400 },
        .{ .rule = us, .at = 1793512800, .offset = -18000 },
        .{ .rule = sydney, .at = 1768435200, .offset = 39600 },
        .{ .rule = sydney, .at = 1775318400 - 1, .offset = 39600 },
        .{ .rule = sydney, .at = 1775318400, .offset = 36000 },
        .{ .rule = sydney, .at = 1791043200 - 1, .offset = 36000 },
        .{ .rule = sydney, .at = 1791043200, .offset = 39600 },
        .{ .rule = chatham, .at = 1790431200 - 1, .offset = 45900 },
        .{ .rule = chatham, .at = 1790431200, .offset = 49500 },
        .{ .rule = chatham, .at = 1775311200 - 1, .offset = 49500 },
        .{ .rule = chatham, .at = 1775311200, .offset = 45900 },
        .{ .rule = nuuk, .at = europe_summer_2026 - 1, .offset = -7200 },
        .{ .rule = nuuk, .at = europe_summer_2026, .offset = -3600 },
        .{ .rule = nuuk, .at = europe_winter_2026 - 1, .offset = -3600 },
        .{ .rule = nuuk, .at = europe_winter_2026, .offset = -7200 },
        .{ .rule = israel, .at = 1774569600 - 1, .offset = 7200 },
        .{ .rule = israel, .at = 1774569600, .offset = 10800 },
        .{ .rule = israel, .at = 1792882800 - 1, .offset = 10800 },
        .{ .rule = israel, .at = 1792882800, .offset = 7200 },
        .{ .rule = saving_all_year, .at = new_year_2026, .offset = -14400 },
        .{ .rule = saving_all_year, .at = 1782864000, .offset = -14400 },
        .{ .rule = "UTC0", .at = 1782864000, .offset = 0 },
        .{ .rule = "<+0545>-5:45", .at = 1782864000, .offset = 20700 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(@as(?i64, case.offset), rule_offset_at(case.rule, case.at));
    }
}

test "a change up to a week from its day is the last one till the next, new year or not" {
    const europe_start_s = europe_summer_2026 - std.time.s_per_hour;
    const midnight_s = @divFloor(europe_start_s, std.time.s_per_day) * std.time.s_per_day;
    const week_late = "CET-1CEST,M3.5.0/167:30,M10.5.0";
    const starts_s = midnight_s + 167 * std.time.s_per_hour + 30 * std.time.s_per_min - 3600;
    try std.testing.expectEqual(@as(?i64, 3600), rule_offset_at(week_late, starts_s - 1));
    try std.testing.expectEqual(@as(?i64, 7200), rule_offset_at(week_late, starts_s));
    const both_past_new_year = "EST5EDT,J365/167,J364/167";
    const second_of_january_2026 = 1767312000;
    const summer = 1782864000;
    try std.testing.expectEqual(
        @as(?i64, -14400),
        rule_offset_at(both_past_new_year, second_of_january_2026),
    );
    try std.testing.expectEqual(@as(?i64, -14400), rule_offset_at(both_past_new_year, summer));
    const furthest = "XXX-26YYY26,0/-167:59:59,J365/167:59:59";
    for (0..366) |day| {
        const at = second_of_january_2026 + @as(i64, @intCast(day)) * std.time.s_per_day;
        try std.testing.expect(rule_offset_at(furthest, at) != null);
    }
}

test "what isn't a rule gives no offset" {
    const not_rules = [_][]const u8{
        "",
        "CET",
        "CE-1",
        "CET-1CEST",
        "CET-1CEST,M3.5.0",
        "CET-1CEST,M3.5.0,M10.6.0",
        "CET-1CEST,M3.5.7,M10.5.0",
        "CET-99",
        "XXX-26:30",
        "XXX-1YYY-26:00:01,M3.5.0,M10.5.0",
        "<+03",
        "CET-1CEST,M3.5.0,M10.5.0/168",
        "CET-1CEST,J0,J365",
        "CET-1 ",
    };
    for (not_rules) |text| {
        try std.testing.expectEqual(@as(?i64, null), rule_offset_at(text, 0));
    }
}

test "days of a rule fall where the calendar puts them" {
    try std.testing.expectEqual(@as(i64, 0), days_from_civil(1970, 1, 1));
    try std.testing.expectEqual(@as(i64, -1), days_from_civil(1969, 12, 31));
    try std.testing.expectEqual(@as(i64, 1970), year_of_day(0));
    try std.testing.expectEqual(@as(i64, 1969), year_of_day(-1));
    const march_2100 = @divExact(4107542400, std.time.s_per_day);
    try std.testing.expectEqual(march_2100, days_from_civil(2100, 3, 1));
    try std.testing.expectEqual(days_from_civil(2100, 2, 28), march_2100 - 1);
}

test "every day of four centuries is in the year the calendar puts it in" {
    var day = days_from_civil(1900, 1, 1);
    var year: i64 = 1900;
    for (0..days_per_era) |_| {
        if (day == days_from_civil(year + 1, 1, 1)) year += 1;
        try std.testing.expectEqual(year, year_of_day(day));
        day += 1;
    }
    try std.testing.expectEqual(days_from_civil(2300, 1, 1), day);
}

test "29 February is counted by a zero-based day, never by a Julian one" {
    const march_2028 = days_from_civil(2028, 3, 1);
    try std.testing.expectEqual(march_2028, day_in_year(.{ .julian = 60 }, 2028));
    try std.testing.expectEqual(march_2028 - 1, day_in_year(.{ .zero_based = 59 }, 2028));
    const march_2027 = days_from_civil(2027, 3, 1);
    try std.testing.expectEqual(march_2027, day_in_year(.{ .julian = 60 }, 2027));
}

test "the zone TZ names: empty is UTC, a rule is read, a file missing is none" {
    var buffer: [zone_bytes_max]u8 = undefined;
    const never_read = "/nonexistent/localtime";
    const utc = offset_named("", never_read, europe_summer_2026, &buffer);
    try std.testing.expectEqual(@as(?i64, 0), utc);
    const summer = offset_named(europe_rule, never_read, europe_summer_2026, &buffer);
    try std.testing.expectEqual(@as(?i64, 7200), summer);
    const missing = ":/nonexistent/zone/file";
    try std.testing.expectEqual(@as(?i64, null), offset_named(missing, never_read, 0, &buffer));
    const unknown = offset_named("Not/A_Zone", never_read, 0, &buffer);
    try std.testing.expectEqual(@as(?i64, null), unknown);
}
