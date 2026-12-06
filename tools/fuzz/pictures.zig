//! What the JPEG and PNG fuzzing share: a picture's decoder run straight at a scale and
//! size, and the picture layer the app draws with, which picks a decoder by the
//! picture's first bytes, kept as it is and deflated as a book may keep it.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const deflate = @import("deflate.zig");

const image = core.cover;

/// The longest side a picture is asked for at random: past a cover's, short of slow.
const side_max = 300;
/// The most pixels `decode_gray_from` is allowed at random: down to a single one.
const pixels_max = 4000;

/// A size a picture may be drawn at: any, its shape or not.
pub fn any_size(random: std.Random) core.rows.Size {
    const size = core.rows.Size{
        .width = 1 + random.uintLessThan(u32, side_max),
        .height = 1 + random.uintLessThan(u32, side_max),
    };
    assert(size.width > 0);
    assert(size.height > 0);
    return size;
}

/// A decoder's rows, the way each format's is called.
pub const Decode = *const fn (
    work: std.mem.Allocator,
    data: []const u8,
    sink: *core.rows.Sink,
    scale: core.cover.Scale,
) bool;

/// The picture's grays decoded straight at `scale` to `size`, its working memory in a
/// workspace as the app's: null when it's refused, the sink then as it was given.
pub fn decoded_at(
    gpa: std.mem.Allocator,
    decode: Decode,
    data: []const u8,
    scale: core.cover.Scale,
    size: core.rows.Size,
) ?[]u8 {
    assert(size.width > 0);
    assert(size.height > 0);
    var work = core.workspace.Workspace.init(gpa, core.workspace.bytes_max);
    defer work.reset();
    var sink = core.rows.Sink{ .size = size, .out = gpa };
    if (!decode(work.allocator(), data, &sink, scale)) {
        assert(sink.mode == .waiting);
        return null;
    }
    const pixels = sink.finish();
    assert(pixels.len == @as(u64, size.width) * size.height);
    return pixels;
}

/// The ways the app asks the picture layer for a picture.
const Ask = union(enum) {
    /// Prepared at a size, dithered.
    prepared: core.rows.Size,
    /// As large as fits a box.
    fitted: core.rows.Size,
    /// At its own size, or smaller to keep within this many pixels.
    own: u64,
};

/// `input` through the picture layer as the app asks for a picture, and deflated in a
/// random block structure as a book may keep it, which must come out exactly as the
/// picture kept as it is, or be refused alike.
pub fn through_image(
    gpa: std.mem.Allocator,
    random: std.Random,
    input: []const u8,
) !common.Outcome {
    assert(input.len <= std.math.maxInt(u32));
    const ask: Ask = switch (random.uintLessThan(u8, 3)) {
        0 => .{ .prepared = any_size(random) },
        1 => .{ .fitted = any_size(random) },
        else => .{ .own = 1 + random.uintLessThan(u64, pixels_max) },
    };
    const plain = asked(gpa, .{ .bytes = input }, ask);
    defer if (plain) |pixels| gpa.free(pixels);
    var deflated: std.ArrayList(u8) = .empty;
    defer deflated.deinit(gpa);
    try deflate.write(gpa, random, input, &deflated);
    const source = image.Encoded{ .bytes = deflated.items, .inflate_to = @intCast(input.len) };
    const inflated = asked(gpa, source, ask);
    defer if (inflated) |pixels| gpa.free(pixels);
    assert((plain == null) == (inflated == null));
    if (plain) |pixels| assert(std.mem.eql(u8, pixels, inflated.?));
    return if (plain == null) .refused else .read;
}

/// The picture's pixels as `ask` asks for them, or null when it's refused. Memory is
/// never short here: the decoders' region is far larger than any picture made.
fn asked(gpa: std.mem.Allocator, source: image.Encoded, ask: Ask) ?[]u8 {
    switch (ask) {
        .prepared => |size| {
            const ready = image.prepare_from(gpa, source, size) catch return null;
            assert(ready.len == @as(u64, size.width) * size.height);
            return ready;
        },
        .fitted => |box| {
            const fitted = image.decode_fitted(gpa, source, box) catch return null;
            assert(fitted.width <= box.width);
            assert(fitted.height <= box.height);
            return fitted.pixels;
        },
        .own => |most| {
            const own = image.decode_gray_from(gpa, source, most) orelse return null;
            assert(@as(u64, own.width) * own.height <= most);
            return own.pixels;
        },
    }
}
