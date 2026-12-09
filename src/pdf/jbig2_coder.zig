//! How a JBIG2 segment's values are coded (ITU-T T.88 | ISO/IEC 14492): by arithmetic
//! coding, each kind of value through its own integer decoding procedure (Annex A), its
//! symbol IDs through IAID, its bitmaps through the generic and refinement contexts
//! (6.2, 6.3); or by Huffman coding, each kind of value through the table the segment
//! selects (Annex B), its symbol IDs by their own table or fixed-length codes, a
//! refinement's bitmap arithmetically coded in bytes of its own (6.4.11). The symbol
//! dictionary and text region procedures (jbig2_symbols.zig) read every value through
//! it, whichever coding their segment uses.
const std = @import("std");
const assert = std.debug.assert;
const mq = @import("../gfx/mq.zig");
const bits_mod = @import("bits.zig");
const bitmap = @import("jbig2_bitmap.zig");
const generic = @import("jbig2_generic.zig");
const huffman = @import("jbig2_huffman.zig");
const integer = @import("jbig2_integer.zig");
const Bits = bits_mod.Bits;
const Bitmap = bitmap.Bitmap;
const Memory = bitmap.Memory;
const Work = bitmap.Work;
const Error = bitmap.Error;
const Table = huffman.Table;

/// The kinds of value the symbol procedures decode, each through its own arithmetic
/// integer decoding procedure (A.1) or Huffman table (7.4.2.1.6, 7.4.3.1.6).
pub const Field = enum {
    /// IADH, SDHUFFDH: a height class's delta height.
    delta_height,
    /// IADW, SDHUFFDW: a symbol's delta width.
    delta_width,
    /// SDHUFFBMSIZE: a height class collective bitmap's size (Huffman only).
    bitmap_size,
    /// IAAI, SDHUFFAGGINST: the symbol instances of an aggregation.
    aggregated,
    /// IAEX, table B.1: a run of export flags.
    export_run,
    /// IAFS, SBHUFFFS: a strip's first S coordinate.
    first_s,
    /// IADS, SBHUFFDS: a later instance's delta S.
    delta_s,
    /// IADT, SBHUFFDT: a strip's delta T.
    delta_t,
    /// IAIT: an instance's T in its strip (Huffman reads its bits plain).
    instance_t,
    /// IARI: whether an instance is refined (Huffman reads its bit plain).
    refined,
    /// IARDW, SBHUFFRDW and so on: a refinement's delta width, height, X and Y.
    refinement_width,
    refinement_height,
    refinement_x,
    refinement_y,
    /// SBHUFFRSIZE: a refinement's bitmap data size (Huffman only).
    refinement_size,
};

/// A segment's arithmetic decoding: one decoder over its data, the integer procedures'
/// contexts, IAID's, and the generic and refinement contexts, each reset as the
/// segment begins (E.3.7, 7.4.2.2 steps 3 to 5, 7.4.3.2 step 3).
pub const Arithmetic = struct {
    decoder: mq.Decoder,
    work: *Work,
    integers: std.EnumArray(Field, integer.Integer),
    id: integer.SymbolId,
    generic: []mq.Context,
    refinement: []mq.Context,
};

/// A segment's Huffman decoding: its data's bits, the table of each kind of value, its
/// symbol IDs' codes, and the refinement contexts each refined bitmap's own bytes are
/// decoded in.
pub const Huffman = struct {
    bits: Bits,
    work: *Work,
    tables: std.EnumArray(Field, ?*const Table),
    ids: Ids,
    refinement: []mq.Context,

    /// A symbol ID's codes: a text region segment's table (7.4.3.1.7), or, in a symbol
    /// dictionary's aggregations, codes of a fixed length, each its ID (6.5.8.2.3).
    pub const Ids = union(enum) { table: *const Table, fixed: u5 };
};

/// The coding a segment's values are read through.
pub const Coder = union(enum) {
    arithmetic: *Arithmetic,
    huffman: *Huffman,

    /// A value of kind `field`: null for the out-of-band value. `Damaged` for a kind a
    /// Huffman segment selects no table for.
    pub fn value(coder: Coder, field: Field) Error!?i32 {
        return switch (coder) {
            .arithmetic => |arithmetic| {
                const procedure = arithmetic.integers.getPtr(field);
                const decoded = try procedure.decode(&arithmetic.decoder);
                try arithmetic.work.arithmetic(&arithmetic.decoder);
                assert(arithmetic.decoder.decisions == 0); // Paid for
                return decoded;
            },
            .huffman => |coded| {
                const table = coded.tables.get(field) orelse return error.Damaged;
                const at = coded.bits.at;
                const decoded = try table.decode(&coded.bits);
                assert(coded.bits.at > at); // A code a bit at least
                try coded.work.spend(coded.bits.at - at); // A bit a piece
                return decoded;
            },
        };
    }

    /// A value of kind `field` that can't be out of band: `Damaged` when it is.
    pub fn number(coder: Coder, field: Field) Error!i32 {
        return try coder.value(field) orelse error.Damaged;
    }

    /// A symbol instance's T within its strip of `strips` (6.4.9): none to decode for
    /// strips of one, `log_strips` plain bits, or IAIT.
    pub fn instance_t(coder: Coder, log_strips: u2) Error!i32 {
        if (log_strips == 0) return 0;
        return switch (coder) {
            .arithmetic => coder.number(.instance_t),
            .huffman => |coded| @intCast(try plain(&coded.bits, log_strips)),
        };
    }

    /// Whether a symbol instance is refined (6.4.11): a plain bit, or IARI.
    pub fn refined(coder: Coder) Error!bool {
        return switch (coder) {
            .arithmetic => try coder.number(.refined) != 0,
            .huffman => |coded| try plain(&coded.bits, 1) == 1,
        };
    }

    /// A symbol ID (6.4.10): its code in the segment's table, its fixed-length bits, or
    /// IAID.
    pub fn symbol_id(coder: Coder) Error!u32 {
        return switch (coder) {
            .arithmetic => |arithmetic| {
                const id = arithmetic.id.decode(&arithmetic.decoder);
                try arithmetic.work.arithmetic(&arithmetic.decoder);
                assert(arithmetic.decoder.decisions == 0); // Paid for
                return id;
            },
            .huffman => |coded| {
                const at = coded.bits.at;
                const id: u32 = switch (coded.ids) {
                    .table => |table| id: {
                        const index = try table.decode(&coded.bits) orelse return error.Damaged;
                        break :id @intCast(index); // A line's own index (7.4.3.1.7)
                    },
                    .fixed => |length| try plain(&coded.bits, length),
                };
                assert(coded.bits.at >= at);
                try coded.work.spend(coded.bits.at - at); // A bit a piece
                return id;
            },
        };
    }

    /// A refinement region decoded (6.3) into `region`: in the segment's own decoding,
    /// or, Huffman coded, from its size's bytes, which come next (6.4.11 steps 5 to 7).
    pub fn refine(coder: Coder, region: *Bitmap, params: *const generic.Refinement) Error!void {
        const reference = params.reference;
        assert(reference.bytes.len == @as(u64, reference.stride) * reference.height);
        switch (coder) {
            .arithmetic => |arithmetic| {
                const decoder = &arithmetic.decoder;
                const contexts = arithmetic.refinement;
                try generic.decode_refinement(decoder, contexts, region, params, arithmetic.work);
            },
            .huffman => |coded| {
                const size = try coder.number(.refinement_size);
                if (size < 0) return error.Damaged;
                const data = coded.bits.bytes(@intCast(size));
                if (coded.bits.past_end()) return error.Damaged;
                const contexts = coded.refinement;
                var decoder: mq.Decoder = .init(data, contexts);
                try generic.decode_refinement(&decoder, contexts, region, params, coded.work);
            },
        }
        assert(region.bytes.len == @as(u64, region.stride) * region.height);
    }
};

/// `count` plain bits: `Damaged` past the data's end.
fn plain(bits: *Bits, count: u6) Error!u32 {
    assert(count <= bits_mod.read_bits_most);
    const read = bits.read(count);
    if (bits.past_end()) return error.Damaged;
    assert(count == 32 or read < @as(u64, 1) << @intCast(count));
    return read;
}
