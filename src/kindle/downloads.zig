//! How a Kindle fetches a file from the web and unpacks a zip: with the curl and unzip
//! its own software carries. Conforms to platform/contracts.zig `Downloads`.
const std = @import("std");
const assert = std.debug.assert;
const Failure = @import("../model/fetched.zig").Failure;

/// The longest one try of curl's may take, connecting included: 27 MB in this time is
/// about 40 KB a second, slower than any Wi-Fi worth downloading on. A retry starts
/// its own clock, so the reader's side (dict_download.zig `download_s_max`) is what
/// bounds the whole.
pub const fetch_s_max: u32 = 12 * 60;

/// `fetch <file> <address>` by curl, failing on an HTTP error, trying twice more;
/// `fetch_most <file> <address> <bytes>` the same, failing for a file past `bytes`;
/// and `unpack <zip> <folder>` by unzip, writing over what's there.
pub const tools: []const u8 = std.fmt.comptimePrint(
    \\fetch() {{ {s} -o "$1" "$2"; }}
    \\fetch_most() {{ {s} --max-filesize "$3" -o "$1" "$2"; }}
    \\unpack() {{ unzip -o -q "$1" -d "$2"; }}
    \\
, .{ curl, curl });

/// How every fetch runs curl: quiet but for errors, failing on an HTTP error, trying
/// twice more, within the most a fetch may take, and reading an address as it is, its
/// braces and brackets never patterns for many fetches (`-g`).
const curl = std.fmt.comptimePrint(
    "curl -fsSLg --retry 2 --connect-timeout 20 --max-time {d}",
    .{fetch_s_max},
);

/// What a fetch that ended with exit code `code` came to, by curl's own exit codes
/// (curl's manual, "EXIT CODES"); 1, which is also a script's `test -s` on nothing
/// fetched, read as nothing sent.
// Assertions: a table of curl's codes, any other read as other.
pub fn failure_of(code: u32) Failure {
    return switch (code) {
        1 => .empty, // Also curl's "unsupported protocol", which `fetchable` rules out
        6 => .no_host, // Couldn't resolve host
        7 => .no_connection, // Failed to connect
        22 => .refused, // HTTP error, 400 or more (`-f`)
        28 => .too_slow, // Operation timeout
        35, 51, 53, 54, 58, 59, 60, 77, 80, 83, 90, 91 => .insecure, // SSL/TLS
        52 => .empty, // Got nothing
        63 => .too_large, // Maximum file size exceeded
        else => .other,
    };
}

test "curl's exit codes are read as what they say" {
    try std.testing.expectEqual(Failure.no_host, failure_of(6));
    try std.testing.expectEqual(Failure.refused, failure_of(22));
    try std.testing.expectEqual(Failure.insecure, failure_of(60));
    try std.testing.expectEqual(Failure.other, failure_of(2));
    assert(failure_of(63) == .too_large);
}
