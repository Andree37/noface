//! A book's tables whose rows are set in columns. A cell is a range of the book's text, which
//! stays in its paragraphs: a table only says where each part of it stands. What its columns
//! need is found once, as the book is read, and tied to no font.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("book.zig");
const Pos = book.Pos;

/// The most columns a table set in columns has: a page has no room for more.
pub const columns_max = 32;

/// Bytes `start` to `end` of the text of paragraph `para`, of which bytes `from` to `to` are in
/// the cell they're in.
pub const Words = struct { para: u32, from: u32, to: u32, start: u32, end: u32 };

/// Part of a row: its text from `from` to the next cell's, or the row's end.
pub const Cell = struct {
    from: Pos,
    /// Its first column, and how many it's over.
    column: u8,
    span: u8,
    alignment: book.Look.Alignment,
};

/// Paragraphs `from` to before `to`, all of their text in its cells, in the text's order.
pub const Row = struct {
    from: u32,
    to: u32,
    cells: []const Cell,

    /// Where its text starts.
    pub fn start(row: *const Row) Pos {
        assert(row.from < row.to);
        return .{ .para = row.from };
    }

    /// Where the text after it starts.
    pub fn end(row: *const Row) Pos {
        assert(row.from < row.to);
        return .{ .para = row.to };
    }

    /// Where the text of its cell `index` ends.
    pub fn cell_end(row: *const Row, index: u32) Pos {
        assert(index < row.cells.len);
        return if (index + 1 < row.cells.len) row.cells[index + 1].from else row.end();
    }

    fn starts_by(para: u32, row: Row) bool {
        return row.from <= para;
    }
};

/// What the cells from `column` over `span` columns need to be wide enough for.
pub const Need = struct {
    column: u8,
    span: u8,
    /// Those of their words, and of their lines if none is broken, with the most characters.
    words: []const Words,
    lines: []const Words,
};

pub const Table = struct {
    /// In the text's order, at least one.
    rows: []const Row,
    /// Two at least, each with a cell that starts in it.
    columns: u8,
    /// How many of its first rows are its header: fewer than it has.
    header_rows: u32,
    /// By how many columns they're over, the fewest first.
    needs: []const Need,

    /// Its first paragraph, and the one after its last.
    pub fn from(table: *const Table) u32 {
        return table.rows[0].from;
    }

    pub fn to(table: *const Table) u32 {
        return table.rows[table.rows.len - 1].to;
    }

    fn starts_by(para: u32, table: Table) bool {
        return table.from() <= para;
    }

    /// Which of its rows paragraph `para` is in, if one is.
    pub fn row_with(table: *const Table, para: u32) ?u32 {
        assert(table.rows.len > 0);
        const begun = std.sort.partitionPoint(Row, table.rows, para, Row.starts_by);
        if (begun == 0) return null;
        const index: u32 = @intCast(begun - 1);
        return if (para < table.rows[index].to) index else null;
    }

    /// Asserts what holds of it in a book of `paragraphs`.
    pub fn check(table: *const Table, paragraphs: []const book.Paragraph) void {
        assert(table.columns > 1);
        assert(table.columns <= columns_max);
        assert(table.header_rows < table.rows.len);
        assert(table.to() <= paragraphs.len);
        var row_to: u32 = 0;
        for (table.rows) |*row| {
            assert(row.from >= row_to);
            row_to = row.to;
            assert(std.meta.eql(row.cells[0].from, row.start()));
            for (row.cells, 0..) |*cell, index| {
                assert(cell.span > 0);
                assert(cell.column + cell.span <= table.columns);
                assert(cell.from.is_before(row.cell_end(@intCast(index))));
                assert(cell.from.byte <= paragraphs[cell.from.para].text.len);
            }
        }
        for (table.needs) |*need| {
            assert(need.column + need.span <= table.columns);
            assert(need.words.len > 0);
            for (need.words) |*words| assert(paragraphs[words.para].flows());
        }
    }
};

/// The one of a book's `tables`, in the text's order, that paragraph `para` is in, if one is:
/// in a row of it or between two.
pub fn with(tables: []const Table, para: u32) ?*const Table {
    const begun = std.sort.partitionPoint(Table, tables, para, Table.starts_by);
    if (begun == 0) return null;
    const table = &tables[begun - 1];
    assert(table.from() <= para);
    return if (para < table.to()) table else null;
}

test "a paragraph's table and row are found, and none for one between rows or tables" {
    const cells = [_]Cell{.{ .from = .{}, .column = 0, .span = 1, .alignment = .auto }};
    const first = [_]Row{
        .{ .from = 2, .to = 4, .cells = &cells },
        .{ .from = 5, .to = 6, .cells = &cells },
    };
    const second = [_]Row{.{ .from = 6, .to = 7, .cells = &cells }};
    const tables = [_]Table{
        .{ .rows = &first, .columns = 2, .header_rows = 0, .needs = &.{} },
        .{ .rows = &second, .columns = 2, .header_rows = 0, .needs = &.{} },
    };
    const want = [_]?struct { u32, ?u32 }{
        null,         null,
        .{ 0, 0 },    .{ 0, 0 },
        .{ 0, null }, .{ 0, 1 },
        .{ 1, 0 },    null,
    };
    for (want, 0..) |expected, index| {
        const para: u32 = @intCast(index);
        const table = with(&tables, para);
        try std.testing.expectEqual(expected == null, table == null);
        const in = expected orelse continue;
        try std.testing.expectEqual(&tables[in[0]], table.?);
        try std.testing.expectEqual(in[1], table.?.row_with(para));
    }
}
