//! A PDF's tiling pattern (ISO 32000-1, 8.7.3) as its dictionary says it: how the
//! graphics state keeps one set as a colour, and the cell its tile is planned from
//! (tile.zig, which an SVG's patterns are drawn through too).
const std = @import("std");
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const Matrix = @import("../pdf/matrix.zig").Matrix;
const tile = @import("tile.zig");
const Document = pdf_document.Document;
const Dict = pdf_object.Dict;

/// A pattern's `/PaintType` for an uncoloured one (8.7.3.2, table 75): its cell is a
/// shape, painted in the colour the pattern is set with.
const paint_type_uncoloured = 2;

/// A tiling pattern set as a colour: pattern `ref`, its dictionary `dict`, placed by
/// `to_device`, an uncoloured one painted in `gray`. No tile is made as it's set, only
/// as it's painted, when what it paints is known, so a pattern set and never painted
/// takes none of the page's memory for tiles (page.zig `ink_ready`).
pub const Asked = struct {
    ref: pdf_object.Ref,
    dict: Dict,
    to_device: Matrix,
    gray: u8,
};

/// A tiling pattern as the graphics state keeps it: the pattern `asked` for, never a
/// tile, as each operator painting in it reaches pixels of its own; and what the
/// operator being painted paints it in, made ready for that operator's reach
/// (page.zig `ink_ready`), nothing before any is.
pub const Set = struct {
    asked: Asked,
    ready: tile.Ready = .nothing,
};

/// The cell a PDF's pattern dictionary gives (8.7.3.2, table 75): null for one whose
/// box or steps can't be read, or draw nothing.
// Assertions: it reads the file's own dictionary, which may hold anything.
pub fn cell_of(doc: *Document, dict: Dict) pdf_document.Error!?tile.Cell {
    const box = try numbers(doc, dict.get("BBox"), 4) orelse return null;
    const step_x = @abs(try number(doc, dict.get("XStep")) orelse return null);
    const step_y = @abs(try number(doc, dict.get("YStep")) orelse return null);
    const kind = try number(doc, dict.get("PaintType")) orelse 1;
    const extent = [2]f64{ @abs(box[2] - box[0]), @abs(box[3] - box[1]) };
    if (!(extent[0] > 0 and extent[1] > 0 and step_x > 0 and step_y > 0)) return null;
    return .{
        .low = .{ @min(box[0], box[2]), @min(box[1], box[3]) },
        .extent = extent,
        .step = .{ step_x, step_y },
        .coloured = kind != paint_type_uncoloured,
    };
}

/// A number the dictionary gives, null for none or one not finite.
fn number(doc: *Document, given: ?pdf_object.Object) pdf_document.Error!?f64 {
    const value = try doc.deref(given orelse return null);
    const read = value.number() orelse return null;
    return if (std.math.isFinite(read)) read else null;
}

/// The `count` numbers an array the dictionary gives holds, null for anything else.
// Assertions: it reads the file's own object, which may hold anything.
fn numbers(
    doc: *Document,
    given: ?pdf_object.Object,
    comptime count: u32,
) pdf_document.Error!?[count]f64 {
    const value = try doc.deref(given orelse return null);
    if (value != .array or value.array.len != count) return null;
    var read: [count]f64 = undefined;
    for (value.array, &read) |item, *out| out.* = try number(doc, item) orelse return null;
    return read;
}
