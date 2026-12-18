//! Where a line may break, by Unicode's line breaking algorithm (UAX #14, revision 57,
//! for Unicode 18.0.0), its default rules untailored: the places between characters a
//! line may end at, and those it must (a line or paragraph separator). Each
//! character's class is read from `line_break_classes.bin`, made from Unicode's
//! LineBreak.txt by tools/line_break_table.zig; the other properties the rules read
//! (East Asian width, a quote's direction, a mark's category, emoji) from the tables
//! every other question about characters is answered by (unicode.zig).
//!
//! Text is read as a run of items, each a character with the marks that follow it
//! (LB9), and each place between two items decided by the rules in order (6.1, 6.2),
//! the first that applies. Some rules look past the place (LB15b, LB15c, LB19a, LB25,
//! LB28a), at most three items on, which the reader keeps decoded ahead; others look
//! back past spaces (LB8, LB14 to LB17) or along a number (LB25), which it keeps as
//! it goes. Text that isn't UTF-8 is read a replacement character a bad byte.
const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("unicode.zig");

/// The line breaking classes (UAX #14, 5.1, table 1), as LineBreak.txt names them in
/// lowercase. The class table stores each by its place here, which never changes
/// without the table made again.
pub const Class = enum(u8) {
    ai,
    ak,
    al,
    ap,
    as,
    b2,
    ba,
    bb,
    bk,
    cb,
    cj,
    cl,
    cm,
    cp,
    cr,
    eb,
    em,
    ex,
    gl,
    h2,
    h3,
    hh,
    hl,
    hy,
    id,
    in,
    is,
    jl,
    jt,
    jv,
    lf,
    nl,
    ns,
    nu,
    op,
    po,
    pr,
    qu,
    ri,
    sa,
    sg,
    sp,
    sy,
    vf,
    vi,
    wj,
    xx,
    zw,
    zwj,
};

/// Each range of code points of one class, from its first, as a u32 a range: the first
/// code point shifted past the class's byte, little-endian, the first range's at 0.
const ranges_data = @embedFile("line_break_classes.bin");
const range_bytes = @sizeOf(u32);
const ranges_count: u32 = ranges_data.len / range_bytes;
/// The class's byte under a range's first code point.
pub const class_bits = 8;

comptime {
    assert(ranges_data.len % range_bytes == 0);
    assert(ranges_count > 0);
    assert(@typeInfo(Class).@"enum".field_names.len <= 1 << class_bits);
    assert(unicode.code_point_max < 1 << (32 - class_bits));
}

/// What the table packs a range as: its first code point and its class.
pub fn range_of(first: u21, class: Class) u32 {
    return @as(u32, first) << class_bits | @backingInt(class);
}

fn range_at(index: u32) u32 {
    assert(index < ranges_count);
    return std.mem.readInt(u32, ranges_data[index * range_bytes ..][0..range_bytes], .little);
}

/// ASCII's classes, looked up as most of a book's characters are, without a search.
const ascii_classes: [unicode.ascii_end]Class = classes: {
    @setEvalBranchQuota(100_000);
    var classes: [unicode.ascii_end]Class = undefined;
    for (&classes, 0..) |*class, cp| class.* = searched(cp);
    break :classes classes;
};

/// `cp`'s class, as LineBreak.txt gives it (before LB1 resolves it).
pub fn class_of(cp: u21) Class {
    assert(cp <= unicode.code_point_max);
    if (cp < unicode.ascii_end) return ascii_classes[cp];
    return searched(cp);
}

/// `cp`'s class by halving the ranges: the last whose first code point is `cp` or
/// before it.
fn searched(cp: u21) Class {
    assert(range_at(0) >> class_bits == 0); // The first range starts at 0
    var low: u32 = 0; // A range starting at or before `cp`
    var high: u32 = ranges_count; // Past the last range that may
    // Halved each turn: as many turns as the count has bits
    for (0..32) |_| {
        if (high - low <= 1) break;
        const middle = low + (high - low) / 2;
        if (range_at(middle) >> class_bits <= cp) low = middle else high = middle;
    } else unreachable;
    assert(range_at(low) >> class_bits <= cp);
    if (low + 1 < ranges_count) assert(range_at(low + 1) >> class_bits > cp);
    const class: u8 = @truncate(range_at(low));
    return @fromBackingInt(@intCast(class));
}

/// `cp`'s class as the rules read it, `class` resolved by LB1's defaults: ambiguous,
/// surrogate and unknown characters as letters (AL), a South East Asian script's marks
/// as marks and its letters as letters, Japanese small kana as non-starters (NS).
fn resolved(cp: u21, class: Class) Class {
    assert(cp <= unicode.code_point_max);
    const result: Class = switch (class) {
        .ai, .sg, .xx => .al,
        .sa => if (unicode.is_spacing_or_nonspacing_mark(cp)) .cm else .al,
        .cj => .ns,
        else => class,
    };
    // None left to resolve
    for ([_]Class{ .ai, .sg, .xx, .sa, .cj }) |unresolved| assert(result != unresolved);
    return result;
}

/// A place a line may end: before byte `at`, which a line must end at when `mandatory`
/// (after a line or paragraph separator, and at the text's end).
pub const Break = struct { at: u32, mandatory: bool };

/// A character and the marks that follow it, as the rules after LB9 read it: its class,
/// its bytes, and what else of its first character the rules ask about.
const Item = struct {
    class: Class,
    start: u32,
    end: u32,
    east_asian: bool = false,
    /// A quotation mark (QU) by its category: initial (Pi) or final (Pf).
    initial_quote: bool = false,
    final_quote: bool = false,
    pictographic_unassigned: bool = false,
    dotted_circle: bool = false,
    /// Its last character is a zero width joiner: nothing breaks after it (LB8a).
    ends_zwj: bool = false,

    /// U+25CC DOTTED CIRCLE, which stands for a missing base in Brahmic scripts (LB28a).
    const dotted_circle_cp = 0x25cc;

    /// An orthographic syllable's base, or the dotted circle standing in for one (LB28a).
    fn syllable(item: Item) bool {
        return item.class == .ak or item.class == .as or item.dotted_circle;
    }

    /// Its class is one of `set`.
    fn in(item: Item, comptime set: []const Class) bool {
        inline for (set) |class| if (item.class == class) return true;
        return false;
    }
};

/// The classes whose characters take no marks after them (LB9's exceptions).
const takes_no_marks = [_]Class{ .bk, .cr, .lf, .nl, .sp, .zw };
/// Hard line breaks (LB4, LB5).
const hard = [_]Class{ .bk, .cr, .lf, .nl };

/// Where a number stands along the items read (LB25): none, digits and their
/// separators (NU (SY | IS)*), or those closed by a bracket (CL or CP after them).
const Number = enum { none, digits, closed };

/// The places a line may break in `text`, one after another (`next`).
pub const Breaks = struct {
    text: []const u8,
    /// Where the next item ahead is read from.
    read_at: u32 = 0,
    /// The item before `before`, the one before the place, the place's item after
    /// (`ahead[0]`) and the two after it. Null before the text's start and past its end.
    earlier: ?Item = null,
    before: ?Item = null,
    ahead: [3]?Item = .{ null, null, null },
    /// The last item that isn't a space, up to `before`, and whether it's an initial
    /// quote opening a quotation (LB15a's start).
    last_non_space: ?Item = null,
    quote_opens: bool = false,
    number: Number = .none,
    /// Regional indicators in a row up to `before` (LB30a).
    indicators: u32 = 0,

    pub fn init(text: []const u8) Breaks {
        assert(text.len <= std.math.maxInt(u32));
        var breaks: Breaks = .{ .text = text };
        for (&breaks.ahead) |*item| item.* = breaks.decoded();
        return breaks;
    }

    /// The next place a line may break, in order; the text's end is the last (LB3), and
    /// none past it. Never at the text's start (LB2).
    pub fn next(breaks: *Breaks) ?Break {
        // Each turn moves on an item, of a byte at least
        for (0..breaks.text.len + 1) |_| {
            const item = breaks.ahead[0] orelse return null;
            assert(item.end <= breaks.text.len);
            breaks.moved_past(item);
            if (breaks.ahead[0] == null) return .{ .at = item.end, .mandatory = true };
            switch (breaks.decided()) {
                .none => {},
                .allowed => return .{ .at = item.end, .mandatory = false },
                .mandatory => return .{ .at = item.end, .mandatory = true },
            }
        } else unreachable;
    }

    /// `item`, the one ahead, now before the place: what's kept behind it moved on.
    fn moved_past(breaks: *Breaks, item: Item) void {
        assert(breaks.ahead[0] != null);
        if (breaks.before) |previous| assert(previous.end == item.start); // In order
        breaks.earlier = breaks.before;
        breaks.before = item;
        breaks.ahead = .{ breaks.ahead[1], breaks.ahead[2], breaks.decoded() };
        if (item.class != .sp) {
            breaks.quote_opens = item.class == .qu and item.initial_quote and
                quote_may_open(breaks.earlier);
            breaks.last_non_space = item;
        }
        breaks.number = switch (item.class) {
            .nu => .digits,
            .sy, .is => if (breaks.number == .digits) .digits else .none,
            .cl, .cp => if (breaks.number == .digits) .closed else .none,
            else => .none,
        };
        breaks.indicators = if (item.class == .ri) breaks.indicators + 1 else 0;
    }

    /// Whether an initial quote after `earlier` opens a quotation (LB15a): at the
    /// text's start, or after a break, an opening, a quote, a space or a glue.
    fn quote_may_open(earlier: ?Item) bool {
        const item = earlier orelse return true;
        return item.in(&.{ .bk, .cr, .lf, .nl, .op, .qu, .gl, .sp, .zw });
    }

    /// The next item from `read_at`, null at the text's end: a character with the marks
    /// and joiners after it (LB9), or a mark with nothing to stand on as a letter (LB10).
    fn decoded(breaks: *Breaks) ?Item {
        const text = breaks.text;
        if (breaks.read_at >= text.len) return null;
        const read_from = breaks.read_at;
        const first = unicode.character_or_replacement(text, breaks.read_at);
        const class = resolved(first.cp, class_of(first.cp));
        var item: Item = .{
            .class = class,
            .start = breaks.read_at,
            .end = breaks.read_at + first.len,
            .east_asian = unicode.is_east_asian_width(first.cp),
            .initial_quote = unicode.is_initial_quote(first.cp),
            .final_quote = unicode.is_final_quote(first.cp),
            .pictographic_unassigned = unicode.is_pictographic_unassigned(first.cp),
            .dotted_circle = first.cp == Item.dotted_circle_cp,
            .ends_zwj = class == .zwj,
        };
        if (!item.in(&takes_no_marks)) {
            // Marks follow it: one a byte at least, bounded by the text
            for (0..text.len) |_| {
                if (item.end >= text.len) break;
                const mark = unicode.character_or_replacement(text, item.end);
                const mark_class = resolved(mark.cp, class_of(mark.cp));
                if (mark_class != .cm and mark_class != .zwj) break;
                item.end += mark.len;
                item.ends_zwj = mark_class == .zwj;
            } else unreachable;
        }
        if (item.class == .cm or item.class == .zwj) {
            // Nothing to stand on: a letter A, with its properties (LB10)
            const ends_zwj = item.ends_zwj;
            item = .{ .class = .al, .start = item.start, .end = item.end, .ends_zwj = ends_zwj };
        }
        assert(item.start == read_from);
        assert(item.end > item.start);
        assert(item.end <= text.len);
        breaks.read_at = item.end;
        return item;
    }

    const Decision = enum { none, allowed, mandatory };

    /// Whether a line may break between `before` and `ahead[0]`, by the first rule that
    /// applies (6.1 and 6.2, LB4 to LB31), the rules taken in three runs in their order.
    fn decided(breaks: *const Breaks) Decision {
        assert(breaks.before != null);
        assert(breaks.ahead[0] != null);
        if (breaks.decided_by_hard_and_glue()) |decision| return decision;
        if (breaks.decided_by_punctuation()) |decision| return decision;
        return breaks.decided_by_letters();
    }

    /// `last_non_space`, or a space standing for the text's start before any.
    fn last_or_start(breaks: *const Breaks) Item {
        const start: Item = .{ .class = .sp, .start = 0, .end = 1 };
        const last = breaks.last_non_space orelse return start;
        assert(last.class != .sp);
        assert(last.end <= breaks.before.?.end); // `before`, or before it
        return last;
    }

    /// Hard line breaks, spaces, joiners and glue (LB4 to LB12a): null when none of
    /// them decides.
    fn decided_by_hard_and_glue(breaks: *const Breaks) ?Decision {
        const a = breaks.before.?;
        const b = breaks.ahead[0].?;
        assert(a.end == b.start); // Next to each other
        assert(b.end <= breaks.text.len);
        if (a.class == .bk) return .mandatory;
        if (a.class == .cr) return if (b.class == .lf) .none else .mandatory;
        if (a.class == .lf or a.class == .nl) return .mandatory;
        if (b.in(&hard)) return .none;
        if (b.class == .sp or b.class == .zw) return .none;
        if (breaks.last_or_start().class == .zw) return .allowed;
        if (a.ends_zwj) return .none;
        if (a.class == .wj or b.class == .wj) return .none;
        if (a.class == .gl) return .none;
        if (b.class == .gl and !a.in(&.{ .sp, .hy, .hh })) return .none;
        return null;
    }

    /// Opening and closing punctuation, spaces and quotation marks (LB13 to LB19a):
    /// null when none of them decides.
    fn decided_by_punctuation(breaks: *const Breaks) ?Decision {
        const a = breaks.before.?;
        const b = breaks.ahead[0].?;
        const c = breaks.ahead[1];
        const last = breaks.last_or_start();
        assert(!b.in(&hard)); // Decided before
        assert(!a.in(&hard));
        if (b.in(&.{ .cl, .cp, .ex, .sy })) return .none;
        if (last.class == .op) return .none;
        if (last.class == .qu and last.initial_quote and breaks.quote_opens) return .none;
        if (b.class == .qu and b.final_quote and closes_quote(c)) return .none;
        if (a.class == .sp and b.class == .is and c != null and c.?.class == .nu) return .allowed;
        if (b.class == .is) return .none;
        if (last.in(&.{ .cl, .cp }) and b.class == .ns) return .none;
        if (last.class == .b2 and b.class == .b2) return .none;
        if (a.class == .sp) return .allowed;
        if (b.class == .qu and !b.initial_quote) return .none;
        if (a.class == .qu and !a.final_quote) return .none;
        if (b.class == .qu) {
            if (!a.east_asian) return .none;
            if (c == null or !c.?.east_asian) return .none;
        }
        if (a.class == .qu) {
            if (!b.east_asian) return .none;
            const earlier = breaks.earlier orelse return .none;
            if (!earlier.east_asian) return .none;
        }
        return null;
    }

    /// Contingent breaks, hyphens, numbers, letters, syllables, brackets, flags and
    /// emoji (LB20 to LB31): every place left is decided here.
    fn decided_by_letters(breaks: *const Breaks) Decision {
        const a = breaks.before.?;
        const b = breaks.ahead[0].?;
        const earlier = breaks.earlier;
        assert(a.class != .sp); // Broken after by LB18
        assert(b.class != .sp); // Kept to by LB7
        if (a.class == .cb or b.class == .cb) return .allowed;
        if (a.in(&.{ .hy, .hh }) and b.in(&.{ .al, .hl }) and word_initial(earlier)) return .none;
        if (b.in(&.{ .ba, .hh, .hy, .ns })) return .none;
        if (a.class == .bb) return .none;
        if (earlier != null and earlier.?.class == .hl and a.in(&.{ .hy, .hh }) and
            b.class != .hl) return .none;
        if (a.class == .sy and b.class == .hl) return .none;
        if (b.class == .in) return .none;
        if (a.in(&.{ .al, .hl }) and b.class == .nu) return .none;
        if (a.class == .nu and b.in(&.{ .al, .hl })) return .none;
        if (a.class == .pr and b.in(&.{ .id, .eb, .em })) return .none;
        if (a.in(&.{ .id, .eb, .em }) and b.class == .po) return .none;
        if (a.in(&.{ .pr, .po }) and b.in(&.{ .al, .hl })) return .none;
        if (a.in(&.{ .al, .hl }) and b.in(&.{ .pr, .po })) return .none;
        if (number_kept(breaks.number, a, b, breaks.ahead[1], breaks.ahead[2])) return .none;
        if (korean_kept(a, b)) return .none;
        if (a.in(&.{ .al, .hl }) and b.in(&.{ .al, .hl })) return .none;
        if (syllable_kept(earlier, a, b, breaks.ahead[1])) return .none;
        if (a.class == .is and b.in(&.{ .al, .hl })) return .none;
        if (a.in(&.{ .al, .hl, .nu }) and b.class == .op and !b.east_asian) return .none;
        if (a.class == .cp and !a.east_asian and b.in(&.{ .al, .hl, .nu })) return .none;
        if (a.class == .ri and b.class == .ri and breaks.indicators % 2 == 1) return .none;
        if (b.class == .em and (a.class == .eb or a.pictographic_unassigned)) return .none;
        return .allowed; // LB31
    }

    /// Whether a Korean syllable block keeps `a` and `b` together (LB26, LB27).
    // Assertions: a table of the rules' pairs of classes, every pair of which is valid.
    fn korean_kept(a: Item, b: Item) bool {
        const jamo_or_syllable = [_]Class{ .jl, .jv, .jt, .h2, .h3 };
        if (a.class == .jl and b.in(&.{ .jl, .jv, .h2, .h3 })) return true;
        if (a.in(&.{ .jv, .h2 }) and b.in(&.{ .jv, .jt })) return true;
        if (a.in(&.{ .jt, .h3 }) and b.class == .jt) return true;
        if (a.in(&jamo_or_syllable) and b.class == .po) return true;
        return a.class == .pr and b.in(&jamo_or_syllable);
    }

    /// What may follow a final quote that a line doesn't break before (LB15b): what
    /// ends a line or keeps to the quote, or the text's end.
    fn closes_quote(after: ?Item) bool {
        const item = after orelse return true;
        return item.in(&.{ .sp, .gl, .wj, .cl, .qu, .cp, .ex, .is, .sy, .bk, .cr, .lf, .nl, .zw });
    }

    /// Whether a hyphen after `earlier` starts a word (LB20a): at the text's start, or
    /// after a break, a space or a glue.
    fn word_initial(earlier: ?Item) bool {
        const item = earlier orelse return true;
        return item.in(&.{ .bk, .cr, .lf, .nl, .sp, .zw, .cb, .gl });
    }

    /// Whether a number keeps `a` and `b` together (LB25).
    // Assertions: a table of the rule's sequences of classes, every one of which is valid.
    fn number_kept(number: Number, a: Item, b: Item, c: ?Item, d: ?Item) bool {
        if (number != .none and b.in(&.{ .po, .pr })) return true;
        if (a.in(&.{ .po, .pr })) {
            if (b.class == .nu) return true;
            if (b.class == .op) {
                const third = c orelse return false;
                if (third.class == .nu) return true;
                const fourth = d orelse return false;
                if (third.class == .is and fourth.class == .nu) return true;
            }
        }
        if (a.in(&.{ .hy, .is }) and b.class == .nu) return true;
        return number == .digits and b.class == .nu;
    }

    /// Whether a Brahmic orthographic syllable keeps `a` and `b` together (LB28a).
    // Assertions: a table of the rule's sequences of classes, every one of which is valid.
    fn syllable_kept(earlier: ?Item, a: Item, b: Item, c: ?Item) bool {
        if (a.class == .ap and b.syllable()) return true;
        if (a.syllable() and b.in(&.{ .vf, .vi })) return true;
        if (a.class == .vi and (b.class == .ak or b.dotted_circle)) {
            if (earlier != null and earlier.?.syllable()) return true;
        }
        if (a.syllable() and b.syllable()) {
            if (c != null and c.?.class == .vf) return true;
        }
        return false;
    }
};

test "a class is read from the table: ASCII without a search, the rest by one" {
    try std.testing.expectEqual(Class.al, class_of('a'));
    try std.testing.expectEqual(Class.sp, class_of(' '));
    try std.testing.expectEqual(Class.hy, class_of('-'));
    try std.testing.expectEqual(Class.lf, class_of('\n'));
    try std.testing.expectEqual(Class.id, class_of(0x6f22)); // 漢
    try std.testing.expectEqual(Class.gl, class_of(0x00a0)); // No-break space
    try std.testing.expectEqual(Class.qu, class_of(0x201c)); // “
    try std.testing.expectEqual(Class.xx, class_of(unicode.code_point_max));
    for (0..unicode.ascii_end) |cp| {
        try std.testing.expectEqual(searched(@intCast(cp)), class_of(@intCast(cp)));
    }
}

/// The breaks of `text` as the byte offsets they fall at, a `!` after a mandatory one.
fn test_breaks(text: []const u8, out: []u32) []u32 {
    var breaks: Breaks = .init(text);
    var count: u32 = 0;
    while (breaks.next()) |found| : (count += 1) out[count] = found.at;
    return out[0..count];
}

test "words break after spaces and hyphens, never before punctuation or inside numbers" {
    var out: [16]u32 = undefined;
    // "one |well-|known |3.14 |(a)!|": the text's end the last, mandatory
    const text = "one well-known 3.14 (a)!";
    try std.testing.expectEqualSlices(u32, &.{ 4, 9, 15, 20, 24 }, test_breaks(text, &out));
    // Ideographs break between each other, but not before a closing mark
    const han = "\u{6f22}\u{5b57}\u{3002}"; // 漢字。
    try std.testing.expectEqualSlices(u32, &.{ 3, 9 }, test_breaks(han, &out));
    // A line separator must break, and nothing breaks at the start
    var breaks: Breaks = .init("a\nb");
    try std.testing.expectEqual(Break{ .at = 2, .mandatory = true }, breaks.next().?);
    try std.testing.expectEqual(Break{ .at = 3, .mandatory = true }, breaks.next().?);
    try std.testing.expectEqual(@as(?Break, null), breaks.next());
}
