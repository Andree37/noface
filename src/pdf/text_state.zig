//! The text state and the text object's matrices (ISO 32000-1, 9.3 and 9.4): what both
//! the text a page gives (text.zig) and the renderer's drawing of it read through, so a
//! glyph sits in the same place for both. The caller keeps `State` in its graphics
//! state (saved by `q`) and sets the font itself (`Tf`), as the two look fonts up
//! differently; `Machine` holds the text and line matrices of the text object.
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const content = @import("content.zig");
const text_font = @import("text_font.zig");
const matrix = @import("matrix.zig");
const Object = object.Object;
const Matrix = matrix.Matrix;

/// Text rendering modes (`Tr`, 9.3.6): 0 fill, 1 stroke, 2 both, 3 neither, and 4 to 7
/// the same, each adding the glyphs to the clip. The last, neither drawn and clipping,
/// is the highest a mode can be; one past it is read as filling, the first.
pub const mode_fill = 0;
pub const mode_stroke = 1;
pub const mode_fill_stroke = 2;
pub const mode_invisible = 3;
/// The first mode adding the glyphs to the clip: each from it is the mode this many
/// below it, clipping too.
pub const mode_clip_from = 4;
pub const mode_invisible_clip = 7;

comptime {
    assert(mode_invisible_clip == mode_clip_from + mode_invisible);
    assert(mode_fill < mode_stroke);
    assert(mode_stroke < mode_fill_stroke);
    assert(mode_fill_stroke < mode_invisible);
}
/// Glyph widths and `TJ`'s adjustments are in thousandths of a unit of text space
/// (9.2.4, 9.4.3); `Tz` is a percentage (9.3.4).
pub const thousandths = 1000;
const percent = 100;

/// What text is drawn with, saved and restored with the graphics state (9.3.1).
pub const State = struct {
    font: ?*const text_font.Font = null,
    size: f32 = 0,
    char_spacing: f32 = 0, // Tc
    word_spacing: f32 = 0, // Tw
    scale: f32 = 1, // Tz, as a share
    leading: f32 = 0, // TL
    rise: f32 = 0, // Ts
    mode: u8 = mode_fill, // Tr, `mode_invisible_clip` at most
};

/// One glyph placed: its matrix from glyph space (an em of 1) to user space, and where
/// its advance ends there, before the current transformation: whoever reads or draws it
/// takes both on through the one it keeps (`through`).
pub const Placed = struct {
    glyph: text_font.Glyph,
    at: Matrix,
    end: Matrix,

    /// Its rendering matrix and its advance's end (9.4.4), through `ctm`.
    pub fn through(placed: Placed, ctm: Matrix) Through {
        return .{ .trm = placed.at.then(ctm), .end = placed.end.then(ctm) };
    }
};

/// A glyph placed, through a current transformation: from glyph space, and where its
/// advance ends.
pub const Through = struct { trm: Matrix, end: Matrix };

/// The text operators that set the text state and the text object's matrices (9.3 and
/// 9.4.2): all but `Tf`, which the caller sets, and `ET`, which ends the object and
/// changes nothing read here.
pub const Setting = enum { BT, Tc, Tw, Tz, TL, Ts, Tr, Td, TD, Tm, @"T*" };
/// The text-showing operators (9.4.3).
pub const Showing = enum { Tj, @"'", @"\"", TJ };

/// A text-showing operator being shown, a glyph at a time: its strings and `TJ`'s
/// adjustments, the next of them, and the glyphs of the string being shown.
pub const Show = struct {
    items: []const Object,
    index: u32 = 0,
    glyphs: ?text_font.Glyphs = null,
};

/// The text object's matrices: the text matrix and the start of its line.
pub const Machine = struct {
    tm: Matrix = .{},
    tlm: Matrix = .{},

    /// Applies text operator `operator` with its `operands`; one with the wrong
    /// operands changes nothing.
    pub fn apply(
        machine: *Machine,
        state: *State,
        operator: Setting,
        operands: []const Object,
    ) void {
        assert(operands.len <= content.operands_max);
        switch (operator) {
            .BT => machine.* = .{},
            .Tc => if (one(operands)) |value| {
                state.char_spacing = @floatCast(value);
            },
            .Tw => if (one(operands)) |value| {
                state.word_spacing = @floatCast(value);
            },
            .Tz => if (one(operands)) |value| {
                state.scale = @floatCast(value / percent);
            },
            .TL => if (one(operands)) |value| {
                state.leading = @floatCast(value);
            },
            .Ts => if (one(operands)) |value| {
                state.rise = @floatCast(value);
            },
            .Tr => if (one(operands)) |value| {
                // NaN fails too
                const known = value >= mode_fill and value <= mode_invisible_clip;
                state.mode = if (known) @intFromFloat(value) else mode_fill;
            },
            .Td, .TD => if (operands.len == 2) {
                const tx: f32 = @floatCast(operands[0].number() orelse 0);
                const ty: f32 = @floatCast(operands[1].number() orelse 0);
                if (operator == .TD) state.leading = -ty;
                machine.tlm = (Matrix{ .e = tx, .f = ty }).then(machine.tlm);
                machine.tm = machine.tlm;
            },
            .Tm => if (Matrix.of(operands)) |given| {
                machine.tlm = given;
                machine.tm = given;
            },
            .@"T*" => machine.next_line(state.*),
        }
        assert(state.mode <= mode_invisible_clip);
    }

    /// Begins text-showing operator `operator` with its `operands`: a new line first
    /// for `'` and `"`, `"`'s spacings set, and its glyphs to be placed one at a time
    /// (`show_next`), as a Type 3 glyph's description is run before the next is placed
    /// (9.6.5). One with the wrong operands shows nothing.
    pub fn show_begin(
        machine: *Machine,
        state: *State,
        operator: Showing,
        operands: []const Object,
    ) Show {
        assert(operands.len <= content.operands_max);
        assert(state.mode <= mode_invisible_clip);
        const shown: []const Object = switch (operator) {
            .Tj => if (operands.len == 1) operands else &.{},
            .@"'" => if (operands.len == 1) shown: {
                machine.next_line(state.*);
                break :shown operands;
            } else &.{},
            .@"\"" => if (operands.len == 3) shown: {
                state.word_spacing = @floatCast(operands[0].number() orelse 0);
                state.char_spacing = @floatCast(operands[1].number() orelse 0);
                machine.next_line(state.*);
                break :shown operands[2..];
            } else &.{},
            .TJ => if (operands.len == 1 and operands[0] == .array) operands[0].array else &.{},
        };
        // One string shown, but by `TJ`'s array
        if (operator != .TJ) assert(shown.len <= 1);
        return .{ .items = shown };
    }

    /// The next glyph `show` places, the text matrix moved past it, `TJ`'s adjustments
    /// before it applied; null once it has placed them all. `state` is the text state
    /// it began in.
    pub fn show_next(machine: *Machine, state: State, show: *Show) ?Placed {
        assert(show.index <= show.items.len);
        assert(state.mode <= mode_invisible_clip);
        // Each turn places a glyph, or takes the next item: a string or an adjustment
        for (0..show.items.len + 1) |_| {
            if (show.glyphs) |*glyphs| {
                if (glyphs.next()) |glyph| return machine.placed(state, glyph);
                show.glyphs = null;
            }
            if (show.index == show.items.len) return null;
            const item = show.items[show.index];
            show.index += 1;
            if (item.number()) |adjust| {
                machine.tm = adjusted(state, adjust).then(machine.tm);
            } else if (item == .string) {
                // Text with no font set draws nothing
                if (state.font) |font| show.glyphs = font.glyphs(item.string);
            }
        }
        unreachable; // Each item taken once, a turn each, and one turn to end
    }

    /// `glyph` placed where the text matrix is, its origin moved by its position vector,
    /// and the text matrix moved past its advance, the way its font sets it (9.4.4).
    fn placed(machine: *Machine, state: State, glyph: text_font.Glyph) Placed {
        assert(glyph.chars.len <= text_font.chars_max);
        const metrics = glyph.metrics;
        if (metrics.writing == .horizontal) { // Set from the origin it's drawn at
            assert(metrics.origin[0] == 0);
            assert(metrics.origin[1] == 0);
        }
        const size: Matrix = .{
            .a = state.size * state.scale,
            .d = state.size,
            .e = -metrics.origin[0] / thousandths * state.size * state.scale,
            .f = state.rise - metrics.origin[1] / thousandths * state.size,
        };
        const moved = metrics.advance / thousandths * state.size + state.char_spacing +
            if (glyph.space) state.word_spacing else 0;
        // Across, horizontal scaling widens the advance; down, it doesn't (9.4.4)
        const step: Matrix = switch (metrics.writing) {
            .horizontal => .{ .e = moved * state.scale },
            .vertical => .{ .f = moved },
        };
        const glyph_placed: Placed = .{
            .glyph = glyph,
            .at = size.then(machine.tm),
            .end = step.then(machine.tm),
        };
        machine.tm = glyph_placed.end;
        return glyph_placed;
    }

    fn next_line(machine: *Machine, state: State) void {
        machine.tlm = (Matrix{ .f = -state.leading }).then(machine.tlm);
        machine.tm = machine.tlm;
    }
};

/// The text matrix's move for `TJ`'s number `adjust`, in thousandths of the font size
/// (9.4.3), taken from the coordinate the font sets its glyphs along: a positive one
/// moves the next glyph back across, or down, horizontal scaling taken only across
/// (9.4.4).
fn adjusted(state: State, adjust: f64) Matrix {
    const moved = -adjust / thousandths * state.size;
    return switch (if (state.font) |font| font.writing() else .horizontal) {
        .horizontal => .{ .e = @floatCast(moved * state.scale) },
        .vertical => .{ .f = @floatCast(moved) },
    };
}

/// A text state operator's one number (9.3); null for any other operands.
fn one(operands: []const Object) ?f64 {
    assert(operands.len <= content.operands_max);
    if (operands.len != 1) return null;
    return operands[0].number();
}
