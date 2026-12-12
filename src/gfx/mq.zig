//! The MQ arithmetic decoder: ITU-T T.800 | ISO/IEC 15444-1 Annex C, which ITU-T T.88 |
//! ISO/IEC 14492 Annex E defines alike (the same probability estimation table, the same
//! DECODE, RENORMD, BYTEIN and INITDEC, in the same register conventions). JPEG 2000's
//! code-blocks (jpx_blocks.zig) and JBIG2's regions and integers (pdf/jbig2*.zig) decode
//! through it, each with contexts of their own. Lent to pdf/ (tools/check/boundaries.zig
//! `lent`), so one decoder serves both.
//!
//! The bytes given are read no further than their end: 0xff past it, as both annexes
//! have the decoder do (T.800 C.3.4, T.88 E.3.4), so damaged data decodes to some
//! symbols, never past its buffer.
const std = @import("std");
const assert = std.debug.assert;

/// A context's state: its more probable symbol and its index into `states`, in a byte,
/// which is its index into `steps`. A context starts at the state its decoding procedure
/// gives it, its more probable symbol 0 (T.88 E.3.7, T.800 table D.7).
pub const Context = packed struct(u8) { more_probable: u1, state: u7 };

/// A context at its first state, as each of JBIG2's starts (E.3.7, "reset to zero").
pub const reset: Context = .{ .state = 0, .more_probable = 0 };

/// A row of the probability estimation table (T.800 table C.2, T.88 table E.1): the less
/// probable symbol's probability, the state after the more and the less probable symbol,
/// and whether the less probable one switches which symbol is more probable.
const State = struct { qe: u16, next_more: u8, next_less: u8, switches: bool };

fn row(qe: u16, next_more: u8, next_less: u8, switches: u1) State {
    return .{ .qe = qe, .next_more = next_more, .next_less = next_less, .switches = switches == 1 };
}

const states = [_]State{
    row(0x5601, 1, 1, 1),   row(0x3401, 2, 6, 0),   row(0x1801, 3, 9, 0),
    row(0x0ac1, 4, 12, 0),  row(0x0521, 5, 29, 0),  row(0x0221, 38, 33, 0),
    row(0x5601, 7, 6, 1),   row(0x5401, 8, 14, 0),  row(0x4801, 9, 14, 0),
    row(0x3801, 10, 14, 0), row(0x3001, 11, 17, 0), row(0x2401, 12, 18, 0),
    row(0x1c01, 13, 20, 0), row(0x1601, 29, 21, 0), row(0x5601, 15, 14, 1),
    row(0x5401, 16, 14, 0), row(0x5101, 17, 15, 0), row(0x4801, 18, 16, 0),
    row(0x3801, 19, 17, 0), row(0x3401, 20, 18, 0), row(0x3001, 21, 19, 0),
    row(0x2801, 22, 19, 0), row(0x2401, 23, 20, 0), row(0x2201, 24, 21, 0),
    row(0x1c01, 25, 22, 0), row(0x1801, 26, 23, 0), row(0x1601, 27, 24, 0),
    row(0x1401, 28, 25, 0), row(0x1201, 29, 26, 0), row(0x1101, 30, 27, 0),
    row(0x0ac1, 31, 28, 0), row(0x09c1, 32, 29, 0), row(0x08a1, 33, 30, 0),
    row(0x0521, 34, 31, 0), row(0x0441, 35, 32, 0), row(0x02a1, 36, 33, 0),
    row(0x0221, 37, 34, 0), row(0x0141, 38, 35, 0), row(0x0111, 39, 36, 0),
    row(0x0085, 40, 37, 0), row(0x0049, 41, 38, 0), row(0x0025, 42, 39, 0),
    row(0x0015, 43, 40, 0), row(0x0009, 44, 41, 0), row(0x0005, 45, 42, 0),
    row(0x0001, 45, 43, 0), row(0x5601, 46, 46, 0),
};

comptime {
    assert(states.len == 47);
    for (states) |state| {
        assert(state.next_more < states.len);
        assert(state.next_less < states.len);
    }
}

/// A context's step on from each of its values (a `Context`'s byte): the less probable
/// symbol's probability, and the context after the more and the less probable symbol,
/// its more probable symbol switched where its state says (C.3.2, E.3.2). One read a
/// decision, where `states` and the switch took three.
const Step = struct { qe: u16, after_more: Context, after_less: Context };

const steps: [256]Step = made: {
    var made: [256]Step = @splat(.{ .qe = 0, .after_more = reset, .after_less = reset });
    for (states, 0..) |state, index| {
        for ([2]u1{ 0, 1 }) |more_probable| {
            const context: Context = .{ .more_probable = more_probable, .state = index };
            const switched = if (state.switches) 1 - more_probable else more_probable;
            made[@as(u8, @bitCast(context))] = .{
                .qe = state.qe,
                .after_more = .{ .more_probable = more_probable, .state = state.next_more },
                .after_less = .{ .more_probable = switched, .state = state.next_less },
            };
        }
    }
    // Every step from a state leads to a state: a context never leaves the table
    for (made) |step| {
        assert(step.after_more.state < states.len);
        assert(step.after_less.state < states.len);
    }
    break :made made;
};

/// The byte a marker's second byte is above (T.800 C.3.4, T.88 E.3.4): the end of the
/// coded data.
const marker_least = 0x8f;
/// The interval's least register value, below which it's renormalised (C.3.2, E.3.2).
const interval_half = 0x8000;

/// The decoder's registers (T.800 figure C.15's, T.88 E.3.1's conventions): C, A, CT and
/// the byte pointer, over one stretch of coded bytes, 0xff past their end, decoding in
/// the contexts lent. A decoding that moves between sets of contexts (JBIG2's
/// procedures, each with its own) sets `contexts` to the set its next decisions are in.
/// It counts the work it does, for a caller that pays for it as it goes (a PDF page's
/// JBIG2 picture): each decision, and each renormalisation, which costs a few.
pub const Decoder = struct {
    bytes: []const u8,
    at: u32,
    c: u32,
    a: u32,
    ct: u32,
    contexts: []Context,
    decisions: u64 = 0,
    renormalisations: u64 = 0,

    /// INITDEC (C.3.5, E.3.5): ready to decode `bytes` in `contexts`.
    pub fn init(bytes: []const u8, contexts: []Context) Decoder {
        assert(bytes.len <= std.math.maxInt(u32));
        assert(contexts.len > 0);
        var mq: Decoder = .{
            .bytes = bytes,
            .at = 0,
            .c = 0,
            .a = 0,
            .ct = 0,
            .contexts = contexts,
        };
        mq.c = @as(u32, mq.byte(0)) << 16;
        mq.byte_in();
        mq.c <<= 7;
        mq.ct -= 7;
        mq.a = interval_half;
        assert(mq.ct <= 8);
        return mq;
    }

    /// The coded byte at `index`: 0xff past their end (C.3.4, E.3.4).
    fn byte(mq: *const Decoder, index: u32) u8 {
        return if (index < mq.bytes.len) mq.bytes[index] else 0xff;
    }

    /// BYTEIN (C.3.4, E.3.4): a byte after 0xff gives seven bits, and a marker none.
    fn byte_in(mq: *Decoder) void {
        assert(mq.at <= mq.bytes.len);
        if (mq.byte(mq.at) == 0xff) {
            if (mq.byte(mq.at + 1) > marker_least) {
                mq.c +%= 0xff00;
                mq.ct = 8;
            } else {
                mq.at += 1;
                mq.c +%= @as(u32, mq.byte(mq.at)) << 9;
                mq.ct = 7;
            }
        } else {
            mq.at += 1;
            mq.c +%= @as(u32, mq.byte(mq.at)) << 8;
            mq.ct = 8;
        }
        assert(mq.at <= mq.bytes.len);
    }

    /// DECODE (C.3.2, E.3.2): a symbol in context `index`, counted in `decisions`.
    pub inline fn decode(mq: *Decoder, index: u32) u1 {
        mq.decisions +%= 1; // A count no decoding nears 2^64 of
        return mq.decide(index);
    }

    /// DECODE (C.3.2, E.3.2), a symbol in context `index`, uncounted: for a caller that
    /// counts its decisions in bulk (`counted`), as a JBIG2 row of pixels does, or by its
    /// own measure, as a JPEG 2000 code-block's passes do (gfx/jpx.zig). Counting each
    /// costs the device a sixteenth of a scan's decoding.
    pub inline fn decide(mq: *Decoder, index: u32) u1 {
        assert(index < mq.contexts.len);
        assert(mq.a >= interval_half);
        const context = &mq.contexts[index];
        const step = steps[@as(u8, @bitCast(context.*))];
        const more_probable = context.more_probable;
        mq.a -= step.qe;
        var symbol: u1 = undefined;
        if ((mq.c >> 16) < step.qe) {
            // LPS_EXCHANGE: the lower interval's
            if (mq.a < step.qe) {
                symbol = more_probable;
                context.* = step.after_more;
            } else {
                symbol = 1 - more_probable;
                context.* = step.after_less;
            }
            mq.a = step.qe;
        } else {
            mq.c -%= @as(u32, step.qe) << 16;
            if (mq.a >= interval_half) return more_probable;
            // MPS_EXCHANGE: the upper interval's
            if (mq.a < step.qe) {
                symbol = 1 - more_probable;
                context.* = step.after_less;
            } else {
                symbol = more_probable;
                context.* = step.after_more;
            }
        }
        mq.renormalise();
        return symbol;
    }

    /// Whether the next `count` decisions in context `index` all give `symbol`, its more
    /// probable symbol, without the interval falling under half: then they're taken at
    /// once, and true; else none is taken. Each such decision (C.3.2's MPS path, no
    /// RENORMD) takes Qe from A and from C's high half and leaves the context as it was,
    /// so `count` of them take `count` Qe from each, as many decisions one at a time
    /// would. Left for the caller to count (`counted`), as `decide`'s are.
    pub inline fn more_probable_run(mq: *Decoder, index: u32, count: u32, symbol: u1) bool {
        assert(count > 0);
        assert(mq.a >= interval_half);
        const context = mq.contexts[index];
        if (context.more_probable != symbol) return false;
        const taken = @as(u32, steps[@as(u8, @bitCast(context))].qe) * count;
        // Each of them in the upper interval, and A at half or more after the last
        if (taken > mq.c >> 16) return false;
        if (taken > mq.a - interval_half) return false;
        mq.a -= taken;
        mq.c -= taken << 16;
        assert(mq.a >= interval_half);
        return true;
    }

    /// `decisions` decided (`decide`) since the decoder last counted, counted.
    pub fn counted(mq: *Decoder, decisions: u64) void {
        assert(decisions <= std.math.maxInt(u64) - mq.decisions); // None nears 2^64
        mq.decisions += decisions;
    }

    /// RENORMD (C.3.3, E.3.3): the interval doubled until it's at least half again.
    /// The doublings are made as many at once as the bits left in C allow, a byte read
    /// in between.
    inline fn renormalise(mq: *Decoder) void {
        mq.renormalisations += 1;
        assert(mq.a > 0);
        assert(mq.a < interval_half);
        // A is never 0 (Qe never is, nor A - Qe when kept): at most 15 doublings, each
        // turn but the last taking all of CT's bits
        var doublings: u32 = @clz(@as(u16, @intCast(mq.a)));
        for (0..16) |_| {
            if (mq.ct == 0) mq.byte_in();
            const now = @min(doublings, mq.ct);
            mq.a <<= @intCast(now);
            mq.c <<= @intCast(now);
            mq.ct -= now;
            doublings -= now;
            if (doublings == 0) break;
        } else unreachable;
        assert(mq.a >= interval_half);
        assert(mq.a < 2 * interval_half);
    }
};

test "the MQ decoder decodes T.88 H.2's and T.800's own test sequence" {
    // The example of ITU-T T.88 H.2 and T.800 J.10's encoder test: 256 bits coded in
    // context 0 from its first state, which every MQ decoder reproduces
    const coded = [_]u8{
        0x84, 0xc7, 0x3b, 0xfc, 0xe1, 0xa1, 0x43, 0x04, 0x02, 0x20, 0x00, 0x00, 0x41, 0x0d,
        0xbb, 0x86, 0xf4, 0x31, 0x7f, 0xff, 0x88, 0xff, 0x37, 0x47, 0x1a, 0xdb, 0x6a, 0xdf,
        0xff, 0xac,
    };
    const expected = [_]u8{
        0x00, 0x02, 0x00, 0x51, 0x00, 0x00, 0x00, 0xc0, 0x03, 0x52, 0x87, 0x2a, 0xaa, 0xaa,
        0xaa, 0xaa, 0x82, 0xc0, 0x20, 0x00, 0xfc, 0xd7, 0x9e, 0xf6, 0xbf, 0x7f, 0xed, 0x90,
        0x4f, 0x46, 0xa3, 0xbf,
    };
    var contexts: [1]Context = .{reset};
    var mq: Decoder = .init(&coded, &contexts);
    for (expected) |byte_expected| {
        var decoded: u8 = 0;
        for (0..8) |_| decoded = decoded << 1 | mq.decode(0);
        try std.testing.expectEqual(byte_expected, decoded);
    }
}
