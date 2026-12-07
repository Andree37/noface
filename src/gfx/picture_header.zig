//! A JPEG's or PNG's size from its header alone, read by its own decoder's reader, as
//! decoding reads it. It reaches nothing of the system (no file, no memory budget):
//! the EPUB reader and the library read pictures' sizes through this file alone
//! (tools/check/boundaries.zig `lent`), and decoding through image.zig, which gives
//! the same function as `header_size`.
const std = @import("std");
const assert = std.debug.assert;
const jpeg = @import("jpeg.zig");
const png = @import("png.zig");
const rows = @import("rows.zig");

/// A size in pixels.
pub const Size = rows.Size;

/// The least of a picture's start its size can be read from: a PNG's signature and
/// IHDR chunk, its first. A JPEG's frame header comes after a few segments at least.
pub const size_bytes_least = png.header_chunk_end;
/// What every PNG starts with, for the EPUB reader's tests, which reach the PNG reader
/// through this file alone.
pub const png_signature = png.signature;

comptime {
    assert(size_bytes_least == 8 + 8 + 13); // The signature, IHDR's length and type, its data
}

/// The picture's size: null for data that isn't a JPEG or PNG, or whose header the
/// decoder turns down. The data may be the picture's start alone: a size read from it
/// is the whole picture's, and null may mean the header goes on past it.
pub fn size(data: []const u8) ?Size {
    const found = size_by_format(data) orelse return null;
    // A picture without pixels can't be laid out nor decoded: every size given is whole
    assert(found.width > 0);
    assert(found.height > 0);
    return found;
}

/// The size its own format's reader reads, as `size` gives it.
fn size_by_format(data: []const u8) ?Size {
    if (jpeg.is_jpeg(data)) return jpeg.frame_size(data);
    if (png.is_png(data)) return png.header_size(data);
    return null;
}
