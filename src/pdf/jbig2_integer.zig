//! JBIG2's arithmetic integer decoding procedures (ITU-T T.88 | ISO/IEC 14492, Annex A):
//! a value as a sign and a magnitude whose bits are each decoded in a context made of
//! the bits before it (A.2, every procedure but IAID, each with 512 contexts of its own),
//! and a symbol ID as a fixed number of bits, each decoded in a context made of all
//! those before it (A.3, IAID). Each decodes through the MQ decoder (gfx/mq.zig).
const std = @import("std");
const assert = std.debug.assert;
const mq = @import("../gfx/mq.zig");
const bitmap = @import("jbig2_bitmap.zig");
const Memory = bitmap.Memory;
const Error = bitmap.Error;

/// The contexts of one procedure but IAID (A.2 step 2): PREV's rightmost nine bits.
const prev_bits = 9;
pub const contexts_count = 1 << prev_bits;
/// PREV keeps its leading 1 at the ninth bit once eight bits have been decoded (A.2 step 3).
const prev_lead = 1 << (prev_bits - 1);

/// One of the procedures of A.2 (IAAI, IADH, IADS, IADT, IADW, IAEX, IAFS, IAIT, IARDH,
/// IARDW, IARDX, IARDY, IARI): its contexts, each starting reset (E.3.7).
pub const Integer = struct {
    contexts: [contexts_count]mq.Context = @splat(mq.reset),

    /// A value (A.2): null for the out-of-band value. `Damaged` for one past 32 bits.
    pub fn decode(integer: *Integer, decoder: *mq.Decoder) Error!?i32 {
        var prev: u32 = 1;
        const sign = integer.bit(decoder, &prev);
        // Figure A.1: each 1 a wider field, the last 32 bits wide
        var magnitude: i64 = 0;
        for (fields) |field| {
            if (field.last or integer.bit(decoder, &prev) == 0) {
                magnitude = field.offset + integer.bits(decoder, &prev, field.bits);
                break;
            }
        } else unreachable; // The last field is always taken
        assert(magnitude >= 0);
        assert(prev > 1); // Bits were decoded
        if (sign == 1 and magnitude == 0) return null; // Out of band
        const value = if (sign == 1) -magnitude else magnitude;
        return std.math.cast(i32, value) orelse error.Damaged;
    }

    /// A bit, decoded in the context PREV names, then put into PREV (A.2 steps 2 and 3).
    fn bit(integer: *Integer, decoder: *mq.Decoder, prev: *u32) u1 {
        assert(prev.* > 0);
        assert(prev.* < contexts_count);
        decoder.contexts = &integer.contexts;
        const decided = decoder.decode(prev.*);
        prev.* = if (prev.* < prev_lead)
            prev.* << 1 | decided
        else
            ((prev.* << 1 | decided) & (contexts_count - 1)) | prev_lead;
        return decided;
    }

    /// `count` bits, the first the highest.
    fn bits(integer: *Integer, decoder: *mq.Decoder, prev: *u32, count: u6) i64 {
        assert(count <= 32);
        var value: i64 = 0;
        for (0..count) |_| value = value << 1 | integer.bit(decoder, prev);
        assert(value < @as(i64, 1) << count);
        return value;
    }
};

/// Figure A.1's fields: after a 0 at each turn, so many bits more, added to the offset;
/// the last taken after five 1s.
const Field = struct { bits: u6, offset: i64, last: bool = false };
const fields = [_]Field{
    .{ .bits = 2, .offset = 0 },
    .{ .bits = 4, .offset = 4 },
    .{ .bits = 6, .offset = 20 },
    .{ .bits = 8, .offset = 84 },
    .{ .bits = 12, .offset = 340 },
    .{ .bits = 32, .offset = 4436, .last = true },
};

comptime {
    // Each field's values follow the last's (table A.1)
    for (fields[0 .. fields.len - 1], fields[1..]) |field, next| {
        assert(field.offset + (1 << field.bits) == next.offset);
    }
}

/// IAID (A.3): a symbol ID of `code_length` bits, each decoded in a context made of all
/// those before it and a leading 1, `1 << code_length` contexts in all.
pub const SymbolId = struct {
    code_length: u5,
    contexts: []mq.Context,

    /// The procedure for IDs of `code_length` bits, its contexts in `memory`.
    pub fn init(memory: *Memory, code_length: u5) Error!SymbolId {
        const contexts = try memory.alloc(mq.Context, @as(u64, 1) << code_length);
        @memset(contexts, mq.reset);
        assert(contexts.len == @as(u64, 1) << code_length);
        return .{ .code_length = code_length, .contexts = contexts };
    }

    /// An ID (A.3 steps 1 to 4): its bits, PREV with its leading 1 cleared.
    pub fn decode(id: *SymbolId, decoder: *mq.Decoder) u32 {
        decoder.contexts = id.contexts;
        var prev: u64 = 1;
        for (0..id.code_length) |_| {
            assert(prev < id.contexts.len);
            prev = prev << 1 | decoder.decode(@intCast(prev));
        }
        const value = prev - (@as(u64, 1) << id.code_length);
        assert(value < @as(u64, 1) << id.code_length);
        return @intCast(value);
    }
};

/// The bits a symbol ID takes for `count` symbols: the base-2 logarithm, rounded up
/// (7.4.3.2 table 31, 6.5.8.2.3). Null past 31 bits, more symbols than a count holds.
pub fn code_length_of(count: u64) ?u5 {
    if (count <= 1) return 0;
    const length = std.math.log2_int_ceil(u64, count);
    if (length > std.math.maxInt(u5)) return null;
    assert(@as(u64, 1) << @intCast(length) >= count);
    return @intCast(length);
}

test "the code length of a symbol count is its base-2 logarithm, rounded up" {
    try std.testing.expectEqual(@as(?u5, 0), code_length_of(1));
    try std.testing.expectEqual(@as(?u5, 1), code_length_of(2));
    try std.testing.expectEqual(@as(?u5, 2), code_length_of(3));
    try std.testing.expectEqual(@as(?u5, 10), code_length_of(1024));
    try std.testing.expectEqual(@as(?u5, 11), code_length_of(1025));
}
