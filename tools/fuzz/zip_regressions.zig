//! The archives that once broke noface's zip reading, run first in every zip fuzzing
//! run, its unit test's too (fuzz/zip.zig): each through every check, so none ever does
//! again. Each says what it once did.
const std = @import("std");
const common = @import("common.zig");
const core = @import("core");
const zip = @import("zip.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const CentralHeader = std.zip.CentralDirectoryFileHeader;

/// Every regression, made by `common.made_all`.
pub const makers = [_]common.Maker{
    go_written,
    flushed_then_empty_final,
    size_past_inflating,
};

/// As Go's archive/zip writes one: each deflated file, an empty one too, ends in an empty
/// final stored block. Inflated straight into the file's own bytes, none of them read.
fn go_written(alloc: Allocator) error{OutOfMemory}![]const u8 {
    return alloc.dupe(u8, core.fuzz_corpus.go_written);
}

/// A file as zlib's sync flush and finish leave it: its bytes in a stored block, an empty one,
/// then an empty fixed block, the last; and an empty file of that alone. None of them read.
fn flushed_then_empty_final(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const text = "flushed";
    const final_fixed = [_]u8{ 0x03, 0x00 };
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
    var nothing_drawn_at_random = std.Random.DefaultPrng.init(0);
    const archive = try zip.written(alloc, nothing_drawn_at_random.random(), &files, false);
    assert(core.zip.is_zip(archive));
    return archive;
}

/// A deflated container.xml of a few dozen bytes said to be 2,227,896,541 inflated: that much
/// memory was asked for, where no deflate data makes over 1032 bytes a byte.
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
    const directory = core.zip.directory(archive) catch |err| switch (err) {
        error.NotZip, error.Truncated => unreachable,
    };
    const second_at = directory.start + @sizeOf(CentralHeader) + files[0].name.len;
    const size_at = second_at + @offsetOf(CentralHeader, "uncompressed_size");
    std.mem.writeInt(u32, archive[size_at..][0..4], said_size, .little);
    const list = core.zip.entries(alloc, archive) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotZip, error.Truncated => unreachable,
    };
    assert(list.len == files.len);
    assert(list[1].size == said_size);
    assert(!core.inflate.could_inflate_to(list[1].data.len, said_size));
    return archive;
}
