//! Transparency groups and soft masks (ISO 32000-1, 11.4, 11.5 and 11.6) as a page is
//! drawn in grays. A form that is a transparency group (11.6.6) is drawn into a layer
//! of its own (painter.zig `Surface`) and put back onto its backdrop as one paint as it
//! ends, when it's isolated (11.4.5) or painted with a constant alpha below 1, a soft
//! mask or a blend mode other than Normal: an isolated group's layer, or one blended
//! otherwise than normally, begun transparent, so what blends inside it blends with its
//! own content alone, its colour and alpha then laid by the state that painted it; a
//! non-isolated group's begun as its backdrop, each pixel then moved from the backdrop
//! toward it by the group's opacity, what compositing it gives for Normal blending
//! (11.4.8). A non-isolated group painted with none of those is drawn straight onto its
//! backdrop, which is what putting it back gives. A knockout group (11.4.6) is drawn as
//! one that isn't, each element over those before it.
//!
//! A soft mask (11.6.5.2) asked for by a graphics state has its group drawn into a layer
//! over the pixels of its box inside the clip: on its backdrop colour, opaque, for a
//! luminosity mask, or transparent for an alpha one (11.5); its luminosity or its alpha,
//! through its transfer function, is the mask, kept as a clip's mask is (painter.zig
//! `Masks`), and past its box, where its group paints nothing, its backdrop's.
//!
//! The layers' memory is a room of the page's (page_work.zig `Room`), each layer on top
//! of the one it's drawn in, let go of as it ends, at most `layer_bytes_max` at once. A
//! layer that doesn't fit is drawn without: a group straight onto its backdrop, each of
//! its elements under the alpha, mask and blend mode the group's painted with; a mask's
//! group drawn nowhere, the state left without a mask.
const std = @import("std");
const assert = std.debug.assert;
const pdf_document = @import("../pdf/document.zig");
const pdf_object = @import("../pdf/object.zig");
const function = @import("../pdf/function.zig");
const walk = @import("../pdf/walk.zig");
const raster = @import("../gfx/raster.zig");
const page_work = @import("page_work.zig");
const color = @import("color.zig");
const painter_mod = @import("painter.zig");
const Document = pdf_document.Document;
const Object = pdf_object.Object;
const Dict = pdf_object.Dict;
const Error = pdf_document.Error;
const Painter = painter_mod.Painter;
const Paint = painter_mod.Paint;
const Surface = painter_mod.Surface;
const Laying = painter_mod.Laying;

/// The most memory a page's layers take at once (page_work.zig's share).
const layer_bytes_max: u32 = page_work.layer_bytes_max;

/// The work a byte of a layer's planes takes, made and put back or made into a mask.
const layer_byte_work = 34;
const byte_full = raster.byte_full;
/// The entries of a mask's transfer table: one for each value a byte takes.
const byte_values = raster.byte_values;

comptime {
    // A layer of the largest device's whole page, its grays and alphas, fits
    assert(2 * @as(u64, page_work.device_pixels_most) <= layer_bytes_max);
}

/// What a soft mask's value is taken from (11.6.5.2, table 144, `/S`): its group's
/// luminosity over its backdrop, or its group's alpha.
const MaskKind = enum { luminosity, alpha };

/// A soft mask a graphics state sets (11.6.5.2), until its group is drawn.
const Asked = struct {
    kind: MaskKind,
    /// The gray of its backdrop (`/BC`), a luminosity mask's group drawn over it.
    backdrop: u8,
    /// Its transfer function (`/TR`) as a table: each byte of the group's luminosity or
    /// alpha to the mask's.
    transfer: [byte_values]u8,

    /// The mask where its group paints nothing: its backdrop's luminosity, or no alpha,
    /// through its transfer.
    fn outside(asked: *const Asked) u8 {
        const value = switch (asked.kind) {
            .luminosity => asked.backdrop,
            .alpha => 0,
        };
        assert(value <= byte_full);
        return asked.transfer[value];
    }
};

/// A soft mask asked for, and its group's form, by reference, for the walk to draw.
pub const Asking = struct { asked: Asked, group: pdf_object.Ref };

/// A layer being drawn: what was painted on before it began, put back as it ends; its
/// own surface, in the room from `mark` on, null for none; and what it is: a group, or a
/// soft mask, none when its box reaches no pixel, and `unfit` when it didn't fit.
const Layer = struct {
    under: Surface,
    own: ?Surface,
    mark: u32,
    kind: union(enum) {
        group: struct { isolated: bool },
        mask: struct { asked: Asked, unfit: bool },
    },
};

/// The layers a page's groups and masks are drawn into, innermost last, and the room
/// their memory is taken from, both the page's.
pub const Layers = struct {
    room: page_work.Room = .{ .bytes_most = layer_bytes_max },
    stack: [walk.forms_depth_max]Layer = undefined,
    count: u32 = 0,
    /// The soft mask the last graphics state set asked for, until the walk begins its
    /// group: never, when the walk refuses it.
    asked: ?Asked = null,

    /// Whether another group or mask may begin inside those begun: as deep as the walk's
    /// frames go, which an SVG's elements may go past (render/svg.zig).
    pub fn holds_another(layers: *const Layers) bool {
        assert(layers.count <= layers.stack.len);
        return layers.count < layers.stack.len;
    }

    /// A transparency group begun (11.6.6): a PDF form the walk begins, whose `/Group`
    /// says whether it's `isolated_said` (`isolated_flag`), or an SVG element drawn with
    /// an opacity (SVG 1.1, 14.5), which isn't; in `paint`, its state, clipped to its
    /// box. Drawn into a layer of its own when it's isolated or painted with any
    /// transparency, the layer `painter` paints on until it ends, its state's alpha, soft
    /// mask and blend mode those a group begins with; else, or when its layer doesn't
    /// fit, drawn straight onto what's below.
    pub fn group_begun(
        layers: *Layers,
        painter: *Painter,
        paint: *Paint,
        isolated_said: bool,
    ) error{OutOfMemory}!void {
        assert(layers.count < layers.stack.len); // No deeper than the walk's frames
        const under = painter.surface;
        const layer = &layers.stack[layers.count];
        layer.* = .{ .under = under, .own = null, .mark = layers.room.used, .kind = .{
            .group = .{ .isolated = false },
        } };
        layers.count += 1;
        const isolated = paint.blend != .normal or isolated_said;
        const unmasked = paint.fill_alpha >= 1 and paint.soft_mask == null;
        // Joined to its backdrop and painted with nothing of transparency: drawn straight,
        // what putting it back gives
        if (!isolated and unmasked) return;
        const box = paint.clip.box();
        if (box.x0 == box.x1 or box.y0 == box.y1) return; // Nothing of it can show
        const planes: u32 = if (isolated or under.alphas != null) 2 else 1;
        const own = try layers.made(painter, box, planes) orelse return;
        if (isolated) {
            @memset(own.grays, byte_full);
            @memset(own.alphas.?, 0);
        } else {
            copy_planes(own, &under);
        }
        layer.own = own;
        layer.kind.group.isolated = isolated;
        begun_initial(paint);
        painter.surface = own;
        assert(painter.surface.box.x1 <= under.box.x1);
    }

    /// The innermost group begun has ended: its layer, if it had one, put back onto what
    /// it was painted over as `under`, the state that painted it, lays it, and let go of.
    pub fn group_ended(layers: *Layers, painter: *Painter, under: *const Paint) void {
        assert(layers.count > 0); // The walk ends only the groups it began
        layers.count -= 1;
        const layer = layers.stack[layers.count];
        assert(layer.kind == .group);
        painter.surface = layer.under;
        defer layers.room.rewind(layer.mark);
        // Put back whatever the page's time left drawn in it, paid for as it was made
        const own = layer.own orelse return;
        if (layer.kind.group.isolated) {
            put_isolated(painter.surface, &own, under);
        } else {
            put_back(&painter.surface, &own, under);
        }
    }

    /// The group of the soft mask asked for last begun by the walk, in `paint`, its
    /// state, clipped to its box: drawn into a layer over the pixels of its box inside
    /// the clip, the layer `painter` paints on until it ends, its state's alpha, soft mask
    /// and blend mode those a group begins with. One whose layer doesn't fit is drawn
    /// nowhere, its clip emptied.
    pub fn mask_begun(layers: *Layers, painter: *Painter, paint: *Paint) Error!void {
        assert(layers.count < layers.stack.len); // No deeper than the walk's frames
        const asked = layers.asked.?; // The walk begins only the group asked for
        layers.asked = null;
        const layer = &layers.stack[layers.count];
        layer.* = .{ .under = painter.surface, .own = null, .mark = layers.room.used, .kind = .{
            .mask = .{ .asked = asked, .unfit = false },
        } };
        layers.count += 1;
        begun_initial(paint);
        const box = paint.clip.box();
        if (box.x0 == box.x1 or box.y0 == box.y1) return; // Its group paints no pixel
        const planes: u32 = switch (asked.kind) {
            .luminosity => 1,
            .alpha => 2,
        };
        const own = try layers.made(painter, box, planes) orelse {
            layer.kind.mask.unfit = true;
            paint.clip.x1 = paint.clip.x0; // Drawn nowhere
            return;
        };
        switch (asked.kind) {
            .luminosity => @memset(own.grays, asked.backdrop),
            .alpha => {
                @memset(own.grays, byte_full);
                @memset(own.alphas.?, 0);
            },
        }
        layer.own = own;
        painter.surface = own;
        assert(layer.kind == .mask);
    }

    /// The innermost soft mask's group has ended: its layer's luminosity or alpha made
    /// the mask through its transfer, `under`'s, the state that asked for it, its
    /// backdrop's past the layer, and the layer let go of. A group that paints no pixel
    /// makes a mask of its backdrop's alone; one whose layer didn't fit, drawn nowhere,
    /// leaves the state without a mask.
    pub fn mask_ended(layers: *Layers, painter: *Painter, under: *Paint) Error!void {
        assert(layers.count > 0); // The walk ends only the masks it began
        layers.count -= 1;
        const layer = layers.stack[layers.count];
        assert(layer.kind == .mask);
        painter.surface = layer.under;
        defer layers.room.rewind(layer.mark);
        if (layer.kind.mask.unfit) return;
        const asked = &layer.kind.mask.asked;
        const outside = asked.outside();
        const own = layer.own orelse {
            under.soft_mask = .{ .bytes = &.{}, .x0 = 0, .y0 = 0, .width = 0, .outside = outside };
            return;
        };
        const width = own.box.x1 - own.box.x0;
        const bytes = try painter.masks.take(painter.work, @intCast(own.grays.len));
        const plane = switch (asked.kind) {
            .luminosity => own.grays,
            .alpha => own.alphas.?,
        };
        for (bytes, plane) |*byte, value| byte.* = asked.transfer[value];
        painter.masks.keep(bytes, under.soft_mask);
        under.soft_mask = .{
            .bytes = bytes,
            .x0 = own.box.x0,
            .y0 = own.box.y0,
            .width = width,
            .outside = outside,
        };
        assert(bytes.len == plane.len);
    }

    /// A layer over `box`, `planes` bytes a pixel, its grays and, for two, its alphas,
    /// from the room, its making and its putting back or making into a mask, a
    /// byte's work each (`layer_byte_work`), charged to the page's budget as it's made, so a
    /// layer begun is always put back: null for one the room, or the page's time, can't hold.
    /// The room is made, while empty, to hold twice what's asked, so one drawn inside it
    /// as large fits too; one deeper or larger than that is drawn without its layer.
    fn made(
        layers: *Layers,
        painter: *Painter,
        box: raster.Box,
        planes: u32,
    ) error{OutOfMemory}!?Surface {
        assert(planes >= 1);
        assert(planes <= 2);
        const width = box.x1 - box.x0;
        const area = @as(u64, width) * (box.y1 - box.y0);
        assert(area > 0); // A box of pixels, as its maker checks
        const size = area * planes;
        if (size > layers.room.bytes_most) return null;
        const room = &layers.room;
        if (size > room.left().len) {
            // Made with room for one drawn inside it as large again, as a mask set
            // inside a group is, while nothing's in it to keep it from growing
            const wanted: u32 = @intCast(@min(room.bytes_most, 2 * size));
            if (!try room.grown(painter.work, wanted)) return null;
        }
        // The page's time spent
        if (!painter.budget.spend((size + area) * layer_byte_work)) return null;
        const bytes = room.take(@intCast(size));
        const pixels: u32 = @intCast(area);
        return .{
            .grays = bytes[0..pixels],
            .alphas = if (planes == 2) bytes[pixels..] else null,
            .box = box,
            .stride = width,
        };
    }
};

/// The soft mask dictionary `given` (11.6.5.2, table 144), what it reads read into
/// `work`: what its value is taken from, its group's
/// backdrop in the group's colour space (`/CS`, 11.6.6) and its transfer, and the
/// group's form; null for `/None`, or one that can't be read.
// Assertions: it reads the file's own dictionary, which may hold anything.
pub fn mask_asked(
    doc: *Document,
    work: std.mem.Allocator,
    spaces: *color.Spaces,
    given: Object,
) Error!?Asking {
    const mask = try doc.dict_of(given) orelse return null; // `/None`, a name
    const group = mask.get("G") orelse return null;
    if (group != .ref) return null; // A form is a stream, so given by reference
    const kind_given = try doc.deref(mask.get("S") orelse return null);
    const kind_name = kind_given.as_name() orelse return null;
    const kind: MaskKind = if (std.mem.eql(u8, kind_name, "Luminosity"))
        .luminosity
    else if (std.mem.eql(u8, kind_name, "Alpha")) .alpha else return null;
    const form = try doc.dict_of(group) orelse return null;
    var space: color.Space = .gray;
    if (try doc.dict_of(form.get("Group"))) |attributes| {
        const named = attributes.get("CS");
        if (named) |object| space = try color.space_of(doc, work, spaces, object);
    }
    var backdrop = color.initial(space);
    if (mask.get("BC")) |components| {
        const array = try doc.deref(components);
        if (array == .array) backdrop = color.of(space, array.array);
    }
    const asked: Asked = .{
        .kind = kind,
        .backdrop = backdrop,
        .transfer = try transfer_of(doc, work, mask.get("TR")),
    };
    return .{ .asked = asked, .group = group.ref };
}

/// A soft mask's transfer function (`/TR`) as a table of each byte's output: each the
/// same for none, `/Identity`, or one that can't be read or gives no output.
fn transfer_of(
    doc: *Document,
    work: std.mem.Allocator,
    given: ?Object,
) Error![byte_values]u8 {
    var table: [byte_values]u8 = undefined;
    for (&table, 0..) |*entry, byte| entry.* = @intCast(byte);
    const object = given orelse return table;
    const functions = try function.Functions.read(doc, work, object, 1) orelse return table;
    assert(functions.outputs >= 1);
    var out: [function.values_max]f64 = undefined;
    for (&table, 0..) |*entry, byte| {
        const in = @as(f64, @floatFromInt(byte)) / byte_full;
        functions.eval(&.{in}, out[0..functions.outputs]);
        entry.* = color.gray_of(out[0]);
    }
    assert(table.len == byte_values);
    return table;
}

/// Whether a transparency group is isolated (`/I`, 11.6.6, table 147): false unless
/// it says so.
pub fn isolated_flag(doc: *Document, group: Dict) Error!bool {
    const given = try doc.deref(group.get("I") orelse return false);
    return given == .boolean and given.boolean;
}

/// A group's state as its content begins (11.6.6): no alpha, soft mask or blend mode of
/// its own, all those it's painted with applied to it as a whole as it ends.
fn begun_initial(paint: *Paint) void {
    paint.fill_alpha = 1;
    paint.stroke_alpha = 1;
    paint.soft_mask = null;
    paint.blend = .normal;
}

/// A non-isolated group's layer `own` begun as its backdrop: `under`'s pixels in its
/// box, their grays and alphas.
fn copy_planes(own: Surface, under: *const Surface) void {
    assert(own.box.x0 >= under.box.x0);
    assert((own.alphas == null) == (under.alphas == null));
    const width = own.box.x1 - own.box.x0;
    for (own.box.y0..own.box.y1) |y_index| {
        const y: u32 = @intCast(y_index);
        const to = own.index(own.box.x0, y);
        const from = under.index(own.box.x0, y);
        @memcpy(own.grays[to..][0..width], under.grays[from..][0..width]);
        if (own.alphas) |alphas| @memcpy(alphas[to..][0..width], under.alphas.?[from..][0..width]);
    }
}

/// An isolated group's layer `own` laid onto `surface` as `under`, the state that
/// painted it, lays a paint (11.4.8): each pixel its own colour, its gray over white
/// taken back off the white, `alpha` of it, inside the layer's box, its content
/// clipped already.
fn put_isolated(surface: Surface, own: *const Surface, under: *const Paint) void {
    assert(own.alphas != null);
    const box = own.box;
    var through = under.*;
    through.clip = .{ .x0 = box.x0, .y0 = box.y0, .x1 = box.x1, .y1 = box.y1 };
    var laying: Laying = .of(surface, under.fill_alpha, &through);
    const alphas = own.alphas.?;
    for (box.y0..box.y1) |y_index| {
        const y: u32 = @intCast(y_index);
        for (box.x0..box.x1) |x_index| {
            const x: u32 = @intCast(x_index);
            const at = own.index(x, y);
            if (alphas[at] == 0) continue; // Nothing of the group here
            const alpha = @as(f32, @floatFromInt(alphas[at])) / byte_full;
            const over_white = @as(f32, @floatFromInt(own.grays[at])) / byte_full;
            const colour = raster.most(1 - (1 - over_white) / alpha, 0);
            laying.put(x, y, alpha, @intCast(raster.round_whole(colour * byte_full)));
        }
    }
    assert(laying.surface.grays.ptr == surface.grays.ptr);
}

/// A non-isolated group's layer `own`, begun as its backdrop, put back onto `surface`
/// (11.4.8): each pixel's gray and alpha moved from the backdrop's toward the layer's
/// by the group's opacity there, `under`'s alpha under its soft mask.
fn put_back(surface: *Surface, own: *const Surface, under: *const Paint) void {
    assert(under.blend == .normal); // Blended otherwise, a group is drawn as isolated
    assert((own.alphas == null) == (surface.alphas == null));
    const box = own.box;
    for (box.y0..box.y1) |y_index| {
        const y: u32 = @intCast(y_index);
        for (box.x0..box.x1) |x_index| {
            const x: u32 = @intCast(x_index);
            const masked = if (under.soft_mask) |mask| mask.coverage(x, y) else 1;
            const opacity = under.fill_alpha * masked;
            if (!(opacity > 0)) continue;
            const at = surface.index(x, y);
            const from = own.index(x, y);
            surface.grays[at] = moved(surface.grays[at], own.grays[from], opacity);
            if (surface.alphas) |alphas| {
                alphas[at] = moved(alphas[at], own.alphas.?[from], opacity);
            }
        }
    }
}

/// Byte `below` moved toward `toward` by `share`.
fn moved(below: u8, toward: u8, share: f32) u8 {
    assert(share > 0);
    assert(share <= 1);
    const from: f32 = @floatFromInt(below);
    const to: f32 = @floatFromInt(toward);
    // Between the two, so not below 0
    return @intCast(raster.round_whole(from + (to - from) * share));
}
