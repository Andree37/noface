//! The JPEGs that once broke noface's decoding, run first in every JPEG fuzzing run, its
//! unit test's too (fuzz/jpeg.zig): each through every check, so none ever does again.
//! Each says what it once did.
const std = @import("std");
const common = @import("common.zig");
const core = @import("core");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// A frame marker of the kinds decoded, and where its height and width are after the
/// marker: past the segment's length and the sample precision.
const frame_codes = [_]u8{ 0xc0, 0xc1, 0xc2 };
const frame_size_at = 2 + 1;

/// Every regression, made by `common.made_all`.
pub const makers = [_]common.Maker{
    small_file_huge_frame,
};

/// A picture of a kilobyte whose frame says 33049 x 18656: once its data ran out, the rest
/// was decoded from zeros before it was refused, seconds of work at each scale tried.
fn small_file_huge_frame(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const picture = try alloc.dupe(u8, core.fuzz_corpus.jpegs[0]);
    const frame_at = for (0..picture.len - 1) |at| {
        if (picture[at] != 0xff) continue;
        if (std.mem.indexOfScalar(u8, &frame_codes, picture[at + 1]) != null) break at;
    } else unreachable;
    const size_at = frame_at + 2 + frame_size_at;
    std.mem.writeInt(u16, picture[size_at..][0..2], 0x48e0, .big);
    std.mem.writeInt(u16, picture[size_at + 2 ..][0..2], 0x8119, .big);
    const size = core.jpeg.frame_size(picture).?;
    assert(size.width == 0x8119);
    assert(size.height == 0x48e0);
    return picture;
}
