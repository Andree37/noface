//! The band under each frame of the tour that names what it shows: white on black, the
//! caption at its left and, at its right, how the part's time was changed when it was.
//! Drawn by noface's own text code in Liberation Sans Bold, the sans face noface carries
//! for PDFs (src/render/stand_in/, THIRD_PARTY_NOTICES.md).
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const gif = @import("gif.zig");
const Font = core.font.Font;
const Page = core.page.Page;

const face = @embedFile("caption_face");

/// The band is this share of the frame's width tall: one line of caption, as large as
/// the screen's own headings look once the GIF is shown at the README's width.
const band_per_width = 0.09;
/// The caption's letters are this share of the band tall, and it starts this share of
/// the band in from either side.
const text_per_band = 0.46;
const inset_per_band = 0.4;
/// How the note at the right is set apart from the caption: lighter.
const note_shade = 0x70;

pub const Band = struct {
    font: Font,
    width: u32,
    height: u32,
    inset: f32,
    /// The band drawn as gray, dark text on white, then turned into palette entries.
    gray: []u8,
    /// The band as palette entries, light text on black.
    indices: []u8,

    pub fn init(gpa: std.mem.Allocator, width: u32) !Band {
        assert(width > 0);
        const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(width)) * band_per_width));
        const height_f: f32 = @floatFromInt(height);
        const band: Band = .{
            .font = try Font.init(face, height_f * text_per_band, 1),
            .width = width,
            .height = height,
            .inset = height_f * inset_per_band,
            .gray = try gpa.alloc(u8, width * height),
            .indices = try gpa.alloc(u8, width * height),
        };
        assert(band.height > band.font.cap_height);
        return band;
    }

    /// Draws `caption`, and `note` at the right when it isn't empty: the caption must
    /// leave the note room, or it's refused.
    pub fn draw(band: *Band, caption: []const u8, note: []const u8) !void {
        assert(caption.len > 0);
        assert(band.gray.len == band.indices.len);
        const page: Page = .{
            .buf = band.gray,
            .width = band.width,
            .height = band.height,
            .stride = band.width,
        };
        page.fill_rect(0, 0, band.width, band.height, 0xff);
        const baseline = band.font.centred_baseline(0, @intCast(band.height));
        const room = @as(f32, @floatFromInt(band.width)) - 2 * band.inset;
        const note_width = if (note.len > 0) try band.font.measure(note) else 0;
        // The caption, then at least an inset's gap before the note
        const gap = if (note.len > 0) band.inset else 0;
        if (try band.font.measure(caption) + gap + note_width > room) return error.CaptionTooLong;
        try band.font.draw(page, band.inset, baseline, caption);
        if (note.len > 0) {
            const note_x = @as(f32, @floatFromInt(band.width)) - band.inset - note_width;
            try band.font.draw(page, note_x, baseline, note);
            const x: u32 = @intFromFloat(note_x);
            band.font.fade(page, x, baseline, band.width - x, note_shade);
        }
        for (band.gray, band.indices) |gray, *index| index.* = gif.index_of(0xff - gray);
    }
};

test "a caption is drawn in the band, light on black, and one too long refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var band = try Band.init(arena.allocator(), 600);
    try band.draw("Your books", "");
    var lit: u32 = 0;
    for (band.indices) |index| lit += @intFromBool(index > 0);
    try std.testing.expect(lit > 0);
    try std.testing.expect(lit < band.indices.len / 4); // Mostly the black band
    try band.draw("Your books", "4× speed");
    const long = "A caption with far more words in it than the band could " ++
        "ever hold in its one line";
    try std.testing.expectError(error.CaptionTooLong, band.draw(long, ""));
}
