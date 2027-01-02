//! The tables of an EPUB being read: which part of the text each cell holds and where it
//! stands (HTML, 4.9.12), noted as the markup is read, and made the book's as a table ends.
//! One of a single column, or with a picture in it, isn't made.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const model = @import("../model/table.zig");
const line_break = @import("../text/line_break.zig");
const unicode = @import("../text/unicode.zig");
const xml = @import("../base/xml.zig");
const Settled = @import("draft.zig").Settled;
const Shelves = @import("shelves.zig").Shelves;

const Pos = book.Pos;
const columns_max = model.columns_max;

/// The most rows a cell is over, one that asks for none being over all that are left.
// HTML, 4.9.11
const row_span_max = 65534;

/// What an element is of a table.
pub const Part = enum {
    table,
    head,
    body,
    row,
    header,
    cell,

    const names = std.StaticStringMap(Part).initComptime(.{
        .{ "table", .table }, .{ "thead", .head }, .{ "tbody", .body }, .{ "tfoot", .body },
        .{ "tr", .row },      .{ "th", .header },  .{ "td", .cell },
    });

    pub fn of(name: []const u8) ?Part {
        return names.get(name);
    }
};

/// A row as its markup has it: its cells among the table's.
const Row = struct { from: u32, to: u32, first_cell: u32, cell_count: u32, header: bool };

/// Those made, and the table being read: the outermost one open, those in its cells read as the
/// cells' text.
pub const Tables = struct {
    /// The book's, in the text's order, in its memory.
    made: std.ArrayList(model.Table) = .empty,
    /// How many are open, one in another.
    depth: u32 = 0,
    /// The outermost one open is shown, so read.
    reading: bool = false,
    in_head: bool = false,
    rows: std.ArrayList(Row) = .empty,
    /// The rows' cells, each up to the next, their columns as the markup has them.
    cells: std.ArrayList(model.Cell) = .empty,
    /// The first of them that starts in the paragraph being read, at a byte of its draft.
    unsettled: u32 = 0,
    row: ?Row = null,
    /// The cell last opened has text, and so its alignment.
    aligned: bool = false,
    /// How many rows from the one being read on have a cell standing in each column.
    held: [columns_max]u32 = @splat(0),
    /// Where the row's next cell may stand.
    column: u32 = 0,
    /// What its cells need, by the columns they're over.
    gathered: std.ArrayList(Gathered) = .empty,
    /// It has more columns than are kept.
    too_wide: bool = false,

    /// Goes into `part`, which `tag` opens with the text so far up to `at`, set to `alignment`.
    /// One that isn't shown has no place in its table.
    pub fn open(
        t: *Tables,
        alloc: std.mem.Allocator,
        part: Part,
        tag: *const xml.Tag,
        at: Pos,
        alignment: book.Look.Alignment,
        shown: bool,
    ) !void {
        assert(t.made.items.len == 0 or t.made.getLast().to() <= at.para);
        if (part == .table) {
            t.depth += 1;
            if (t.depth == 1) t.start(shown);
            return;
        }
        assert(t.depth > 0 or t.row == null);
        if (t.depth != 1 or !t.reading) return;
        switch (part) {
            .table => unreachable,
            .head, .body => {
                t.in_head = part == .head;
                t.held = @splat(0);
            },
            .row => {
                try t.end_row(alloc, at);
                if (shown) t.start_row(at);
            },
            .header, .cell => if (shown) try t.start_cell(alloc, part, tag, at, alignment),
        }
    }

    /// Comes out of `part`, the text so far up to `at`: `paragraphs` are the book's so far.
    pub fn close(
        t: *Tables,
        alloc: std.mem.Allocator,
        part: Part,
        at: Pos,
        paragraphs: *Shelves,
    ) !void {
        assert(at.para == paragraphs.count);
        if (t.depth == 0) return;
        if (part == .table) {
            if (t.depth == 1) try t.end(alloc, at, paragraphs);
            t.depth -= 1;
            return;
        }
        assert(t.unsettled <= t.cells.items.len);
        if (t.depth != 1) return;
        switch (part) {
            .table => unreachable,
            .head => t.in_head = false,
            .row => try t.end_row(alloc, at),
            .body, .header, .cell => {},
        }
    }

    /// The chapter ends, and the tables its markup leaves open.
    pub fn end_chapter(t: *Tables, alloc: std.mem.Allocator, at: Pos, paragraphs: *Shelves) !void {
        if (t.depth > 0) try t.end(alloc, at, paragraphs);
        t.depth = 0;
        assert(t.row == null);
    }

    fn start(t: *Tables, shown: bool) void {
        assert(t.row == null);
        assert(t.depth == 1);
        t.reading = shown;
        t.in_head = false;
        t.too_wide = false;
        t.held = @splat(0);
        t.unsettled = 0;
        t.rows.clearRetainingCapacity();
        t.cells.clearRetainingCapacity();
    }

    fn start_row(t: *Tables, at: Pos) void {
        assert(t.row == null);
        assert(at.byte == 0);
        t.row = .{
            .from = at.para,
            .to = at.para,
            .first_cell = @intCast(t.cells.items.len),
            .cell_count = 0,
            .header = true,
        };
        t.column = 0;
    }

    /// The next cell of the row, in the first column free of those above it (HTML, 4.9.12.1).
    fn start_cell(
        t: *Tables,
        alloc: std.mem.Allocator,
        part: Part,
        tag: *const xml.Tag,
        at: Pos,
        alignment: book.Look.Alignment,
    ) !void {
        const row = if (t.row) |*open_row| open_row else return;
        while (t.column < columns_max and t.held[t.column] > 0) t.column += 1;
        if (t.column == columns_max) {
            t.too_wide = true;
            return;
        }
        const column = t.column;
        const span = std.math.clamp(span_of(tag, "colspan"), 1, columns_max - column);
        const rows_asked = span_of(tag, "rowspan");
        const rows_over = if (rows_asked == 0) row_span_max else @min(rows_asked, row_span_max);
        for (t.held[column..][0..span]) |*held| held.* = @max(held.*, rows_over);
        assert(span > 0);
        t.column += span;
        try t.cells.append(alloc, .{
            .from = at,
            .column = @intCast(column),
            .span = @intCast(span),
            .alignment = alignment,
        });
        t.aligned = false;
        row.cell_count += 1;
        row.header = row.header and (part == .header or t.in_head);
        assert(t.column <= columns_max);
    }

    /// The cell being read has more `text`, set to `alignment`: its first with ink says how all
    /// of it is.
    pub fn add_text(t: *Tables, text: []const u8, alignment: book.Look.Alignment) void {
        assert(t.unsettled <= t.cells.items.len);
        const row = t.row orelse return;
        if (t.aligned or row.cell_count == 0) return;
        if (book.is_blank(text)) return;
        assert(t.cells.items.len > 0);
        t.cells.items[t.cells.items.len - 1].alignment = alignment;
        t.aligned = true;
    }

    /// The paragraph being read has ended, as `settled`, or with no text: the cells that start
    /// in it do at a byte of its own.
    pub fn settle(t: *Tables, settled: ?*const Settled) void {
        assert(t.unsettled <= t.cells.items.len);
        for (t.cells.items[t.unsettled..]) |*cell| {
            const byte = if (settled) |paragraph| paragraph.place(cell.from.byte) else 0;
            const past_its_text = if (settled) |paragraph| byte == paragraph.text.len else false;
            assert(byte <= cell.from.byte);
            cell.from = if (past_its_text)
                .{ .para = cell.from.para + 1 }
            else
                .{ .para = cell.from.para, .byte = byte };
        }
        t.unsettled = @intCast(t.cells.items.len);
    }

    fn end_row(t: *Tables, alloc: std.mem.Allocator, at: Pos) !void {
        const open_row = t.row orelse return;
        assert(at.byte == 0);
        assert(t.unsettled == t.cells.items.len);
        var row = open_row;
        row.to = at.para;
        t.row = null;
        try t.rows.append(alloc, row);
        for (&t.held) |*rows| rows.* -|= 1;
    }

    /// The table being read has ended: made, when it's one to set in columns.
    fn end(t: *Tables, alloc: std.mem.Allocator, at: Pos, paragraphs: *Shelves) !void {
        assert(t.depth > 0);
        try t.end_row(alloc, at);
        assert(t.unsettled == t.cells.items.len);
        if (!t.reading or t.too_wide) return;
        if (has_picture(paragraphs, t.rows.items)) return;
        t.drop_empty(paragraphs);
        const columns = t.close_up();
        if (columns < 2) return;
        try t.made.append(alloc, try t.as_made(alloc, columns, paragraphs));
    }

    /// Lets go of the cells no text is shown in, and the rows of none. The text round a row's
    /// cells is the cell's before it, or the first one's.
    fn drop_empty(t: *Tables, paragraphs: *Shelves) void {
        var rows_kept: u32 = 0;
        var cells_kept: u32 = 0;
        for (t.rows.items) |row| {
            var kept = row;
            kept.first_cell = cells_kept;
            kept.cell_count = 0;
            const last = row.first_cell + row.cell_count;
            for (row.first_cell..last) |index| {
                var cell = t.cells.items[index];
                const until: Pos = if (index + 1 < last)
                    t.cells.items[index + 1].from
                else
                    .{ .para = row.to };
                if (!has_text(paragraphs, cell.from, until)) continue;
                if (kept.cell_count == 0) cell.from = .{ .para = row.from };
                t.cells.items[cells_kept] = cell;
                cells_kept += 1;
                kept.cell_count += 1;
            }
            if (kept.cell_count == 0) continue;
            assert(rows_kept < t.rows.items.len);
            t.rows.items[rows_kept] = kept;
            rows_kept += 1;
        }
        assert(cells_kept >= rows_kept);
        t.rows.shrinkRetainingCapacity(rows_kept);
        t.cells.shrinkRetainingCapacity(cells_kept);
        t.unsettled = cells_kept;
    }

    /// Takes out the columns no cell starts in; how many are left.
    fn close_up(t: *Tables) u32 {
        var starts: [columns_max + 1]u8 = @splat(0);
        for (t.cells.items) |cell| starts[cell.column + 1] = 1;
        for (starts[1..], starts[0..columns_max]) |*before, less| before.* += less;
        for (t.cells.items) |*cell| {
            const first = starts[cell.column];
            const past = starts[cell.column + cell.span];
            assert(first < past);
            cell.column = first;
            cell.span = past - first;
        }
        assert(starts[columns_max] <= columns_max);
        return starts[columns_max];
    }

    /// The table in the book's memory.
    fn as_made(
        t: *Tables,
        alloc: std.mem.Allocator,
        columns: u32,
        paragraphs: *Shelves,
    ) !model.Table {
        assert(columns > 1);
        assert(t.rows.items.len > 0);
        const cells = try alloc.dupe(model.Cell, t.cells.items);
        const rows = try alloc.alloc(model.Row, t.rows.items.len);
        for (t.rows.items, rows) |row, *made| {
            const own = cells[row.first_cell..][0..row.cell_count];
            made.* = .{ .from = row.from, .to = row.to, .cells = own };
        }
        const header_rows: u32 = for (t.rows.items, 0..) |row, index| {
            if (!row.header) break @intCast(index);
        } else @intCast(rows.len);
        return .{
            .rows = rows,
            .columns = @intCast(columns),
            .header_rows = header_rows,
            .needs = try needs_of(alloc, &t.gathered, rows, paragraphs),
        };
    }
};

/// The number `name` of `tag` says: one where it says none (HTML, 4.9.11).
fn span_of(tag: *const xml.Tag, name: []const u8) u32 {
    const text = xml.attribute(tag.attributes, name) orelse return 1;
    return std.fmt.parseInt(u32, std.mem.trim(u8, text, xml.whitespace), 10) catch 1;
}

/// The text shown from one place to another, a paragraph's part at a time.
const Parts = struct {
    paragraphs: *Shelves,
    at: Pos,
    until: Pos,

    fn next(parts: *Parts) ?model.Words {
        while (parts.at.is_before(parts.until)) {
            assert(parts.until.para <= parts.paragraphs.count);
            const para = parts.at.para;
            const start = parts.at.byte;
            const paragraph = parts.paragraphs.at(para);
            const length: u32 = @intCast(paragraph.text.len);
            const end = if (para == parts.until.para) parts.until.byte else length;
            parts.at = .{ .para = para + 1 };
            assert(end <= length);
            if (paragraph.hidden or start >= end) continue;
            return .{ .para = para, .from = start, .to = end, .start = start, .end = end };
        }
        return null;
    }

    fn text(parts: *const Parts, range: model.Words) []const u8 {
        return parts.paragraphs.at(range.para).text[range.start..range.end];
    }
};

fn has_text(paragraphs: *Shelves, from: Pos, until: Pos) bool {
    var parts: Parts = .{ .paragraphs = paragraphs, .at = from, .until = until };
    while (parts.next()) |range| {
        if (std.mem.trim(u8, parts.text(range), xml.whitespace).len > 0) return true;
    }
    return false;
}

fn has_picture(paragraphs: *Shelves, rows: []const Row) bool {
    for (rows) |row| {
        assert(row.from <= row.to);
        assert(row.to <= paragraphs.count);
        for (row.from..row.to) |index| {
            const paragraph = paragraphs.at(@intCast(index));
            if (paragraph.image != null and !paragraph.hidden) return true;
        }
    }
    return false;
}

/// How many of a need's longest words, and lines, are kept: among as many, one is all but sure
/// to be the widest in any font.
const longest_kept = 8;

/// The longest texts met so far by their characters, each once.
const Longest = struct {
    ranges: [longest_kept]model.Words = undefined,
    texts: [longest_kept][]const u8 = undefined,
    characters: [longest_kept]u32 = undefined,
    count: u32 = 0,

    fn add(l: *Longest, range: model.Words, text: []const u8) void {
        assert(text.len > 0);
        assert(text.len == range.end - range.start);
        var at = l.count;
        if (l.count == longest_kept) {
            at = @intCast(std.mem.indexOfMin(u32, &l.characters));
            const no_longer = text.len <= l.characters[at];
            if (no_longer) return;
        }
        var it: unicode.Characters = .{ .text = text };
        var characters: u32 = 0;
        while (it.next() != null) characters += 1;
        if (at < l.count and characters <= l.characters[at]) return;
        for (l.texts[0..l.count]) |kept| if (std.mem.eql(u8, kept, text)) return;
        l.ranges[at] = range;
        l.texts[at] = text;
        l.characters[at] = characters;
        l.count = @max(l.count, at + 1);
        assert(l.count <= longest_kept);
    }
};

/// The longest words and lines of the cells from `column` over `span` columns.
const Gathered = struct {
    column: u8,
    span: u8,
    words: Longest = .{},
    lines: Longest = .{},

    /// The words and lines of `text`, a cell's at `range`, as they may be broken (UAX #14).
    fn add(g: *Gathered, range: model.Words, text: []const u8) void {
        assert(text.len > 0);
        var breaks: line_break.Breaks = .init(text);
        var word: u32 = 0;
        var line: u32 = 0;
        while (breaks.next()) |place| {
            assert(place.at > word);
            add_part(&g.words, range, text, word, place.at);
            word = place.at;
            if (!place.mandatory) continue;
            add_part(&g.lines, range, text, line, place.at);
            line = place.at;
        }
        assert(line == text.len);
    }

    fn add_part(l: *Longest, range: model.Words, text: []const u8, start: u32, end: u32) void {
        assert(start < end);
        assert(end <= text.len);
        const part = text[start..end];
        const after = std.mem.trimStart(u8, part, xml.whitespace);
        const shown = std.mem.trimEnd(u8, after, xml.whitespace);
        if (shown.len == 0) return;
        var words = range;
        words.start = range.from + end - @as(u32, @intCast(after.len));
        words.end = words.start + @as(u32, @intCast(shown.len));
        l.add(words, shown);
    }

    fn comes_first(_: void, a: Gathered, b: Gathered) bool {
        if (a.span != b.span) return a.span < b.span;
        return a.column < b.column;
    }
};

/// What the cells of `rows` need of their columns, worked out in `all`.
fn needs_of(
    alloc: std.mem.Allocator,
    all: *std.ArrayList(Gathered),
    rows: []const model.Row,
    paragraphs: *Shelves,
) ![]const model.Need {
    all.clearRetainingCapacity();
    for (rows) |*row| for (row.cells, 0..) |*cell, index| {
        const gathered = for (all.items) |*found| {
            if (found.column == cell.column and found.span == cell.span) break found;
        } else added: {
            try all.append(alloc, .{ .column = cell.column, .span = cell.span });
            break :added &all.items[all.items.len - 1];
        };
        const until = row.cell_end(@intCast(index));
        var parts: Parts = .{ .paragraphs = paragraphs, .at = cell.from, .until = until };
        while (parts.next()) |range| gathered.add(range, parts.text(range));
    };
    std.sort.block(Gathered, all.items, {}, Gathered.comes_first);
    assert(all.items.len >= 1);
    assert(all.items.len <= columns_max * columns_max);
    const needs = try alloc.alloc(model.Need, all.items.len);
    for (all.items, needs) |*gathered, *need| need.* = .{
        .column = gathered.column,
        .span = gathered.span,
        .words = try alloc.dupe(model.Words, gathered.words.ranges[0..gathered.words.count]),
        .lines = try alloc.dupe(model.Words, gathered.lines.ranges[0..gathered.lines.count]),
    };
    return needs;
}
