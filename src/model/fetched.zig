//! What a fetch from the web that failed came to, in the reader's terms: each device
//! family reads its own fetching tool's exit codes into one of these
//! (platform/contracts.zig `Downloads`), so a card can say what to do about it.
const std = @import("std");

/// What a fetch is written as in its folder: a link's, a list's, or a test's.
pub const fetched_name = "fetched";

/// What a fetch's script ends with when its fetch ended well and brought nothing: no fetching
/// tool's own code, nor one a shell gives.
pub const nothing_fetched_code: u32 = 120;

/// Why a fetch failed.
pub const Failure = enum {
    /// The site's name was found nowhere: misspelt, or no such site.
    no_host,
    /// The site was found but didn't answer: no Wi-Fi, or it's down.
    no_connection,
    /// The site answered with an error: no page at that address, or it won't serve it.
    refused,
    /// A secure connection couldn't be made with it.
    insecure,
    /// It was larger than what was asked for at most.
    too_large,
    /// It took longer than a fetch may.
    too_slow,
    /// It answered with nothing.
    empty,
    /// Any other way.
    other,

    /// Whether trying again later would come to the same (reading_lists.zig `tries_max`).
    pub fn lasting(f: Failure) bool {
        return switch (f) {
            .too_large => true,
            .refused, .empty, .no_host, .no_connection, .insecure, .too_slow, .other => false,
        };
    }

    /// What the reader is told, and what to do about it.
    pub fn said(f: Failure) []const u8 {
        return switch (f) {
            .no_host => "Couldn't find that site. Check the address's spelling.",
            .no_connection => "Couldn't reach the site. Check the Wi-Fi, or try later.",
            .refused => "The site has no page at that address, or won't serve it.",
            .insecure => "Couldn't connect to the site securely.",
            .too_large => "That's too large to fetch.",
            .too_slow => "The site took too long to answer.",
            .empty => "The site sent nothing back.",
            .other => "The address couldn't be fetched.",
        };
    }
};

test "a site busy for now or a connection cut short may be tried again, a file too large not" {
    const busy: Failure = .refused;
    const cut_short: Failure = .empty;
    try std.testing.expect(!busy.lasting());
    try std.testing.expect(!cut_short.lasting());
    try std.testing.expect(Failure.too_large.lasting());
}
