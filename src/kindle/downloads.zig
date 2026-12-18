//! How a Kindle fetches a file from the web and unpacks a zip: with the curl and unzip
//! its own software carries. Conforms to platform/contracts.zig `Downloads`.
const std = @import("std");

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
