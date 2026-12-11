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

/// The most pixels a picture is decoded to at its own size: past it, a size at random
/// instead, as a small file can say it's of hundreds of megapixels.
const own_pixels_max = side_max * side_max;

/// The picture's own size at `scale`, half the time, when it says one no larger than
/// `own_pixels_max`; else a size at random.
pub fn own_or_any(
    random: std.Random,
    own: ?core.rows.Size,
    scale: core.decoded.Scale,
) core.rows.Size {
    const whole = own orelse return any_size(random);
    const size = at_scale(whole, scale);
    const small = @as(u64, size.width) * size.height <= own_pixels_max;
    return if (small and random.boolean()) size else any_size(random);
}

/// A picture's size at `scale`, as its decoder makes it: each side divided, rounded up.
pub fn at_scale(whole: core.rows.Size, scale: core.decoded.Scale) core.rows.Size {
    assert(whole.width > 0);
    assert(whole.height > 0);
    const size = core.rows.Size{
        .width = @intCast(core.arithmetic.div_ceil(u64, whole.width, scale.divisor())),
        .height = @intCast(core.arithmetic.div_ceil(u64, whole.height, scale.divisor())),
    };
    assert(size.width > 0);
    assert(size.height > 0);
    return size;
}

/// How a picture is decoded straight: at a scale, its components read as a JPEG's are
/// asked to be (a PNG's are read as they are, whatever's asked).
pub const Reading = struct {
    scale: core.decoded.Scale,
    colour: core.decoded.ColourReading,
};

/// A decoder's rows, the way each format's is called.
pub const Decode = *const fn (
    work: *core.workspace.Workspace,
    data: []const u8,
    sink: *core.rows.Sink,
    reading: Reading,
) bool;

/// A picture decoded straight: its grays at the size asked, and the size its decoder
/// gave its rows at, which its header says.
pub const Decoded = struct { pixels: []u8, source: core.rows.Size };

/// The picture's grays decoded straight as `reading` says, to `size`, its working
/// memory in a workspace as the app's: null when it's refused, the sink then as it
/// was given.
pub fn decoded_at(
    gpa: std.mem.Allocator,
    decode: Decode,
    data: []const u8,
    reading: Reading,
    size: core.rows.Size,
) ?Decoded {
    assert(size.width > 0);
    assert(size.height > 0);
    var work = core.workspace.Workspace.init(gpa, core.workspace.bytes_max);
    defer work.reset();
    var sink = core.rows.Sink{ .size = size, .out = gpa };
    if (!decode(&work, data, &sink, reading)) {
        assert(sink.mode == .waiting);
        return null;
    }
    const source = sink.source;
    const pixels = sink.finish();
    assert(pixels.len == @as(u64, size.width) * size.height);
    assert(source.width > 0);
    return .{ .pixels = pixels, .source = source };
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
    // Read as a book's pictures are, or as a PDF says
    const colour = random.enumValue(core.decoded.ColourReading);
    const plain = asked(gpa, .{ .bytes = input, .colour = colour }, ask);
    defer if (plain) |pixels| gpa.free(pixels);
    var deflated: std.ArrayList(u8) = .empty;
    defer deflated.deinit(gpa);
    try deflate.write(gpa, random, input, &deflated);
    const source = image.Encoded{
        .bytes = deflated.items,
        .inflate_to = @intCast(input.len),
        .colour = colour,
    };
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
            const own = image.decode_gray_from(gpa, source, most) catch return null;
            assert(@as(u64, own.width) * own.height <= most);
            return own.pixels;
        },
    }
}
