//! The pretend reader's typefaces: three, named as the test fonts' files are, so the
//! typeface grid is laid out for a count no Kindle has. It has no Chinese typeface and
//! no folder for the reader's own. Conforms to platform/contracts.zig `SystemFonts`.
const font_dir = "/opt/pretend/fonts/";

/// Each typeface's four files: regular, bold, italic and bold italic, the regular's
/// standing in for a style a typeface hasn't got.
pub const faces: []const [4][:0]const u8 = &.{
    .{
        font_dir ++ "Go-Regular.ttf",
        font_dir ++ "Go-Bold.ttf",
        font_dir ++ "Go-Regular.ttf",
        font_dir ++ "Go-Bold.ttf",
    },
    .{
        font_dir ++ "GoCubic.otf",
        font_dir ++ "GoCubic.otf",
        font_dir ++ "GoCubic.otf",
        font_dir ++ "GoCubic.otf",
    },
    .{
        font_dir ++ "GoKernGpos.ttf",
        font_dir ++ "GoKernGpos.ttf",
        font_dir ++ "GoKernGpos.ttf",
        font_dir ++ "GoKernGpos.ttf",
    },
};

/// Books and the interface alike in Go.
pub const book_face: u32 = 0;
pub const ui_face: u32 = 0;
pub const fallback: ?[:0]const u8 = null;
pub const own_dir: ?[:0]const u8 = null;
