//! The test books, built in: read by the scenarios, and written by the device tests'
//! runner into the test folders it makes on the Kindle (tools/e2e.zig `all`), so both
//! play on the same books.
/// Three chapters of plain text, many pages long.
pub const scenario = @embedFile("scenario.epub");
/// A footnote's mark and a picture on its first page, then long paragraphs after.
pub const notes = @embedFile("notes.epub");
/// One short chapter, "A Short Novel" by Ann Writer: the book a test catalog gives, so
/// the library tells it from the scenario's own once it's saved.
pub const novel = @embedFile("novel.epub");
/// A PDF of three pages of text in a font it doesn't embed, a gray bar on each, titled
/// "Three Pages": made for the tests with pypdf.
pub const pages = @embedFile("pages.pdf");
/// A book's cover as a catalog shows it, a small gray PNG of a frame, a band and a disc,
/// 60 by 90: made for the tests.
pub const cover = @embedFile("cover.png");
/// A one-page PDF locked with AES-256: it opens with "user", or the author's "owner".
pub const locked = @embedFile("locked.pdf");
