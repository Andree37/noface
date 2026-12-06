//! The archives that once broke noface's zip reading, run first in every zip fuzzing
//! run, its unit test's too (fuzz/zip.zig): each through every check, so none ever does
//! again. Each says what it once did.
const std = @import("std");
const core = @import("core");
const zip = @import("zip.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Every regression, made in `alloc`.
pub fn all(alloc: Allocator) error{OutOfMemory}![]const []const u8 {
    const makers = [_]*const fn (Allocator) error{OutOfMemory}![]const u8{
        go_written,
        flushed_then_empty_final,
    };
    comptime assert(makers.len > 0);
    const inputs = try alloc.alloc([]const u8, makers.len);
    for (makers, inputs) |maker, *input| input.* = try maker(alloc);
    assert(inputs.len == makers.len);
    return inputs;
}

/// As Go's archive/zip writes one: each deflated file ending in an empty final stored
/// block after its last byte, and one deflated from nothing. Inflated straight into
/// the file's own bytes, without a window, none of them read.
fn go_written(alloc: Allocator) error{OutOfMemory}![]const u8 {
    return alloc.dupe(u8, core.fuzz_corpus.go_written);
}

/// A file as zlib's sync flush and finish leave it: its bytes in a stored block not the
/// last, an empty stored block (the flush), then an empty fixed block, the last; and an
/// empty file deflated as that fixed block alone. Turned down for the same reason.
fn flushed_then_empty_final(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const text = "flushed";
    const length = [2]u8{ text.len, 0 };
    const stored = [_]u8{ 0, length[0], length[1], ~length[0], ~length[1] } ++ text.*;
    const flush = [_]u8{ 0, 0, 0, 0xff, 0xff };
    const final_fixed = [_]u8{ 0x03, 0x00 };
    comptime assert(stored.len == flush.len + text.len); // A stored block's head is 5 bytes
    const files = [_]zip.File{
        .{
            .name = "flushed.txt",
            .contents = text,
            .deflated = true,
            .encoded = &(stored ++ flush ++ final_fixed),
        },
        .{ .name = "empty.txt", .contents = "", .deflated = true, .encoded = &final_fixed },
    };
    // The encoded data is used as given: nothing is drawn at random
    var unused = std.Random.DefaultPrng.init(0);
    const archive = try zip.written(alloc, unused.random(), &files, false);
    assert(core.zip.is_zip(archive));
    return archive;
}
