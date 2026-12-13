//! How the pretend reader fetches a file and unpacks a zip: with busybox's wget and
//! unzip, as a plain Linux device would. Conforms to platform/contracts.zig
//! `Downloads`.

/// The longest one fetch may take: as long as a Kindle's.
pub const fetch_s_max: u32 = 12 * 60;

/// `fetch <file> <address>` by wget, and `unpack <zip> <folder>` by unzip.
pub const tools: []const u8 =
    \\fetch() { wget -q -O "$1" "$2"; }
    \\unpack() { unzip -o -q "$1" -d "$2"; }
    \\
;
