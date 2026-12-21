//! Reading statistics: how fast this reader reads, and so how long is left.
//! Like the Kindle's own reading timer, speed is words per minute learned from page
//! turns, pages that don't look like reading are left out, and each book has its own
//! (`BookSpeed`), every page of it counted alike, so it settles as the book goes on.
//! Unlike it, speed is total words over total time (an average of per-page speeds
//! reads fast whenever page times vary). Until a book's own is learned, its time left
//! says it's still learning: the reader's speed across every book (`Speed`, older pages
//! fading) is for the stats and running mode's first pace, never a book's time left.
const std = @import("std");
const assert = std.debug.assert;
const line_of = @import("../text/line.zig").of;
const unicode = @import("../text/unicode.zig");
const line = @import("../text/line.zig");

/// Longer than this, the reader stepped away: not reading.
pub const max_page_seconds = 300;
pub const min_page_seconds = 3; // Quicker than this is flicking past
const min_wpm = 40; // The bounds of a speed that is reading, on any device
const max_wpm = 900;
const min_page_words = 20; // Fewer words (a title page) says little about speed
const learn_pages = 5; // Before estimates are shown: this many pages...
const learn_seconds = 120; // ...and this much reading
/// Weight left on older pages after each new one: about 35 pages to halve.
const fade = 0.98;
/// A page this many times faster or slower than the reader's usual is a fluke...
const fluke_ratio = 3.0;
const flukes_to_believe = 5; // ...unless it keeps happening: then the reader changed
/// A book's page further from its average than this many spreads (standard deviations
/// of its pages' speeds) is a fluke, as the Kindle's own reader judges...
const spread_flukes = 3.0;
const spread_judged_pages = 10; // ...once this many pages give the spread

/// Decayed sums can't grow past this many seconds of reading.
const max_seconds: f64 = @as(f64, max_page_seconds) / (1 - fade);

comptime {
    assert(min_page_seconds < max_page_seconds);
    assert(min_wpm < max_wpm);
    assert(fade > 0);
    assert(fade < 1);
    assert(fluke_ratio > 1);
    assert(spread_flukes > 0);
    assert(spread_judged_pages > 1); // A spread takes two pages at least
    // Squares of every page's speed a book could count fit the saved sums
    assert(@as(u128, max_wpm * max_wpm) * std.math.maxInt(u32) < std.math.maxInt(u64));
    // Learning can finish: the pages it takes can hold the time it takes.
    assert(learn_seconds <= learn_pages * max_page_seconds);
    assert(learn_seconds < max_seconds);
}

/// This reader's speed, over every book: what the reader's statistics show and running
/// mode starts at. A book's time left goes by its own (`BookSpeed`) alone.
pub const Speed = struct {
    pages: u32 = 0, // Pages counted
    words: f64 = 0, // Words read, older pages fading
    seconds: f64 = 0, // Time spent reading them, fading alike
    flukes: Flukes = .{}, // Not saved

    pub fn wpm(s: Speed) f64 {
        // `record` and `parse` keep both sums from going negative.
        assert(s.seconds >= 0);
        assert(s.words >= 0);
        return if (s.seconds > 0) s.words * 60 / s.seconds else 0;
    }

    /// Counts one page read forward, unless it doesn't look like reading.
    pub fn record(s: *Speed, words: u64, us: u64) void {
        const page_wpm = reading_wpm(words, us) orelse return;
        const unusual = if (s.known()) far_from(page_wpm, s.wpm()) else false;
        if (!s.flukes.believed(unusual)) return;
        s.words = s.words * fade + @as(f64, @floatFromInt(words));
        s.seconds = s.seconds * fade + @as(f64, @floatFromInt(us)) / 1e6;
        s.pages +|= 1;
        assert(s.seconds <= max_seconds + 1); // As `parse` allows
    }

    /// Enough reading to give honest estimates.
    pub fn known(s: Speed) bool {
        const enough = s.pages >= learn_pages and s.seconds >= learn_seconds;
        return enough;
    }

    /// Minutes to read `words` more, rounded up. Null while still learning.
    pub fn minutes_for(s: Speed, words: u64) ?u64 {
        if (!s.known()) return null;
        // Every page counted reads at `min_wpm` or more, so a known speed isn't zero.
        assert(s.wpm() > 0);
        return minutes_at(s.wpm(), words);
    }
};

/// A book's own speed: every page read in it for the first time counted alike, total
/// words over total time, so the more of it is read, the less a page moves it, and its
/// time left settles instead of following the last few pages. Saved with the book's
/// place (sys/state.zig).
pub const BookSpeed = struct {
    pages: u32 = 0, // Pages counted
    words: u64 = 0, // Words read on them
    ms: u64 = 0, // Time spent reading them
    spread: Spread = .{}, // How the speeds of the pages counted spread
    flukes: Flukes = .{}, // Not saved

    /// The speed saved for a book. It sits on the USB drive, so sums that couldn't come
    /// from `record` mean none learned yet; it must never stop the reader.
    pub fn of(pages: u32, words: u64, ms: u64) BookSpeed {
        const none: BookSpeed = .{};
        if (ms == 0) return none; // Nothing read: nothing learned
        // Each page counted took a time a page can take
        const page_ms_max: u64 = max_page_seconds * std.time.ms_per_s;
        const page_ms_min: u64 = min_page_seconds * std.time.ms_per_s;
        if (ms > @as(u64, pages) * page_ms_max) return none;
        if (ms < @as(u64, pages) * page_ms_min) return none;
        const page_wpm = @as(f64, @floatFromInt(words)) * 60_000 / @as(f64, @floatFromInt(ms));
        if (!(page_wpm >= min_wpm * 0.99 and page_wpm <= max_wpm * 1.01)) return none;
        const b: BookSpeed = .{ .pages = pages, .words = words, .ms = ms };
        assert(b.ms > 0);
        return b;
    }

    /// Words a minute, whole, once learned: what the book's time left goes by, in the
    /// reader and in the library alike. Null while still learning.
    pub fn wpm(b: BookSpeed) ?u32 {
        if (!b.known()) return null;
        assert(b.ms > 0); // Known only after reading time
        const words_a_minute = @as(f64, @floatFromInt(b.words)) * 60_000 /
            @as(f64, @floatFromInt(b.ms));
        // As `record` and `of` bound every speed counted
        assert(words_a_minute >= min_wpm * 0.99);
        assert(words_a_minute <= max_wpm * 1.01);
        return @intFromFloat(@round(words_a_minute));
    }

    /// Counts one page read through for the first time, unless it doesn't look like
    /// reading, or it's a fluke by the book's own spread of page speeds (`Spread`).
    /// The reader's other books never judge it: a book far slower or quicker than they
    /// are is the one a speed of its own is for.
    pub fn record(b: *BookSpeed, words: u64, us: u64) void {
        const page_wpm = reading_wpm(words, us) orelse return;
        if (!b.flukes.believed(b.spread.unusual(page_wpm))) return;
        b.words +|= words;
        b.ms +|= us / std.time.us_per_ms;
        b.pages +|= 1;
        b.spread.add(page_wpm);
        assert(b.ms > 0); // A page counted takes `min_page_seconds` at least
    }

    /// Enough of this book read to give honest estimates by it.
    pub fn known(b: BookSpeed) bool {
        const enough = b.pages >= learn_pages and b.ms >= learn_seconds * std.time.ms_per_s;
        return enough;
    }
};

/// Whether a page was on screen long enough to have been read, not flicked past: one
/// that was is read, however it was left, and never teaches a speed again.
pub fn seen(us: u64) bool {
    return us >= min_page_seconds * std.time.us_per_s;
}

/// The most spans of a book's words read kept apart (`ReadSpans`).
pub const read_spans_max = 8;

/// The spans of a book's words already read, by words from its start: a page that
/// reaches into one is being read again, quicker than the first time, so it teaches
/// no speed. Saved with the book's place, so a page read in an earlier sitting is
/// known too. Kept sorted, apart, and at most `read_spans_max`: past that, the two
/// spans nearest each other are joined, the few words between them taken as read.
pub const ReadSpans = struct {
    spans: [read_spans_max]Span = undefined,
    count: u8 = 0,

    pub const Span = struct { from: u64, to: u64 };
    /// As saved: each span's first word and the word after its last, unused ones 0 0.
    pub const Saved = [read_spans_max][2]u64;

    /// The spans saved. They come from the USB drive, so they're put in order again,
    /// and an empty or backward one is passed over.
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
        // Sorted and apart, so one pass joins every span touching the new one
        for (r.spans[0..r.count]) |s| {
            if (s.to >= joined.from and s.from <= joined.to) {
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
            if (i > 0) assert(r.spans[i - 1].to < s.from); // Apart, never touching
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
    assert(w > 0); // Learned speeds are `min_wpm` or more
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

/// How a book's page speeds spread around their average: how many, their sum and the
/// sum of their squares, each page in whole words a minute so the sums save as they
/// are. A page further than `spread_flukes` spreads from the average is unusual, as the
/// Kindle's own reader judges its pages; a reader steady in a book is judged closely,
/// an uneven one loosely.
pub const Spread = struct {
    pages: u32 = 0,
    sum: u64 = 0,
    squares: u64 = 0,

    /// The spread saved for a book. Sums that couldn't come from `add` mean none yet,
    /// as the file sits on the USB drive.
    pub fn of(pages: u32, sum: u64, squares: u64) Spread {
        const none: Spread = .{};
        if (pages == 0) return none;
        const n: u128 = pages;
        if (sum < n * min_wpm or sum > n * max_wpm) return none;
        // A sum of squares is at least the square of the sum over the count, and at
        // most the count of the fastest page's
        if (@as(u128, squares) * n < @as(u128, sum) * sum) return none;
        if (squares > n * max_wpm * max_wpm) return none;
        const s: Spread = .{ .pages = pages, .sum = sum, .squares = squares };
        assert(s.pages > 0);
        return s;
    }

    fn add(s: *Spread, page_wpm: f64) void {
        // `reading_wpm` bounds every page counted
        assert(page_wpm >= min_wpm);
        assert(page_wpm <= max_wpm);
        const w: u64 = @intFromFloat(@round(page_wpm));
        if (s.pages == std.math.maxInt(u32)) return; // Spread enough known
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
        // Rounding can take a spread of none a hair under zero
        const deviation = @sqrt(@max(variance, 0));
        assert(mean >= min_wpm);
        return @abs(page_wpm - mean) > spread_flukes * deviation;
    }
};

/// Minutes to read `words` at `wpm` words a minute, rounded up: the reader's speed's,
/// and running mode's pace's.
pub fn minutes_at(wpm: f64, words: u64) u64 {
    assert(wpm > 0);
    assert(std.math.isFinite(wpm));
    // Less a hair, so 1000 words at 250 a minute is 4 minutes, not 5 by rounding error.
    const minutes = @ceil(@as(f64, @floatFromInt(words)) / wpm - 1e-9);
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
/// Japanese, which put no spaces between words (`unicode.is_word_by_itself`). Whole
/// books are counted when opened, so ASCII goes 32 bytes at a time.
pub fn count_words(text: []const u8) u64 {
    // A paragraph's text, on a 32-bit device: its length fits.
    assert(text.len <= std.math.maxInt(u32));
    var count: Count = .{};
    var i: u32 = 0;
    // Each step takes a byte at least
    while (i < text.len) {
        const before = i;
        // ASCII a chunk at a time, unless after a word by itself, where a letter starts
        // a word and punctuation doesn't (`unicode.word_step`), so a character at a time
        if (i + lanes <= text.len and count.state != .by_itself) {
            const chunk: Bytes = text[i..][0..lanes].*;
            const high: u32 = @bitCast(chunk >= @as(Bytes, @splat(ascii_end)));
            // The ASCII up to the first other character, all of it when none is
            const ascii: u32 = @ctz(high);
            count.ascii_bytes(chunk, ascii);
            i += ascii;
            if (high == 0) continue;
        }
        // Not UTF-8: the replacement character, a byte of a word
        const c = unicode.character_or_replacement(text, i);
        count.character(c.cp);
        i += c.len;
        assert(i > before);
    }
    assert(count.words <= text.len); // A word takes a byte at least
    return count.words;
}

const lanes = 32;
const Bytes = @Vector(lanes, u8);
const ascii_end = unicode.ascii_end;

/// Words counted so far, and whether the last character ended one.
const Count = struct {
    words: u64 = 0,
    state: unicode.WordState = .space,

    /// By the one rule of where words start, which running's phrases read by too.
    fn character(c: *Count, cp: u21) void {
        const step = unicode.word_step(c.state, cp);
        if (step.starts) c.words += 1;
        c.state = step.after;
    }

    /// The first `len` bytes of `chunk`, ASCII, at once: a word starts on a non-space
    /// after a space.
    fn ascii_bytes(c: *Count, chunk: Bytes, len: u32) void {
        assert(len <= lanes);
        if (len == 0) return;
        // As `ascii_space`, a range at a time
        const controls = (chunk >= @as(Bytes, @splat('\t'))) &
            (chunk <= @as(Bytes, @splat('\r')));
        const separators = (chunk >= @as(Bytes, @splat(separators_first))) &
            (chunk <= @as(Bytes, @splat(' ')));
        assert(c.state != .by_itself); // Its followers go a character at a time
        const sp: u32 = @as(u32, @bitCast(controls)) | @as(u32, @bitCast(separators));
        const prev: u32 = (sp << 1) | @intFromBool(c.state == .space);
        const all: u32 = std.math.maxInt(u32);
        const taken: u32 = if (len == lanes) all else (@as(u32, 1) << @intCast(len)) - 1;
        c.words += @popCount(~sp & prev & taken);
        c.state = if ((sp >> @intCast(len - 1)) & 1 == 1) .space else .word;
    }
};

/// The ASCII that separates words, as unicode.zig's `is_space` has it (a test checks):
/// tab to carriage return, and the four information separators just before the space.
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
    // The same 32 bytes at a time
    const chunked = "a\rb\rc\rd\re\rf\rg\rh\ri\rj\rk\rl\rm\rn\ro\rp\r" ++
        "a\x0bb\x0cc\x1cd\x1de\x1ff\rg\rh\ri\rj\rk\rl\rm\rn\ro\rp";
    try std.testing.expectEqual(@as(u64, 32), count_words(chunked));
}

test "Chinese and Japanese count a word a character, beside spaced words, in any order" {
    const cat = "\u{543e}\u{8f29}\u{306f}\u{732b}\u{3067}\u{3042}\u{308b}"; // 吾輩は猫である
    try std.testing.expectEqual(@as(u64, 7), count_words(cat));
    try std.testing.expectEqual(@as(u64, 3), count_words("Hello \u{4e16}\u{754c}")); // Hello 世界
    // A no-break space parts words too
    try std.testing.expectEqual(@as(u64, 2), count_words("caf\u{e9}\u{a0}cr\u{e8}me"));
    try std.testing.expectEqual(@as(u64, 2), count_words("\u{4e16}abc")); // 世 then a word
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
        // Counted from a character's start only: one inside é starts nowhere
        if (unicode.character_at(text, @intCast(start)) == null) continue;
        try std.testing.expectEqual(one.words, count_words(text[start..]));
    }
}

/// Time counted toward a book: the time on a page, unless it was left open.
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

/// How long a book has been read, for a line about it: "3 h 12 min", or null under a
/// minute, when there's nothing worth saying. Callers add their own words around it.
pub fn reading_time(buf: *Minutes, seconds: u64) ?[]const u8 {
    if (seconds < 60) return null;
    const minutes = seconds / 60;
    assert(minutes >= 1); // So "1 min" is never a rounded-up zero
    return format_minutes(buf, minutes);
}

/// Timestamps before this (2001) can't be a real reading: a clock reset to 1970, or
/// a placeholder like 1.
const earliest_plausible = 1_000_000_000;

/// After 2001 and not more than a day ahead of `now` (a clock set back): a time the
/// device's clock could really have had, when a reading or a battery sample was taken.
pub fn plausible(time: u64, now: u64) bool {
    return time >= earliest_plausible and time <= now +| std.time.s_per_day;
}

/// The longest `ago` says: the largest count there is of its longest unit.
pub const ago_bytes_max = std.fmt.count("{d} {s} ago", .{ std.math.maxInt(i64), "months" });

const Unit = struct { days: i64, name: []const u8, most: i64 };
// Largest first. A unit is used from two of it up, so no "1 weeks"; months stop at
// 23 so they never read as "24 months" before turning into "2 years".
const units = [_]Unit{
    .{ .days = 365, .name = "years", .most = std.math.maxInt(i64) },
    .{ .days = 30, .name = "months", .most = 23 },
    .{ .days = 7, .name = "weeks", .most = std.math.maxInt(i64) },
    .{ .days = 1, .name = "days", .most = std.math.maxInt(i64) },
};

/// When `then` was, in words: "today", "yesterday", "3 days ago". Days are calendar
/// days in local time (`utc_offset` seconds east of UTC), so last night is
/// "yesterday" by morning. Null for a time that can't be right: before 2001, or more
/// than a day ahead of `now`, as after the clock is set back.
pub fn ago(buf: []u8, then: u64, now: u64, utc_offset: i64) ?[]const u8 {
    assert(buf.len >= ago_bytes_max); // Whatever it says fits
    if (!plausible(then, now)) return null;
    const day_then = @divFloor(@as(i64, @intCast(then)) + utc_offset, std.time.s_per_day);
    const day_now = @divFloor(@as(i64, @intCast(now)) + utc_offset, std.time.s_per_day);
    // At most a day ahead, so at most a calendar day ahead.
    assert(day_then <= day_now + 1);
    const days = @max(day_now - day_then, 0);
    // Into `buf` too, as every answer is: a caller keeps what's in its buffer
    if (days == 0) return std.fmt.bufPrint(buf, "today", .{}) catch null;
    if (days == 1) return std.fmt.bufPrint(buf, "yesterday", .{}) catch null;
    assert(days >= 2);
    for (units) |u| {
        if (days >= 2 * u.days) {
            const count = @min(@divFloor(days, u.days), u.most);
            return std.fmt.bufPrint(buf, "{d} {s} ago", .{ count, u.name }) catch null;
        }
    }
    unreachable; // Two days or more always meets the last unit
}

test "time since counts calendar days in local time" {
    var buf: [ago_bytes_max]u8 = undefined;
    const midnight: u64 = 1_800_000_000 - (1_800_000_000 % 86400); // A UTC midnight
    const morning = midnight + 7 * 3600;
    // Read at 23:30, looked at 07:00 next day: yesterday, though under 24 hours
    try std.testing.expectEqualStrings("yesterday", ago(&buf, midnight - 1800, morning, 0).?);
    const evening = midnight + 20 * 3600;
    try std.testing.expectEqualStrings("today", ago(&buf, midnight + 3600, evening, 0).?);
    // An hour east of UTC moves midnight: 23:30 UTC is already the next day there
    try std.testing.expectEqualStrings("today", ago(&buf, midnight - 1800, morning, 3600).?);
    // Slight skew
    try std.testing.expectEqualStrings("today", ago(&buf, midnight + 50, midnight, 0).?);
}

test "time since steps through units at their edges" {
    var buf: [ago_bytes_max]u8 = undefined;
    const now: u64 = 1_800_000_000 - (1_800_000_000 % 86400) + 43200; // Midday
    const day: u64 = 86400;
    const cases = [_]struct { days: u64, want: []const u8 }{
        .{ .days = 1, .want = "yesterday" },       .{ .days = 2, .want = "2 days ago" },
        .{ .days = 13, .want = "13 days ago" },    .{ .days = 14, .want = "2 weeks ago" },
        .{ .days = 59, .want = "8 weeks ago" },    .{ .days = 60, .want = "2 months ago" },
        .{ .days = 700, .want = "23 months ago" }, .{ .days = 729, .want = "23 months ago" },
        .{ .days = 730, .want = "2 years ago" },
    };
    for (cases) |c| {
        try std.testing.expectEqualStrings(c.want, ago(&buf, now - c.days * day, now, 0).?);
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

/// The saved speed. It sits on the USB drive, so anything that couldn't come from
/// record() means start over; it must never stop the reader.
pub fn parse(content: []const u8) Speed {
    var it = std.mem.tokenizeAny(u8, content, " \n");
    // Older files start over
    if (!std.mem.eql(u8, it.next() orelse return .{}, format_tag)) return .{};
    const pages = std.fmt.parseInt(u32, it.next() orelse return .{}, 10) catch return .{};
    const words = std.fmt.parseFloat(f64, it.next() orelse return .{}) catch return .{};
    const seconds = std.fmt.parseFloat(f64, it.next() orelse return .{}) catch return .{};
    // Each test is also false for NaN.
    if (!(seconds >= 0 and seconds <= max_seconds + 1 and words >= 0)) return .{};
    if (seconds > 0) {
        const w = words * 60 / seconds;
        if (!(w >= min_wpm * 0.99 and w <= max_wpm * 1.01)) return .{};
    } else if (words != 0) return .{};
    const speed: Speed = .{ .pages = pages, .words = words, .seconds = seconds };
    assert(speed.seconds >= 0);
    assert(speed.words >= 0);
    return speed;
}

/// Room for the speed's line in the speed file: its tag, the pages, and the two sums,
/// which `record` keeps far under ten digits before their decimals.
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
    // 250 words a minute: 1000 more words is 4 minutes, 1001 rounds up to 5.
    try std.testing.expectEqual(@as(u64, 4), s.minutes_for(1000).?);
    try std.testing.expectEqual(@as(u64, 5), s.minutes_for(1001).?);
}

test "five quick pages aren't enough to learn from" {
    var s = Speed{};
    for (0..5) |_| page(&s, 60, 5); // 720 wpm, 25 s in all
    try std.testing.expect(!s.known());
}

test "each filter alone keeps a page out" {
    const cases = [_]struct { words: u64, seconds: f64 }{
        .{ .words = 10, .seconds = 2 }, // Too few words (300 wpm otherwise)
        .{ .words = 30, .seconds = 2.5 }, // Too quick (720 wpm otherwise)
        .{ .words = 2000, .seconds = 301 }, // Stepped away (399 wpm otherwise)
        .{ .words = 1000, .seconds = 60 }, // Faster than anyone reads
        .{ .words = 30, .seconds = 60 }, // Slower than reading
    };
    for (cases) |c| {
        var s = Speed{};
        page(&s, c.words, c.seconds);
        try std.testing.expectEqual(@as(u32, 0), s.pages);
    }
}

test "a page far from the usual speed is a fluke" {
    var s = learned(250);
    const before = s;
    page(&s, 900, 60); // 3.6 times faster
    page(&s, 40, 60); // 6 times slower
    try std.testing.expectEqual(before.words, s.words);
    page(&s, 600, 60); // 2.4 times: a lighter book, counted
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
    // 250 words a minute over the time actually spent: 240 minutes, give or take the
    // fading (an average of page speeds would say 180).
    const minutes = s.minutes_for(60000).?;
    try std.testing.expect(minutes >= 238 and minutes <= 246);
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
        const len = r.uintLessThan(usize, buf.len);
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
    // Still learning, however well the reader's speed across books is known
    try std.testing.expectEqual(@as(?u64, null), minutes_left(b.wpm(), 1000));
    for (0..learn_pages - 1) |_| book_page(&b, 200, 60);
    try std.testing.expectEqual(@as(?u64, null), minutes_left(b.wpm(), 1000));
    book_page(&b, 200, 60);
    // 1000 words at the book's own 200 a minute
    try std.testing.expectEqual(@as(?u32, 200), b.wpm());
    try std.testing.expectEqual(@as(?u64, 5), minutes_left(b.wpm(), 1000));
}

test "a book's speed settles as it's read, a few quick pages late in it barely moving it" {
    var b: BookSpeed = .{};
    for (0..200) |_| book_page(&b, 250, 60);
    try std.testing.expectEqual(@as(?u32, 250), b.wpm());
    // Ten pages at twice the speed: the reader's own speed fading would follow them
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
    // The reader reads 300 a minute elsewhere; this book, 80: under a third of that
    var b: BookSpeed = .{};
    for (0..learn_pages) |_| book_page(&b, 80, 60);
    try std.testing.expectEqual(@as(?u32, 80), b.wpm());
}

test "the spans read join as they touch, and keep apart otherwise" {
    var r: ReadSpans = .{};
    r.add(100, 200);
    try std.testing.expect(r.overlaps(150, 160));
    try std.testing.expect(r.overlaps(50, 101));
    try std.testing.expect(!r.overlaps(200, 300)); // The next page, from the word after
    try std.testing.expect(!r.overlaps(0, 100));
    r.add(300, 400);
    r.add(200, 300); // The page between: one span
    try std.testing.expectEqual(@as(u8, 1), r.count);
    try std.testing.expectEqual(@as(u64, 100), r.spans[0].from);
    try std.testing.expectEqual(@as(u64, 400), r.spans[0].to);
    // A page far ahead stays apart, and reads back as saved
    r.add(9000, 9300);
    const back = ReadSpans.of(r.to_saved());
    try std.testing.expectEqual(@as(u8, 2), back.count);
    try std.testing.expect(!back.overlaps(400, 8999));
}

test "past the most spans kept, the two nearest are joined" {
    var r: ReadSpans = .{};
    // Spans 1000 words apart, but the last two only 10
    for (0..read_spans_max) |i| r.add(i * 1000, i * 1000 + 100);
    r.add(read_spans_max * 1000 - 890, read_spans_max * 1000 - 800);
    try std.testing.expectEqual(@as(u8, read_spans_max), r.count);
    try std.testing.expect(r.overlaps(read_spans_max * 1000 - 895, read_spans_max * 1000 - 894));
    try std.testing.expect(!r.overlaps(150, 900)); // The others still apart
}

test "spans saved out of order or backward read back sorted, the bad ones passed over" {
    var saved: ReadSpans.Saved = @splat(.{ 0, 0 });
    saved[0] = .{ 500, 600 };
    saved[1] = .{ 100, 200 };
    saved[2] = .{ 900, 800 }; // Backward
    saved[3] = .{ 150, 550 }; // Joins the two
    const r = ReadSpans.of(saved);
    try std.testing.expectEqual(@as(u8, 1), r.count);
    try std.testing.expectEqual(@as(u64, 100), r.spans[0].from);
    try std.testing.expectEqual(@as(u64, 600), r.spans[0].to);
}

test "a book's speed keeps to the pages that look like reading" {
    var b: BookSpeed = .{};
    for (0..learn_pages) |_| book_page(&b, 250, 60);
    const before = b;
    book_page(&b, 250, 2); // Flicked past
    book_page(&b, 2000, 301); // Left open
    book_page(&b, 10, 30); // A title page
    try std.testing.expectEqual(before.pages, b.pages);
    try std.testing.expectEqual(before.words, b.words);
}

test "a book's speed saved reads back, and sums that couldn't be are none learned" {
    var b: BookSpeed = .{};
    for (0..learn_pages) |_| book_page(&b, 250, 60);
    const back = BookSpeed.of(b.pages, b.words, b.ms);
    try std.testing.expectEqual(b.wpm(), back.wpm());
    const bad = [_][3]u64{
        .{ 5, 1250, 0 }, // Words in no time
        .{ 5, 1, 300_000 }, // Slower than reading
        .{ 5, 1_000_000, 300_000 }, // Faster than anyone reads
        .{ 1, 4000, 600_000 }, // A page longer than a page is counted (400 a minute)
        .{ 5, 50, 5_000 }, // Pages quicker than a page is counted
    };
    for (bad) |c| {
        const of = BookSpeed.of(@intCast(c[0]), c[1], c[2]);
        try std.testing.expectEqual(@as(u32, 0), of.pages);
        try std.testing.expectEqual(@as(?u32, null), of.wpm());
    }
}

test "a damaged speed file starts over instead of stopping the reader" {
    const bad = [_][]const u8{
        "garbage",
        "13203 57\n", // The first, byte-based file
        "wpm 5 250 0\n", // The short-lived per-page average
        "speed 5 1e-300 0\n",
        "speed 5 100 1e-300\n", // Absurdly fast
        "speed 7 1e50 1e50\n",
        "speed 5 nan 600\n",
        "speed 5 10 600\n", // 1 wpm
        "speed 4294967296 2500 600\n",
    };
    for (bad) |content| try std.testing.expectEqual(Speed{}, parse(content));
    // The largest real file still fits the save buffer.
    var buf: SpeedLine = undefined;
    const most = Speed{
        .pages = std.math.maxInt(u32),
        .words = max_seconds * max_wpm / 60,
        .seconds = max_seconds,
    };
    try std.testing.expect(format(&buf, most).len > 0);
    try std.testing.expectEqual(most.pages, parse(format(&buf, most)).pages);
}

test "a book judges its pages by their own spread once enough give it, as the Kindle does" {
    var b: BookSpeed = .{};
    // Pages of 200 to 300 words a minute, evenly: 250 on average, spread about 41
    for (0..spread_judged_pages) |i| book_page(&b, 200 + 100 * (i % 2), 60);
    const before = b;
    book_page(&b, 450, 60); // Five spreads off: a fluke
    try std.testing.expectEqual(before.pages, b.pages);
    book_page(&b, 330, 60); // Within three: counted
    try std.testing.expectEqual(before.pages + 1, b.pages);
    // A steadier reader is judged more closely: 330 is far from a steady 250
    var steady: BookSpeed = .{};
    for (0..spread_judged_pages) |i| book_page(&steady, 245 + 10 * (i % 2), 60);
    const steady_before = steady;
    book_page(&steady, 330, 60);
    try std.testing.expectEqual(steady_before.pages, steady.pages);
    // Flukes that keep coming mean the reader changed
    for (0..flukes_to_believe - 1) |_| book_page(&steady, 330, 60);
    try std.testing.expectEqual(steady_before.pages + 1, steady.pages);
}

test "a book's spread saved reads back, and sums that couldn't be are none" {
    var b: BookSpeed = .{};
    for (0..spread_judged_pages) |i| book_page(&b, 200 + 100 * (i % 2), 60);
    const back = Spread.of(b.spread.pages, b.spread.sum, b.spread.squares);
    try std.testing.expectEqual(b.spread, back);
    const bad = [_][3]u64{
        .{ 0, 250, 62_500 }, // Sums of no pages
        .{ 2, 20, 200 }, // Slower than reading
        .{ 2, 2_000, 2_000_000 }, // Faster than anyone reads
        .{ 2, 500, 100 }, // Squares too few for the sum
        .{ 2, 500, 2_000_000 }, // Squares too many for any page
    };
    for (bad) |c| {
        const of = Spread.of(@intCast(c[0]), c[1], c[2]);
        try std.testing.expectEqual(@as(u32, 0), of.pages);
    }
}
