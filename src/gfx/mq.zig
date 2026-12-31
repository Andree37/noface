//! The MQ arithmetic decoder of JPEG 2000 (ITU-T T.800, annex C) and JBIG2 (ITU-T T.88,
//! annex E), which define one alike: lent to pdf/, so one decoder serves both. Past the end
//! of its bytes it reads 0xff (T.800 C.3.4, T.88 E.3.4), so damaged data decodes to some
//! symbols.
const std = @import("std");
const assert = std.debug.assert;

/// A context's state: its more probable symbol and its index into `states`, in a byte,
/// which is its index into `steps` (T.88 E.3.7, T.800 table D.7).
pub const Context = packed struct(u8) { more_probable: u1, state: u7 };

/// A context at its first state, as each of JBIG2's starts (E.3.7, "reset to zero").
pub const reset: Context = .{ .state = 0, .more_probable = 0 };

/// A row of the probability estimation table (T.800 table C.2, T.88 table E.1): the less
/// probable symbol's probability, the states after either, and whether they switch.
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

/// A context's step on from each of its values, `State` and its switch in one read: the less
/// probable symbol's probability, and the context after either symbol (C.3.2, E.3.2).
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

/// The decoder's registers (T.800 figure C.15, T.88 E.3.1), C, A, CT and the byte pointer,
/// decoding in the contexts lent, and the work it has done, for a caller that pays for it.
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
        mq.decisions +%= 1;
        return mq.decide(index);
    }

    /// DECODE (C.3.2, E.3.2), a symbol in context `index`, left for the caller to count in
    /// bulk (`counted`): counting each takes a sixteenth of a scan's decoding.
    pub inline fn decide(mq: *Decoder, index: u32) u1 {
        assert(index < mq.contexts.len);
        assert(mq.a >= interval_half);
        const context = &mq.contexts[index];
        const step = steps[@as(u8, @bitCast(context.*))];
        const more_probable = context.more_probable;
        mq.a -= step.qe;
        var symbol: u1 = undefined;
        if ((mq.c >> 16) < step.qe) {
            const exchanged = mq.a < step.qe;
            if (exchanged) {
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
            const exchanged = mq.a < step.qe;
            if (exchanged) {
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

    /// Takes the next `count` decisions in context `index` at once where they all give
    /// `symbol`, with no RENORMD (C.3.2), and says whether it did: uncounted, as `decide`.
    pub inline fn more_probable_run(mq: *Decoder, index: u32, count: u32, symbol: u1) bool {
        assert(count > 0);
        assert(mq.a >= interval_half);
        const context = mq.contexts[index];
        if (context.more_probable != symbol) return false;
        const taken = @as(u32, steps[@as(u8, @bitCast(context))].qe) * count;
        const all_in_the_upper_interval = taken <= mq.c >> 16;
        if (!all_in_the_upper_interval) return false;
        const half_or_more_left = taken <= mq.a - interval_half;
        if (!half_or_more_left) return false;
        mq.a -= taken;
        mq.c -= taken << 16;
        assert(mq.a >= interval_half);
        return true;
    }

    /// `decisions` decided (`decide`) since the decoder last counted, counted.
    pub fn counted(mq: *Decoder, decisions: u64) void {
        assert(decisions <= std.math.maxInt(u64) - mq.decisions);
        mq.decisions += decisions;
    }

    /// RENORMD (C.3.3, E.3.3): the interval doubled until it's at least half again, as many
    /// doublings at once as the bits left in C allow.
    inline fn renormalise(mq: *Decoder) void {
        mq.renormalisations += 1;
        assert(mq.a > 0);
        assert(mq.a < interval_half);
        var doublings: u32 = @clz(@as(u16, @intCast(mq.a)));
        for (0..@bitSizeOf(u16)) |_| {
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

test "the MQ decoder decodes the example of T.88 H.2 and T.800 J.10" {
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
