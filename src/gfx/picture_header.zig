//! A picture's size from its header alone, read by its own format's reader: the one list of
//! the formats. It reaches no file and no memory budget, so the EPUB reader and the library
//! are lent this file alone (tools/check/boundaries.zig `lent`).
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

/// The least of a picture's start its size can be read from: a PNG's signature and IHDR
/// chunk. Every other format's size stands further on.
pub const size_bytes_least = png.header_chunk_end;
/// What every PNG starts with, lent on to the EPUB reader's tests.
pub const png_signature = png.signature;

comptime {
    assert(size_bytes_least > png.signature.len);
}

/// The picture's size: null when its header isn't one a reader takes, or goes on past the
/// end of `data`, which may be the picture's start alone.
pub fn size(data: []const u8) ?Size {
    const found = size_by_format(data) orelse return null;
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
