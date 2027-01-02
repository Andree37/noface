//! The tables of an EPUB being read: which part of the text each cell holds and where it
//! stands (HTML, 4.9.12), noted as the markup is read, and made the book's once it's known
//! what of the text is shown. One of a single column, or with a picture in it, isn't made.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const book = @import("../model/book.zig");
const model = @import("../model/table.zig");
const integer_in = @import("numbers.zig").integer_in;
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

/// A cell up to the next, its columns as the markup has them, the first of a row with its row.
const Noted = struct { cell: model.Cell, row: ?Row = null };

/// How much of the chapter's memory left as a table starts its cells may take: what's read in
/// it has as much.
const scratch_parts = 2;

/// A table read, in the book's memory, with the next one: its cells have text, which the
/// book may still hide or set apart as notes.
const Read = struct {
    rows: []model.Row,
    /// The rows', in their order.
    cells: []model.Cell,
    header_rows: u32,
    next: ?*Read = null,
};

/// Those read, and the one being read: the outermost open, those in its cells read as the
/// cells' text. What's worked on is in `scratch`, given back as its table ends.
pub const Tables = struct {
    /// The book's memory.
    alloc: std.mem.Allocator,
    scratch: *memory.Budget,
    /// In the text's order.
    first: ?*Read = null,
    last: ?*Read = null,
    count: u32 = 0,
    /// How many are open, one in another.
    depth: u32 = 0,
    /// The outermost one open may be set in columns, so its cells are noted.
    reading: bool = false,
    in_head: bool = false,
    /// What its cells are noted in, of `scratch` from `found_scratch`.
    room: memory.Budget = undefined,
    found_scratch: memory.Budget.Mark = undefined,
    cells: std.ArrayList(Noted) = .empty,
    rows_count: u32 = 0,
    /// The first of them that starts in the paragraph being read, at a byte of its draft.
    unsettled: u32 = 0,
    row: ?Row = null,
    /// The row's last cell has text.
    filled: bool = false,
    /// How many rows from the one being read on have a cell standing in each column.
    held: [columns_max]u32 = @splat(0),
    /// Where the row's next cell may stand.
    column: u32 = 0,

    /// Goes into `part`, which `tag` opens with the text so far up to `at`, set to `alignment`:
    /// one not shown has no place in its table. `paragraphs` are the book's so far.
    pub fn open(
        t: *Tables,
        part: Part,
        tag: *const xml.Tag,
        at: Pos,
        alignment: book.Look.Alignment,
        shown: bool,
        paragraphs: *Shelves,
    ) void {
        assert(t.depth > 0 or t.row == null);
        assert(at.para == paragraphs.count);
        if (part == .table) {
            t.depth += 1;
            if (t.depth == 1) t.start(shown);
            return;
        }
        if (t.depth != 1 or !t.reading) return;
        switch (part) {
            .table => unreachable,
            .head, .body => t.turn_group(part == .head),
            .row => {
                t.end_row(at, paragraphs);
                if (shown) t.start_row(at);
            },
            .header, .cell => if (shown) t.start_cell(part, tag, at, alignment),
        }
    }

    /// Comes out of `part`, the text so far up to `at`: `paragraphs` are the book's so far.
    pub fn close(t: *Tables, part: Part, at: Pos, paragraphs: *Shelves) !void {
        assert(at.para == paragraphs.count);
        if (t.depth == 0) return;
        if (part == .table) {
            if (t.depth == 1) try t.end(at, paragraphs);
            t.depth -= 1;
            return;
        }
        assert(t.unsettled <= t.cells.items.len);
        if (t.depth != 1) return;
        switch (part) {
            .table => unreachable,
            .head, .body => t.turn_group(false),
            .row => t.end_row(at, paragraphs),
            .header, .cell => {},
        }
    }

    /// The chapter ends, and the tables its markup leaves open.
    pub fn end_chapter(t: *Tables, at: Pos, paragraphs: *Shelves) !void {
        assert(at.byte == 0);
        if (t.depth > 0) try t.end(at, paragraphs);
        t.depth = 0;
        assert(t.row == null);
        assert(t.cells.capacity == 0);
    }

    fn start(t: *Tables, shown: bool) void {
        assert(t.row == null);
        assert(t.depth == 1);
        t.reading = shown;
        t.turn_group(false);
        assert(t.cells.capacity == 0);
        t.rows_count = 0;
        t.found_scratch = t.scratch.mark();
        const region = t.scratch.region.?;
        t.room = .{
            .name = "table",
            .region = region,
            .limit = (region.bytes.len - region.end) / scratch_parts,
        };
    }

    /// Gives back what the table's cells were noted in.
    fn let_go(t: *Tables) void {
        assert(t.row == null);
        assert(t.unsettled == t.cells.items.len);
        t.reading = false;
        t.cells = .empty;
        t.unsettled = 0;
        t.scratch.rewind(t.found_scratch);
    }

    /// Goes from one group of rows to another, or to rows in none: no cell reaches past its
    /// own (HTML, 4.9.11).
    fn turn_group(t: *Tables, to_head: bool) void {
        assert(t.depth == 1);
        t.in_head = to_head;
        t.held = @splat(0);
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
        t.filled = false;
    }

    /// The next cell of the row, in the first column free of those above it (HTML, 4.9.12.1).
    fn start_cell(
        t: *Tables,
        part: Part,
        tag: *const xml.Tag,
        at: Pos,
        alignment: book.Look.Alignment,
    ) void {
        t.drop_unfilled();
        const row = if (t.row) |*open_row| open_row else return;
        while (t.column < columns_max and t.held[t.column] > 0) t.column += 1;
        if (t.column == columns_max) {
            t.reading = false;
            return;
        }
        const column = t.column;
        const columns_asked: u32 = @intCast(span_of(tag, "colspan"));
        const span = std.math.clamp(columns_asked, 1, columns_max - column);
        const rows_asked: u32 = @intCast(span_of(tag, "rowspan"));
        const rows_over = if (rows_asked == 0) row_span_max else @min(rows_asked, row_span_max);
        for (t.held[column..][0..span]) |*held| held.* = @max(held.*, rows_over);
        assert(span > 0);
        t.column += span;
        const cell: model.Cell = .{
            .from = at,
            .column = @intCast(column),
            .span = @intCast(span),
            .alignment = alignment,
        };
        t.cells.append(t.room.allocator(), .{ .cell = cell }) catch {
            t.reading = false;
            return;
        };
        t.filled = false;
        row.cell_count += 1;
        row.header = row.header and (part == .header or t.in_head);
        assert(t.column <= columns_max);
    }

    /// Lets go of the row's last cell when it has no text: its place in the row stays taken.
    fn drop_unfilled(t: *Tables) void {
        const row = if (t.row) |*open_row| open_row else return;
        if (t.filled or row.cell_count == 0) return;
        assert(row.cell_count <= columns_max);
        assert(t.cells.items.len == row.first_cell + row.cell_count);
        row.cell_count -= 1;
        t.cells.items.len -= 1;
        t.unsettled = @min(t.unsettled, @as(u32, @intCast(t.cells.items.len)));
        t.filled = row.cell_count > 0;
    }

    /// The cell being read has more `text`, set to `alignment`: its first with ink says how all
    /// of it is.
    pub fn add_text(t: *Tables, text: []const u8, alignment: book.Look.Alignment) void {
        assert(t.unsettled <= t.cells.items.len);
        const row = t.row orelse return;
        if (t.filled or row.cell_count == 0) return;
        if (!is_filled(text)) return;
        assert(t.cells.items.len > 0);
        t.cells.items[t.cells.items.len - 1].cell.alignment = alignment;
        t.filled = true;
    }

    /// The paragraph being read has ended, as `settled`, or with no text: the cells that start
    /// in it do at a byte of its own.
    pub fn settle(t: *Tables, settled: ?*const Settled) void {
        assert(t.unsettled <= t.cells.items.len);
        for (t.cells.items[t.unsettled..]) |*noted| {
            const cell = &noted.cell;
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

    /// The row being read has ended, if one is: kept when it has text, its table read no more
    /// when it has a picture.
    fn end_row(t: *Tables, at: Pos, paragraphs: *Shelves) void {
        t.drop_unfilled();
        const open_row = t.row orelse return;
        assert(at.byte == 0);
        assert(t.unsettled == t.cells.items.len);
        var row = open_row;
        row.to = at.para;
        t.row = null;
        for (&t.held) |*rows| rows.* -|= 1;
        if (has_picture(paragraphs, row.from, row.to)) t.reading = false;
        if (row.cell_count == 0) return;
        t.cells.items[row.first_cell].row = row;
        t.rows_count += 1;
    }

    /// The table being read has ended: it's kept when it may have columns.
    fn end(t: *Tables, at: Pos, paragraphs: *Shelves) !void {
        assert(t.depth > 0);
        t.end_row(at, paragraphs);
        assert(t.unsettled == t.cells.items.len);
        defer t.let_go();
        if (!t.reading) return;
        var columns: Columns = .{};
        for (t.cells.items) |*noted| columns.add(&noted.cell);
        if (columns.count() < 2) return;
        const read = try t.alloc.create(Read);
        const cells = try t.alloc.alloc(model.Cell, t.cells.items.len);
        const rows = try t.alloc.alloc(model.Row, t.rows_count);
        read.* = .{ .rows = rows, .cells = cells, .header_rows = 0 };
        var rows_made: u32 = 0;
        for (t.cells.items, cells) |*noted, *cell| {
            cell.* = noted.cell;
            const row = noted.row orelse continue;
            const own = cells[row.first_cell..][0..row.cell_count];
            rows[rows_made] = .{ .from = row.from, .to = row.to, .cells = own };
            if (row.header and read.header_rows == rows_made) read.header_rows += 1;
            rows_made += 1;
        }
        assert(rows_made == rows.len);
        if (t.last) |last| last.next = read else t.first = read;
        t.last = read;
        t.count += 1;
    }

    /// The book's tables, its `paragraphs` all read and its notes set apart.
    pub fn finish(t: *Tables, paragraphs: []const book.Paragraph) ![]const model.Table {
        assert(t.depth == 0);
        assert(t.cells.items.len == 0);
        assert(t.row == null);
        const found_scratch = t.scratch.mark();
        defer t.scratch.rewind(found_scratch);
        var made: std.ArrayList(model.Table) = try .initCapacity(t.alloc, t.count);
        var gathered: std.ArrayList(Gathered) = .empty;
        var next = t.first;
        while (next) |read| {
            next = read.next;
            keep_shown(read, paragraphs);
            var columns: Columns = .{};
            for (read.cells) |*cell| columns.add(cell);
            if (columns.count() < 2) continue;
            columns.close_up(read.cells);
            try gather(t.scratch.allocator(), &gathered, read.rows, paragraphs);
            const table: model.Table = .{
                .rows = read.rows,
                .columns = columns.count(),
                .header_rows = if (read.header_rows == read.rows.len) 0 else read.header_rows,
                .needs = try needs_of(t.alloc, gathered.items),
            };
            table.check(paragraphs);
            made.appendAssumeCapacity(table);
        }
        return made.items;
    }
};

/// Lets go of the cells of `read` none of whose text is shown, and the rows of none. The text
/// round a row's cells is the cell's before it, or the first one's.
fn keep_shown(read: *Read, paragraphs: []const book.Paragraph) void {
    var rows_kept: u32 = 0;
    var cells_kept: u32 = 0;
    var headers_kept: u32 = 0;
    for (read.rows, 0..) |row, row_index| {
        const first = cells_kept;
        for (row.cells, 0..) |found, index| {
            var cell = found;
            if (!has_text(paragraphs, cell.from, row.cell_end(@intCast(index)))) continue;
            if (cells_kept == first) cell.from = row.start();
            read.cells[cells_kept] = cell;
            cells_kept += 1;
        }
        if (cells_kept == first) continue;
        read.rows[rows_kept] = row;
        read.rows[rows_kept].cells = read.cells[first..cells_kept];
        rows_kept += 1;
        if (row_index < read.header_rows) headers_kept += 1;
    }
    assert(rows_kept <= cells_kept);
    assert(headers_kept <= rows_kept);
    read.rows = read.rows[0..rows_kept];
    read.cells = read.cells[0..cells_kept];
    read.header_rows = headers_kept;
}

/// The columns cells start in.
const Columns = struct {
    started: std.bit_set.Integer(columns_max) = .empty,

    fn add(columns: *Columns, cell: *const model.Cell) void {
        assert(cell.span > 0);
        columns.started.set(cell.column);
    }

    fn count(columns: *const Columns) u8 {
        return @intCast(columns.started.count());
    }

    /// Takes the others out of what `cells` say.
    fn close_up(columns: *const Columns, cells: []model.Cell) void {
        assert(columns.count() > 0);
        for (cells) |*cell| {
            const first = columns.before(cell.column);
            const past = columns.before(cell.column + cell.span);
            assert(first < past);
            cell.column = first;
            cell.span = past - first;
        }
    }

    /// How many there are before `column`.
    fn before(columns: *const Columns, column: u32) u8 {
        assert(column <= columns_max);
        var those = columns.started;
        those.setRangeValue(.{ .start = column, .end = columns_max }, false);
        return @intCast(those.count());
    }
};

/// The number `name` of `tag` says: one where it says none, or less than nothing.
fn span_of(tag: *const xml.Tag, name: []const u8) i32 {
    // HTML, 4.9.11
    assert(name.len > 0);
    const said = integer_in(tag, name) orelse return 1;
    return if (said < 0) 1 else said;
}

/// Whether `text` has anything but white space.
fn is_filled(text: []const u8) bool {
    return std.mem.trim(u8, text, xml.whitespace).len > 0;
}

/// The text shown from one place to another, a paragraph's part at a time.
const Parts = struct {
    paragraphs: []const book.Paragraph,
    at: Pos,
    until: Pos,

    fn next(parts: *Parts) ?model.Words {
        while (parts.at.is_before(parts.until)) {
            assert(parts.until.para <= parts.paragraphs.len);
            const para = parts.at.para;
            const start = parts.at.byte;
            const paragraph = &parts.paragraphs[para];
            const length: u32 = @intCast(paragraph.text.len);
            const end = if (para == parts.until.para) parts.until.byte else length;
            parts.at = .{ .para = para + 1 };
            assert(end <= length);
            if (!paragraph.flows() or start >= end) continue;
            return .{ .para = para, .from = start, .to = end, .start = start, .end = end };
        }
        return null;
    }

    fn text(parts: *const Parts, range: model.Words) []const u8 {
        return parts.paragraphs[range.para].text[range.start..range.end];
    }
};

fn has_text(paragraphs: []const book.Paragraph, from: Pos, until: Pos) bool {
    var parts: Parts = .{ .paragraphs = paragraphs, .at = from, .until = until };
    while (parts.next()) |range| {
        if (is_filled(parts.text(range))) return true;
    }
    return false;
}

/// Whether a picture is shown among the paragraphs from `from` up to `to`.
fn has_picture(paragraphs: *Shelves, from: u32, to: u32) bool {
    assert(from <= to);
    assert(to <= paragraphs.count);
    for (from..to) |index| {
        const paragraph = paragraphs.at(@intCast(index));
        if (paragraph.image != null and !paragraph.hidden) return true;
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

/// The words and lines of the cells of `rows`, into `all` by the columns they're over, those
/// over the fewest first.
fn gather(
    scratch: std.mem.Allocator,
    all: *std.ArrayList(Gathered),
    rows: []const model.Row,
    paragraphs: []const book.Paragraph,
) !void {
    all.clearRetainingCapacity();
    for (rows) |*row| for (row.cells, 0..) |*cell, index| {
        const gathered = for (all.items) |*found| {
            if (found.column == cell.column and found.span == cell.span) break found;
        } else added: {
            try all.append(scratch, .{ .column = cell.column, .span = cell.span });
            break :added &all.items[all.items.len - 1];
        };
        const until = row.cell_end(@intCast(index));
        var parts: Parts = .{ .paragraphs = paragraphs, .at = cell.from, .until = until };
        while (parts.next()) |range| gathered.add(range, parts.text(range));
    };
    std.sort.block(Gathered, all.items, {}, Gathered.comes_first);
    assert(all.items.len > 0);
    assert(all.items.len <= columns_max * columns_max);
}

/// What a table's columns need, of all that was `gathered`, in the book's memory.
fn needs_of(alloc: std.mem.Allocator, gathered: []const Gathered) ![]const model.Need {
    const needs = try alloc.alloc(model.Need, gathered.len);
    for (gathered, needs) |*from, *need| {
        assert(from.words.count > 0);
        assert(from.lines.count > 0);
        need.* = .{
            .column = from.column,
            .span = from.span,
            .words = try alloc.dupe(model.Words, from.words.ranges[0..from.words.count]),
            .lines = try alloc.dupe(model.Words, from.lines.ranges[0..from.lines.count]),
        };
    }
    return needs;
}
