//! How a Kindle fetches a file from the web and unpacks a zip: with the curl and unzip
//! its own software carries. Conforms to platform/contracts.zig `Downloads`.
const std = @import("std");
const Failure = @import("../model/fetched.zig").Failure;
const CurlExit = @import("curl.zig").Exit;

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

/// What a fetch that ended with curl's exit code `code` came to.
pub fn failure_of(code: u32) Failure {
    const exit: CurlExit = @fromBackingInt(code);
    return switch (exit) {
        .host_not_found => .no_host,
        .not_connected, .cut_short, .send_failed, .receive_failed => .no_connection,
        .http_error => .refused,
        .timed_out => .too_slow,
        .tls_handshake,
        .peer_not_verified_before_7_62,
        .crypto_engine_missing,
        .crypto_engine_not_set,
        .own_certificate,
        .cipher,
        .peer_not_verified,
        .crypto_engine_not_started,
        .authorities_unreadable,
        .revocations_unreadable,
        .issuer,
        .pinned_key,
        .certificate_status,
        => .insecure,
        .nothing_sent_back => .empty,
        .larger_than_allowed => .too_large,
        .proxy_not_found, _ => .other,
    };
}

test "curl's exit codes are read as what they say" {
    const protocol_not_offered = 1;
    const not_started = 2;
    const tls_not_shut_down = 80;
    try std.testing.expectEqual(Failure.other, failure_of(protocol_not_offered));
    try std.testing.expectEqual(Failure.other, failure_of(not_started));
    try std.testing.expectEqual(Failure.other, failure_of(tls_not_shut_down));
    try std.testing.expectEqual(Failure.no_host, failure_of(6));
    try std.testing.expectEqual(Failure.refused, failure_of(22));
    try std.testing.expectEqual(Failure.no_connection, failure_of(56));
    try std.testing.expectEqual(Failure.insecure, failure_of(60));
    try std.testing.expectEqual(Failure.too_large, failure_of(63));
    try std.testing.expectEqual(Failure.insecure, failure_of(82));
}

test "a fetch cut short partway is said as the site not reached" {
    const cut_short = failure_of(18);
    try std.testing.expect(std.mem.startsWith(u8, cut_short.said(), "Couldn't reach the site."));
}
