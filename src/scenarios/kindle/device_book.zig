//! The Kindle's own book for the scenarios: one sent to it, in Amazon's format, named
//! and numbered by its own software (testing/kindle/kfx_book.zig). Reached through
//! scenarios/family.zig `device_book`, as harness.zig's `TestBook.device_own`.
const std = @import("std");
const kfx_book = @import("../../testing/kindle/kfx_book.zig");

/// The book's bytes, in `alloc`.
pub fn bytes(alloc: std.mem.Allocator) anyerror![]const u8 {
    return kfx_book.make(alloc);
}

/// How the Kindle's catalog names it: a book sent by Send to Kindle ("PDOC").
pub const key: []const u8 = "SENTBOOK0001";
pub const kind: []const u8 = "PDOC";
pub const guid: []const u8 = "noface-tests";
