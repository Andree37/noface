//! Days of the calendar counted from 1 January 1970, as noface's clock and its zones count
//! them, their weekdays and their dates.
const std = @import("std");
const assert = std.debug.assert;

pub const days_per_week = 7;
/// 1 January 1970's: a Thursday, counted from Sunday.
const weekday_of_1970 = 4;

/// The day of the week of day `days` since 1970, from Sunday, 0, to Saturday, 6, as a
/// zone's rules and `date` count them.
pub fn weekday_of(days: i64) u32 {
    const weekday: u32 = @intCast(@mod(days + weekday_of_1970, days_per_week));
    assert(weekday < days_per_week);
    return weekday;
}

/// A day of the calendar as people name it: its year, its month from 1 to 12, and its
/// day of the month from 1.
pub const Date = struct { year: i32, month: u4, day: u5 };

/// The date of day `days` since 1970, before it too: the proleptic Gregorian calendar,
/// worked out in whole eras of 400 years (146,097 days), each of which repeats.
pub fn date_of(days: i64) Date {
    const days_per_era = 146_097;
    const days_per_century = 36_524;
    const days_per_four_years = 1461;
    const days_per_year = 365;
    const days_from_march_of_year_0 = 719_468;
    const shifted = days + days_from_march_of_year_0;
    const era = @divFloor(shifted, days_per_era);
    const day_of_era = shifted - era * days_per_era;
    assert(day_of_era < days_per_era);
    const year_of_era = @divTrunc(day_of_era - @divTrunc(day_of_era, days_per_four_years - 1) +
        @divTrunc(day_of_era, days_per_century) -
        @divTrunc(day_of_era, days_per_era - 1), days_per_year);
    const day_from_march = day_of_era - (days_per_year * year_of_era +
        @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100));
    assert(day_from_march <= days_per_year);
    const month_from_march = @divTrunc(5 * day_from_march + 2, 153);
    assert(month_from_march < months_per_year);
    const day: u5 = @intCast(day_from_march - @divTrunc(153 * month_from_march + 2, 5) + 1);
    const from_january = if (month_from_march < 10) month_from_march + 3 else month_from_march - 9;
    const month: u4 = @intCast(from_january);
    const year: i32 = @intCast(year_of_era + era * 400 + @intFromBool(month <= 2));
    assert(month >= 1);
    assert(month <= months_per_year);
    assert(day >= 1);
    return .{ .year = year, .month = month, .day = day };
}

pub const months_per_year = 12;

/// The months' names, short, from January: as `date` prints them, and as the stats'
/// calendar heads its weeks.
pub const month_names = [months_per_year][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

test "a day's date, before and after 1970, matches the standard library's from 1970 on" {
    try std.testing.expectEqual(Date{ .year = 1970, .month = 1, .day = 1 }, date_of(0));
    try std.testing.expectEqual(Date{ .year = 1969, .month = 12, .day = 31 }, date_of(-1));
    try std.testing.expectEqual(Date{ .year = 2000, .month = 2, .day = 29 }, date_of(11_016));
    var day: i64 = 0;
    while (day < 60_000) : (day += 37) {
        const known = (std.time.epoch.EpochDay{ .day = @intCast(day) }).calculateYearDay();
        const month_day = known.calculateMonthDay();
        const found = date_of(day);
        try std.testing.expectEqual(@as(i32, known.year), found.year);
        try std.testing.expectEqual(month_day.month.numeric(), found.month);
        try std.testing.expectEqual(@as(u5, month_day.day_index) + 1, found.day);
    }
}

test "the weekdays of days before and after 1970 count from Sunday" {
    const known = [_]struct { i64, Date, u32 }{
        .{ 0, .{ .year = 1970, .month = 1, .day = 1 }, 4 },
        .{ -1, .{ .year = 1969, .month = 12, .day = 31 }, 3 },
        .{ 20_767, .{ .year = 2026, .month = 11, .day = 10 }, 2 },
        .{ 20_772, .{ .year = 2026, .month = 11, .day = 15 }, 0 },
    };
    for (known) |one| {
        const days, const date, const weekday = one;
        try std.testing.expectEqual(date, date_of(days));
        try std.testing.expectEqual(weekday, weekday_of(days));
    }
}
