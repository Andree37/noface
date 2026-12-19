//! How the pretend reader fetches a file and unpacks a zip: with busybox's wget and
//! unzip, as a plain Linux device would. Conforms to platform/contracts.zig
//! `Downloads`.
const Failure = @import("../model/fetched.zig").Failure;

/// The longest one fetch may take: as long as a Kindle's.
pub const fetch_s_max: u32 = 12 * 60;

/// `fetch <file> <address>` by wget; `fetch_most <file> <address> <bytes>` the same, cut
/// at `bytes`, as busybox's wget has no limit of its own; and `unpack <zip> <folder>` by
/// unzip.
pub const tools: []const u8 =
    \\fetch() { wget -q -O "$1" "$2"; }
    \\fetch_most() { wget -q -O - "$2" | head -c "$3" > "$1"; }
    \\unpack() { unzip -o -q "$1" -d "$2"; }
    \\
;

/// What a fetch that ended with exit code `code` came to: wget's failure is hidden by
/// the pipe into head, so a fetch that failed leaves nothing, which a script's
/// `test -s` gives as 1.
pub fn failure_of(code: u32) Failure {
    return if (code == 1) .empty else .other;
}
