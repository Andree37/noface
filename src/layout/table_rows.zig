//! A table's rows set in columns on a page (CSS 2.1, 17.5): how wide each column is, whether a
//! row has room, and where its cells go. Their text is set as any is (lines.zig).
const std = @import("std");
const assert = std.debug.assert;
const Font = @import("../gfx/font.zig").Font;
const Page = @import("../gfx/page.zig").Page;
const book_model = @import("../model/book.zig");
const table_model = @import("../model/table.zig");
const columns = @import("columns.zig");
const lines = @import("lines.zig");
const Hits = @import("hits.zig").Hits;
const Above = lines.Above;
const Column = lines.Column;
const Paragraph = book_model.Paragraph;
const Pen = lines.Pen;
const Pos = book_model.Pos;
const Row = table_model.Row;
const Table = table_model.Table;

/// Sets the rows of a page's tables. One whose table has no room for its columns, or that no
/// page has room for, is set as any paragraphs are.
pub const Rows = struct {
    font: *Font,
    paras: []const Paragraph,
    layout: *const lines.Layout,
    hits: ?*Hits,
    /// The page's, between its margins, and where its text ends.
    column: Column,
    bottom: i32,
    /// The table last come to, its columns' widths null when it has no room for them.
    fitted: ?struct { table: *const Table, widths: ?columns.Widths } = null,
    /// The paragraph up to which those of tables are set one under another.
    stacked_to: u32 = 0,

    /// The row paragraph `para` is in, when it's set in columns.
    pub fn row_at(rows: *Rows, para: u32) !?PlacedRow {
        if (para < rows.stacked_to) return null;
        const table = table_model.with(rows.layout.tables, para) orelse return null;
        const index = table.row_with(para) orelse return null;
        const widths = try rows.widths_of(table) orelse {
            rows.stacked_to = table.to();
            return null;
        };
        const column = try rows.column_of(table);
        if (try rows.measured(table, index, widths, &column)) |placed| return placed;
        rows.stacked_to = table.rows[index].to;
        assert(para < rows.stacked_to);
        return null;
    }

    /// Where `table` is set across the page: as far in as the list it's in.
    fn column_of(rows: *const Rows, table: *const Table) !Column {
        return rows.column.in_list(rows.font, rows.paras[table.from()].list_depth);
    }

    /// Row `index` of `table`, measured at the top of a page: null when it has no room there.
    fn measured(
        rows: *const Rows,
        table: *const Table,
        index: u32,
        widths: *const columns.Widths,
        column: *const Column,
    ) !?PlacedRow {
        const row = &table.rows[index];
        const first = for (rows.paras[row.from..row.to]) |*para| {
            if (para.flows()) break para;
        } else unreachable;
        assert(first.image == null);
        var placed: PlacedRow = .{
            .table = table,
            .row = row,
            .index = index,
            .first = first,
            .widths = widths,
            .column = column.*,
            .size = undefined,
        };
        const top = Above.top_of_page(&first.look, rows.font, rows.layout);
        const foot = try rows.set_cells(&placed, row.start(), row.end(), top, null) orelse
            return null;
        assert(foot.top >= top);
        placed.size = .{ .top = foot.top - top, .baseline = foot.baseline - top };
        return placed;
    }

    /// How wide the columns of `table` are: null when its longest words have no room side by
    /// side, or take none.
    fn widths_of(rows: *Rows, table: *const Table) !?*const columns.Widths {
        const found = if (rows.fitted) |*fitted| fitted.table == table else false;
        if (!found) rows.fitted = .{ .table = table, .widths = try rows.fitted_widths(table) };
        return if (rows.fitted.?.widths) |*widths| widths else null;
    }

    fn fitted_widths(rows: *const Rows, table: *const Table) !?columns.Widths {
        // CSS 2.1, 17.5.2.2
        assert(table.needs.len > 0);
        const column = try rows.column_of(table);
        var least: columns.Widths = .{ .count = table.columns, .gap = @round(rows.font.em()) };
        for (table.needs) |*need| {
            for (need.words) |*words| {
                const width = try rows.width_of(words, &column, .word);
                least.widen(need.column, need.span, width);
            }
            if (least.total() > column.width) return null;
            if (least.reach(need.column, need.span).width == 0) return null;
        }
        var wanted = least;
        for (table.needs) |*need| {
            for (need.lines) |*words| {
                const width = try rows.width_of(words, &column, .line);
                wanted.widen(need.column, need.span, width);
            }
        }
        return least.shared(&wanted, column.width);
    }

    fn width_of(
        rows: *const Rows,
        words: *const table_model.Words,
        column: *const Column,
        together: lines.Measured,
    ) !f32 {
        assert(words.from <= words.start);
        assert(words.end <= words.to);
        var source: lines.Source = .whole(rows.layout, rows.font, rows.paras, words.para);
        source.from = words.from;
        source.to = words.to;
        return lines.width_needed(&source, words.start, words.end, column, together);
    }

    /// Sets the row at `pos`, from there on, never splitting it, and drawn into `target` when
    /// given: where the next page starts, or null when there's room for more.
    pub fn set(
        rows: *const Rows,
        placed: *const PlacedRow,
        pos: Pos,
        filled: *lines.Filled,
        target: ?Page,
    ) !?Pos {
        const row = placed.row;
        const look = &placed.first.look;
        const font = rows.font;
        assert(!pos.is_before(row.start()));
        assert(pos.is_before(row.end()));
        if (placed.first.page_start and filled.inked) return row.start();
        const blank = for (rows.paras[row.from..row.to]) |*para| {
            if (para.flows() and !book_model.is_blank(para.text)) break false;
        } else true;
        if (blank and filled.carries_over(look)) return null;
        var above: Above = .of(look, font, filled.inked);
        const opens_table = placed.index == 0;
        if (filled.inked and opens_table) above.height = @max(above.height, row_gap(font));
        const kept = try rows.kept_with(placed);
        const fits = filled.top + above.height + kept.room <= rows.bottom;
        if (!fits and filled.inked) return row.start();
        const page_top = Above.top_of_page(look, font, rows.layout);
        const top = if (fits) filled.top + above.height else page_top;
        const stop = rows.layout.stop orelse row.end();
        const until = if (stop.is_before(row.end())) stop else row.end();
        if (target) |page| {
            if (above.rule) above.draw(page, font, rows.layout, &rows.column, top);
            const drawn = try rows.set_cells(placed, pos, until, top, page);
            assert(drawn != null);
            if (placed.ends_header()) {
                placed.draw_rule(page, font, top + placed.size.top + row_gap(font));
            }
        }
        filled.top = top + placed.height(font);
        filled.inked = filled.inked or !blank;
        return if (until.is_before(row.end())) until else null;
    }

    /// Which rows stay on one page with `placed`: a table's header with the first row under it,
    /// as many of its rows as a page holds with that one, and any other row alone.
    fn kept_with(rows: *const Rows, placed: *const PlacedRow) !Kept {
        const headers = placed.table.header_rows;
        assert(placed.index < placed.table.rows.len);
        assert(headers < placed.table.rows.len);
        var kept: Kept = .{ .first = placed.index, .room = placed.size.baseline };
        if (placed.index > headers) return kept;
        var under = try rows.beside(placed, headers) orelse return kept;
        var room = under.size.baseline;
        var first = headers;
        while (first > 0 and !under.first.page_start) {
            const over = try rows.beside(placed, first - 1) orelse break;
            const between = Above.of(&under.first.look, rows.font, true).height;
            room += over.height(rows.font) + between;
            const page_top = Above.top_of_page(&over.first.look, rows.font, rows.layout);
            if (page_top + room > rows.bottom) break;
            first -= 1;
            under = over;
            if (first == placed.index) kept.room = room;
        }
        kept.first = @min(first, placed.index);
        return kept;
    }

    /// Row `index` of the table `placed` is in, measured as it was.
    fn beside(rows: *const Rows, placed: *const PlacedRow, index: u32) !?PlacedRow {
        return rows.measured(placed.table, index, placed.widths, &placed.column);
    }

    /// Where the page that's to show paragraph `para` of a row set in columns starts: with the
    /// first row that stays with it. Null for any other paragraph.
    pub fn page_start(rows: *Rows, para: u32) !?Pos {
        const placed = try rows.row_at(para) orelse return null;
        const kept = try rows.kept_with(&placed);
        assert(kept.first <= placed.index);
        return placed.table.rows[kept.first].start();
    }

    /// Sets what `placed`'s cells have from `from` to `until`, each in its columns, from `top`
    /// down: how far the longest gets, or null for one that goes past the page.
    fn set_cells(
        rows: *const Rows,
        placed: *const PlacedRow,
        from: Pos,
        until: Pos,
        top: i32,
        target: ?Page,
    ) !?Pen {
        assert(from.is_before(until));
        var lowest: Pen = .{ .top = top };
        for (placed.row.cells, 0..) |*cell, index| {
            const end = placed.row.cell_end(@intCast(index));
            const part: CellPart = .{
                .cell = cell,
                .from = if (cell.from.is_before(from)) from else cell.from,
                .until = if (until.is_before(end)) until else end,
            };
            if (!part.from.is_before(part.until)) continue;
            var pen: Pen = .{ .top = top };
            if (!try rows.set_cell(placed, &part, target, &pen)) return null;
            lowest.top = @max(lowest.top, pen.top);
            lowest.baseline = @max(lowest.baseline, pen.baseline);
        }
        return lowest;
    }

    /// Sets `part` of a cell, its paragraphs one under another, moving `pen` down: whether the
    /// page has room for it.
    fn set_cell(
        rows: *const Rows,
        placed: *const PlacedRow,
        part: *const CellPart,
        target: ?Page,
        pen: *Pen,
    ) !bool {
        assert(part.from.is_before(part.until));
        const column = placed.column_of(part.cell);
        const top = pen.top;
        const past = if (part.until.byte > 0) part.until.para + 1 else part.until.para;
        for (part.from.para..past) |index| {
            var source: lines.Source = .whole(rows.layout, rows.font, rows.paras, @intCast(index));
            if (index == part.from.para) source.from = part.from.byte;
            if (index == part.until.para) source.to = part.until.byte;
            const para = &rows.paras[index];
            if (!para.flows() or source.from == source.to) continue;
            const starts = source.from == 0 and para != placed.first;
            const under_another = pen.top > top;
            const left_off = try lines.set_lines(&.{
                .source = source,
                .look = part.cell_look(&para.look),
                .target = target,
                .byte = source.from,
                .until = source.to,
                .hits = rows.hits,
                .column = column,
                .bottom = rows.bottom,
                .above = if (starts) .of(&para.look, rows.font, under_another) else .none,
            }, pen);
            if (left_off != null) return false;
        }
        assert(pen.top >= top);
        return true;
    }
};

/// Rows that stay on one page.
const Kept = struct {
    /// The first of them in their table.
    first: u32,
    /// What a page has left to hold them from the one asked about on: down to the last one's
    /// last baseline.
    room: i32,
};

/// A row of a table set in columns.
pub const PlacedRow = struct {
    table: *const Table,
    row: *const Row,
    /// Its place among the table's.
    index: u32,
    /// The first of its paragraphs that's shown.
    first: *const Paragraph,
    widths: *const columns.Widths,
    /// Where its table is across the page.
    column: Column,
    /// How far from its top its foot is, and its last baseline.
    size: Pen,

    fn column_of(placed: *const PlacedRow, cell: *const table_model.Cell) Column {
        const reach = placed.widths.reach(cell.column, cell.span);
        assert(reach.width > 0);
        assert(reach.left + reach.width <= placed.column.width);
        return .{
            .left = placed.column.left + reach.left,
            .width = reach.width,
            .list_depth = placed.column.list_depth,
        };
    }

    /// How far down from its top the next row starts: past the gap under it, and under a
    /// header past its line and as much again.
    fn height(placed: *const PlacedRow, font: *const Font) i32 {
        const gaps: i32 = if (placed.ends_header()) 2 else 1;
        return placed.size.top + gaps * row_gap(font);
    }

    /// Whether it's the last of its table's header, over other rows.
    fn ends_header(placed: *const PlacedRow) bool {
        assert(placed.index < placed.table.rows.len);
        return placed.index + 1 == placed.table.header_rows;
    }

    /// A line across the table at `top`.
    fn draw_rule(placed: *const PlacedRow, page: Page, font: *const Font, top: i32) void {
        assert(placed.ends_header());
        assert(top > 0);
        const left: u32 = @intFromFloat(placed.column.left);
        const width: u32 = @intFromFloat(placed.widths.total());
        page.fill_rect(left, @intCast(top), width, lines.line_thickness(font), 0x00);
    }
};

/// Part of a cell's text.
const CellPart = struct {
    cell: *const table_model.Cell,
    from: Pos,
    until: Pos,

    /// How a paragraph of it that looks as `look` is set: from its column's edges, its lines
    /// centred or to the right where its book has them so, and from the left elsewhere.
    fn cell_look(part: *const CellPart, look: *const book_model.Look) book_model.Look {
        var own = look.*;
        own.left = 0;
        own.right = 0;
        own.first_line = 0;
        own.alignment = switch (part.cell.alignment) {
            .center, .right => |alignment| alignment,
            .auto, .left, .justify => .left,
        };
        return own;
    }
};

/// What's between two rows of a table, of an em: two cells' padding and the space between them,
/// four pixels of a browser's sixteen.
// HTML, 15.3.8
const row_gap_parts = 4;

fn row_gap(font: *const Font) i32 {
    const gap: i32 = @intFromFloat(@ceil(font.em() / row_gap_parts));
    assert(gap >= 0);
    return gap;
}
