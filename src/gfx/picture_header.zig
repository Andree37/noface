//! A JPEG's, PNG's, JPEG 2000's, WebP's or SVG's size from its header alone, read by its
//! own reader, as decoding or drawing reads it: the one list of the formats a picture's
//! size is read for. It reaches nothing of the system (no file, no memory budget): the
//! EPUB reader and the library read pictures' sizes through this file alone
//! (tools/check/boundaries.zig `lent`), and decoding (image.zig) through it too. An SVG's
//! header is its root element (svg_header.zig), its size the one it's laid out and drawn
//! at (render/svg.zig).
const std = @import("std");
const assert = std.debug.assert;
const jpeg = @import("jpeg.zig");
const jpx = @import("jpx.zig");
const png = @import("png.zig");
const rows = @import("rows.zig");
const svg_header = @import("svg_header.zig");
const webp = @import("webp.zig");

/// A size in pixels.
pub const Size = rows.Size;

/// The least of a picture's start its size can be read from: a PNG's signature and
/// IHDR chunk, its first. A JPEG's frame header comes after a few segments at least,
/// and a WebP's first chunk a byte further on (webp.zig `frame_size`).
pub const size_bytes_least = png.header_chunk_end;
/// What every PNG starts with, for the EPUB reader's tests, which reach the PNG reader
/// through this file alone.
pub const png_signature = png.signature;

comptime {
    assert(size_bytes_least == 8 + 8 + 13); // The signature, IHDR's length and type, its data
}

/// The picture's size: null for data that isn't a JPEG, PNG, JPEG 2000, WebP or SVG, or
/// whose header its reader turns down. The data may be the picture's start alone: a size
/// read from it is the whole picture's, and null may mean the header goes on past it.
pub fn size(data: []const u8) ?Size {
    const found = size_by_format(data) orelse return null;
    // A picture without pixels can't be laid out nor decoded: every size given is whole
    assert(found.width > 0);
    assert(found.height > 0);
    return found;
}

/// Whether `data`, a picture's start whose size was read, is an SVG's: drawn where the
/// others are decoded (render/book_picture.zig).
pub fn is_svg(data: []const u8) bool {
    return svg_header.is_svg(data);
}

/// The size its own format's reader reads, as `size` gives it.
fn size_by_format(data: []const u8) ?Size {
    if (jpeg.is_jpeg(data)) return jpeg.frame_size(data);
    if (png.is_png(data)) return png.header_size(data);
    if (jpx.is_jpx(data)) return jpx.frame_size(data);
    if (webp.is_webp(data)) return webp.frame_size(data);
    return svg_header.size(data);
}
