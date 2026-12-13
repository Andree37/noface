//! How a Kindle fetches a file from the web and unpacks a zip: with the curl and unzip
//! its own software carries. Conforms to platform/contracts.zig `Downloads`.
const std = @import("std");

/// The longest one try of curl's may take, connecting included: 27 MB in this time is
/// about 40 KB a second, slower than any Wi-Fi worth downloading on. A retry starts
/// its own clock, so the reader's side (dict_download.zig `download_s_max`) is what
/// bounds the whole.
pub const fetch_s_max: u32 = 12 * 60;

/// `fetch <file> <address>` by curl, failing on an HTTP error, trying twice more; and
/// `unpack <zip> <folder>` by unzip, writing over what's there.
pub const tools: []const u8 = std.fmt.comptimePrint(
    \\fetch() {{ curl -fsSL --retry 2 --connect-timeout 20 --max-time {d} -o "$1" "$2"; }}
    \\unpack() {{ unzip -o -q "$1" -d "$2"; }}
    \\
, .{fetch_s_max});
