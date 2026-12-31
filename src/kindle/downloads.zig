//! How a Kindle fetches a file from the web and unpacks a zip: with the curl and unzip
//! its own software carries. Conforms to platform/contracts.zig `Downloads`.
const std = @import("std");
const Failure = @import("../model/fetched.zig").Failure;

/// The longest one try of curl's may take: 27 MB in this time is about 40 KB a second. A
/// retry has its own; the whole is bounded by dict_download.zig `download_s_max`.
pub const fetch_s_max: u32 = 12 * 60;

/// What platform/contracts.zig `Downloads` asks, by curl and unzip, which writes over what's
/// there.
pub const tools: []const u8 = std.fmt.comptimePrint(
    \\fetch() {{ {s} -o "$1" "$2"; }}
    \\fetch_most() {{ {s} --max-filesize "$3" -o "$1" "$2"; }}
    \\unpack() {{ unzip -o -q "$1" -d "$2"; }}
    \\
, .{ curl, curl });

/// How every fetch runs curl: quiet, its errors said, failing on an HTTP error, trying twice
/// more, an address's braces and brackets never patterns for many fetches (`-g`).
const curl = std.fmt.comptimePrint(
    "curl -fsSLg --retry 2 --connect-timeout 20 --max-time {d}",
    .{fetch_s_max},
);

/// What a fetch that ended with exit code `code` came to, by curl's own exit codes (curl's
/// manual, "EXIT CODES"), or 1, a script's `test -s` on nothing fetched.
pub fn failure_of(code: u32) Failure {
    return switch (code) {
        1 => .empty,
        6 => .no_host,
        7 => .no_connection,
        22 => .refused,
        28 => .too_slow,
        35, 51, 53, 54, 58, 59, 60, 77, 80, 83, 90, 91 => .insecure,
        52 => .empty,
        63 => .too_large,
        else => .other,
    };
}

test "curl's exit codes are read as what they say" {
    try std.testing.expectEqual(Failure.no_host, failure_of(6));
    try std.testing.expectEqual(Failure.refused, failure_of(22));
    try std.testing.expectEqual(Failure.insecure, failure_of(60));
    try std.testing.expectEqual(Failure.other, failure_of(2));
    try std.testing.expectEqual(Failure.too_large, failure_of(63));
}
