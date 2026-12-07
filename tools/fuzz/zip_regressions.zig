//! The archives that once broke noface's zip reading, run first in every zip fuzzing
//! run, its unit test's too (fuzz/zip.zig): each through every check, so none ever does
//! again. Each says what it once did.
const std = @import("std");
const core = @import("core");
const zip = @import("zip.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const CentralHeader = std.zip.CentralDirectoryFileHeader;

/// Every regression, made in `alloc`.
pub fn all(alloc: Allocator) error{OutOfMemory}![]const []const u8 {
    const makers = [_]*const fn (Allocator) error{OutOfMemory}![]const u8{
        go_written,
        flushed_then_empty_final,
        size_past_inflating,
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
    const final_fixed = [_]u8{ 0x03, 0x00 };
    // The writer fails only when it can't grow
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    core.inflate.write_stored(&encoded.writer, text, false) catch return error.OutOfMemory;
    core.inflate.write_stored(&encoded.writer, "", false) catch return error.OutOfMemory;
    encoded.writer.writeAll(&final_fixed) catch return error.OutOfMemory;
    const files = [_]zip.File{
        .{
            .name = "flushed.txt",
            .contents = text,
            .deflated = true,
            .encoded = encoded.written(),
        },
        .{ .name = "empty.txt", .contents = "", .deflated = true, .encoded = &final_fixed },
    };
    // The encoded data is used as given: nothing is drawn at random
    var unused = std.Random.DefaultPrng.init(0);
    const archive = try zip.written(alloc, unused.random(), &files, false);
    assert(core.zip.is_zip(archive));
    return archive;
}

/// A book whose directory says its deflated container.xml, a few dozen bytes, is
/// 2,227,896,541 bytes once inflated, as one the EPUB fuzzer damaged said: that much
/// memory was asked for, and inflated into for seconds, before the file was found
/// short. Now turned down at once, as no deflate data makes over 1032 bytes a byte.
fn size_past_inflating(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const said_size = 2_227_896_541;
    const container = "<?xml version=\"1.0\"?><container><rootfiles/></container>";
    const files = [_]zip.File{
        .{ .name = "mimetype", .contents = "application/epub+zip", .deflated = false },
        .{ .name = "META-INF/container.xml", .contents = container, .deflated = true },
    };
    var random = std.Random.DefaultPrng.init(0);
    const written = try zip.written(alloc, random.random(), &files, false);
    const archive = try alloc.dupe(u8, written);
    // Ignored: written whole just above, so its directory is there
    const directory = core.zip.directory(archive) catch unreachable;
    const second_at = directory.start + @sizeOf(CentralHeader) + files[0].name.len;
    const size_at = second_at + @offsetOf(CentralHeader, "uncompressed_size");
    std.mem.writeInt(u32, archive[size_at..][0..4], said_size, .little);
    const list = core.zip.entries(alloc, archive) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotZip, error.Truncated => unreachable, // Its size alone changed
    };
    assert(list.len == files.len);
    assert(list[1].size == said_size);
    assert(!core.inflate.could_inflate_to(list[1].data.len, said_size));
    return archive;
}
