//! Days of the calendar counted from 1 January 1970, as noface's clock and its zones
//! count them: one way to name a day's weekday, for the reading journal, the time zone
//! rules and the launcher's log alike.
const std = @import("std");
const assert = std.debug.assert;

pub const days_per_week = 7;

/// The day of the week of day `days` since 1970, from Sunday, 0, to Saturday, 6, as a
/// zone's rules and `date` count them.
pub fn weekday_of(days: i64) u32 {
    const thursday = 4; // 1 January 1970 was one
    const weekday: u32 = @intCast(@mod(days + thursday, days_per_week));
    assert(weekday < days_per_week);
    return weekday;
}

test "the weekdays of days before and after 1970 count from Sunday" {
    try std.testing.expectEqual(@as(u32, 4), weekday_of(0)); // 1970-01-01, a Thursday
    try std.testing.expectEqual(@as(u32, 3), weekday_of(-1)); // 1969-12-31, a Wednesday
    try std.testing.expectEqual(@as(u32, 2), weekday_of(20767)); // 2026-11-10, a Tuesday
    try std.testing.expectEqual(@as(u32, 0), weekday_of(20772)); // 2026-11-15, a Sunday
}
