//! The kinds of device noface runs on, each with its own software around noface: what a
//! book is called there, where its reading place and notes are kept, how they sync.
//! src/platform.zig picks the code for the family the build is for, and only it, the
//! build and the scenarios' own family switch may name a family (tools/check): nothing
//! else can ask which device it's on.
const std = @import("std");
const assert = std.debug.assert;
const models = @import("models.zig");

/// Each family, named as its folder in src/ (tools/check/family_reach.zig): the
/// Kindle, and the pretend reader the tests run as a second family, never shipped.
pub const Family = enum { kindle, pretend };

/// The family a model belongs to.
pub fn family(m: models.Model) Family {
    return switch (m) {
        .paperwhite_12, .basic_11, .scribe, .basic_10 => .kindle,
        .pretend_reader => .pretend,
    };
}

comptime {
    // Every family has a model: one with none would never be built or checked
    for (std.enums.values(Family)) |f| {
        const has_model = for (std.enums.values(models.Model)) |m| {
            if (family(m) == f) break true;
        } else false;
        assert(has_model);
    }
}
