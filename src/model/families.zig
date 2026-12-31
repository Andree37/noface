//! The kinds of device noface runs on, each with its own software around noface: what a book
//! is called there, where its reading place and notes are kept, how they sync. Only
//! src/platform.zig, the build and the scenarios' own family switch may name a family
//! (tools/check).
const std = @import("std");
const assert = std.debug.assert;
const models = @import("models.zig");

/// Each family, named as its folder in src/ (tools/check/family_reach.zig): the Kindle, and
/// the pretend reader the tests run as a second family, never shipped.
pub const Family = enum { kindle, pretend };

/// The family a model belongs to.
pub fn family(m: models.Model) Family {
    return switch (m) {
        .paperwhite_12, .basic_11, .scribe, .basic_10 => .kindle,
        .pretend_reader => .pretend,
    };
}

comptime {
    for (std.enums.values(Family)) |f| {
        const has_model = for (std.enums.values(models.Model)) |m| {
            if (family(m) == f) break true;
        } else false;
        assert(has_model);
    }
}
