//! Reading statistics: how fast this reader reads, and so how long is left. As the Kindle's
//! own reading timer does, words a minute are learned from page turns, those that don't look
//! like reading left out, and each book has its own. Speed is total words over total time, as
//! an average of per-page speeds reads fast whenever page times vary.
const std = @import("std");
const assert = std.debug.assert;
const line_of = @import("../text/line.zig").of;
const unicode = @import("../text/unicode.zig");
const line = @import("../text/line.zig");

/// Longer than this, the reader stepped away: not reading.
pub const max_page_seconds = 300;
/// Quicker than this is flicking past.
pub const min_page_seconds = 3;
/// The bounds of a speed that is reading, on any device.
const min_wpm = 40;
const max_wpm = 900;
/// Saved sums are rounded, so a speed read back may be this share past the bounds.
const saved_rounding = 0.01;
/// Fewer words than this (a title page) say little about speed.
const min_page_words = 20;
/// A speed is learned, and estimates shown, after this many pages and this much reading.
const learn_pages = 5;
const learn_seconds = 120;
/// Weight left on older pages after each new one: about 35 pages to halve.
const fade = 0.98;
/// A page this many times faster or slower than the reader's usual is a fluke.
const fluke_ratio = 3.0;
/// This many flukes in a row, and the reader changed.
const flukes_to_believe = 5;
/// A book's page further from its average than this many standard deviations of its pages'
/// speeds is a fluke, as the Kindle's own reader judges, once this many pages give them.
const spread_flukes = 3.0;
const spread_judged_pages = 10;

/// Decayed sums can't grow past this many seconds of reading.
const max_seconds: f64 = @as(f64, max_page_seconds) / (1 - fade);
/// Sums rounded as they're added up and saved may be a second past that.
const seconds_rounding = 1;

comptime {
    assert(min_page_seconds < max_page_seconds);
    assert(min_wpm < max_wpm);
    assert(fade > 0);
    assert(fade < 1);
    assert(fluke_ratio > 1);
    assert(spread_flukes > 0);
    const two_pages_at_least_give_a_spread = spread_judged_pages > 1;
    assert(two_pages_at_least_give_a_spread);
    const squares_max = @as(u128, max_wpm * max_wpm) * std.math.maxInt(u32);
    const squares_fit = squares_max < std.math.maxInt(@FieldType(Spread, "squares"));
    assert(squares_fit);
    const learning_can_finish = learn_seconds <= learn_pages * max_page_seconds;
    assert(learning_can_finish);
    assert(learn_seconds < max_seconds);
}

/// This reader's speed over every book, older pages fading, for the reader's statistics and
/// running mode's first pace: never a book's time left, which goes by its own (`BookSpeed`).
pub const Speed = struct {
    pages: u32 = 0,
    words: f64 = 0,
    seconds: f64 = 0,
    /// Not saved.
    flukes: Flukes = .{},

    pub fn wpm(s: Speed) f64 {
        assert(s.seconds >= 0);
        assert(s.words >= 0);
        return if (s.seconds > 0) s.words * 60 / s.seconds else 0;
    }

    /// Counts one page read forward, when it looks like reading.
    pub fn record(s: *Speed, words: u64, us: u64) void {
        const page_wpm = reading_wpm(words, us) orelse return;
        const unusual = if (s.known()) far_from(page_wpm, s.wpm()) else false;
        if (!s.flukes.believed(unusual)) return;
        s.words = s.words * fade + @as(f64, @floatFromInt(words));
        s.seconds = s.seconds * fade + @as(f64, @floatFromInt(us)) / 1e6;
        s.pages +|= 1;
        assert(s.seconds <= max_seconds + seconds_rounding);
    }

    /// Enough reading to give honest estimates.
    pub fn known(s: Speed) bool {
        const enough = s.pages >= learn_pages and s.seconds >= learn_seconds;
        return enough;
    }

    /// Minutes to read `words` more, rounded up. Null while still learning.
    pub fn minutes_for(s: Speed, words: u64) ?u64 {
        if (!s.known()) return null;
        const every_page_counted_took_reading = s.wpm() > 0;
        assert(every_page_counted_took_reading);
        return minutes_at(s.wpm(), words);
    }
};

/// A book's own speed: every page read in it for the first time counted alike, so its time left
/// settles as more of it is read. Saved with the book's place (sys/state.zig).
pub const BookSpeed = struct {
    /// The pages counted, their words, and the time spent reading them.
    pages: u32 = 0,
    words: u64 = 0,
    ms: u64 = 0,
    /// How the speeds of the pages counted spread.
    spread: Spread = .{},
    /// Not saved.
    flukes: Flukes = .{},

    /// The speed saved for a book: none learned yet for sums that couldn't come from `record`,
    /// as they sit on the USB drive.
    pub fn of(pages: u32, words: u64, ms: u64) BookSpeed {
        const none: BookSpeed = .{};
        if (ms == 0) return none;
        const page_ms_max: u64 = max_page_seconds * std.time.ms_per_s;
        const page_ms_min: u64 = min_page_seconds * std.time.ms_per_s;
        if (ms > @as(u64, pages) * page_ms_max) return none;
        if (ms < @as(u64, pages) * page_ms_min) return none;
        const page_wpm = @as(f64, @floatFromInt(words)) * 60_000 / @as(f64, @floatFromInt(ms));
        if (!could_be_reading(page_wpm)) return none;
        const b: BookSpeed = .{ .pages = pages, .words = words, .ms = ms };
        assert(b.ms > 0);
        return b;
    }

    /// Words a minute, whole, once learned: what the book's time left goes by, in the
    /// reader and in the library alike. Null while still learning.
    pub fn wpm(b: BookSpeed) ?u32 {
        if (!b.known()) return null;
        assert(b.ms > 0);
        const words_a_minute = @as(f64, @floatFromInt(b.words)) * 60_000 /
            @as(f64, @floatFromInt(b.ms));
        assert(could_be_reading(words_a_minute));
        return @intFromFloat(@round(words_a_minute));
    }

    /// Counts one page read through for the first time, when it looks like reading and is no
    /// fluke by the book's own spread: the reader's other books never judge it.
    pub fn record(b: *BookSpeed, words: u64, us: u64) void {
        const page_wpm = reading_wpm(words, us) orelse return;
        if (!b.flukes.believed(b.spread.unusual(page_wpm))) return;
        b.words +|= words;
        b.ms +|= us / std.time.us_per_ms;
        b.pages +|= 1;
        b.spread.add(page_wpm);
        const took_time = b.ms > 0;
        assert(took_time);
    }

    /// Enough of this book read to give honest estimates by it.
    pub fn known(b: BookSpeed) bool {
        const enough = b.pages >= learn_pages and b.ms >= learn_seconds * std.time.ms_per_s;
        return enough;
    }
};

/// Whether a page was on screen long enough to have been read, not flicked past: one that was
/// never teaches a speed again.
pub fn seen(us: u64) bool {
    return us >= min_page_seconds * std.time.us_per_s;
}

/// The most spans of a book's words read kept apart (`ReadSpans`).
pub const read_spans_max = 8;

/// The spans of a book's words already read, by words from its start, as a page read again
/// teaches no speed. Sorted, apart, and few: past the most, the nearest two are joined.
pub const ReadSpans = struct {
    spans: [read_spans_max]Span = undefined,
    count: u8 = 0,

    pub const Span = struct { from: u64, to: u64 };
    /// As saved: each span's first word and the word after its last, unused ones 0 0.
    pub const Saved = [read_spans_max][2]u64;

    /// The spans saved, put in order again, as they sit on the USB drive: an empty or backward
    /// one is passed over.
    pub fn of(saved: Saved) ReadSpans {
        var r: ReadSpans = .{};
        for (saved) |s| {
            if (s[1] > s[0]) r.add(s[0], s[1]);
        }
        return r;
    }

    pub fn to_saved(r: *const ReadSpans) Saved {
        var out: Saved = @splat(.{ 0, 0 });
        for (r.spans[0..r.count], 0..) |s, i| out[i] = .{ s.from, s.to };
        return out;
    }

    /// Whether any of the words from `from` up to `to` were read already.
    pub fn overlaps(r: *const ReadSpans, from: u64, to: u64) bool {
        assert(from < to);
        for (r.spans[0..r.count]) |s| {
            if (s.from < to and from < s.to) return true;
        }
        return false;
    }

    /// The words from `from` up to `to` read: joined with any span they touch.
    pub fn add(r: *ReadSpans, from: u64, to: u64) void {
        assert(from < to);
        assert(r.count <= read_spans_max);
        var joined: Span = .{ .from = from, .to = to };
        var all: [read_spans_max + 1]Span = undefined;
        var n: u32 = 0;
        for (r.spans[0..r.count]) |s| {
            const touches = s.to >= joined.from and s.from <= joined.to;
            if (touches) {
                joined = .{ .from = @min(s.from, joined.from), .to = @max(s.to, joined.to) };
            } else {
                all[n] = s;
                n += 1;
            }
        }
        all[n] = joined;
        n += 1;
        std.sort.insertion(Span, all[0..n], {}, span_before);
        if (n > read_spans_max) n = join_nearest(all[0..n]);
        assert(n <= read_spans_max);
        @memcpy(r.spans[0..n], all[0..n]);
        r.count = @intCast(n);
        r.invariants();
    }

    fn invariants(r: *const ReadSpans) void {
        assert(r.count <= read_spans_max);
        for (r.spans[0..r.count], 0..) |s, i| {
            assert(s.from < s.to);
            const apart = i == 0 or r.spans[i - 1].to < s.from;
            assert(apart);
        }
    }

    fn span_before(_: void, a: Span, b: Span) bool {
        return a.from < b.from;
    }

    /// Joins the two sorted spans with the fewest words between them: how many spans
    /// are left.
    fn join_nearest(spans: []Span) u32 {
        assert(spans.len >= 2);
        var nearest: u32 = 0;
        for (1..spans.len - 1) |i| {
            const gap = spans[i + 1].from - spans[i].to;
            if (gap < spans[nearest + 1].from - spans[nearest].to) nearest = @intCast(i);
        }
        spans[nearest].to = spans[nearest + 1].to;
        const after = nearest + 1;
        std.mem.copyForwards(Span, spans[after .. spans.len - 1], spans[after + 1 ..]);
        return @intCast(spans.len - 1);
    }
};

/// Minutes to read `words` more of a book at its own speed, `book_wpm`: null while
/// the book is still learning it.
pub fn minutes_left(book_wpm: ?u32, words: u64) ?u64 {
    const w = book_wpm orelse return null;
    assert(w > 0);
    return minutes_at(@floatFromInt(w), words);
}

/// A page's words a minute, when it looks like reading: enough words, a time neither
/// flicked past nor left open, and a speed someone reads at. Null for one that doesn't.
fn reading_wpm(words: u64, us: u64) ?f64 {
    const seconds = @as(f64, @floatFromInt(us)) / 1e6;
    if (words < min_page_words) return null;
    if (seconds < min_page_seconds or seconds > max_page_seconds) return null;
    const page_wpm = @as(f64, @floatFromInt(words)) * 60 / seconds;
    if (page_wpm < min_wpm or page_wpm > max_wpm) return null;
    assert(page_wpm > 0);
    return page_wpm;
}

/// Whether `wpm` is a speed `reading_wpm` counts pages at, as its sums are saved: false for NaN.
fn could_be_reading(wpm: f64) bool {
    return wpm >= min_wpm * (1 - saved_rounding) and wpm <= max_wpm * (1 + saved_rounding);
}

/// Pages far from the usual speed in a row: each a fluke, until there are enough of
/// them to believe the reader changed.
pub const Flukes = struct {
    in_row: u8 = 0,

    /// Whether a page counts, `unusual` or not: a run of unusual ones long enough to
    /// believe is counted, which ends the run.
    fn believed(f: *Flukes, unusual: bool) bool {
        assert(f.in_row < flukes_to_believe);
        if (unusual) {
            f.in_row += 1;
            if (f.in_row < flukes_to_believe) return false;
        }
        f.in_row = 0;
        return true;
    }
};

/// Whether `page_wpm` is `fluke_ratio` times faster or slower than `usual`.
fn far_from(page_wpm: f64, usual: f64) bool {
    assert(page_wpm > 0);
    assert(usual > 0);
    const ratio = page_wpm / usual;
    return ratio > fluke_ratio or ratio < 1.0 / fluke_ratio;
}

/// How a book's page speeds spread around their average: how many, their sum and the sum of
/// their squares, each page in whole words a minute so the sums save as they are.
pub const Spread = struct {
    pages: u32 = 0,
    sum: u64 = 0,
    squares: u64 = 0,

    /// The spread saved for a book: none yet for sums that couldn't come from `add`, as they
    /// sit on the USB drive.
    pub fn of(pages: u32, sum: u64, squares: u64) Spread {
        const none: Spread = .{};
        if (pages == 0) return none;
        const n: u128 = pages;
        if (sum < n * min_wpm or sum > n * max_wpm) return none;
        const squares_least = @as(u128, sum) * sum;
        const squares_most = n * max_wpm * max_wpm;
        if (@as(u128, squares) * n < squares_least or squares > squares_most) return none;
        const s: Spread = .{ .pages = pages, .sum = sum, .squares = squares };
        assert(s.pages > 0);
        return s;
    }

    /// Counts a page, whose speed is one of reading, until there are as many as are counted.
    fn add(s: *Spread, page_wpm: f64) void {
        assert(page_wpm >= min_wpm);
        assert(page_wpm <= max_wpm);
        const w: u64 = @intFromFloat(@round(page_wpm));
        if (s.pages == std.math.maxInt(u32)) return;
        s.pages += 1;
        s.sum += w;
        s.squares += w * w;
    }

    /// Whether a page at `page_wpm` is further from the book's average than
    /// `spread_flukes` spreads: none is, until `spread_judged_pages` give the spread.
    fn unusual(s: Spread, page_wpm: f64) bool {
        assert(page_wpm > 0);
        if (s.pages < spread_judged_pages) return false;
        const n: f64 = @floatFromInt(s.pages);
        const mean = @as(f64, @floatFromInt(s.sum)) / n;
        const variance = @as(f64, @floatFromInt(s.squares)) / n - mean * mean;
        const never_below_zero_by_rounding = @max(variance, 0);
        const deviation = @sqrt(never_below_zero_by_rounding);
        assert(mean >= min_wpm);
        return @abs(page_wpm - mean) > spread_flukes * deviation;
    }
};

/// Minutes to read `words` at `wpm` words a minute, rounded up.
pub fn minutes_at(wpm: f64, words: u64) u64 {
    assert(wpm > 0);
    assert(std.math.isFinite(wpm));
    const division_error = 1e-9;
    const minutes = @ceil(@as(f64, @floatFromInt(words)) / wpm - division_error);
    const minutes_capped = @min(@max(minutes, 0), 1e9);
    assert(minutes_capped <= 1e9);
    return @intFromFloat(minutes_capped);
}

test "minutes at a pace are rounded up, and exact ones stay exact" {
    try std.testing.expectEqual(@as(u64, 1), minutes_at(150, 150));
    try std.testing.expectEqual(@as(u64, 2), minutes_at(150, 151));
    try std.testing.expectEqual(@as(u64, 4), minutes_at(250, 1000));
    try std.testing.expectEqual(@as(u64, 0), minutes_at(150, 0));
}

/// Words in some text: runs of anything but spaces, and each character of Chinese and
/// Japanese (`unicode.word_step`). Whole books are counted as they open, so ASCII goes fast.
pub fn count_words(text: []const u8) u64 {
    assert(text.len <= std.math.maxInt(u32));
    var count: Count = .{};
    var i: u32 = 0;
    while (i < text.len) {
        const before = i;
        const chunk_fits = i + lanes <= text.len;
        if (chunk_fits and count.takes_ascii_at_once()) {
            const ascii = count.leading_ascii(text[i..][0..lanes].*);
            i += ascii;
            const all_ascii = ascii == lanes;
            if (all_ascii) continue;
        }
        i += count.character_at(text, i);
        assert(i > before);
    }
    const a_word_takes_a_byte = count.words <= text.len;
    assert(a_word_takes_a_byte);
    return count.words;
}

const lanes = 32;
const Bytes = @Vector(lanes, u8);
const ascii_end = unicode.ascii_end;

/// Words counted so far, and whether the last character ended one.
const Count = struct {
    words: u64 = 0,
    state: unicode.WordState = .space,

    /// Whether words may be counted many bytes at a time: not after a word by itself, where a
    /// letter starts a word and punctuation doesn't (`unicode.word_step`).
    fn takes_ascii_at_once(c: *const Count) bool {
        return c.state != .by_itself;
    }

    /// Counts `chunk` up to the first byte that isn't ASCII: how many bytes come before it, all
    /// of them when there's none.
    fn leading_ascii(c: *Count, chunk: Bytes) u32 {
        const not_ascii: u32 = @bitCast(chunk >= @as(Bytes, @splat(ascii_end)));
        const ascii: u32 = @ctz(not_ascii);
        c.ascii_bytes(chunk, ascii);
        return ascii;
    }

    /// Counts the character at `at` in `text`, a byte that isn't UTF-8 as one of a word: how
    /// many bytes it took.
    fn character_at(c: *Count, text: []const u8, at: u32) u32 {
        const found = unicode.character_or_replacement(text, at);
        c.character(found.cp);
        assert(found.len > 0);
        return found.len;
    }

    fn character(c: *Count, cp: u21) void {
        const step = unicode.word_step(c.state, cp);
        if (step.starts) c.words += 1;
        c.state = step.after;
    }

    /// The first `len` bytes of `chunk`, ASCII, at once: a word starts on a non-space after a
    /// space (`ascii_space`).
    fn ascii_bytes(c: *Count, chunk: Bytes, len: u32) void {
        assert(len <= lanes);
        if (len == 0) return;
        const controls = (chunk >= @as(Bytes, @splat('\t'))) &
            (chunk <= @as(Bytes, @splat('\r')));
        const separators = (chunk >= @as(Bytes, @splat(separators_first))) &
            (chunk <= @as(Bytes, @splat(' ')));
        assert(c.takes_ascii_at_once());
        const sp: u32 = @as(u32, @bitCast(controls)) | @as(u32, @bitCast(separators));
        const prev: u32 = (sp << 1) | @intFromBool(c.state == .space);
        const all: u32 = std.math.maxInt(u32);
        const taken: u32 = if (len == lanes) all else (@as(u32, 1) << @intCast(len)) - 1;
        c.words += @popCount(~sp & prev & taken);
        c.state = if ((sp >> @intCast(len - 1)) & 1 == 1) .space else .word;
    }
};

/// Whether `c` is ASCII that separates words, as unicode.zig's `is_space` has it: tab to
/// carriage return, and the four information separators just before the space.
fn ascii_space(c: u8) bool {
    return (c >= '\t' and c <= '\r') or (c >= separators_first and c <= ' ');
}

/// The first of the information separators (file, group, record, unit), which Unicode
/// counts as spaces.
const separators_first = 0x1c;

test "the ASCII spaces counted between words are Unicode's" {
    for (0..ascii_end) |c| {
        try std.testing.expectEqual(unicode.is_space(@intCast(c)), ascii_space(@intCast(c)));
    }
    try std.testing.expectEqual(@as(u64, 2), count_words("a\rb"));
    const chunked = "a\rb\rc\rd\re\rf\rg\rh\ri\rj\rk\rl\rm\rn\ro\rp\r" ++
        "a\x0bb\x0cc\x1cd\x1de\x1ff\rg\rh\ri\rj\rk\rl\rm\rn\ro\rp";
    try std.testing.expectEqual(@as(u64, 32), count_words(chunked));
}

test "Chinese and Japanese count a word a character, beside spaced words, in any order" {
    try std.testing.expectEqual(@as(u64, 7), count_words("吾輩は猫である"));
    try std.testing.expectEqual(@as(u64, 3), count_words("Hello 世界"));
    try std.testing.expectEqual(@as(u64, 2), count_words("世abc"));
}

test "a no-break space parts words" {
    try std.testing.expectEqual(@as(u64, 2), count_words("caf\u{e9}\u{a0}cr\u{e8}me"));
}

test "words are counted the same 32 bytes at a time as a character at a time" {
    const text = "  The quick brown fox\tjumps over\nthe lazy dog, d\u{e9}j\u{e0} vu, " ++
        "\u{732b} and more words to pass a chunk or two of thirty-two bytes each.";
    for (0..text.len) |start| {
        var one: Count = .{};
        var at: u32 = @intCast(start);
        while (at < text.len) {
            const c = unicode.character_at(text, at) orelse break;
            one.character(c.cp);
            at += c.len;
        }
        const starts_a_character = unicode.character_at(text, @intCast(start)) != null;
        if (!starts_a_character) continue;
        try std.testing.expectEqual(one.words, count_words(text[start..]));
    }
}

/// Time counted toward a book: the time on a page, or none for one left open.
pub fn counted_seconds(seconds: u64) u64 {
    const counted = if (seconds > max_page_seconds) 0 else seconds;
    assert(counted <= max_page_seconds);
    return counted;
}

/// Room for a time `format_minutes` writes: the most hours there can be, and minutes.
pub const Minutes = [std.fmt.count("{d} h {d} min", most_hours_minutes)]u8;
/// The longest hours and minutes there can be, by their types.
const most_hours_minutes = .{ std.math.maxInt(u64), std.math.maxInt(u8) };

/// "12 min", "1 h 5 min", "3 h".
pub fn format_minutes(buf: *Minutes, minutes: u64) []const u8 {
    if (minutes < 60) return line.of(buf, "{d} min", .{@max(minutes, 1)});
    const h = minutes / 60;
    const m: u8 = @intCast(minutes % 60);
    assert(h > 0);
    assert(m < 60);
    if (m == 0) return line.of(buf, "{d} h", .{h});
    return line.of(buf, "{d} h {d} min", .{ h, m });
}

/// How long a book has been read, for a line about it: "3 h 12 min", or null under a minute,
/// when there's nothing worth saying.
pub fn reading_time(buf: *Minutes, seconds: u64) ?[]const u8 {
    if (seconds < 60) return null;
    const minutes = seconds / 60;
    const no_zero_said_as_one = minutes >= 1;
    assert(no_zero_said_as_one);
    return format_minutes(buf, minutes);
}

/// In September 2001: before it is no real reading, but a clock reset to 1970, or a
/// placeholder like 1.
const earliest_plausible = 1_000_000_000;

/// Whether the device's clock could really have had `time`, by `now`: not before
/// `earliest_plausible`, nor more than a day ahead, as after the clock is set back.
pub fn plausible(time: u64, now: u64) bool {
    return time >= earliest_plausible and time <= now +| std.time.s_per_day;
}

/// The longest `ago` says: the largest count there is of its longest unit.
pub const ago_bytes_max = std.fmt.count("{d} {s} ago", .{ std.math.maxInt(i64), "months" });

const Unit = struct { days: i64, name: []const u8, most: i64 };
/// Largest first, each used from two of it up, so there's no "1 weeks". Months stop at 23,
/// short of 24 months, till there are "2 years".
const units = [_]Unit{
    .{ .days = 365, .name = "years", .most = std.math.maxInt(i64) },
    .{ .days = 30, .name = "months", .most = 23 },
    .{ .days = 7, .name = "weeks", .most = std.math.maxInt(i64) },
    .{ .days = 1, .name = "days", .most = std.math.maxInt(i64) },
};

/// When `then` was, in words in `buf`: "today", "yesterday", "3 days ago", by calendar days in
/// local time, `utc_offset` seconds east of UTC. Null for a time that isn't `plausible`.
pub fn ago(buf: []u8, then: u64, now: u64, utc_offset: i64) ?[]const u8 {
    const whatever_it_says_fits = buf.len >= ago_bytes_max;
    assert(whatever_it_says_fits);
    if (!plausible(then, now)) return null;
    const day_then = @divFloor(@as(i64, @intCast(then)) + utc_offset, std.time.s_per_day);
    const day_now = @divFloor(@as(i64, @intCast(now)) + utc_offset, std.time.s_per_day);
    const a_calendar_day_ahead_at_most = day_then <= day_now + 1;
    assert(a_calendar_day_ahead_at_most);
    const days = @max(day_now - day_then, 0);
    if (days == 0) return std.fmt.bufPrint(buf, "today", .{}) catch null;
    if (days == 1) return std.fmt.bufPrint(buf, "yesterday", .{}) catch null;
    assert(days >= 2);
    for (units) |u| {
        if (days >= 2 * u.days) {
            const count = @min(@divFloor(days, u.days), u.most);
            return std.fmt.bufPrint(buf, "{d} {s} ago", .{ count, u.name }) catch null;
        }
    }
    @panic("two days or more, and not two of the smallest unit");
}

test "time since counts calendar days in local time" {
    var buf: [ago_bytes_max]u8 = undefined;
    const utc_midnight: u64 = 1_800_000_000 - (1_800_000_000 % 86400);
    const midnight = utc_midnight;
    const morning = midnight + 7 * 3600;
    const night_before = midnight - 1800;
    try std.testing.expectEqualStrings("yesterday", ago(&buf, night_before, morning, 0).?);
    const evening = midnight + 20 * 3600;
    try std.testing.expectEqualStrings("today", ago(&buf, midnight + 3600, evening, 0).?);
    const past_midnight_an_hour_east = ago(&buf, night_before, morning, 3600).?;
    try std.testing.expectEqualStrings("today", past_midnight_an_hour_east);
}

test "a time a moment ahead, the clock set back a little, is today" {
    var buf: [ago_bytes_max]u8 = undefined;
    try std.testing.expectEqualStrings("today", ago(&buf, 1_800_000_050, 1_800_000_000, 0).?);
}

test "time since steps through units at their edges" {
    var buf: [ago_bytes_max]u8 = undefined;
    const midnight: u64 = 1_800_000_000 - (1_800_000_000 % 86400);
    const midday = midnight + 43200;
    const day: u64 = 86400;
    const cases = [_]struct { days: u64, want: []const u8 }{
        .{ .days = 1, .want = "yesterday" },       .{ .days = 2, .want = "2 days ago" },
        .{ .days = 13, .want = "13 days ago" },    .{ .days = 14, .want = "2 weeks ago" },
        .{ .days = 59, .want = "8 weeks ago" },    .{ .days = 60, .want = "2 months ago" },
        .{ .days = 700, .want = "23 months ago" }, .{ .days = 729, .want = "23 months ago" },
        .{ .days = 730, .want = "2 years ago" },
    };
    for (cases) |c| {
        try std.testing.expectEqualStrings(c.want, ago(&buf, midday - c.days * day, midday, 0).?);
    }
}

test "impossible times say nothing" {
    var buf: [ago_bytes_max]u8 = undefined;
    try std.testing.expect(ago(&buf, 1, 1_800_000_000, 0) == null);
    try std.testing.expect(ago(&buf, 1_800_000_000 + 3 * 86400, 1_800_000_000, 0) == null);
}

test "reading time is only worth saying past a minute" {
    var buf: Minutes = undefined;
    try std.testing.expect(reading_time(&buf, 59) == null);
    const time = reading_time(&buf, 3 * 3600 + 12 * 60).?;
    try std.testing.expectEqualStrings("3 h 12 min", time);
}

const format_tag = "speed";

/// The saved speed: none learned yet for a file of another form, or for sums that couldn't
/// come from `Speed.record`, as it sits on the USB drive.
pub fn parse(content: []const u8) Speed {
    var it = std.mem.tokenizeAny(u8, content, " \n");
    if (!std.mem.eql(u8, it.next() orelse return .{}, format_tag)) return .{};
    const pages = std.fmt.parseInt(u32, it.next() orelse return .{}, 10) catch return .{};
    const words = std.fmt.parseFloat(f64, it.next() orelse return .{}) catch return .{};
    const seconds = std.fmt.parseFloat(f64, it.next() orelse return .{}) catch return .{};
    const sums_fit = seconds >= 0 and seconds <= max_seconds + seconds_rounding and words >= 0;
    if (!sums_fit) return .{};
    const nothing_read = seconds == 0 and words == 0;
    if (!nothing_read and !could_be_reading(words * 60 / seconds)) return .{};
    const speed: Speed = .{ .pages = pages, .words = words, .seconds = seconds };
    assert(speed.seconds >= 0);
    assert(speed.words >= 0);
    return speed;
}

/// Room for the speed's line in the speed file: its tag, the pages, and the two sums, which
/// `Speed.record` keeps far under ten digits before their decimals.
pub const SpeedLine = [80]u8;

pub fn format(buf: *SpeedLine, s: Speed) []const u8 {
    assert(s.seconds >= 0);
    assert(s.words >= 0);
    const fields = .{ format_tag, s.pages, s.words, s.seconds };
    return line_of(buf, "{s} {d} {d:.2} {d:.2}\n", fields);
}

fn page(s: *Speed, words: u64, seconds: f64) void {
    s.record(words, @intFromFloat(seconds * 1e6));
}

fn learned(wpm: u64) Speed {
    var s = Speed{};
    for (0..10) |_| page(&s, wpm, 60);
    return s;
}

test "speed is learned from a few minutes of real reading" {
    var s = Speed{};
    for (0..4) |_| page(&s, 250, 60);
    try std.testing.expect(!s.known());
    try std.testing.expect(s.minutes_for(1000) == null);
    page(&s, 250, 60);
    try std.testing.expect(s.known());
    try std.testing.expectEqual(@as(u64, 4), s.minutes_for(1000).?);
    try std.testing.expectEqual(@as(u64, 5), s.minutes_for(1001).?);
}

test "five quick pages aren't enough to learn from" {
    var s = Speed{};
    const read_s = 25;
    for (0..learn_pages) |_| page(&s, 60, read_s / learn_pages);
    comptime assert(read_s < learn_seconds);
    try std.testing.expect(!s.known());
}

test "each filter alone keeps a page out" {
    const Page = struct { words: u64, seconds: f64 };
    const too_few_words: Page = .{ .words = 10, .seconds = 4 };
    const too_quick: Page = .{ .words = 30, .seconds = 2.5 };
    const stepped_away: Page = .{ .words = 2000, .seconds = 301 };
    const faster_than_reading: Page = .{ .words = 1000, .seconds = 60 };
    const slower_than_reading: Page = .{ .words = 30, .seconds = 60 };
    for ([_]Page{
        too_few_words,       too_quick,           stepped_away,
        faster_than_reading, slower_than_reading,
    }) |c| {
        var s = Speed{};
        page(&s, c.words, c.seconds);
        try std.testing.expectEqual(@as(u32, 0), s.pages);
    }
}

test "a page far from the usual speed is a fluke" {
    const usual = 250;
    const far_faster = 900;
    const far_slower = 40;
    const lighter_book = 600;
    comptime {
        assert(far_faster > fluke_ratio * usual);
        assert(far_slower * fluke_ratio < usual);
        assert(lighter_book < fluke_ratio * usual);
    }
    var s = learned(usual);
    const before = s;
    page(&s, far_faster, 60);
    page(&s, far_slower, 60);
    try std.testing.expectEqual(before.words, s.words);
    page(&s, lighter_book, 60);
    try std.testing.expectEqual(before.pages + 1, s.pages);
}

test "flukes that keep coming mean the reader changed" {
    var s = learned(250);
    for (0..flukes_to_believe) |_| page(&s, 800, 60);
    try std.testing.expect(s.wpm() > 250);
}

test "a slower book is followed, not ignored" {
    var s = learned(300);
    for (0..100) |_| page(&s, 150, 60);
    try std.testing.expectApproxEqAbs(@as(f64, 150), s.wpm(), 10);
}

test "uneven pages don't make the estimate short" {
    var s = Speed{};
    for (0..20) |i| page(&s, 250, if (i % 2 == 0) 30 else 90);
    const minutes = s.minutes_for(60000).?;
    const by_time_spent = 60000 / 250;
    const average_of_page_speeds = (500.0 + 250.0 * 60.0 / 90.0) / 2.0;
    const by_average_of_page_speeds: u64 = @intFromFloat(60000.0 / average_of_page_speeds);
    const fading = 6;
    try std.testing.expect(minutes >= by_time_spent - fading);
    try std.testing.expect(minutes <= by_time_spent + fading);
    try std.testing.expect(minutes > by_average_of_page_speeds + fading);
}

test "words are runs of non-spaces" {
    try std.testing.expectEqual(@as(u64, 0), count_words("  "));
    try std.testing.expectEqual(@as(u64, 4), count_words("Café — done, really"));
    try std.testing.expectEqual(@as(u64, 2), count_words(" two\nwords "));
}

test "counting 32 bytes at a time matches counting one by one" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var buf: [300]u8 = undefined;
    for (0..200) |_| {
        const len = r.uintLessThan(u32, buf.len);
        for (buf[0..len]) |*c| c.* = switch (r.uintLessThan(u8, 5)) {
            0 => ' ',
            1 => '\n',
            else => 'a' + r.uintLessThan(u8, 3),
        };
        var slow: u64 = 0;
        var prev_space = true;
        for (buf[0..len]) |c| {
            const space = c == ' ' or c == '\n' or c == '\t';
            if (!space and prev_space) slow += 1;
            prev_space = space;
        }
        try std.testing.expectEqual(slow, count_words(buf[0..len]));
    }
}

test "time on a page left open isn't counted" {
    try std.testing.expectEqual(@as(u64, 0), counted_seconds(9999));
    try std.testing.expectEqual(@as(u64, 40), counted_seconds(40));
}

test "durations read naturally" {
    var buf: Minutes = undefined;
    try std.testing.expectEqualStrings("12 min", format_minutes(&buf, 12));
    try std.testing.expectEqualStrings("1 min", format_minutes(&buf, 0));
    try std.testing.expectEqualStrings("1 h 5 min", format_minutes(&buf, 65));
    try std.testing.expectEqualStrings("3 h", format_minutes(&buf, 180));
}

test "speed survives a save" {
    var buf: SpeedLine = undefined;
    const s = learned(260);
    const back = parse(format(&buf, s));
    try std.testing.expectEqual(s.pages, back.pages);
    try std.testing.expectApproxEqAbs(s.words, back.words, 0.01);
    try std.testing.expectApproxEqAbs(s.seconds, back.seconds, 0.01);
}

fn book_page(b: *BookSpeed, words: u64, seconds: f64) void {
    b.record(words, @intFromFloat(seconds * 1e6));
}

test "a book has no time left until its own speed is learned, whatever the reader's" {
    var b: BookSpeed = .{};
    try std.testing.expectEqual(@as(?u64, null), minutes_left(b.wpm(), 1000));
    for (0..learn_pages - 1) |_| book_page(&b, 200, 60);
    try std.testing.expectEqual(@as(?u64, null), minutes_left(b.wpm(), 1000));
    book_page(&b, 200, 60);
    try std.testing.expectEqual(@as(?u32, 200), b.wpm());
    try std.testing.expectEqual(@as(?u64, 5), minutes_left(b.wpm(), 1000));
}

test "quick pages late in a book barely move its speed, and the reader's follows them" {
    var b: BookSpeed = .{};
    for (0..200) |_| book_page(&b, 250, 60);
    try std.testing.expectEqual(@as(?u32, 250), b.wpm());
    var reader = learned(250);
    for (0..200) |_| page(&reader, 250, 60);
    for (0..10) |_| {
        book_page(&b, 500, 60);
        page(&reader, 500, 60);
    }
    try std.testing.expect(b.wpm().? <= 262);
    try std.testing.expect(reader.wpm() > 290);
}

test "a book far slower than the reader's others learns its own speed all the same" {
    const elsewhere = 300;
    const here = 80;
    comptime assert(here * fluke_ratio < elsewhere);
    var b: BookSpeed = .{};
    for (0..learn_pages) |_| book_page(&b, here, 60);
    try std.testing.expectEqual(@as(?u32, here), b.wpm());
}

test "the spans read join as they touch" {
    var r: ReadSpans = .{};
    r.add(100, 200);
    try std.testing.expect(r.overlaps(150, 160));
    try std.testing.expect(r.overlaps(50, 101));
    const next_page_overlaps = r.overlaps(200, 300);
    try std.testing.expect(!next_page_overlaps);
    try std.testing.expect(!r.overlaps(0, 100));
    r.add(300, 400);
    const page_between: ReadSpans.Span = .{ .from = 200, .to = 300 };
    r.add(page_between.from, page_between.to);
    try std.testing.expectEqual(@as(u8, 1), r.count);
    try std.testing.expectEqual(@as(u64, 100), r.spans[0].from);
    try std.testing.expectEqual(@as(u64, 400), r.spans[0].to);
}

test "a page read far ahead stays apart, and reads back as saved" {
    var r: ReadSpans = .{};
    r.add(100, 400);
    r.add(9000, 9300);
    const back = ReadSpans.of(r.to_saved());
    try std.testing.expectEqual(@as(u8, 2), back.count);
    try std.testing.expect(!back.overlaps(400, 8999));
}

test "past the most spans kept, the two nearest are joined, the others still apart" {
    var r: ReadSpans = .{};
    for (0..read_spans_max) |i| r.add(i * 1000, i * 1000 + 100);
    const last_ends = (read_spans_max - 1) * 1000 + 100;
    const near_the_last = last_ends + 10;
    r.add(near_the_last, near_the_last + 90);
    try std.testing.expectEqual(@as(u8, read_spans_max), r.count);
    try std.testing.expect(r.overlaps(last_ends, near_the_last));
    try std.testing.expect(!r.overlaps(150, 900));
}

test "spans saved out of order or backward read back sorted, the bad ones passed over" {
    var saved: ReadSpans.Saved = @splat(.{ 0, 0 });
    const backward = .{ 900, 800 };
    const joins_the_two = .{ 150, 550 };
    saved[0] = .{ 500, 600 };
    saved[1] = .{ 100, 200 };
    saved[2] = backward;
    saved[3] = joins_the_two;
    const r = ReadSpans.of(saved);
    try std.testing.expectEqual(@as(u8, 1), r.count);
    try std.testing.expectEqual(@as(u64, 100), r.spans[0].from);
    try std.testing.expectEqual(@as(u64, 600), r.spans[0].to);
}

test "a book's speed keeps to the pages that look like reading" {
    var b: BookSpeed = .{};
    for (0..learn_pages) |_| book_page(&b, 250, 60);
    const before = b;
    const flicked_past_s = min_page_seconds - 1;
    const left_open_s = max_page_seconds + 1;
    const title_page_words = 10;
    book_page(&b, 250, flicked_past_s);
    book_page(&b, 2000, left_open_s);
    book_page(&b, title_page_words, 30);
    try std.testing.expectEqual(before.pages, b.pages);
    try std.testing.expectEqual(before.words, b.words);
}

test "a book's speed saved reads back, and sums that couldn't be are none learned" {
    var b: BookSpeed = .{};
    for (0..learn_pages) |_| book_page(&b, 250, 60);
    const back = BookSpeed.of(b.pages, b.words, b.ms);
    try std.testing.expectEqual(b.wpm(), back.wpm());
    const words_in_no_time = [3]u64{ 5, 1250, 0 };
    const slower_than_reading = [3]u64{ 5, 1, 300_000 };
    const faster_than_reading = [3]u64{ 5, 1_000_000, 300_000 };
    const page_longer_than_counted = [3]u64{ 1, 4000, 600_000 };
    const pages_quicker_than_counted = [3]u64{ 5, 50, 5_000 };
    const bad = [_][3]u64{
        words_in_no_time,         slower_than_reading,        faster_than_reading,
        page_longer_than_counted, pages_quicker_than_counted,
    };
    for (bad) |c| {
        const of = BookSpeed.of(@intCast(c[0]), c[1], c[2]);
        try std.testing.expectEqual(@as(u32, 0), of.pages);
        try std.testing.expectEqual(@as(?u32, null), of.wpm());
    }
}

test "a damaged speed file starts over" {
    const words_in_no_time = "speed 5 1e-300 0\n";
    const faster_than_reading = "speed 5 100 1e-300\n";
    const slower_than_reading = "speed 5 10 600\n";
    const bad = [_][]const u8{
        "garbage",
        words_in_no_time,
        faster_than_reading,
        slower_than_reading,
        "speed 7 1e50 1e50\n",
        "speed 5 nan 600\n",
        "speed 4294967296 2500 600\n",
    };
    for (bad) |content| try std.testing.expectEqual(Speed{}, parse(content));
}

test "a speed file of an older form starts over" {
    const first_by_bytes = "13203 57\n";
    const average_of_pages = "wpm 5 250 0\n";
    try std.testing.expectEqual(Speed{}, parse(first_by_bytes));
    try std.testing.expectEqual(Speed{}, parse(average_of_pages));
}

test "the largest speed there can be fits its line" {
    var buf: SpeedLine = undefined;
    const most = Speed{
        .pages = std.math.maxInt(u32),
        .words = max_seconds * max_wpm / 60,
        .seconds = max_seconds,
    };
    try std.testing.expect(format(&buf, most).len > 0);
    try std.testing.expectEqual(most.pages, parse(format(&buf, most)).pages);
}

/// A book of `spread_judged_pages` pages read at 250 words a minute on average, each `off` from
/// it, over or under in turn: their spread.
fn test_spread(off: u64) BookSpeed {
    var b: BookSpeed = .{};
    for (0..spread_judged_pages) |i| book_page(&b, if (i % 2 == 0) 250 - off else 250 + off, 60);
    assert(b.pages == spread_judged_pages);
    return b;
}

test "a book judges its pages by their own spread once enough give it, as the Kindle does" {
    var b = test_spread(50);
    const before = b;
    const past_three_spreads = 250 + 4 * 50;
    book_page(&b, past_three_spreads, 60);
    try std.testing.expectEqual(before.pages, b.pages);
    const within_three_spreads = 250 + 80;
    book_page(&b, within_three_spreads, 60);
    try std.testing.expectEqual(before.pages + 1, b.pages);
}

test "a steadier reader is judged more closely, till flukes that keep coming are believed" {
    var steady = test_spread(5);
    const before = steady;
    for (0..flukes_to_believe - 1) |_| book_page(&steady, 330, 60);
    try std.testing.expectEqual(before.pages, steady.pages);
    book_page(&steady, 330, 60);
    try std.testing.expectEqual(before.pages + 1, steady.pages);
}

test "a book's spread saved reads back, and sums that couldn't be are none" {
    const b = test_spread(50);
    const back = Spread.of(b.spread.pages, b.spread.sum, b.spread.squares);
    try std.testing.expectEqual(b.spread, back);
    const sums_of_no_pages = [3]u64{ 0, 250, 62_500 };
    const slower_than_reading = [3]u64{ 2, 20, 200 };
    const faster_than_reading = [3]u64{ 2, 2_000, 2_000_000 };
    const squares_too_few_for_the_sum = [3]u64{ 2, 500, 100 };
    const squares_too_many_for_any_page = [3]u64{ 2, 500, 2_000_000 };
    const bad = [_][3]u64{
        sums_of_no_pages,            slower_than_reading,           faster_than_reading,
        squares_too_few_for_the_sum, squares_too_many_for_any_page,
    };
    for (bad) |c| {
        const of = Spread.of(@intCast(c[0]), c[1], c[2]);
        try std.testing.expectEqual(@as(u32, 0), of.pages);
    }
}
