//! The files each format's fuzzing starts from (tools/fuzz.zig) unless given a corpus
//! folder, each damaged from there: small
//! pictures of every kind the decoders read, archives of the kinds books come in, and
//! PDFs. A format's inputs that once broke a reader are kept with its fuzzing instead
//! (tools/fuzz/<format>_regressions.zig), made there.
//! The pictures in pictures/fuzz/ were made for this, of shapes and noise: named for
//! their size, then how they're kept: b (baseline) or p (progressive) with their chroma
//! sampling, gray, rgb, cmyk, Adobe's marker late, restarts every MCU (rst1) or in a
//! progressive file (prst), optimized tables (optrst), several scans (seq3), custom
//! progression (pcustom), and PNG's gray (L), palette (P), colour and colour with alpha;
//! and JPEG 2000 codestreams (.j2k) and JP2 files (.jp2) of gray, RGB and RGB with
//! alpha, reversible or lossy (with a region of interest), in tiles and precincts,
//! every code-block style at once (modes), packets with SOP and EPH, components
//! subsampled, and progression changes over tile-parts (poc); and WebP files: lossy
//! with the normal and the simple filter (simple), segments, alpha raw and coded, 4
//! token partitions (libvpx's), lossless with and without alpha, a colour table
//! (palette), and an animation whose first frame lies inside its canvas.

pub const jpegs = [_][]const u8{
    @embedFile("pictures/adobe_first.jpg"),
    @embedFile("pictures/adobe_late.jpg"),
    @embedFile("pictures/baseline420.jpg"),
    @embedFile("pictures/cmyk.jpg"),
    @embedFile("pictures/gray.jpg"),
    @embedFile("pictures/progressive_restarts.jpg"),
    @embedFile("pictures/progressive444_gray.jpg"),
    @embedFile("pictures/progressive444.jpg"),
    @embedFile("pictures/restarts444.jpg"),
    @embedFile("pictures/rgb_subsampled.jpg"),
    @embedFile("pictures/sequential444.jpg"),
    @embedFile("pictures/fuzz/s101x37_b2x2.jpg"),
    @embedFile("pictures/fuzz/s101x37_p4x2.jpg"),
    @embedFile("pictures/fuzz/s17x9_b1x1.jpg"),
    @embedFile("pictures/fuzz/s17x9_b1x2.jpg"),
    @embedFile("pictures/fuzz/s17x9_b1x4.jpg"),
    @embedFile("pictures/fuzz/s17x9_b2x1.jpg"),
    @embedFile("pictures/fuzz/s17x9_b2x2.jpg"),
    @embedFile("pictures/fuzz/s17x9_b4x1.jpg"),
    @embedFile("pictures/fuzz/s17x9_b4x2.jpg"),
    @embedFile("pictures/fuzz/s17x9_cmyk.jpg"),
    @embedFile("pictures/fuzz/s17x9_gray.jpg"),
    @embedFile("pictures/fuzz/s17x9_late_app14_prog.jpg"),
    @embedFile("pictures/fuzz/s17x9_late_app14.jpg"),
    @embedFile("pictures/fuzz/s17x9_optrst.jpg"),
    @embedFile("pictures/fuzz/s17x9_p1x1.jpg"),
    @embedFile("pictures/fuzz/s17x9_p1x2.jpg"),
    @embedFile("pictures/fuzz/s17x9_p1x4.jpg"),
    @embedFile("pictures/fuzz/s17x9_p2x1.jpg"),
    @embedFile("pictures/fuzz/s17x9_p2x2.jpg"),
    @embedFile("pictures/fuzz/s17x9_p4x1.jpg"),
    @embedFile("pictures/fuzz/s17x9_p4x2.jpg"),
    @embedFile("pictures/fuzz/s17x9_pcmyk.jpg"),
    @embedFile("pictures/fuzz/s17x9_pcustom.jpg"),
    @embedFile("pictures/fuzz/s17x9_pgray.jpg"),
    @embedFile("pictures/fuzz/s17x9_prgb.jpg"),
    @embedFile("pictures/fuzz/s17x9_prst.jpg"),
    @embedFile("pictures/fuzz/s17x9_q100.jpg"),
    @embedFile("pictures/fuzz/s17x9_rgb.jpg"),
    @embedFile("pictures/fuzz/s17x9_rst1.jpg"),
    @embedFile("pictures/fuzz/s17x9_seq3.jpg"),
    @embedFile("pictures/fuzz/s17x9_seqchroma.jpg"),
    @embedFile("pictures/fuzz/s33x65_late_app14_prog.jpg"),
    @embedFile("pictures/fuzz/s33x65_optrst.jpg"),
    @embedFile("pictures/fuzz/s33x65_p4x2.jpg"),
    @embedFile("pictures/fuzz/s33x65_pcustom.jpg"),
    @embedFile("pictures/fuzz/s33x65_prst.jpg"),
    @embedFile("pictures/fuzz/s33x65_seq3.jpg"),
};

pub const jpxs = [_][]const u8{
    @embedFile("pictures/fuzz/s17x9_gray.j2k"),
    @embedFile("pictures/fuzz/s17x9_gray_lossy.j2k"),
    @embedFile("pictures/fuzz/s33x65_modes.j2k"),
    @embedFile("pictures/fuzz/s33x65_poc.j2k"),
    @embedFile("pictures/fuzz/s33x65_rgb.j2k"),
    @embedFile("pictures/fuzz/s33x65_rgb_lossy.jp2"),
    @embedFile("pictures/fuzz/s33x65_sop_eph.j2k"),
    @embedFile("pictures/fuzz/s33x65_subsampled.j2k"),
    @embedFile("pictures/fuzz/s33x65_tiles_rpcl.j2k"),
    @embedFile("pictures/fuzz/s41x23_alpha.jp2"),
};

pub const pngs = [_][]const u8{
    @embedFile("pictures/gray_alpha16.png"),
    @embedFile("pictures/gray2_interlaced.png"),
    @embedFile("pictures/palette4_interlaced.png"),
    @embedFile("pictures/palette8_transparent.png"),
    @embedFile("pictures/rgb16.png"),
    @embedFile("pictures/rgba8_interlaced.png"),
    @embedFile("pictures/fuzz/s33x65_png.png"),
    @embedFile("pictures/fuzz/s33x65_pngL.png"),
    @embedFile("pictures/fuzz/s33x65_pngP.png"),
    @embedFile("pictures/fuzz/s33x65_pngRGBA.png"),
};

/// CCITT fax data and what it's decoded with: its row's width, and its `/K` (ISO
/// 32000-1, table 11): negative for G4, 0 for G3, positive for G3 2-D.
pub const Ccitt = struct { data: []const u8, columns: u16, k: i8 };

/// CCITT fax data libtiff wrote (pdf/testdata/ccitt/): pictures of noise, of runs past
/// 2560 in both colours, and of text, each as G4, G3 and G3 2-D, G3's with an EOL
/// before each row, filled to end on a byte or not.
pub const ccitts = ccitt_pictures("noise", 37) ++ ccitt_pictures("wide", 2700) ++
    ccitt_pictures("text", 155);

// Assertions: it lists files, each of which the compiler finds or fails on.
fn ccitt_pictures(comptime name: []const u8, comptime columns: u16) [5]Ccitt {
    const folder = "../pdf/testdata/ccitt/";
    return .{
        .{ .data = @embedFile(folder ++ name ++ ".g4"), .columns = columns, .k = -1 },
        .{ .data = @embedFile(folder ++ name ++ ".g3"), .columns = columns, .k = 0 },
        .{ .data = @embedFile(folder ++ name ++ ".g3fill"), .columns = columns, .k = 0 },
        .{ .data = @embedFile(folder ++ name ++ ".g32d"), .columns = columns, .k = 1 },
        .{ .data = @embedFile(folder ++ name ++ ".g32dfill"), .columns = columns, .k = 1 },
    };
}

pub const webps = [_][]const u8{
    @embedFile("pictures/fuzz/s120x90_segments.webp"),
    @embedFile("pictures/fuzz/s17x9_palette.webp"),
    @embedFile("pictures/fuzz/s23x13_palette.webp"),
    @embedFile("pictures/fuzz/s33x29_alpha_raw.webp"),
    @embedFile("pictures/fuzz/s33x29_alpha.webp"),
    @embedFile("pictures/fuzz/s33x29_lossless_alpha.webp"),
    @embedFile("pictures/fuzz/s33x65_lossless.webp"),
    @embedFile("pictures/fuzz/s33x65_lossy.webp"),
    @embedFile("pictures/fuzz/s33x65_simple.webp"),
    @embedFile("pictures/fuzz/s37x65_animation.webp"),
    @embedFile("pictures/fuzz/s48x40_partitions.webp"),
};

/// JBIG2 data as a PDF's picture holds it (ISO 32000-1, 7.4.7): its `/JBIG2Globals`
/// stream's segments, and its own.
pub const Jbig2 = struct { globals: []const u8, data: []const u8 };

/// The codings jbig2enc made of a page of made-up block glyphs (pdf/testdata/jbig2/): a
/// generic region, the same with typical prediction, and a symbol dictionary in the
/// globals with a text region of its symbols.
pub const jbig2s = [_]Jbig2{
    .{ .globals = "", .data = @embedFile("../pdf/testdata/jbig2/blocks.generic") },
    .{ .globals = "", .data = @embedFile("../pdf/testdata/jbig2/blocks.tpgd") },
    .{
        .globals = @embedFile("../pdf/testdata/jbig2/blocks.symbols"),
        .data = @embedFile("../pdf/testdata/jbig2/blocks.text"),
    },
};

/// ITU-T T.88 H.1's datastream, a file of a global symbol dictionary and three pages
/// using most of what JBIG2 codes (Huffman and MMR, arithmetic, refinement and
/// aggregation, halftones), which the fuzzer takes apart into its pages' streams.
pub const jbig2_datastream = @embedFile("../pdf/testdata/jbig2/t88_h1.jb2");

/// Zip archives: EPUBs, a plain zip, and one as Go's archive/zip writes it (its sizes
/// after each file's data, and each deflated file ending in an empty block).
pub const archives = [_][]const u8{
    @embedFile("scenario.epub"),
    @embedFile("notes.epub"),
    @embedFile("../epub/testdata/sample.epub"),
    @embedFile("../epub/testdata/sample.zip"),
    @embedFile("../epub/testdata/go_written.zip"),
};

/// An archive as Go's archive/zip writes one, which noface once turned down.
pub const go_written = @embedFile("../epub/testdata/go_written.zip");

/// PDFs: a few pages of text in a font it doesn't embed, and one locked with AES-256.
pub const pdfs = [_][]const u8{
    @embedFile("pages.pdf"),
    @embedFile("locked.pdf"),
};

/// SVG pictures, noface's own (svg/): every shape and path command, strokes, styles
/// and their sheet; gradients, clips, groups, `use` of itself, symbols and viewports;
/// text and pictures, the one these name (`svg_part`) given them as a book would; and
/// patterns, in each other and in themselves.
pub const svgs = [_][]const u8{
    @embedFile("svg/shapes.svg"),
    @embedFile("svg/paint.svg"),
    @embedFile("svg/text.svg"),
    @embedFile("svg/patterns.svg"),
};

/// The picture the SVGs name, `p.png`.
pub const svg_part = @embedFile("pictures/fuzz/s33x65_pngL.png");

/// The EPUBs alone, for reading as books: one of them SVGs, its cover and a page in the
/// spine, one named by `img` and one written into a chapter, each naming a picture.
pub const epubs = [_][]const u8{
    @embedFile("scenario.epub"),
    @embedFile("notes.epub"),
    @embedFile("../epub/testdata/sample.epub"),
    @embedFile("svg/pictures.epub"),
};
