//! The Kindle's own book formats, covers and pictures, as tables src/formats.zig walks:
//! KFX books, the covers inside them, and JPEG XR pictures, which the Kindle's own
//! library decodes. Each member conforms to its platform/contracts.zig contract.
const kfx_format = @import("kfx_format.zig");
const jpegxr = @import("jpegxr.zig");

/// Book formats besides EPUB, which noface reads on every device.
pub const natives = .{kfx_format};
/// Where a book's own cover is found, tried before its thumbnail.
pub const covers = .{kfx_format};
/// Picture decoders besides noface's own JPEG and PNG.
pub const pictures = .{jpegxr};
