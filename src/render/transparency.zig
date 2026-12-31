//! Transparency groups and soft masks (ISO 32000-1, 11.4, 11.5 and 11.6) as a page is drawn
//! in grays: which are drawn into a layer of their own (painter.zig `Surface`), and how each
//! layer is put back onto its backdrop, or made a mask, as it ends. Knockout groups (11.4.6)
//! are drawn as others are.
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
const Budget = @import("../gfx/work_budget.zig").Budget;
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

/// The work a pixel of a layer takes, made and gone through as it's put back or made a mask.
const layer_pixel_work = 10;
/// The work a pixel the group painted takes put back: an isolated group's laid plainly, each
/// plane of another's moved toward it, and a soft mask read.
const isolated_work = 70;
const joined_plane_work = 45;
const masked_work: u32 = 30;
const byte_full = raster.byte_full;
/// The entries of a mask's transfer table: one for each value a byte takes.
const byte_values = raster.byte_values;

comptime {
    const largest_whole_page = 2 * @as(u64, page_work.device_pixels_most);
    assert(largest_whole_page <= layer_bytes_max);
}

/// What a soft mask's value is taken from (11.6.5.2, table 144, `/S`): its group's
/// luminosity over its backdrop, or its group's alpha.
const MaskKind = enum { luminosity, alpha };

/// A soft mask a graphics state sets (11.6.5.2), its group still to be drawn.
const Asked = struct {
    kind: MaskKind,
    /// The gray of its backdrop (`/BC`), a luminosity mask's group drawn over it.
    backdrop: u8,
    /// Its transfer function (`/TR`) as a table: each byte of the group's luminosity or
    /// alpha to the mask's.
    transfer: [byte_values]u8,

    /// The mask where its group paints nothing: its backdrop's luminosity, or no alpha, through
    /// its transfer.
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

/// A layer being drawn: what was painted on before it, its own surface, null for none, in the
/// room from `mark` on, and what it is. A mask is `unfit` when the layer it needs didn't fit.
const Layer = struct {
    under: Surface,
    own: ?Surface,
    mark: u32,
    kind: union(enum) {
        group: struct { isolated: bool, pixel_work: u32 = 0 },
        mask: struct { asked: Asked, unfit: bool },
    },
};

/// The layers a page's groups and masks are drawn into, innermost last, and the room
/// their memory is taken from, both the page's.
pub const Layers = struct {
    room: page_work.Room = .{ .bytes_most = layer_bytes_max },
    stack: [walk.forms_depth_max]Layer = undefined,
    count: u32 = 0,
    /// The soft mask the last graphics state set asked for, until the walk begins its group.
    asked: ?Asked = null,

    /// Whether another group or mask may begin inside those begun, as deep as the walk's
    /// frames go: an SVG's elements may go past them (render/svg.zig).
    pub fn holds_another(layers: *const Layers) bool {
        assert(layers.count <= layers.stack.len);
        return layers.count < layers.stack.len;
    }

    /// A transparency group begun in `paint`, its state, clipped to its box (11.6.6; SVG 1.1,
    /// 14.5): in a layer when it's isolated or painted with any transparency, and it fits.
    pub fn group_begun(
        layers: *Layers,
        painter: *Painter,
        paint: *Paint,
        isolated_said: bool,
    ) error{OutOfMemory}!void {
        assert(layers.count < layers.stack.len);
        const under = painter.surface;
        const layer = &layers.stack[layers.count];
        layer.* = .{ .under = under, .own = null, .mark = layers.room.used, .kind = .{
            .group = .{ .isolated = false },
        } };
        layers.count += 1;
        const isolated = paint.blend != .normal or isolated_said;
        const unmasked = paint.fill_alpha >= 1 and paint.soft_mask == null;
        const same_drawn_straight = !isolated and unmasked;
        if (same_drawn_straight) return;
        const box = paint.clip.box();
        if (box.x0 == box.x1 or box.y0 == box.y1) return;
        const planes: u32 = if (isolated or under.alphas != null) 2 else 1;
        const pixel_work: u32 = if (isolated)
            Laying.of(under, paint.fill_alpha, paint).put_work(isolated_work)
        else
            planes * joined_plane_work + (if (paint.soft_mask == null) 0 else masked_work);
        const own = try layers.made(painter, box, planes, pixel_work) orelse return;
        if (isolated) {
            @memset(own.grays, byte_full);
            @memset(own.alphas.?, 0);
        } else {
            copy_planes(own, &under);
        }
        layer.own = own;
        layer.kind.group = .{ .isolated = isolated, .pixel_work = pixel_work };
        begun_initial(paint);
        painter.surface = own;
        assert(painter.surface.box.x1 <= under.box.x1);
    }

    /// The innermost group begun has ended: its layer, if it had one, put back as `under`, the
    /// state that painted it, lays it. The work paid for pixels it left alone is given back.
    pub fn group_ended(layers: *Layers, painter: *Painter, under: *const Paint) void {
        assert(layers.count > 0);
        layers.count -= 1;
        const layer = layers.stack[layers.count];
        assert(layer.kind == .group);
        painter.surface = layer.under;
        defer layers.room.rewind(layer.mark);
        const own = layer.own orelse return;
        const put = if (layer.kind.group.isolated)
            put_isolated(painter.surface, &own, under)
        else
            put_back(&painter.surface, &own, under);
        assert(put <= own.grays.len);
        painter.budget.give_back((own.grays.len - put) * layer.kind.group.pixel_work);
    }

    /// The group of the soft mask last asked for begun in `paint`, its state, clipped to its
    /// box: in a layer over those pixels, or drawn nowhere, its clip emptied, where none fits.
    pub fn mask_begun(layers: *Layers, painter: *Painter, paint: *Paint) Error!void {
        assert(layers.count < layers.stack.len);
        const asked = layers.asked.?;
        layers.asked = null;
        const layer = &layers.stack[layers.count];
        layer.* = .{ .under = painter.surface, .own = null, .mark = layers.room.used, .kind = .{
            .mask = .{ .asked = asked, .unfit = false },
        } };
        layers.count += 1;
        begun_initial(paint);
        const box = paint.clip.box();
        if (box.x0 == box.x1 or box.y0 == box.y1) return;
        const planes: u32 = switch (asked.kind) {
            .luminosity => 1,
            .alpha => 2,
        };
        const own = try layers.made(painter, box, planes, 0) orelse {
            layer.kind.mask.unfit = true;
            paint.clip.x1 = paint.clip.x0;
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

    /// The innermost soft mask's group has ended: its layer made `under`'s mask, of its backdrop
    /// alone for one of no pixels, and none for one whose layer didn't fit.
    pub fn mask_ended(layers: *Layers, painter: *Painter, under: *Paint) Error!void {
        assert(layers.count > 0);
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

    /// A layer over `box`, `planes` bytes a pixel: null for one past the room, or the page's
    /// time, all its work charged now, `putting` a pixel to put it back, so it always can be.
    fn made(
        layers: *Layers,
        painter: *Painter,
        box: raster.Box,
        planes: u32,
        putting: u32,
    ) error{OutOfMemory}!?Surface {
        assert(planes >= 1);
        assert(planes <= 2);
        const width = box.x1 - box.x0;
        const area = @as(u64, width) * (box.y1 - box.y0);
        assert(area > 0);
        const size = area * planes;
        if (size > layers.room.bytes_most) return null;
        const room = &layers.room;
        if (size > room.left().len) {
            const with_one_inside_as_large = 2 * size;
            const wanted: u32 = @intCast(@min(room.bytes_most, with_one_inside_as_large));
            if (!try room.grown(painter.work, wanted)) return null;
        }
        if (!painter.budget.spend(area * (layer_pixel_work + putting))) return null;
        const bytes = room.take(@intCast(size));
        assert(bytes.len == size);
        const pixels: u32 = @intCast(area);
        return .{
            .grays = bytes[0..pixels],
            .alphas = if (planes == 2) bytes[pixels..] else null,
            .box = box,
            .stride = width,
        };
    }
};

/// The soft mask dictionary `given` (11.6.5.2, table 144), what it reads read into `work`:
/// null for `/None`, or one that can't be read.
pub fn mask_asked(
    doc: *Document,
    work: std.mem.Allocator,
    spaces: *color.Spaces,
    given: Object,
) Error!?Asking {
    assert(doc.is_open());
    const mask = try doc.dict_of(given) orelse return null;
    const group = mask.get("G") orelse return null;
    if (group != .ref) return null;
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

/// A soft mask's transfer function (`/TR`) as a table of each byte's output: each the same
/// for none, `/Identity`, or one that can't be read or gives no output.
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

/// The blend mode `/BM` gives (11.6.3): a name, or the first known of an array of names;
/// `Normal` for none, or once `budget` can't pay for another name looked at.
pub fn blend_of(doc: *Document, budget: *Budget, given: Object) Error!painter_mod.Blend {
    assert(doc.is_open());
    const value = try doc.deref(given);
    const names: []const Object = if (value == .array) value.array else &.{value};
    for (names) |item| {
        if (!budget.spend(resource_work)) return .normal;
        const name = (try doc.deref(item)).as_name() orelse continue;
        if (painter_mod.Blend.named(name)) |blend| return blend;
    }
    return .normal;
}

/// The work looking at one resource, or one name of a blend mode's, takes: a turn of the
/// walk's, which finds and reads its resources as this does.
const resource_work = walk.turn_work;

/// Whether a page of `resources` may blend by a mode that tells its bare paper from white
/// (painter.zig `Blend.tells_paper`), in it or a form or font it names; false past `budget`.
pub fn paper_told(
    doc: *Document,
    work: std.mem.Allocator,
    budget: *Budget,
    resources: Dict,
) Error!bool {
    assert(doc.is_open());
    var search: PaperSearch = .{ .doc = doc, .work = work, .budget = budget };
    defer search.seen.deinit(work);
    defer search.waiting.deinit(work);
    try search.waiting.append(work, resources);
    while (search.waiting.pop()) |named| {
        if (try search.states_tell(named)) return true;
        for ([_][]const u8{ "XObject", "Font" }) |kind| {
            const holders = try search.unseen(named.get(kind)) orelse continue;
            for (holders.entries) |entry| {
                if (!budget.spend(resource_work)) return false;
                try search.holder_found(entry.value);
            }
        }
    }
    assert(search.waiting.items.len == 0);
    return false;
}

/// `paper_told`'s way through a page's resources: those still to look through, and each
/// object looked at, by its number, so what many name is looked at once.
const PaperSearch = struct {
    doc: *Document,
    work: std.mem.Allocator,
    budget: *Budget,
    seen: std.AutoHashMapUnmanaged(u32, void) = .empty,
    waiting: std.ArrayList(Dict) = .empty,

    /// The dictionary `given` is or refers to: null for none, or one referred to before.
    fn unseen(search: *PaperSearch, given: ?Object) Error!?Dict {
        assert(search.doc.is_open());
        const value = given orelse return null;
        if (value == .ref) {
            const slot = try search.seen.getOrPut(search.work, value.ref.num);
            if (slot.found_existing) return null;
        }
        return search.doc.dict_of(value);
    }

    /// Whether a graphics state `named` names blends by a mode that tells bare paper. The fonts
    /// they set (8.4.5, table 58) are looked through too. False once the budget can't pay.
    fn states_tell(search: *PaperSearch, named: Dict) Error!bool {
        const doc = search.doc;
        assert(doc.is_open());
        const states = try search.unseen(named.get("ExtGState")) orelse return false;
        for (states.entries) |entry| {
            if (!search.budget.spend(resource_work)) return false;
            const parameters = try search.unseen(entry.value) orelse continue;
            if (parameters.get("BM")) |mode| {
                if ((try blend_of(doc, search.budget, mode)).tells_paper()) return true;
            }
            const font = try doc.deref(parameters.get("Font") orelse continue);
            if (font == .array and font.array.len > 0) try search.holder_found(font.array[0]);
        }
        return false;
    }

    /// The resources of `given`, an external object or a font, wait to be looked through: none
    /// of an isolated group's, which blends in a layer of its own.
    fn holder_found(search: *PaperSearch, given: Object) Error!void {
        assert(search.doc.is_open());
        const holder = try search.unseen(given) orelse return;
        if (try walk.transparency_group(search.doc, holder)) |group| {
            if (try isolated_flag(search.doc, group)) return;
        }
        const own = try search.unseen(holder.get("Resources")) orelse return;
        try search.waiting.append(search.work, own);
    }
};

/// Whether a transparency group says it's isolated (`/I`, 11.6.6, table 147).
pub fn isolated_flag(doc: *Document, group: Dict) Error!bool {
    const given = try doc.deref(group.get("I") orelse return false);
    return given == .boolean and given.boolean;
}

/// A group's state as its content begins (11.6.6): the alpha, soft mask and blend mode it's
/// painted with are applied to it as a whole as it ends.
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
    assert(own.box.x1 <= under.box.x1);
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

/// An isolated group's layer `own` laid onto `surface` as `under`, the state that painted it,
/// lays a paint (11.4.8), each pixel in its own colour. Returns how many pixels it painted.
fn put_isolated(surface: Surface, own: *const Surface, under: *const Paint) u64 {
    assert(own.alphas != null);
    const box = own.box;
    var through = under.*;
    through.clip = .{ .x0 = box.x0, .y0 = box.y0, .x1 = box.x1, .y1 = box.y1 };
    var laying: Laying = .of(surface, under.fill_alpha, &through);
    const alphas = own.alphas.?;
    const width = box.x1 - box.x0;
    var put: u64 = 0;
    for (box.y0..box.y1) |y_index| {
        const y: u32 = @intCast(y_index);
        const from = own.index(box.x0, y);
        const row_alphas = alphas[from..][0..width];
        for (row_alphas, own.grays[from..][0..width], box.x0..) |alpha_byte, gray, x| {
            if (alpha_byte == 0) continue;
            const alpha = @as(f32, @floatFromInt(alpha_byte)) / byte_full;
            const over_white = @as(f32, @floatFromInt(gray)) / byte_full;
            const colour = raster.most(1 - (1 - over_white) / alpha, 0);
            const own_gray: u8 = @intCast(raster.round_whole(colour * byte_full));
            laying.put(@intCast(x), y, alpha, own_gray);
            put += 1;
        }
    }
    assert(laying.surface.grays.ptr == surface.grays.ptr);
    return put;
}

/// A non-isolated group's layer `own` put back onto `surface` (11.4.8): each pixel moved from
/// the backdrop toward the layer's by the group's opacity. Returns how many it changed.
fn put_back(surface: *Surface, own: *const Surface, under: *const Paint) u64 {
    assert(under.blend == .normal);
    assert((own.alphas == null) == (surface.alphas == null));
    const box = own.box;
    const width = box.x1 - box.x0;
    var put: u64 = 0;
    for (box.y0..box.y1) |y_index| {
        const y: u32 = @intCast(y_index);
        const at = surface.index(box.x0, y);
        const from = own.index(box.x0, y);
        const grays = surface.grays[at..][0..width];
        const own_grays = own.grays[from..][0..width];
        const alphas = if (surface.alphas) |all| all[at..][0..width] else null;
        const own_alphas = if (own.alphas) |all| all[from..][0..width] else null;
        const grays_kept = std.mem.eql(u8, grays, own_grays);
        const alphas_kept = alphas == null or std.mem.eql(u8, alphas.?, own_alphas.?);
        if (grays_kept and alphas_kept) continue;
        for (grays, own_grays, 0..) |*gray, own_gray, column| {
            const alpha_kept = alphas == null or alphas.?[column] == own_alphas.?[column];
            if (gray.* == own_gray and alpha_kept) continue;
            put += 1;
            const x: u32 = @intCast(box.x0 + column);
            const masked = if (under.soft_mask) |mask| mask.coverage(x, y) else 1;
            const opacity = under.fill_alpha * masked;
            if (!(opacity > 0)) continue;
            assert(opacity <= 1);
            gray.* = raster.moved(gray.*, own_gray, opacity);
            const all = alphas orelse continue;
            all[column] = raster.moved(all[column], own_alphas.?[column], opacity);
        }
    }
    assert(put <= own.grays.len);
    return put;
}
