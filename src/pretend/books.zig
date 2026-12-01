//! The pretend reader's own book formats, covers and pictures: none, so it reads EPUB
//! and noface's own JPEG and PNG alone. Conforms to platform/contracts.zig `Books`.

/// Book formats besides EPUB.
pub const natives = .{};
/// Where a book's own cover is found, tried before its thumbnail.
pub const covers = .{};
/// Picture decoders besides noface's own JPEG and PNG.
pub const pictures = .{};
