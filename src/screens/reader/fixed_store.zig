//! What a book laid out by its file (a PDF) was read to hold, saved beside its state so
//! opening it again skips reading every page's text and measuring its pages: each
//! page's text (its paragraph), where that text lays out ink (what the book's box is
//! found from), and each page as measured for its crop, once it has been.
//!
//! All of it depends on the file, on the screen (pages are measured at a quarter of
//! it) and on the code that reads and measures pages. The file starts with the head
//! every saved file does (base/saved_file.zig): its version, the code's part, and its
//! key, the file's print and the screen's size; a saved file of another version or key
//! is never read, and is written over. `version` is raised by hand when reading or
//! measuring finds anything else, or the file is written otherwise: the test
//! "what the test PDFs are read to hold is what saved files were made by" fails until
//! it is. The file is read with read(), never mapped: one renamed over on the user drive
//! while mapped faults the program on its next read of the mapping.
//!
//! Pages are measured in the fonts the PDF embeds, and in noface's stand-in faces for
//! those it can't draw (render/stand_in.zig). Most PDFs never need them, so they
//! aren't in the key: the file says whether a page measured in them may have been,
//! and which faces those were (`stand_in_print`). One measured in other faces than
//! today's (a later noface's) reads as nothing saved, and is measured again.
//!
//! A page whose measure ran out of memory is saved as not measured: running out
//! depends on what else its memory held then (fonts read in it once the kept ones
//! fill), not on the page, so it's measured again next time.
//!
//! A book opened with a password is never saved: its text would lie on the drive
//! unlocked.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.fixed_store);
const text_draw = @import("../../render/text_draw.zig");
const painter_mod = @import("../../render/painter.zig");
const digest = @import("../../base/digest.zig");
const book_model = @import("../../model/book.zig");
const page_ink = @import("../../model/page_ink.zig");
const crop = @import("../../render/crop.zig");
const Kept = @import("../../render/picture_kept.zig").Kept;
const file = @import("../../sys/file.zig");
const state = @import("../../sys/state.zig");
const calls = @import("../../sys/calls.zig");
const test_paths = @import("../../sys/test_paths.zig");
const memory = @import("../../base/memory.zig");
const pdf_format = @import("../../pdf/format.zig");
const pdf_document = @import("../../pdf/document.zig");
const truetype = @import("../../gfx/truetype.zig");
const stand_in_faces = @import("../../render/stand_in.zig");
const formats = @import("../../formats.zig");
const saved_file = @import("../../base/saved_file.zig");
const workspace = @import("../../gfx/workspace.zig");

/// Raised by hand when reading a PDF's text or its ink (pdf/text.zig, pdf/text_ink.zig,
/// model/page_ink.zig) or measuring its pages (render/) finds anything else, so saved
/// files are read again; `made_by_print` says when.
/// 1: the first. 2: pages measured with text's contrast (render/painter.zig `text_ink`),
/// its faint edges no longer ink; the test PDFs' print the same, their text solid.
/// 3: letters drawn once and painted again at the nearest quarter pixel
/// (render/letters.zig), their edges an eighth of a pixel off at most; the test PDFs'
/// print the same, their letters set on whole pixels.
/// 4: dashed lines drawn with their dashes (render/page.zig `stroke_of`), which before
/// were read from memory already let go of, mostly not drawn at all; the test PDFs'
/// print the same, as they have none.
/// 5: the header says whether pages were measured in the stand-in face, and which face,
/// so a PDF's measures in one book face aren't kept in a wider one; every PDF read and
/// measured once again. The test PDFs' print moves with the header alone.
/// 6: light gray text keeps its own gray (render/painter.zig `text_gray`) where the
/// contrast took it to white, so pages set in it measure their text; the test PDFs'
/// print the same, their text black.
/// 7: the file starts with the head every saved file does, the version in it, its key
/// the book's print (formats.zig `print`) and the screen; and a PDF's composite fonts
/// are split by their own CMaps, its Flate streams read to their end, its streams undone
/// by their own crypt filters and its wrong table entries found where the file has them
/// (pdf/), so such a book's text and measures can differ: every PDF read and measured
/// once again. The test PDFs' print moves with the header alone.
/// 8: a closed path joined at its start, where it was left unjoined when its last point
/// repeated its first (render/path.zig), so a stroked frame's or arrowhead's corner can
/// ink a pixel more, and a page's ink measure with it; every PDF measured once again.
/// The test PDFs' print moves with the header alone.
/// 9: the header written as a struct (`Header`), the face's print before whether it was
/// used, padded with zeros to a whole 8 bytes, where 8 packed it; every PDF read and
/// measured once again. Raised, not folded into 8, which never shipped either (0.5.0
/// wrote 5): a file 8 wrote reads as another version's, never misread. The test PDFs'
/// print moves with the header alone.
/// 10: a PDF's CMYK JPEGs read as stored, not taken as inverted, dashes turning corners
/// and following curves, subpaths of no length drawn as the spec says (render/), so a
/// page's ink measure can differ; every PDF measured once again. The test PDFs' print
/// moves with the header alone, as they have none of these.
/// 11: a PDF's colours made gray by a picture's weights (gfx/decoded.zig
/// `luma_weights`, 77, 150 and 29 out of 256) where they were 0.3, 0.59 and 0.11, so a
/// coloured page's grays move by a level at most, and its ink measure can with them;
/// every PDF measured once again. The test PDFs' print moves with the header alone, as
/// they're black on white.
/// 12: a PDF's CMYK made gray by inks that multiply, its colours and its pictures'
/// samples as its JPEGs' (gfx/decoded.zig `cmyk_gray`), where they added them; and an
/// RGB colour's gray its fraction dropped (`luma`), as a JPEG's was, where it was
/// rounded; so a page in colour can measure its ink otherwise. Raised, not
/// folded into 11, which never shipped either (0.5.0 wrote 5): a file 11 wrote reads
/// as another version's, never misread. The test PDFs' print moves with the header
/// alone, as they're black on white.
/// 13: a PDF's pictures drawn under their own soft or image masks, a damaged page tree
/// read for every page it reaches, a content stream read on past what it can't read
/// (each operator its last operands), a damaged Flate stream's last bytes kept, a page's
/// resources put over its ancestors' kind by kind, TIFF predictors at every depth, an
/// inline picture after a CR LF, and a wrong table's missing objects found (pdf/,
/// render/picture.zig); a PDF font's codes found by its encoding's glyph names (bare CFF
/// and TrueType fonts, render/glyphs.zig), a CFF font's em by its matrix and its
/// accented glyphs drawn, a composite font naming an identity `ToUnicode` read as UTF-16
/// text (pdf/text_font.zig), and fonts a PDF leaves out drawn in noface's own stand-in
/// faces (render/stand_in.zig), not the reader's book face; a Type 3 font's glyphs drawn
/// by their descriptions (pdf/walk.zig), its widths read in its glyph space, a code a
/// simple font's widths don't cover as wide as its `/MissingWidth`, an unfiltered inline
/// picture as long as its dictionary says; shadings and shading patterns drawn,
/// separation, DeviceN and Lab colours made gray through their own functions
/// (render/shading.zig, render/color.zig), and a form clipped to its box (pdf/walk.zig);
/// text a composite font sets down placed and read down (pdf/text_state.zig,
/// pdf/text.zig); optional content the document doesn't show neither drawn nor read
/// (pdf/optional.zig); a picture or stencil drawn smaller than its samples each pixel
/// their mean (render/picture.zig); tiling patterns drawn by their cells, not a flat
/// gray (render/tile.zig); a Type 1 font's glyphs drawn from its own program
/// (gfx/type1.zig), not a stand-in face; soft masks, blend modes and transparency groups
/// drawn as transparency asks (render/transparency.zig); JPEG 2000 pictures (JPXDecode)
/// decoded and drawn (gfx/jpx.zig), and CCITT fax pictures (CCITTFaxDecode) and JBIG2
/// pictures (JBIG2Decode), a scan's, decoded and drawn (pdf/ccitt.zig, pdf/jbig2.zig),
/// not passed over; a composite font's codes split by the predefined CJK CMap it names
/// and its text, without a `ToUnicode` map, read through its collection's characters
/// (pdf/cjk_tables.zig), and a font of CJK text it leaves out drawn in the CJK face
/// (render/stand_in.zig), whose file the face's print (`stand_in_print`) says whether
/// pages were measured with: so a book's pages, their text and their ink measures can
/// differ; every PDF read and measured once again. The test PDFs' print moves with the
/// header alone, as they have none of these.
/// 14: every curve cut into lines within the device's flatness tolerance
/// (gfx/flatten.zig), where a page's paths and glyphs were cut by their length; and a
/// picture's pixels each the box mean of the samples under it, each sample by the share
/// of it covered and rounded to the nearest gray (gfx/box_mean.zig), where whole
/// samples were averaged and a picture drawn larger took the one under each centre: so
/// a page's curves, letters and pictures ink their pixels otherwise, and its ink measure
/// with them; every PDF measured once again. Both changes in one version, as neither
/// shipped. The test PDFs' print moves with the header alone.
/// Also in 14, as none of it shipped either: a `ToUnicode` map written with `cidrange`
/// and `cidchar` read as codes to characters (pdf/text_font.zig `read_cmap`), and a
/// font called fixed-pitch whose widths differ drawn in a proportional stand-in face
/// (render/stand_in.zig `choose`): so such a book's text, and its ink measures, differ.
/// And a ZapfDingbats font's codes read by its own encoding and glyph names
/// (pdf/encodings.zig `zapf_dingbats`), and drawn in the symbols face, whose file the
/// faces' print says whether pages were measured with. And text in a stroking mode
/// stroked, its outline alone where it isn't filled (render/text_draw.zig), where it
/// was filled: so such a page's ink, and its measure, differ. And a `W` no painting
/// follows in a form clipping nothing after it (pdf/walk.zig), so such a page inks what
/// it hid. And a line stroked through a transform that stretches one way more than
/// another as wide as it makes it each way (render/path.zig `through`), so such a
/// page's lines ink otherwise. And an object in an object stream found where the
/// stream's header numbers it (pdf/document.zig `position_of`), so a file whose table
/// wraps its index reads its own objects. And a standard font's non-breaking space and
/// soft hyphen as wide as its space and hyphen (pdf/text_font.zig `typeset_as`), so
/// such text is set narrower. And a graphics state's `/Font` set as `Tf` sets one
/// (pdf/walk.zig), so such text is read and set in its own font. And a picture's colour
/// key leaving its samples out (render/picture.zig `key_gray`), so such a page inks
/// less. And a font giving no widths, or too few, as wide as the standard font of its
/// kind (pdf/text_font.zig `own_widths`), where each code was half an em, so such text
/// is read and set otherwise. And a Flate picture charged the page's time its own
/// inflater takes (render/picture.zig `inflated_byte_work`), less than the standard
/// library's took, so a page that ran out of time before its last pictures draws them,
/// and inks more. And, from the review before it shipped, a ToUnicode map's CID ranges
/// turned against one budget for the whole map (pdf/text_font.zig `put_cid_ranges`), so
/// a map of ranges past any character reads fewer codes; and curves cut and filter
/// chains charged to the page's time (render/path.zig, pdf/document.zig), so a page of
/// them inks less once its time is spent.
/// 15: an encrypted file's object of more side-by-side values than objects nest deep
/// decrypted (pdf/document.zig `decrypt_strings`), and an AES string that isn't whole
/// blocks losing only its tail (pdf/crypt.zig `aes_cbc`), so such a file's fonts'
/// widths and its text read where they were lost. And a damaged file whose trailer is
/// its cross-reference stream's dictionary keeping its `/Encrypt` (pdf/xref.zig
/// `recover`), so its saved text is its text decrypted, where it was the encrypted
/// bytes. Also in 15, as it didn't ship either: a page's content walk charged to the
/// page's time (pdf/walk.zig `turn_work`, `byte_work`), its text read within as much
/// (pdf/text.zig `text_work_max`) and its measure's drawing within the page's budget,
/// so a page of more operators than its time pays for saves the text, and the ink
/// measure, of what's read by then. The test PDFs' print moves with the header alone.
/// 16: a code an embedded font has no glyph for drawing the font's own `.notdef`, and
/// MacRomanEncoding's currency sign read and drawn as itself, not as a Mac map's euro
/// (render/glyphs.zig, pdf/encodings.zig), so such a page's text and ink differ. And each
/// kind of drawing and reading charged the time it takes on the device
/// (gfx/work_budget.zig), so a page that ran out of time before its last pictures inks
/// more, and one that ran on past it inks less. A page of many tiling patterns of a size
/// painted in each, not in the pattern gray (render/tile.zig). Text in Wingdings and
/// Webdings read as their own signs (pdf/encodings.zig), and drawn as them where the file
/// doesn't carry the font; and what blends on bare paper laid as itself
/// (render/transparency.zig `paper_told`), so such a page's ink differs. The test PDFs'
/// print moves with the header alone.
const version: u32 = 16;

/// A saved file's kind and version, keyed by `key`.
const file_format: saved_file.Format = .{ .magic = "NFFX".*, .version = version };

/// The print of what the test PDFs are read and measured to hold (`print_of`) by the code
/// that made `version`'s files. Recorded by hand with `version`, raised with it.
const made_by_print: u64 = 0xbb39d93f157001f4;

/// Where a book's saved file is, the key it's saved under, the stand-in faces its
/// pages are measured in today (`stand_in_print`), how many of its pages the file on
/// the drive holds measured (null while there's none for this key), and whether any of
/// those may have been measured in those faces.
pub const Store = struct {
    path: [:0]const u8,
    key: u64,
    faces_print: u64,
    measured: ?u32 = null,
    stand_in: bool = false,
};

/// What a saved file holds: the book as its format's parse makes it, each page as
/// measured (null where it wasn't), and whether any page may have been measured in the
/// stand-in face, the one the file was read for.
pub const Saved = struct {
    book: book_model.Book,
    measured: []const ?crop.Measured,
    stand_in: bool,
};

/// The store for the book printed `print` (formats.zig `print`), kept as
/// `state_path`'s, its path in `alloc`, its pages measured in the stand-in faces
/// `faces` for fonts noface can't draw: null for one opened with a password, never
/// saved.
pub fn store_at(
    alloc: std.mem.Allocator,
    state_path: []const u8,
    print: u64,
    screen: Screen,
    password: []const u8,
    faces: *const stand_in_faces.Faces,
) !?Store {
    assert(state_path.len > 0);
    assert(screen.width > 0);
    if (password.len > 0) return null;
    var buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try state.sibling(&buffer, state_path, .fixed);
    return .{
        .path = try alloc.dupeSentinel(u8, path, 0),
        .key = key(print, screen),
        .faces_print = stand_in_print(faces),
    };
}

/// Which stand-in faces pages are measured in (render/stand_in.zig), as one number:
/// each face's print (`face_print`) in turn, the CJK face's and the symbols face's
/// last, or none without its file, so a face changed in a later noface, or its file
/// found or lost, changes it, and pages measured in the old ones are measured again.
fn stand_in_print(faces: *const stand_in_faces.Faces) u64 {
    var print: u64 = 0;
    for (stand_in_faces.faces) |family| {
        for (family) |face| print = digest.of_numbers(print, &.{face_print(face)});
    }
    const cjk_print = if (faces.cjk) |cjk_face| face_print(cjk_face) else 0;
    const symbols_print = if (faces.symbols) |symbols_face| face_print(symbols_face) else 0;
    print = digest.of_numbers(print, &.{ cjk_print, symbols_print });
    assert(stand_in_faces.faces.len > 0);
    return print;
}

/// Which face `face` is, as one number: its file's size, where the face starts in it,
/// and its ends (formats.zig `ends_print`). A font file's start holds its table
/// directory, each table's checksum in it, so another face, or the same one changed,
/// almost always reads another there, without reading all of it (a face for every
/// script runs to megabytes) at every open.
fn face_print(face: truetype.Info) u64 {
    assert(face.data.len > 0);
    assert(face.start < face.data.len);
    return digest.of_numbers(0, &.{ face.data.len, face.start, formats.ends_print(face.data) });
}

/// The screen pages are measured for: its whole width and height in pixels.
pub const Screen = struct { width: u32, height: u32 };

/// Everything what's saved depends on but the code (`version`): the book, by its
/// print (formats.zig `print`), as its page breaks are kept, and the screen.
pub fn key(print: u64, screen: Screen) u64 {
    assert(screen.width > 0);
    assert(screen.height > 0);
    return digest.of_numbers(0, &.{ print, screen.width, screen.height });
}

/// What's saved under `s`'s key, read whole into `alloc`, which keeps it: the pages'
/// text points into it. Null when there's nothing saved for the key, it's damaged, or
/// its pages were measured in another stand-in face than `s`'s.
pub fn load(store: *Store, alloc: std.mem.Allocator, pages: u32) ?Saved {
    assert(store.path.len > 0);
    assert(store.measured == null); // Read once, as the book opens
    assert(pages > 0);
    const data = file.read_whole(alloc, store.path) catch |err| {
        log.info("pdf saved: none read: {s}", .{@errorName(err)});
        return null;
    };
    const want: Want = .{ .key = store.key, .faces_print = store.faces_print, .pages = pages };
    const saved = decode(alloc, data, want) orelse {
        // Why, as far as the head tells: another version's, another book's or screen's,
        // or its records (another face, or damaged)
        const why = if (file_format.holds(data, want.key)) "its records" else "its head";
        log.info("pdf saved: not read, by {s}", .{why});
        alloc.free(data);
        return null;
    };
    store.measured = measured_count(saved.measured);
    store.stand_in = saved.stand_in;
    return saved;
}

/// Saves the book's pages' text `paragraphs`, their ink `ink` and `measured`, when the
/// file on the drive holds less than they do: none yet, or fewer pages measured.
/// `stand_in` says whether the fonts they were measured in drew any in the stand-in
/// face (render/text_draw.zig Fonts `stand_in_drawn`). Its records made in `alloc`, let
/// go of after.
/// Not saved only costs reading the book again next time.
pub fn save(
    store: *Store,
    alloc: std.mem.Allocator,
    paragraphs: []const book_model.Paragraph,
    ink: []const ?page_ink.Shape,
    measured: []const ?crop.Measured,
    stand_in: bool,
) void {
    assert(paragraphs.len == ink.len);
    assert(paragraphs.len == measured.len);
    const count = measured_count(measured);
    if (store.measured) |held| if (count <= held) return;
    // Pages read as saved in it keep depending on it, whatever this opening drew
    const face: Face = .{ .used = store.stand_in or stand_in, .print = store.faces_print };
    const parts = records(alloc, store.key, face, paragraphs, ink, measured) catch |err| {
        log.info("pdf saved: not made: {s}", .{@errorName(err)});
        return;
    };
    const head = parts[0]; // The only part made here, the rest the book's own
    defer alloc.free(head);
    defer alloc.free(parts);
    if (!file.write_parts(store.path, parts)) {
        log.info("pdf saved: not written", .{});
        return;
    }
    log.info("pdf saved: {d} pages, {d} measured", .{ paragraphs.len, count });
    store.measured = count;
    store.stand_in = face.used;
}

/// A saved file's parts, in `alloc`: its head (`encode_head`), then each page's text,
/// the book's own.
fn records(
    alloc: std.mem.Allocator,
    book_key: u64,
    face: Face,
    paragraphs: []const book_model.Paragraph,
    ink: []const ?page_ink.Shape,
    measured: []const ?crop.Measured,
) ![][]const u8 {
    assert(paragraphs.len == ink.len);
    const head = try encode_head(alloc, book_key, face, paragraphs, ink, measured);
    errdefer alloc.free(head);
    const parts = try alloc.alloc([]const u8, paragraphs.len + 1);
    parts[0] = head;
    for (parts[1..], paragraphs) |*part, paragraph| part.* = paragraph.text;
    assert(parts.len == paragraphs.len + 1);
    return parts;
}

/// What a saved file says of the stand-in face: whether any page may have been measured
/// in it, and which face it was (`face_print`), read only when one was.
const Face = struct { used: bool, print: u64 };

/// The pages of `measured` a saved file holds measured: those whose measure found
/// something, not those that ran out of memory.
fn measured_count(measured: []const ?crop.Measured) u32 {
    var count: u32 = 0;
    for (measured) |page| count += @intFromBool(page != null and page.? != .failed);
    assert(count <= measured.len);
    return count;
}

/// A file's start: the head (`file_format`'s, keyed by `key`), the page count, the
/// text's bytes, the stand-in face's print and whether it was used; each page's record
/// follows, then every page's text, one after another.
const Header = extern struct {
    head: saved_file.Head,
    page_count: u32,
    text_bytes: u32,
    faces_print: u64,
    stand_in: u8, // 1 when used, else 0
    /// Zeros, written so: the header a whole 8 bytes, never bytes left as memory had
    /// them.
    padding: [7]u8 = @splat(0),
};
const header_len = @sizeOf(Header);
/// A page's record: its text's length, its ink as its text lays it out, its measure.
const record_len = measure_at + slot_len;
/// Where a record's ink slot and measure slot start, past its text's length (a u32).
const ink_at = 4;
const measure_at = ink_at + slot_len;
/// A shape's slot: what it holds (`Held`), which bands it has, then its 16 numbers.
const slot_len = floats_at + shape_floats * 4;
/// Where a slot's numbers start, past what it holds and its bands, a byte each; each
/// number an f32's 4 bytes.
const floats_at = 2;
/// A shape's numbers: its middle, its head's box and rest, its foot's, its column.
const shape_floats = 4 + 5 + 5 + 2;

/// What a shape's slot holds: for a page's ink, a shape or none; for its measure, none
/// taken yet (or one that ran out of memory) or what it found.
const Held = enum(u8) { none, ink, blank };

/// The bits of a slot's second byte saying which bands its shape has.
const head_bit: u8 = 1 << 0;
const foot_bit: u8 = 1 << 1;

comptime {
    // Written as it lies in memory: every byte a field's, none the compiler's padding,
    // between the fields or after them
    assert(std.meta.hasUniqueRepresentation(Header));
    assert(@offsetOf(Header, "padding") + @sizeOf(@FieldType(Header, "padding")) == header_len);
    // A record's offsets are written out from these
    assert(record_len == 136);
}

/// The file's start, before the pages' text: the header and each page's record.
fn encode_head(
    alloc: std.mem.Allocator,
    book_key: u64,
    face: Face,
    paragraphs: []const book_model.Paragraph,
    ink: []const ?page_ink.Shape,
    measured: []const ?crop.Measured,
) ![]u8 {
    assert(paragraphs.len > 0);
    assert(paragraphs.len == ink.len);
    assert(ink.len == measured.len);
    const out = try alloc.alloc(u8, header_len + paragraphs.len * record_len);
    var text_bytes: u64 = 0;
    for (paragraphs) |paragraph| text_bytes += paragraph.text.len;
    // Lengths are u32: a book's text fits its memory budget, far below that
    assert(text_bytes <= std.math.maxInt(u32));
    const header: Header = .{
        .head = file_format.head(book_key),
        .page_count = @intCast(paragraphs.len),
        .text_bytes = @intCast(text_bytes),
        .faces_print = face.print,
        .stand_in = @intFromBool(face.used),
    };
    @memcpy(out[0..header_len], std.mem.asBytes(&header));
    for (paragraphs, ink, measured, 0..) |paragraph, shape, page_measured, i| {
        const record = out[header_len + i * record_len ..][0..record_len];
        std.mem.writeInt(u32, record[0..4], @intCast(paragraph.text.len), .little);
        const ink_held: Held = if (shape != null) .ink else .none;
        put_slot(record[ink_at..][0..slot_len], ink_held, shape);
        const measured_held: Held = if (page_measured) |found| switch (found) {
            .ink => .ink,
            .blank => .blank,
            .failed => .none, // Ran out of memory, not the page's own: measured again
        } else .none;
        const measured_shape: ?page_ink.Shape = if (page_measured) |found| switch (found) {
            .ink => |found_shape| found_shape,
            .blank, .failed => null,
        } else null;
        put_slot(record[measure_at..][0..slot_len], measured_held, measured_shape);
    }
    return out;
}

fn put_slot(slot: *[slot_len]u8, held: Held, shape: ?page_ink.Shape) void {
    assert((held == .ink) == (shape != null));
    @memset(slot, 0); // A band or shape not there: zeros, never read back
    slot[0] = @backingInt(held);
    const given = shape orelse return;
    assert(given.well_made()); // As it's read back, or it would be refused
    slot[1] = (if (given.head != null) head_bit else 0) | (if (given.foot != null) foot_bit else 0);
    const none: page_ink.Band = .{ .box = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }, .rest = 0 };
    const head = given.head orelse none;
    const foot = given.foot orelse none;
    const floats = [shape_floats]f32{
        given.middle.x0, given.middle.y0, given.middle.x1, given.middle.y1,
        head.box.x0,     head.box.y0,     head.box.x1,     head.box.y1,
        head.rest,       foot.box.x0,     foot.box.y0,     foot.box.x1,
        foot.box.y1,     foot.rest,       given.column[0], given.column[1],
    };
    for (floats, 0..) |float, i| {
        std.mem.writeInt(u32, slot[floats_at + i * 4 ..][0..4], @bitCast(float), .little);
    }
}

/// What a saved file must be to be read: of the file and screen keyed `key`, measured
/// in the stand-in face printed `face`, and of the file's own count of `pages`.
pub const Want = struct { key: u64, faces_print: u64, pages: u32 };

/// Reads a saved file, `data`, kept in `alloc`, which the pages' text points into. It
/// comes from the drive, so anything off reads as nothing saved: another key, pages
/// measured in another stand-in face than `want.faces_print` prints, another count of pages
/// than the file has (its key looks at the file's print, not at how its pages are
/// found), a length that doesn't add up, a slot holding what no slot holds, or a shape
/// not as page_ink makes them. Its count is read before anything is made, so a file of
/// another leaves nothing in `alloc` but `data`.
// Assertions: it reads a file from the drive, outside data.
pub fn decode(alloc: std.mem.Allocator, data: []const u8, want: Want) ?Saved {
    if (data.len < header_len) return null;
    if (!file_format.holds(data, want.key)) return null;
    const header = std.mem.bytesToValue(Header, data[0..header_len]);
    const count = header.page_count;
    const text_bytes = header.text_bytes;
    if (count == 0) return null;
    if (count != want.pages) return null;
    if (header.stand_in > 1) return null; // Used or not, nothing else
    if (!std.mem.allEqual(u8, &header.padding, 0)) return null; // Never written so
    const stand_in = header.stand_in == 1;
    if (stand_in and header.faces_print != want.faces_print) return null;
    if (data.len != header_len + @as(u64, count) * record_len + text_bytes) return null;
    const paragraphs = alloc.alloc(book_model.Paragraph, count) catch return null;
    const ink = alloc.alloc(?page_ink.Shape, count) catch {
        alloc.free(paragraphs);
        return null;
    };
    const measured = alloc.alloc(?crop.Measured, count) catch {
        alloc.free(ink);
        alloc.free(paragraphs);
        return null;
    };
    if (!decode_pages(data, paragraphs, ink, measured)) {
        // Let go of in turn, last first, as a region of the book's memory takes them back
        alloc.free(measured);
        alloc.free(ink);
        alloc.free(paragraphs);
        return null;
    }
    const book = book_model.fixed(paragraphs, ink);
    return .{ .book = book, .measured = measured, .stand_in = stand_in };
}

/// Each page's record and text read from `data`, whose header says there are as many
/// as `paragraphs` holds: false for anything off.
// Assertions: it reads a file from the drive, outside data.
fn decode_pages(
    data: []const u8,
    paragraphs: []book_model.Paragraph,
    ink: []?page_ink.Shape,
    measured: []?crop.Measured,
) bool {
    var at: u64 = header_len + @as(u64, paragraphs.len) * record_len;
    for (paragraphs, ink, measured, 0..) |*paragraph, *shape, *page_measured, i| {
        const record = data[header_len + i * record_len ..][0..record_len];
        const len = std.mem.readInt(u32, record[0..4], .little);
        if (at + len > data.len) return false;
        paragraph.* = .{ .text = data[@intCast(at)..][0..len] };
        at += len;
        const ink_slot = read_slot(record[ink_at..][0..slot_len]) orelse return false;
        shape.* = switch (ink_slot.held) {
            .none => null,
            .ink => ink_slot.shape,
            .blank => return false, // A page's text lays out ink or none
        };
        const measured_slot = read_slot(record[measure_at..][0..slot_len]) orelse return false;
        page_measured.* = switch (measured_slot.held) {
            .none => null,
            .ink => .{ .ink = measured_slot.shape.? },
            .blank => .blank,
        };
    }
    return at == data.len;
}

const Slot = struct { held: Held, shape: ?page_ink.Shape };

/// A shape's slot as read: null when it holds what no slot holds.
// Assertions: it reads a file from the drive, outside data.
fn read_slot(slot: *const [slot_len]u8) ?Slot {
    const held = std.enums.fromInt(Held, slot[0]) orelse return null;
    if (held != .ink) return .{ .held = held, .shape = null };
    const bands = slot[1];
    if (bands & ~(head_bit | foot_bit) != 0) return null;
    var floats: [shape_floats]f32 = undefined;
    for (&floats, 0..) |*float, i| {
        float.* = @bitCast(std.mem.readInt(u32, slot[floats_at + i * 4 ..][0..4], .little));
    }
    const head: page_ink.Band = .{
        .box = .{ .x0 = floats[4], .y0 = floats[5], .x1 = floats[6], .y1 = floats[7] },
        .rest = floats[8],
    };
    const foot: page_ink.Band = .{
        .box = .{ .x0 = floats[9], .y0 = floats[10], .x1 = floats[11], .y1 = floats[12] },
        .rest = floats[13],
    };
    const shape: page_ink.Shape = .{
        .middle = .{ .x0 = floats[0], .y0 = floats[1], .x1 = floats[2], .y1 = floats[3] },
        .head = if (bands & head_bit != 0) head else null,
        .foot = if (bands & foot_bit != 0) foot else null,
        .column = .{ floats[14], floats[15] },
    };
    if (!shape.well_made()) return null;
    return .{ .held = held, .shape = shape };
}

/// The PDFs the tests read, whose print stands for what reading and measuring find.
const test_pdfs = [_][]const u8{
    @embedFile("../../pdf/testdata/plain.pdf"),
    @embedFile("../../testdata/pages.pdf"),
};

/// The size the print's pages are measured at: a quarter of a screen, as the reader
/// measures them, of no device in particular, so every layout's tests agree.
const print_measure: Screen = .{ .width = 300, .height = 400 };

/// A PDF read as the reader reads it and each of its pages measured, into `alloc`.
fn read_as_reader(alloc: std.mem.Allocator, data: []const u8) !Saved {
    assert(data.len > 0);
    var region = try memory.Region.reserve("fixed store test", .bump, 4 << 20);
    defer region.release();
    const book = try pdf_format.parse(alloc, &region, data);
    var doc = try pdf_document.Document.open(alloc, data, "");
    const measure = print_measure;
    var shape_raster = try painter_mod.Raster.init(alloc, measure.width, measure.height);
    var fonts = try text_draw.Fonts.init(alloc, null);
    var pictures: Kept = .none;
    // The test's own decoders, as large a workspace as the app's
    const decoders: workspace.Memory = .{ .parent = alloc, .limit = workspace.bytes_max };
    const measured = try alloc.alloc(?crop.Measured, book.paragraphs.len);
    for (measured, 0..) |*page, i| {
        const width = print_measure.width;
        const height = print_measure.height;
        const index: u32 = @intCast(i);
        const raster = &shape_raster;
        page.* = crop.measure(
            &doc,
            alloc,
            decoders,
            index,
            width,
            height,
            &fonts,
            &pictures,
            raster,
        );
    }
    assert(measured.len == doc.pages.len); // Read from the same file
    assert(!fonts.stand_in_drawn); // None given
    return .{ .book = book, .measured = measured, .stand_in = false };
}

/// What the test PDFs are read and measured to hold, as one number: their saved files'
/// bytes hashed.
fn print_of(alloc: std.mem.Allocator) !u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (test_pdfs) |data| {
        const read = try read_as_reader(alloc, data);
        const book = read.book;
        assert(book.fixed_layout);
        assert(book.page_ink.len == read.measured.len);
        const face: Face = .{ .used = false, .print = 0 };
        const head = try encode_head(alloc, 0, face, book.paragraphs, book.page_ink, read.measured);
        hasher.update(head);
        for (book.paragraphs) |paragraph| hasher.update(paragraph.text);
    }
    return hasher.final();
}

test "what the test PDFs are read to hold is what saved files were made by" {
    // A change to how a PDF's text, its ink or its pages' measures are found changes
    // this: raise `version`, so every reader's saved files are read again, and record
    // the new print in `made_by_print`
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const print = try print_of(arena.allocator());
    try saved_file.expect_print("fixed_store", made_by_print, print);
}

/// A saved file's bytes, as `save` writes them, its pages measured in the stand-in
/// face `face` prints when `read` says so.
fn test_file(alloc: std.mem.Allocator, book_key: u64, face: u64, read: Saved) ![]u8 {
    const book = read.book;
    assert(book.paragraphs.len > 0);
    assert(book.paragraphs.len == read.measured.len);
    const used_face: Face = .{ .used = read.stand_in, .print = face };
    const paragraphs = book.paragraphs;
    const ink = book.page_ink;
    const head = try encode_head(alloc, book_key, used_face, paragraphs, ink, read.measured);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, head);
    for (book.paragraphs) |paragraph| try out.appendSlice(alloc, paragraph.text);
    return out.items;
}

/// How many pages `read` has, as a file read back is checked against.
fn test_pages(read: Saved) u32 {
    assert(read.book.paragraphs.len > 0);
    return @intCast(read.book.paragraphs.len);
}

/// What a file saved from `read` under key `book_key`, in face `face`, is read back as.
fn test_want(book_key: u64, face: u64, read: Saved) Want {
    return .{ .key = book_key, .faces_print = face, .pages = test_pages(read) };
}

test "a saved PDF reads back as a fresh parse; another key, or a damaged file, as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (test_pdfs) |data| {
        const fresh = try read_as_reader(alloc, data);
        const book_key = key(formats.print(data, .pdf), print_measure);
        const bytes = try test_file(alloc, book_key, test_face, fresh);
        const as_saved = test_want(book_key, test_face, fresh);
        const back = decode(alloc, bytes, as_saved).?;
        const fresh_book = fresh.book;
        const back_book = back.book;
        try std.testing.expect(back_book.fixed_layout);
        try std.testing.expectEqual(fresh_book.paragraphs.len, back_book.paragraphs.len);
        for (fresh_book.paragraphs, back_book.paragraphs) |want, got| {
            try std.testing.expectEqualStrings(want.text, got.text);
            try std.testing.expectEqual(want.position, got.position);
            try std.testing.expectEqual(want.page_start, got.page_start);
        }
        try std.testing.expectEqualSlices(?page_ink.Shape, fresh_book.page_ink, back_book.page_ink);
        try std.testing.expectEqualSlices(?crop.Measured, fresh.measured, back.measured);
        var other_key = as_saved;
        other_key.key +%= 1;
        try std.testing.expect(decode(alloc, bytes, other_key) == null);
        // Another count of pages than the file has: read again, never drawn from
        var other_count = as_saved;
        other_count.pages += 1;
        try std.testing.expect(decode(alloc, bytes, other_count) == null);
        try std.testing.expect(decode(alloc, bytes[0 .. bytes.len - 1], as_saved) == null);
        // A shape's number out of the page
        const spoilt = try alloc.dupe(u8, bytes);
        if (fresh_book.page_ink[0] != null) {
            const x1 = header_len + ink_at + floats_at + 2 * 4; // Its middle's x1
            std.mem.writeInt(u32, spoilt[x1..][0..4], @bitCast(@as(f32, 2)), .little);
            try std.testing.expect(decode(alloc, spoilt, as_saved) == null);
        }
    }
}

test "a changed file or another screen is another key" {
    const data = test_pdfs[0];
    const book_key = key(formats.print(data, .pdf), print_measure);
    var changed = data.*;
    changed[changed.len - 2] +%= 1; // Its trailer, at its end
    try std.testing.expect(key(formats.print(&changed, .pdf), print_measure) != book_key);
    changed = data.*;
    changed[3] +%= 1; // Its header
    try std.testing.expect(key(formats.print(&changed, .pdf), print_measure) != book_key);
    const shorter = data[0 .. data.len - 1];
    try std.testing.expect(key(formats.print(shorter, .pdf), print_measure) != book_key);
    const wider: Screen = .{ .width = print_measure.width + 1, .height = print_measure.height };
    try std.testing.expect(key(formats.print(data, .pdf), wider) != book_key);
}

test "saved and read back through the drive; a store saves only what it lacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "fixed");
    defer _ = calls.unlink(path); // Ignored: only /tmp is left fuller
    const data = test_pdfs[1];
    const fresh = try read_as_reader(alloc, data);
    const book = fresh.book;
    const book_key = key(formats.print(data, .pdf), print_measure);
    var store: Store = .{ .path = path, .key = book_key, .faces_print = test_face };
    try std.testing.expect(load(&store, alloc, test_pages(fresh)) == null);
    // Its text first, nothing measured
    const none = try alloc.alloc(?crop.Measured, book.paragraphs.len);
    @memset(none, null);
    save(&store, alloc, book.paragraphs, book.page_ink, none, false);
    try std.testing.expectEqual(@as(?u32, 0), store.measured);
    var again: Store = .{ .path = path, .key = store.key, .faces_print = test_face };
    const back = load(&again, alloc, test_pages(fresh)).?;
    try std.testing.expectEqual(@as(?u32, 0), again.measured);
    try std.testing.expectEqualStrings(book.paragraphs[0].text, back.book.paragraphs[0].text);
    // Then its measures, once taken
    save(&again, alloc, book.paragraphs, book.page_ink, fresh.measured, false);
    const count: u32 = @intCast(book.paragraphs.len);
    try std.testing.expectEqual(@as(?u32, count), again.measured);
    var third: Store = .{ .path = path, .key = store.key, .faces_print = test_face };
    const measured = load(&third, alloc, test_pages(fresh)).?.measured;
    try std.testing.expectEqualSlices(?crop.Measured, fresh.measured, measured);
    // Under another key, none
    var stale: Store = .{ .path = path, .key = store.key +% 1, .faces_print = test_face };
    try std.testing.expect(load(&stale, alloc, test_pages(fresh)) == null);
}

test "a page whose measure ran out of memory is saved unmeasured, to be measured again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const data = test_pdfs[1];
    const fresh = try read_as_reader(alloc, data);
    const book = fresh.book;
    const book_key = key(formats.print(data, .pdf), print_measure);
    const measured = try alloc.dupe(?crop.Measured, fresh.measured);
    measured[0] = .failed;
    const read: Saved = .{ .book = book, .measured = measured, .stand_in = false };
    const file_data = try test_file(alloc, book_key, test_face, read);
    const back = decode(alloc, file_data, test_want(book_key, test_face, read)).?;
    try std.testing.expect(back.measured[0] == null);
    try std.testing.expectEqual(measured_count(fresh.measured) - 1, measured_count(measured));
    // Saved after such a page alone, a store that holds none writes nothing more
    const nowhere = "/nonexistent/noface-fixed";
    var store: Store = .{
        .path = nowhere,
        .key = book_key,
        .faces_print = test_face,
        .measured = 0,
    };
    const none = try alloc.alloc(?crop.Measured, book.paragraphs.len);
    @memset(none, null);
    none[0] = .failed;
    save(&store, alloc, book.paragraphs, book.page_ink, none, false);
    try std.testing.expectEqual(@as(?u32, 0), store.measured);
}

test "a book opened with a password is never saved" {
    const data = test_pdfs[0];
    const state_path = "/d/state-0bee89b07a248e27";
    const alloc = std.testing.allocator;
    const print = formats.print(data, .pdf);
    const locked = try store_at(alloc, state_path, print, print_measure, "pw", &.{});
    try std.testing.expect(locked == null);
    const store = (try store_at(alloc, state_path, print, print_measure, "", &.{})).?;
    defer alloc.free(store.path);
    try std.testing.expectEqualStrings("/d/fixed-0bee89b07a248e27", store.path);
    try std.testing.expectEqual(stand_in_print(&.{}), store.faces_print);
}

test "the stand-in faces have a print of their own, the same each time" {
    const regular = face_print(truetype.init(test_fonts[0]).?);
    const latin = stand_in_print(&.{});
    try std.testing.expect(latin != regular);
    try std.testing.expect(latin != 0);
    try std.testing.expectEqual(latin, stand_in_print(&.{}));
    // A CJK face found, or another one, is another print
    const with_cjk = stand_in_print(&.{ .cjk = truetype.init(test_fonts[0]).? });
    try std.testing.expect(with_cjk != latin);
    try std.testing.expect(with_cjk != stand_in_print(&.{ .cjk = truetype.init(test_fonts[1]).? }));
}

/// Two faces a PDF's pages may be measured in, for fonts noface can't draw.
const test_fonts = [_][]const u8{
    @embedFile("../../testdata/fonts/Go-Regular.ttf"),
    @embedFile("../../testdata/fonts/Go-Bold.ttf"),
};

/// Any face's print, for tests where which doesn't matter.
const test_face: u64 = 1;

test "measures taken in a stand-in face read as none in another; those taken without, kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const regular = face_print(truetype.init(test_fonts[0]).?);
    const bold = face_print(truetype.init(test_fonts[1]).?);
    try std.testing.expect(regular != bold);
    const data = test_pdfs[1];
    const book_key = key(formats.print(data, .pdf), print_measure);
    const fresh = try read_as_reader(alloc, data);
    // Measured without it: kept whichever face is the stand-in today
    const without = try test_file(alloc, book_key, regular, fresh);
    try std.testing.expect(!decode(alloc, without, test_want(book_key, bold, fresh)).?.stand_in);
    // Measured in it: kept in that face, none in another
    const read: Saved = .{ .book = fresh.book, .measured = fresh.measured, .stand_in = true };
    const with = try test_file(alloc, book_key, regular, read);
    try std.testing.expect(decode(alloc, with, test_want(book_key, regular, fresh)).?.stand_in);
    try std.testing.expect(decode(alloc, with, test_want(book_key, bold, fresh)) == null);
    // Neither used nor not: damaged
    const spoilt = try alloc.dupe(u8, with);
    spoilt[@offsetOf(Header, "stand_in")] = 2;
    try std.testing.expect(decode(alloc, spoilt, test_want(book_key, regular, fresh)) == null);
}

test "a store saving pages measured in the stand-in says so, and keeps saying so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "fixed-face");
    defer _ = calls.unlink(path); // Ignored: only /tmp is left fuller
    const data = test_pdfs[1];
    const fresh = try read_as_reader(alloc, data);
    const book = fresh.book;
    const book_key = key(formats.print(data, .pdf), print_measure);
    const regular = face_print(truetype.init(test_fonts[0]).?);
    const bold = face_print(truetype.init(test_fonts[1]).?);
    // Its first page measured in the stand-in, the rest later without
    const first = try alloc.alloc(?crop.Measured, book.paragraphs.len);
    @memset(first, null);
    first[0] = fresh.measured[0];
    var store: Store = .{ .path = path, .key = book_key, .faces_print = regular };
    save(&store, alloc, book.paragraphs, book.page_ink, first, true);
    try std.testing.expect(store.stand_in);
    var again: Store = .{ .path = path, .key = book_key, .faces_print = regular };
    _ = load(&again, alloc, test_pages(fresh)).?;
    try std.testing.expect(again.stand_in);
    save(&again, alloc, book.paragraphs, book.page_ink, fresh.measured, false);
    var other: Store = .{ .path = path, .key = book_key, .faces_print = bold };
    try std.testing.expect(load(&other, alloc, test_pages(fresh)) == null);
}
