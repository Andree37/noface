//! Shared by the app and the tools in tools/, which can't reach into src/ directly.

pub const own_paths = @import("sys/paths.zig");

// The device, whichever family the build is for (src/platform.zig).
const platform = @import("platform.zig");
/// Where noface, the reader's things and the books are.
pub const storage = platform.storage;
/// The device's own typefaces.
pub const system_fonts = platform.system_fonts;
/// What the status bar shows, as the device says it.
pub const status = platform.status;
/// How the device fetches from the web, and the longest one fetch may take.
pub const downloads = platform.downloads;
/// Whether the device is awake, and keeping it so.
pub const power = platform.power;
/// What the device family offers the screens: the quick panel's tiles among it.
pub const offers = platform.offers;
/// The device's own list of its books, read a row at a time.
pub const device_catalog = platform.catalog;
/// The device's own event sources: where its touch panel is.
pub const events = platform.events;

// Linux.
pub const calls = @import("sys/calls.zig");
pub const clock = @import("base/clock.zig");
pub const file = @import("sys/file.zig");
pub const os = @import("sys/os.zig");
pub const process = @import("sys/process.zig");

// Ours.
pub const book = @import("model/book.zig");
pub const note_rules = @import("model/notes.zig");
pub const catalog = @import("model/catalog.zig");
/// The books a library view shows, found as the library finds them.
pub const library_view = @import("library/view.zig");
pub const quick = @import("model/quick.zig");
pub const search = @import("model/search.zig");
pub const device = @import("model/device.zig");
/// The models noface knows, and those a release carries a zip for.
pub const models = @import("model/models.zig");
/// What a character is, by Unicode's tables: the only way to uucode.
pub const unicode = @import("text/unicode.zig");
pub const line_break = @import("text/line_break.zig");
pub const web_article = @import("web/article.zig");
pub const web_article_book = @import("web/article_book.zig");
pub const web_url = @import("web/url.zig");
pub const settings = @import("model/settings.zig");
/// The book catalogs followed, and the folder in documents their books are saved in.
pub const opds_catalogs = @import("opds_catalogs.zig");
/// When noface turns Wi-Fi off for reading, and how long Wi-Fi is given to connect.
pub const wifi_pause = @import("model/wifi_pause.zig");
pub const text = @import("layout/text.zig");
pub const cover = @import("gfx/image.zig");
pub const font = @import("gfx/font.zig");
pub const page = @import("gfx/page.zig");
pub const fb = @import("epd/fb.zig");
pub const pgm = @import("base/pgm.zig");
pub const line = @import("text/line.zig");
pub const decoder_memory = @import("gfx/decoder_memory.zig");
pub const memory = @import("base/memory.zig");
pub const arithmetic = @import("base/arithmetic.zig");
/// A path in a folder, joined the one way.
pub const path = @import("base/path.zig");
pub const card = @import("ui/card.zig");
pub const style = @import("ui/style.zig");
pub const covers = @import("ui/covers.zig");
pub const aa = @import("ui/aa.zig");
pub const fonts = @import("ui/fonts.zig");
pub const goto = @import("ui/goto.zig");
pub const keyboard = @import("ui/keyboard.zig");
pub const library = @import("ui/library.zig");
pub const menu = @import("ui/menu.zig");
pub const notes = @import("ui/notes.zig");
pub const search_sheet = @import("ui/search_sheet.zig");
pub const book_actions = @import("ui/book_actions.zig");
pub const toolbar = @import("ui/toolbar.zig");
/// Every control a script taps, by name, for the device tests (tools/e2e.zig).
pub const places = @import("screens/places.zig");
pub const placed = @import("screens/placed.zig");
/// The quick panel: its tiles over the library and a book, on this device family.
pub const quick_panel = @import("screens/panel.zig");
/// When noface has done all its touches asked, for the device tests to wait on.
pub const idle = @import("input/idle.zig");
pub const inputs = @import("sys/inputs.zig");
pub const dictionary = @import("model/dictionary.zig");
/// The reading journal's days and its file, for the tour's demo history (tools/tour/seed.zig).
pub const journal = @import("model/journal.zig");
pub const setup = @import("setup.zig");
pub const evdev = @import("sys/evdev.zig");
/// The test books, which the device tests' runner puts in its test folders.
pub const test_books = @import("testdata/books.zig");
/// Hyphenation's languages, told from a book's text as it opens.
pub const hyphen = @import("layout/hyphen.zig");
// PDF documents and their pages drawn, for the PDF benchmark (tools/pdf_bench.zig).
pub const pdf_document = @import("pdf/document.zig");
/// PDFs written for the tests, and for the fuzzer's regressions.
pub const pdf_test_files = @import("pdf/test_files.zig");
/// Type 1 font programs' cipher, for the PDFs the fuzzer makes (tools/fuzz/pdf_objects.zig).
pub const type1 = @import("gfx/type1.zig");
pub const pdf_format = @import("pdf/format.zig");
/// A PDF's title and author as the library reads them, for the fuzzer (tools/fuzz.zig).
pub const pdf_info = @import("pdf/info.zig");
/// CCITT fax data's rows, decoded straight for the fuzzer (tools/fuzz/ccitt.zig).
pub const pdf_ccitt = @import("pdf/ccitt.zig");
/// JBIG2 data's page, decoded straight for the fuzzer (tools/fuzz/jbig2.zig), in what a
/// page's drawing may take (`page_work`).
pub const pdf_jbig2 = @import("pdf/jbig2.zig");
pub const page_work = @import("render/page_work.zig");
pub const pdf_text = @import("pdf/text.zig");
/// CMaps and character collections, read from Adobe's by tools/cjk_tables.zig.
pub const pdf_cmap = @import("pdf/cmap.zig");
pub const pdf_cjk = @import("pdf/cjk.zig");
/// The faces PDF text is drawn in where its fonts are left out.
pub const pdf_stand_in = @import("render/stand_in.zig");
pub const pdf_text_font = @import("pdf/text_font.zig");
pub const pdf_render = @import("render/page.zig");
pub const pdf_matrix = @import("pdf/matrix.zig");
pub const pdf_crop = @import("render/crop.zig");
pub const pdf_fit = @import("render/fit.zig");
pub const pdf_cover = @import("render/cover.zig");
pub const book_picture = @import("render/book_picture.zig");
pub const svg = @import("render/svg.zig");
pub const svg_words = @import("render/svg_words.zig");
pub const svg_header = @import("gfx/svg_header.zig");
pub const page_ink = @import("model/page_ink.zig");
/// What a PDF was read to hold, saved beside its state, as the reader saves it.
pub const pdf_store = @import("screens/reader/fixed_store.zig");
pub const pdf_shown = @import("screens/reader/shown_store.zig");
/// A PDF's pages shown as the reader shows them, in the area it shows them in: for the
/// benchmark, the conformance tool and the fuzzer, which show pages the reader's way.
pub const pdf_view = @import("render/view.zig");
pub const pdf_place = @import("screens/reader/pdf_place.zig");
// The way a book is opened whatever its format, an EPUB's title and author as the
// library reads them, and gray pages written as PNG, for the conformance suites
// (tools/conformance.zig), which open public test files as the reader opens books.
pub const formats = @import("formats.zig");
pub const epub = @import("epub/epub.zig");
pub const epub_package = @import("epub/package.zig");
pub const png_write = @import("gfx/png_write.zig");
// The readers the fuzzers damage files for (tools/fuzz.zig), and the files they start from.
pub const jpeg = @import("gfx/jpeg.zig");
pub const decoded = @import("gfx/decoded.zig");
pub const jpx = @import("gfx/jpx.zig");
pub const work_budget = @import("gfx/work_budget.zig");
pub const png = @import("gfx/png.zig");
pub const webp = @import("gfx/webp.zig");
pub const rows = @import("gfx/rows.zig");
pub const workspace = @import("gfx/workspace.zig");
pub const zip = @import("epub/zip.zig");
pub const zip_write = @import("epub/zip_write.zig");
pub const inflate = @import("base/inflate.zig");
pub const record = @import("base/record.zig");
pub const fuzz_corpus = @import("testdata/fuzz.zig");
