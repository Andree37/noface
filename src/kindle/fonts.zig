//! The Kindle's typefaces: its own, in its system folder, each family's four files in
//! the order model/device.zig `typeface_names` names them; the reader's own, in the
//! fonts folder on the Kindle's drive (the one the Kindle itself reads sideloaded fonts
//! from); and its Chinese typeface, for characters the others haven't got. Data alone:
//! what is done with them is src/font_files.zig's. Conforms to platform/contracts.zig
//! `SystemFonts`.
const paths = @import("paths.zig");

const font_dir = paths.kindle_fonts ++ "/";

/// Each typeface's four files: regular, bold, italic and bold italic.
pub const faces: []const [4][:0]const u8 = &.{
    .{
        font_dir ++ "Amazon-Ember-Regular.ttf",
        font_dir ++ "Amazon-Ember-Bold.ttf",
        font_dir ++ "Amazon-Ember-RegularItalic.ttf",
        font_dir ++ "Amazon-Ember-BoldItalic.ttf",
    },
    .{
        font_dir ++ "Bookerly-Regular.ttf",
        font_dir ++ "Bookerly-Bold.ttf",
        font_dir ++ "Bookerly-Italic.ttf",
        font_dir ++ "Bookerly-BoldItalic.ttf",
    },
    .{
        font_dir ++ "Baskerville-Regular.ttf",
        font_dir ++ "Baskerville-Bold.ttf",
        font_dir ++ "Baskerville-Italic.ttf",
        font_dir ++ "Baskerville-BoldItalic.ttf",
    },
    .{
        font_dir ++ "AmazonEmberSerif_Rg.ttf",
        font_dir ++ "AmazonEmberSerif_Bd.ttf",
        font_dir ++ "AmazonEmberSerif_RgIt.ttf",
        font_dir ++ "AmazonEmberSerif_BdIt.ttf",
    },
};

/// The typeface a book is set in before the reader's settings choose one: Bookerly.
pub const book_face: u32 = 1;
/// The interface's typeface: Ember.
pub const ui_face: u32 = 0;
/// The Kindle's Chinese typeface: a serif, as the reading fonts mostly are.
pub const fallback: ?[:0]const u8 = paths.fallback_font;
/// Where the reader's own typefaces are.
pub const own_dir: ?[:0]const u8 = paths.own_fonts;
