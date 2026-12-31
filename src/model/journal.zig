//! The reading journal: how long was read each day, how many pages, and how many books were
//! finished, by local calendar days counted from 1970. The file keeps every day, for good;
//! memory the last `kept`, all the stats look at day by day, and how many reading days in a
//! row came just before them.
const std = @import("std");
const assert = std.debug.assert;
const calendar = @import("../base/calendar.zig");
const line_of = @import("../text/line.zig").of;

/// How many days memory holds: about a year and a month.
pub const kept = 400;

pub const Day = struct { day: i32, seconds: u32 = 0, pages: u32 = 0, finished: u16 = 0 };

/// A day counts toward a streak once this much was read in it.
pub const streak_seconds = 60;

pub const Journal = struct {
    /// Oldest first.
    days: [kept]Day = undefined,
    len: u32 = 0,
    /// Reading days in a row, in the file, ending the day before `days[0]`.
    run_before: u32 = 0,

    /// The entry of `day`, or the last one's when the clock was set back before it, so time
    /// is never counted in days gone by.
    fn day_entry(j: *Journal, day: i32) *Day {
        assert(j.len <= kept);
        if (j.len > 0 and day <= j.days[j.len - 1].day) return &j.days[j.len - 1];
        if (j.len == kept) {
            j.run_before = run_after(j.run_before, j.days[0], j.days[1].day);
            std.mem.copyForwards(Day, j.days[0 .. kept - 1], j.days[1..kept]);
            j.len -= 1;
        }
        assert(j.len < kept);
        if (j.len > 0) assert(j.days[j.len - 1].day < day);
        j.days[j.len] = .{ .day = day };
        j.len += 1;
        return &j.days[j.len - 1];
    }

    /// Time and pages read, counted on `day`.
    pub fn add(j: *Journal, day: i32, seconds: u32, pages: u32) void {
        if (seconds == 0 and pages == 0) return;
        const d = j.day_entry(day);
        d.seconds +|= seconds;
        d.pages +|= pages;
        assert(d.seconds >= seconds);
        assert(d.pages >= pages);
    }

    /// A book finished on `day`.
    pub fn finish(j: *Journal, day: i32) void {
        const d = j.day_entry(day);
        d.finished +|= 1;
        assert(d.finished > 0);
        assert(j.len > 0);
    }

    /// A book marked finished then unread: taken back from the last day, up to `day`, that
    /// counted one, whichever day the book itself was counted on.
    pub fn unfinish(j: *Journal, day: i32) void {
        assert(j.len <= kept);
        var i = j.len;
        while (i > 0) {
            i -= 1;
            if (j.days[i].day > day or j.days[i].finished == 0) continue;
            j.days[i].finished -= 1;
            return;
        }
    }

    pub fn get(j: *const Journal, day: i32) Day {
        assert(j.len <= kept);
        var i = j.len;
        while (i > 0) {
            i -= 1;
            if (j.days[i].day == day) return j.days[i];
            if (j.days[i].day < day) break;
        }
        const missing: Day = .{ .day = day };
        assert(missing.seconds == 0);
        return missing;
    }

    /// Seconds read over the `n` days ending with `day`.
    pub fn seconds_over(j: *const Journal, day: i32, n: i32) u64 {
        assert(n > 0);
        assert(j.len <= kept);
        var total: u64 = 0;
        for (j.days[0..j.len]) |d| {
            if (d.day > day - n and d.day <= day) total += d.seconds;
        }
        return total;
    }

    /// Days in a row with some reading, ending today, or yesterday when nothing has
    /// been read yet today (the streak isn't lost until the day is over).
    pub fn streak(j: *const Journal, day: i32) u32 {
        var at = day;
        if (j.get(day).seconds < streak_seconds) at -= 1;
        var n: u32 = 0;
        while (j.get(at).seconds >= streak_seconds) : (at -= 1) n += 1;
        assert(n <= j.len);
        assert(at < day);
        const all_in_memory_read = j.len > 0 and at == j.days[0].day - 1;
        if (all_in_memory_read) n += j.run_before;
        return n;
    }

    /// Books finished and seconds read from `first` to `day`, as for a year so far.
    pub fn since(
        j: *const Journal,
        first: i32,
        day: i32,
    ) struct { finished: u32, seconds: u64 } {
        assert(first <= day);
        assert(j.len <= kept);
        var finished: u32 = 0;
        var seconds: u64 = 0;
        for (j.days[0..j.len]) |d| {
            if (d.day < first or d.day > day) continue;
            finished += d.finished;
            seconds += d.seconds;
        }
        return .{ .finished = finished, .seconds = seconds };
    }
};

/// Reading days in a row ending the day before `next_day`, given `day` and the run
/// that ended the day before it.
fn run_after(run_before_day: u32, day: Day, next_day: i32) u32 {
    assert(next_day > day.day);
    const read = day.seconds >= streak_seconds;
    const run: u32 = if (read) run_before_day + 1 else 0;
    return if (next_day == day.day + 1) run else 0;
}

/// The local calendar day of a Unix time, `utc_offset` seconds east of UTC, held within the
/// days the journal counts, from 0 on.
pub fn day_of(unix: u64, utc_offset: i64) i32 {
    const zone_max = std.time.s_per_day;
    const offset = std.math.clamp(utc_offset, -zone_max, zone_max);
    const seconds: i64 = @intCast(@min(unix, std.math.maxInt(i64) - zone_max));
    const day = @divFloor(seconds + offset, std.time.s_per_day);
    return @intCast(std.math.clamp(day, 0, std.math.maxInt(i32)));
}

/// The first day of the year `day` falls in.
pub fn year_start(day: i32) i32 {
    assert(day >= 0);
    const es = std.time.epoch.EpochDay{ .day = @intCast(day) };
    const year = es.calculateYearDay().year;
    var start: i32 = 0;
    var y: std.time.epoch.Year = 1970;
    while (y < year) : (y += 1) start += std.time.epoch.getDaysInYear(y);
    assert(start <= day);
    assert(day - start < 366);
    return start;
}

/// Weekday of a day, 0 for Monday, as the week of the reading stats starts.
pub fn weekday(day: i32) u32 {
    const week = calendar.days_per_week;
    const sunday_first = calendar.weekday_of(day);
    const monday_first = (sunday_first + week - 1) % week;
    assert(monday_first < week);
    return monday_first;
}

const format_tag = "journal 1";

/// The longest line a day can take.
const day_line_size_max = std.fmt.count("{d} {d} {d} {d}\n", .{
    std.math.minInt(i32), std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u16),
});

comptime {
    const days_in_a_year_max = 366;
    assert(kept > days_in_a_year_max);
    assert(day_line_size_max <= 40);
    assert(format_tag.len + 1 <= 16);
}

/// The saved journal: its last `kept` days, and the reading run before them. A line that
/// doesn't read, as one torn by a power cut, is passed over, and the rest kept.
pub fn parse(content: []const u8) Journal {
    const days = count_days(content);
    var j = Journal{};
    var lines: Days = .init(content);
    var previous: ?Day = null;
    for (0..days -| kept) |_| {
        const d = lines.next().?.day;
        if (previous) |p| j.run_before = run_after(j.run_before, p, d.day);
        previous = d;
    }
    while (lines.next()) |line| {
        if (previous) |p| {
            if (j.len == 0) j.run_before = run_after(j.run_before, p, line.day.day);
        }
        j.days[j.len] = line.day;
        j.len += 1;
    }
    assert(j.len == @min(days, kept));
    if (days <= kept) assert(j.run_before == 0);
    return j;
}

/// How many days the journal file holds, as `Days` reads them.
fn count_days(content: []const u8) u32 {
    var lines: Days = .init(content);
    var count: u32 = 0;
    while (lines.next()) |_| count += 1;
    assert(count <= content.len);
    return count;
}

/// The days of a journal file, a line at a time, in order: a line that isn't a day, or that
/// comes out of order, is passed over.
const Days = struct {
    lines: std.mem.TokenIterator(u8, .scalar),
    /// The day read last, which the next must come after.
    last: ?i32 = null,

    /// A day, and where its line starts in the file.
    const Line = struct { day: Day, start: u32 };

    fn init(content: []const u8) Days {
        assert(content.len <= std.math.maxInt(u32));
        return .{ .lines = std.mem.tokenizeScalar(u8, content, '\n') };
    }

    fn next(d: *Days) ?Line {
        while (d.lines.next()) |text| {
            const day = parse_day(text) orelse continue;
            if (d.last) |last| {
                if (day.day <= last) continue;
            }
            d.last = day.day;
            const line_end = d.lines.index;
            const start = line_end - text.len;
            assert(std.mem.eql(u8, d.lines.buffer[start..][0..text.len], text));
            return .{ .day = day, .start = @intCast(start) };
        }
        return null;
    }
};

/// The day `line` of the file tells of, or null for one that tells of none.
fn parse_day(line: []const u8) ?Day {
    var f = std.mem.tokenizeScalar(u8, line, ' ');
    const day = std.fmt.parseInt(u31, f.next() orelse return null, 10) catch return null;
    const seconds = std.fmt.parseInt(u32, f.next() orelse return null, 10) catch return null;
    const pages = std.fmt.parseInt(u32, f.next() orelse return null, 10) catch return null;
    const finished = std.fmt.parseInt(u16, f.next() orelse return null, 10) catch return null;
    return .{ .day = day, .seconds = seconds, .pages = pages, .finished = finished };
}

/// The lines of the file `content` for days before `first_day`, all with null, as they are
/// there from its first day on, for writing back; then a line break if they end without one.
pub fn older_lines(content: []const u8, first_day: ?i32) [2][]const u8 {
    var lines: Days = .init(content);
    const first = lines.next() orelse return .{ "", "" };
    var end: u32 = @intCast(content.len);
    var at: ?Days.Line = first;
    while (at) |line| : (at = lines.next()) {
        const memory_first = first_day orelse break;
        if (line.day.day >= memory_first) {
            end = line.start;
            break;
        }
    }
    assert(first.start <= end);
    const older = content[first.start..end];
    const ended = older.len == 0 or older[older.len - 1] == '\n';
    return .{ older, if (ended) "" else "\n" };
}

/// The journal's tag line, which `format` starts with, so older lines can follow it.
pub const tag_line_bytes: u32 = format_tag.len + 1;

/// Writes the journal into `buf`, a line a day.
pub fn format(buf: *[max_format_bytes]u8, j: *const Journal) []const u8 {
    assert(j.len <= kept);
    const tag_line = format_tag ++ "\n";
    comptime assert(tag_line.len == tag_line_bytes);
    buf[0..tag_line.len].* = tag_line.*;
    var len: u32 = tag_line.len;
    for (j.days[0..j.len]) |d| {
        var line_buffer: [day_line_size_max]u8 = undefined;
        const fields = .{ d.day, d.seconds, d.pages, d.finished };
        const line = line_of(&line_buffer, "{d} {d} {d} {d}\n", fields);
        assert(line[line.len - 1] == '\n');
        @memcpy(buf[len..][0..line.len], line);
        len += @intCast(line.len);
    }
    return buf[0..len];
}

pub const max_format_bytes = tag_line_bytes + kept * day_line_size_max;

test "days add up and a new day starts its own entry" {
    var j = Journal{};
    j.add(100, 300, 2);
    j.add(100, 60, 1);
    j.add(101, 120, 1);
    try std.testing.expectEqual(@as(u32, 360), j.get(100).seconds);
    try std.testing.expectEqual(@as(u32, 3), j.get(100).pages);
    try std.testing.expectEqual(@as(u32, 0), j.get(99).seconds);
    try std.testing.expectEqual(@as(u64, 480), j.seconds_over(101, 7));
    try std.testing.expectEqual(@as(u64, 120), j.seconds_over(101, 1));
}

test "a clock set back adds to the latest day rather than rewriting history" {
    var j = Journal{};
    j.add(200, 60, 1);
    j.add(150, 60, 1);
    try std.testing.expectEqual(@as(usize, 1), j.len);
    try std.testing.expectEqual(@as(u32, 120), j.get(200).seconds);
}

test "streaks run back from today, or yesterday until today has reading" {
    var j = Journal{};
    j.add(10, 600, 1);
    j.add(11, 600, 1);
    const under_a_minute = 30;
    j.add(12, under_a_minute, 1);
    j.add(13, 600, 1);
    j.add(14, 600, 1);
    const last_read = 14;
    try std.testing.expectEqual(@as(u32, 2), j.streak(last_read));
    try std.testing.expectEqual(@as(u32, 2), j.streak(last_read + 1));
    try std.testing.expectEqual(@as(u32, 0), j.streak(last_read + 2));
}

test "the oldest days leave memory when full, and a streak through them goes on" {
    var j = Journal{};
    var d: i32 = 0;
    while (d < kept + 5) : (d += 1) j.add(d, 60, 1);
    try std.testing.expectEqual(@as(usize, kept), j.len);
    try std.testing.expectEqual(@as(i32, 5), j.days[0].day);
    try std.testing.expectEqual(@as(u32, kept + 5), j.streak(d - 1));
}

test "every day stays in the file, and a streak over years is counted whole" {
    const days = 3 * 365;
    const first_day = 1000;
    const day_not_read = 10;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendSlice(std.testing.allocator, format_tag ++ "\n");
    for (0..days) |i| {
        const seconds: u32 = if (i == day_not_read) 0 else 600;
        const fields = .{ first_day + i, seconds };
        try text.print(std.testing.allocator, "{d} {d} 1 0\n", fields);
    }
    const j = parse(text.items);
    try std.testing.expectEqual(@as(u32, kept), j.len);
    const read_since = days - (day_not_read + 1);
    try std.testing.expectEqual(@as(u32, read_since), j.streak(first_day + days - 1));
    const older = older_lines(text.items, j.days[0].day);
    try std.testing.expectEqual(@as(usize, days - kept), std.mem.count(u8, older[0], "\n"));
    try std.testing.expectEqualStrings("", older[1]);
    var buf: [max_format_bytes]u8 = undefined;
    const window = format(&buf, &j);
    var saved: std.ArrayList(u8) = .empty;
    defer saved.deinit(std.testing.allocator);
    try saved.appendSlice(std.testing.allocator, window[0..tag_line_bytes]);
    try saved.appendSlice(std.testing.allocator, older[0]);
    try saved.appendSlice(std.testing.allocator, window[tag_line_bytes..]);
    try std.testing.expectEqualStrings(text.items, saved.items);
}

/// What saving writes over `content` with `j` in memory, as user_data.zig's `save_journal`.
fn test_save(buf: []u8, content: []const u8, j: *const Journal) ![]const u8 {
    var window_buf: [max_format_bytes]u8 = undefined;
    const window = format(&window_buf, j);
    const first_day: ?i32 = if (j.len > 0) j.days[0].day else null;
    const older = older_lines(content, first_day);
    const parts = .{ window[0..tag_line_bytes], older[0], older[1], window[tag_line_bytes..] };
    return std.fmt.bufPrint(buf, "{s}{s}{s}{s}", parts);
}

test "a damaged line costs only itself, now and after the next save" {
    const torn_tag = "jour";
    const damaged_day = "10x 60 1 0";
    const out_of_order = "99 1 1 0";
    const content = torn_tag ++ "\n\n100 600 1 0\n" ++ damaged_day ++ "\n\n101 600 2 0\n" ++
        out_of_order ++ "\n102 60 1 1";
    const j = parse(content);
    try std.testing.expectEqual(3, j.len);
    try std.testing.expectEqual(@as(u32, 600), j.get(101).seconds);
    try std.testing.expectEqual(@as(u16, 1), j.get(102).finished);
    var buf: [1024]u8 = undefined;
    const saved = try test_save(&buf, content, &j);
    try std.testing.expectEqualStrings("journal 1\n100 600 1 0\n101 600 2 0\n102 60 1 1\n", saved);
}

test "the days memory no longer holds are kept as they are, damage and all" {
    const today = 20_001;
    var j = Journal{};
    j.add(today, 60, 1);
    const content = "journal 1\n19999 5 1 0\nbroken\n20000 10 2 0";
    const older = older_lines(content, today);
    try std.testing.expectEqualStrings("19999 5 1 0\nbroken\n20000 10 2 0", older[0]);
    try std.testing.expectEqualStrings("\n", older[1]);
    var buf: [1024]u8 = undefined;
    const saved = try test_save(&buf, content, &j);
    const back = parse(saved);
    try std.testing.expectEqual(3, back.len);
    try std.testing.expectEqual(@as(u32, 10), back.get(20_000).seconds);
    try std.testing.expectEqual(@as(u32, 60), back.get(today).seconds);
}

test "a file with no day in it has no line to keep" {
    try std.testing.expectEqualStrings("", older_lines("not a journal\n", 5)[0]);
    try std.testing.expectEqualStrings("1 2 3 4\n", older_lines("not a journal\n1 2 3 4\n", 5)[0]);
}

test "a year so far counts finished books and time" {
    var j = Journal{};
    j.add(19_700, 600, 3);
    j.finish(19_700);
    j.add(19_800, 900, 4);
    j.finish(19_800);
    const y = j.since(19_750, 19_900);
    try std.testing.expectEqual(@as(u32, 1), y.finished);
    try std.testing.expectEqual(@as(u64, 900), y.seconds);
}

test "a book marked finished, unread and finished again counts once" {
    var j = Journal{};
    j.finish(19_700);
    j.finish(19_800);
    j.unfinish(19_800);
    j.finish(19_800);
    try std.testing.expectEqual(@as(u32, 2), j.since(19_000, 19_900).finished);
}

test "a book marked unread is taken from the last day that counted one, none below none" {
    var j = Journal{};
    j.finish(19_700);
    j.finish(19_800);
    j.unfinish(19_900);
    try std.testing.expectEqual(@as(u16, 0), j.get(19_800).finished);
    try std.testing.expectEqual(@as(u16, 1), j.get(19_700).finished);
    j.unfinish(19_900);
    j.unfinish(19_900);
    try std.testing.expectEqual(@as(u32, 0), j.since(19_000, 19_900).finished);
}

test "journal survives saving, and a line that isn't a day in order is passed over" {
    var j = Journal{};
    j.add(20_000, 600, 3);
    j.finish(20_001);
    var buf: [max_format_bytes]u8 = undefined;
    const back = parse(format(&buf, &j));
    try std.testing.expectEqual(@as(usize, 2), back.len);
    try std.testing.expectEqual(@as(u32, 600), back.get(20_000).seconds);
    try std.testing.expectEqual(@as(u16, 1), back.get(20_001).finished);
    try std.testing.expectEqual(@as(usize, 0), parse("journal 1\n5 x 1 0\n").len);
    try std.testing.expectEqual(@as(usize, 1), parse("journal 1\n5 1 1 0\n4 1 1 0\n").len);
    try std.testing.expectEqual(@as(usize, 0), parse("something else\n").len);
    try std.testing.expectEqual(@as(usize, 0), parse("journal 1\n-5 1 1 0\n").len);
}

test "a time is a day the journal counts, even from a clock reset or a damaged file" {
    const day_last = std.math.maxInt(i32);
    const west = -3600;
    const east = 3600;
    try std.testing.expectEqual(@as(i32, 0), day_of(3600, 0));
    try std.testing.expectEqual(@as(i32, day_last), day_of(std.math.maxInt(u64), 0));
    try std.testing.expectEqual(@as(i32, 0), day_of(0, west));
    try std.testing.expectEqual(@as(i32, 0), year_start(day_of(0, west)));
    const half_past_eleven_pm = 86400 - 1800;
    try std.testing.expectEqual(@as(i32, 1), day_of(half_past_eleven_pm, east));
}

test "a line of a day before 1970 is none of the journal's" {
    try std.testing.expectEqual(null, parse_day("-5 1 1 0"));
}

test "a day's year starts on its first, and its week on Monday" {
    const thursday = 3;
    const day_1970_01_01 = 0;
    try std.testing.expectEqual(@as(u32, thursday), weekday(day_1970_01_01));
    const tuesday = 1;
    const day_2026_01_01 = 20454;
    const day_2026_11_10 = 20767;
    try std.testing.expectEqual(@as(u32, tuesday), weekday(day_2026_11_10));
    try std.testing.expectEqual(@as(i32, day_2026_01_01), year_start(day_2026_11_10));
    try std.testing.expectEqual(@as(i32, day_2026_01_01), year_start(day_2026_01_01));
}
