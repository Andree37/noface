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
pub const mode_invisible = 3;
/// The first mode adding the glyphs to the clip: each from it is the mode this many
/// below it, clipping too.
pub const mode_clip_from = 4;
pub const mode_invisible_clip = 7;

comptime {
    assert(mode_invisible_clip == mode_clip_from + mode_invisible);
    assert(mode_fill < mode_invisible);
}
/// Glyph widths and `TJ`'s adjustments are in thousandths of a unit of text space
/// (9.2.4, 9.4.3); `Tz` is a percentage (9.3.4).
const thousandths = 1000;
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

    /// Applies text-showing operator `operator` with its `operands`, calling
    /// `sink.glyph` for each glyph it places; one with the wrong operands shows nothing.
    pub fn show_op(
        machine: *Machine,
        state: *State,
        operator: Showing,
        operands: []const Object,
        sink: anytype,
    ) !void {
        assert(operands.len <= content.operands_max);
        assert(state.mode <= mode_invisible_clip);
        switch (operator) {
            .Tj => if (operands.len == 1) try machine.show(state.*, operands[0], sink),
            .@"'" => if (operands.len == 1) {
                machine.next_line(state.*);
                try machine.show(state.*, operands[0], sink);
            },
            .@"\"" => if (operands.len == 3) {
                state.word_spacing = @floatCast(operands[0].number() orelse 0);
                state.char_spacing = @floatCast(operands[1].number() orelse 0);
                machine.next_line(state.*);
                try machine.show(state.*, operands[2], sink);
            },
            .TJ => if (operands.len == 1 and operands[0] == .array) {
                for (operands[0].array) |item| {
                    if (item.number()) |adjust| {
                        const tx: f32 =
                            @floatCast(-adjust / thousandths * state.size * state.scale);
                        machine.tm = (Matrix{ .e = tx }).then(machine.tm);
                    } else try machine.show(state.*, item, sink);
                }
            },
        }
    }

    fn next_line(machine: *Machine, state: State) void {
        machine.tlm = (Matrix{ .f = -state.leading }).then(machine.tlm);
        machine.tm = machine.tlm;
    }

    /// A string's glyphs placed in turn, the text matrix moved past each.
    fn show(machine: *Machine, state: State, string: Object, sink: anytype) !void {
        if (string != .string) return;
        const font = state.font orelse return; // Text with no font set draws nothing
        assert(state.mode <= mode_invisible_clip);
        var glyphs = font.glyphs(string.string);
        const size: Matrix = .{ .a = state.size * state.scale, .d = state.size, .f = state.rise };
        for (0..string.string.len) |_| {
            const glyph = glyphs.next() orelse break;
            assert(glyph.chars.len <= text_font.chars_max);
            const advance = (glyph.width / thousandths * state.size + state.char_spacing +
                if (glyph.space) state.word_spacing else 0) * state.scale;
            const step: Matrix = .{ .e = advance };
            try sink.glyph(.{
                .glyph = glyph,
                .at = size.then(machine.tm),
                .end = step.then(machine.tm),
            });
            machine.tm = step.then(machine.tm);
        }
    }
};

/// A text state operator's one number (9.3); null for any other operands.
fn one(operands: []const Object) ?f64 {
    assert(operands.len <= content.operands_max);
    if (operands.len != 1) return null;
    return operands[0].number();
}
