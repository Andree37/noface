//! A paragraph of an EPUB being read: its text as the markup adds to it, and what lies in that
//! text, its runs, links, inserts and what's left out, kept with it as it's trimmed and cut,
//! until it's settled.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const zip = @import("zip.zig");
const xml = @import("../base/xml.zig");
const cuts = @import("cuts.zig");
const links = @import("links.zig");
const math = @import("math.zig");
const spacing = @import("spacing.zig");

/// The spaces a tab in preformatted text stands for, as editors show code.
const tab_spaces = 4;
/// A preformatted line's indent (U+00A0), which layout keeps at a line's start, where it lets
/// ordinary spaces go.
const no_break_space = "\u{00a0}";

/// How text is set apart from its paragraph's look.
pub const Setting = struct {
    bold: ?bool = null,
    italic: ?bool = null,
    small_caps: ?bool = null,
    case: ?book.Case = null,
    lines: ?book.Lines = null,
    level: book.Level = .base,
};

/// An insert noted as its paragraph is read, and whether the book hides it.
const Shown = struct { insert: book.Insert, hidden: bool };

/// What of the text so far has ink.
const Extent = struct {
    /// Where the last character with ink ends.
    inked_end: u32 = 0,
    /// Where the last character with ink that's shown ends.
    shown_end: u32 = 0,
    /// The least size of what's shown, against the book's.
    size_least: f32 = std.math.floatMax(f32),
    /// The most size of it.
    size_most: f32 = 0,
};

/// A paragraph read whole: its text, runs and links the draft's own until it's cleared, its
/// inserts and cuts made for the book.
pub const Settled = struct {
    text: []const u8,
    runs: []const book.Run,
    links: []const links.Link,
    inserts: []const book.Insert,
    cuts: []const book.Cut,
    /// What was taken out of its text, until it's cleared: null for nothing.
    taken: ?*const cuts.Cuts,
    /// The book hides it whole. It keeps its text, as it's still a paragraph (book.zig).
    hidden: bool,
    /// The size all of its text has, against the book's; null when it's of several, or none is
    /// shown.
    size: ?f32,

    /// Where in its text byte `at` of it as it was read is.
    pub fn place(settled: *const Settled, at: u32) u32 {
        const moved = if (settled.taken) |taken| taken.moved(at) else at;
        assert(moved <= at);
        return @intCast(@min(moved, settled.text.len));
    }
};

/// What the paragraph holds goes as it's cleared; how the markup sets its text, and what it
/// has open, go on into the next.
pub const Draft = struct {
    /// The book's memory.
    alloc: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(book.Run) = .empty,
    links: std.ArrayList(links.Link) = .empty,
    /// What the markup shows beside the text so far (book.zig `Insert`).
    inserts: std.ArrayList(Shown) = .empty,
    /// Where text set apart from what's beside it starts and ends.
    edges: std.ArrayList(u32) = .empty,
    /// What's left out of the text as it's settled.
    cuts: cuts.Cuts = .{},
    extent: Extent = .{},
    setting: Setting = .{},
    /// Where the text set as `setting` began, when it's set apart.
    run_start: ?u32 = null,
    /// Where the text the book hides began, while it goes on.
    hidden_start: ?u32 = null,
    /// Where the text that's in a link began, while it goes on.
    link_start: ?u32 = null,

    /// The text so far, in bytes: of one chapter's file, which decoding only shrinks.
    pub fn length(d: *const Draft) u32 {
        const bytes = d.text.items.len;
        assert(bytes <= zip.size_max);
        return @intCast(bytes);
    }

    /// The text added from byte `start` on.
    pub fn since(d: *const Draft, start: u32) []const u8 {
        assert(start <= d.length());
        return d.text.items[start..];
    }

    pub fn is_empty(d: *const Draft) bool {
        return d.text.items.len == 0;
    }

    /// The text from here on is set as `setting`: where that's not as it was, a run ends
    /// and another starts.
    pub fn set(d: *Draft, setting: Setting) !void {
        if (std.meta.eql(setting, d.setting)) return;
        try d.end_run();
        d.setting = setting;
        d.start_run();
        assert(std.meta.eql(d.setting, setting));
    }

    fn start_run(d: *Draft) void {
        assert(d.run_start == null);
        if (!std.meta.eql(d.setting, Setting{})) d.run_start = d.length();
        if (d.runs.getLastOrNull()) |last| assert(last.end <= d.length());
    }

    fn end_run(d: *Draft) !void {
        const start = d.run_start orelse return;
        d.run_start = null;
        const end = d.length();
        assert(start <= end);
        if (d.runs.getLastOrNull()) |last| assert(last.end <= start);
        if (end == start) return;
        try d.runs.append(d.alloc, .{
            .start = start,
            .end = end,
            .bold = d.setting.bold,
            .italic = d.setting.italic,
            .small_caps = d.setting.small_caps,
            .case = d.setting.case,
            .lines = d.setting.lines,
            .level = d.setting.level,
        });
    }

    /// The book hides the text from here on, up to `show`.
    pub fn hide(d: *Draft) void {
        assert(d.hidden_start == null);
        d.hidden_start = d.length();
        assert(d.extent.shown_end <= d.length());
    }

    pub fn show(d: *Draft) !void {
        const start = d.hidden_start.?;
        try d.cuts.add(d.alloc, start, d.length());
        d.hidden_start = null;
        assert(start <= d.text.items.len);
    }

    /// The text from here on is a link's, up to `end_link`, its last paragraph's alone.
    pub fn start_link(d: *Draft) void {
        d.link_start = d.length();
        if (d.links.getLastOrNull()) |last| assert(last.end <= d.length());
    }

    /// The link started ends here: where its text starts, null when it has none.
    pub fn end_link(d: *Draft) ?u32 {
        const start = d.link_start.?;
        d.link_start = null;
        assert(start <= d.length());
        return if (start < d.length()) start else null;
    }

    /// The text from `start` on, where a link has ended, goes to `target`.
    pub fn add_link(d: *Draft, start: u32, target: links.Place) !void {
        assert(d.link_start == null);
        assert(start < d.length());
        try d.links.append(d.alloc, .{ .start = start, .end = d.length(), .target = target });
    }

    /// Adds `raw`, markup's text, each run of its white space, which is layout, one space;
    /// whether it was spaced from what came before by its own.
    pub fn add(d: *Draft, raw: []const u8) !bool {
        const start = d.length();
        try xml.decode(&d.text, d.alloc, raw);
        const written = d.text.items[start..];
        const spaced = written.len > 0 and
            std.mem.indexOfScalar(u8, spacing.whitespace, written[0]) != null;
        d.text.shrinkRetainingCapacity(spacing.collapse(d.text.items, start));
        if (d.text.items.len > 0) assert(d.text.items[0] != ' ');
        assert(d.text.items.len >= start);
        return spaced;
    }

    /// Adds `raw`, preformatted text, as written (HTML, 13.2.6.4.7): each of its line breaks
    /// one, each tab as spaces, and each line's indent made no-break spaces.
    pub fn add_preformatted(d: *Draft, raw: []const u8) !void {
        const start = d.length();
        try xml.decode(&d.text, d.alloc, raw);
        const written = try d.alloc.dupe(u8, d.text.items[start..]);
        defer d.alloc.free(written);
        d.text.shrinkRetainingCapacity(start);
        assert(written.len <= raw.len);
        var line_start = start == 0 or d.text.items[start - 1] == '\n';
        for (written, 0..) |byte, at| {
            if (byte == '\r' and at + 1 < written.len and written[at + 1] == '\n') continue;
            if (byte == '\n' or byte == '\r') {
                const opens_the_element = d.text.items.len == 0;
                if (!opens_the_element) try d.text.append(d.alloc, '\n');
                line_start = true;
                continue;
            }
            const spaces: u32 = if (byte == ' ') 1 else if (byte == '\t') tab_spaces else 0;
            if (spaces == 0) {
                try d.text.append(d.alloc, byte);
                line_start = false;
                continue;
            }
            const space: []const u8 = if (line_start) no_break_space else " ";
            for (0..spaces) |_| try d.text.appendSlice(d.alloc, space);
        }
        assert(d.text.items.len >= start);
    }

    /// Lays out the white space of the text from `start`, just added, as `space` has it: left
    /// out when it's a formula's markup. `spaced` text shows again the space before it.
    pub fn space_out(d: *Draft, start: u32, space: math.Space, spaced: bool) !void {
        assert(start <= d.text.items.len);
        assert(d.extent.inked_end <= start);
        const wants_space_before = switch (space) {
            .kept => spaced and d.hidden_start == null,
            .kept_before => true,
            .dropped => false,
        };
        const has_space_before = start > 0 and d.text.items[start - 1] == ' ';
        if (wants_space_before and has_space_before) d.cuts.give_back(start - 1);
        if (space != .dropped) return;
        for (d.text.items[start..], start..) |byte, at| {
            if (byte == ' ') try d.cuts.add(d.alloc, @intCast(at), @intCast(at + 1));
        }
    }

    /// Notes what of the text from `start`, just added at `size` of the book's, has ink.
    pub fn measure(d: *Draft, start: u32, size: f32) void {
        assert(size > 0);
        assert(start <= d.text.items.len);
        if (book.is_blank(d.text.items[start..])) return;
        d.extent.inked_end = d.length();
        if (d.hidden_start != null) return;
        d.extent.shown_end = d.extent.inked_end;
        d.extent.size_least = @min(d.extent.size_least, size);
        d.extent.size_most = @max(d.extent.size_most, size);
    }

    /// Shows `text` beside the paragraph's, before what comes next or after what came
    /// last (book.zig `Insert`), copied into the book's memory.
    pub fn insert(d: *Draft, side: book.Side, text: []const u8) !void {
        if (text.len == 0) return;
        const kept = try d.alloc.dupe(u8, text);
        try d.inserts.append(d.alloc, .{
            .insert = .{ .at = d.length(), .side = side, .text = kept },
            .hidden = d.hidden_start != null,
        });
        assert(d.inserts.items.len > 0);
    }

    /// What comes before here and after it are kept apart, as two spaces do, where they'd touch.
    pub fn set_apart(d: *Draft) !void {
        if (d.edges.getLastOrNull()) |last| assert(last <= d.length());
        try d.edges.append(d.alloc, d.length());
        assert(d.edges.items.len > 0);
    }

    /// Shows `text` after what came last, closing what an insert before it opened: neither
    /// round nothing.
    pub fn insert_closing(d: *Draft, text: []const u8) !void {
        if (text.len == 0) return;
        assert(d.extent.shown_end <= d.extent.inked_end);
        assert(d.extent.inked_end <= d.length());
        const hidden = d.hidden_start != null;
        const end = if (hidden) d.extent.inked_end else d.extent.shown_end;
        while (d.inserts.items.len > 0) {
            const last = d.inserts.items[d.inserts.items.len - 1];
            assert(last.insert.at <= d.text.items.len);
            const shown_since = last.insert.at < end;
            if (shown_since) break;
            const hidden_inside = last.hidden and !hidden;
            if (!hidden_inside and last.insert.side == .after) break;
            d.inserts.shrinkRetainingCapacity(d.inserts.items.len - 1);
            if (!hidden_inside) return;
        }
        try d.insert(.after, text);
    }

    /// The paragraph, ended here: null when it has no text. One shown is without what the book
    /// hides of it and its formulas' white space; one hidden whole keeps its text.
    pub fn settle(d: *Draft) !?Settled {
        try d.end_run();
        if (d.hidden_start) |start| try d.cuts.add(d.alloc, start, d.length());
        _ = d.trim_end();
        if (d.is_empty()) return null;
        assert(d.text.items[0] != ' ');
        const any_shown = d.extent.shown_end > 0;
        const hidden = !any_shown and d.cuts.any();
        const left_out = if (any_shown) try d.take_cuts() else &.{};
        assert(!d.is_empty());
        if (any_shown) assert(d.extent.size_least <= d.extent.size_most);
        const one_size = d.extent.size_least == d.extent.size_most;
        return .{
            .text = d.text.items,
            .runs = d.runs.items,
            .links = d.links.items,
            .inserts = try d.settle_inserts(hidden),
            .cuts = left_out,
            .taken = if (left_out.len > 0) &d.cuts else null,
            .hidden = hidden,
            .size = if (one_size) d.extent.size_most else null,
        };
    }

    /// Lets go of the paragraph settled. What was open in it goes on from the next's start.
    pub fn clear(d: *Draft) void {
        assert(d.run_start == null);
        d.text.clearRetainingCapacity();
        d.runs.clearRetainingCapacity();
        d.links.clearRetainingCapacity();
        d.inserts.clearRetainingCapacity();
        d.edges.clearRetainingCapacity();
        d.cuts.clear();
        d.extent = .{};
        if (d.hidden_start != null) d.hidden_start = 0;
        if (d.link_start != null) d.link_start = 0;
        d.start_run();
        assert(d.is_empty());
        if (d.run_start) |start| assert(start == 0);
    }

    /// Takes the spaces and line breaks off the text's end, which end nothing, and the
    /// runs and links back to where it now ends; how many.
    fn trim_end(d: *Draft) u32 {
        const before = d.length();
        while (d.text.items.len > 0) {
            const last = d.text.items[d.text.items.len - 1];
            if (last != ' ' and last != '\n') break;
            _ = d.text.pop();
        }
        const after = d.length();
        trim_ranges(book.Run, &d.runs, after);
        trim_ranges(links.Link, &d.links, after);
        assert(after <= before);
        return before - after;
    }

    /// Takes the cuts out of the text, its runs, links, inserts and edges moved with the rest;
    /// what went, for the paragraph to keep.
    fn take_cuts(d: *Draft) ![]const book.Cut {
        assert(d.extent.shown_end > 0);
        if (!d.cuts.settle(d.text.items)) return &.{};
        d.move_ranges(book.Run, d.runs.items);
        d.move_ranges(links.Link, d.links.items);
        for (d.inserts.items) |*shown| shown.insert.at = d.cuts.moved(shown.insert.at);
        for (d.edges.items) |*edge| edge.* = d.cuts.moved(edge.*);
        d.text.shrinkRetainingCapacity(d.cuts.take(d.text.items));
        const trimmed = d.trim_end();
        assert(!d.is_empty());
        return d.cuts.left_out(d.alloc, d.length(), trimmed);
    }

    fn move_ranges(d: *const Draft, comptime Range: type, ranges: []Range) void {
        for (ranges) |*range| {
            assert(range.start <= range.end);
            range.start = d.cuts.moved(range.start);
            range.end = d.cuts.moved(range.end);
            assert(range.start <= range.end);
        }
    }

    /// The inserts of the paragraph, its text settled, each against the character it's shown
    /// beside, in the order they're shown: those beside none, or hidden in one shown, gone.
    fn settle_inserts(d: *const Draft, hidden: bool) ![]const book.Insert {
        const text = d.text.items;
        assert(text.len > 0);
        const settled = try d.alloc.alloc(book.Insert, d.inserts.items.len + d.edges.items.len);
        var kept: u32 = 0;
        for (d.inserts.items) |*noted| {
            if (noted.hidden and !hidden) continue;
            const shown = noted.insert;
            var at: u32 = @min(shown.at, d.length());
            switch (shown.side) {
                .before => while (at < text.len and text[at] == ' ') {
                    at += 1;
                },
                .after => while (at > 0 and text[at - 1] == ' ') {
                    at -= 1;
                },
            }
            if (at == @as(u32, if (shown.side == .before) d.length() else 0)) continue;
            settled[kept] = .{ .at = at, .side = shown.side, .text = shown.text };
            kept += 1;
        }
        kept += d.settle_edges(settled[kept..]);
        assert(kept <= settled.len);
        std.sort.block(book.Insert, settled[0..kept], {}, comes_first);
        return settled[0..kept];
    }

    /// The room at each of the text's edges that touches what's beside it, into `rooms`, after
    /// what ends there; how many.
    fn settle_edges(d: *const Draft, rooms: []book.Insert) u32 {
        const text = d.text.items;
        assert(rooms.len >= d.edges.items.len);
        var count: u32 = 0;
        var last: u32 = 0;
        for (d.edges.items) |edge| {
            assert(edge >= last);
            if (edge == last or edge >= text.len) continue;
            last = edge;
            if (text[edge - 1] == ' ' or text[edge] == ' ') continue;
            const room = no_break_space ++ no_break_space;
            rooms[count] = .{ .at = edge, .side = .after, .text = room };
            count += 1;
        }
        assert(count <= rooms.len);
        return count;
    }

    fn comes_first(_: void, a: book.Insert, b: book.Insert) bool {
        if (a.at != b.at) return a.at < b.at;
        return a.side == .after and b.side == .before;
    }
};

/// Ends each of `ranges` by `length`, where the text now ends once trimmed, one left over no
/// text dropped.
fn trim_ranges(comptime Range: type, ranges: *std.ArrayList(Range), length: u32) void {
    var kept: u32 = 0;
    for (ranges.items) |range| {
        const end = @min(range.end, length);
        if (range.start >= end) continue;
        ranges.items[kept] = range;
        ranges.items[kept].end = end;
        kept += 1;
    }
    assert(kept <= ranges.items.len);
    ranges.shrinkRetainingCapacity(kept);
    for (ranges.items) |range| assert(range.end <= length);
}

test "a paragraph's last space ends nothing, nor a run that took it in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Draft = .{ .alloc = arena.allocator() };
    _ = try d.add("One ");
    try d.set(.{ .bold = true });
    _ = try d.add("two ");
    d.measure(0, 1);
    const one = (try d.settle()).?;
    try std.testing.expectEqualStrings("One two", one.text);
    try std.testing.expectEqual(@as(u32, "One two".len), one.runs[0].end);
    d.clear();
    try std.testing.expect(try d.settle() == null);
}

test "a run and a link that go on past a paragraph's end start the next, which has the link" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Draft = .{ .alloc = arena.allocator() };
    try d.set(.{ .bold = true });
    d.start_link();
    _ = try d.add("two");
    d.measure(0, 1);
    try std.testing.expectEqual(@as(usize, 0), (try d.settle()).?.links.len);
    d.clear();
    _ = try d.add("three");
    try d.add_link(d.end_link().?, links.place("c.xhtml", null));
    d.measure(0, 2);
    const next = (try d.settle()).?;
    try std.testing.expectEqual(true, next.runs[0].bold.?);
    try std.testing.expectEqual(@as(u32, 0), next.links[0].start);
    try std.testing.expectEqual(@as(?f32, 2), next.size);
}
