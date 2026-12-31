//! The Kindle's annotation database: reading a book's records and queuing changes for sync.
const std = @import("std");
const assert = std.debug.assert;
const paths = @import("paths.zig");
const linux = @import("../sys/calls.zig");
const os = @import("../sys/os.zig");
const failed = os.failed;
const annotations = @import("annotations.zig");
const notes_model = @import("../model/notes.zig");
const process = @import("../sys/process.zig");
const safe = @import("safe.zig");
const check = @import("../base/check.zig");
const Note = @import("../model/highlights.zig").Note;

/// Where stock keeps the database: a folder per account, so the shell finds it.
const database_glob = paths.annotations_dir ++ "/*/" ++ paths.annotations_name;

/// Starts a command with the database it works on in `$db`: the one changed last, the current
/// account's. With none there the command stops here and prints nothing.
const find_database = "db=\"$(ls -t " ++ database_glob ++ " 2>/dev/null | head -n 1)\" && " ++
    "[ -n \"$db\" ] && ";

/// Starts a read as `find_database` does, or with none there says `none_mark` and stops: a
/// Kindle never signed in keeps no notes, which is an answer, not a failed read.
const find_database_or_none = "db=\"$(ls -t " ++ database_glob ++ " 2>/dev/null | " ++
    "head -n 1)\"; [ -n \"$db\" ] || {{ echo " ++ none_mark ++ "; exit 0; }}; ";
/// What a read says when there's no database at all.
pub const none_mark = "none";
const none_line = none_mark ++ "\n";

/// A record's ID and where it starts and ends.
const record_fields = "annotation_id, " ++
    "json_extract(serialized_payload, '$.start_position.shortPosition'), " ++
    "json_extract(serialized_payload, '$.end_position.shortPosition')";

/// A book's records: those Amazon sent that aren't being changed here, and those queued here
/// that aren't deletes, a page at a time in the ids' order, then `end_mark` if whole.
const read_format = find_database_or_none ++ "sqlite3 -separator '|' -cmd '.timeout 3000' " ++
    "\"file:$db?mode=ro\" " ++
    "\"select * from (select {s} from server_view where dataset={d} and {s} and " ++
    "annotation_id not in (select annotation_id from local_edit where {s}) " ++
    "union select {s} from local_edit where dataset={d} and action != 3 and {s}) " ++
    "where annotation_id > '{s}' order by 1 limit {d}\" && echo " ++ end_mark;
/// The line after a whole answer, never a record's: one has two '|' in it.
pub const end_mark = "end";
/// Room for `read_format` filled in: two record fields, four book matches, two dataset
/// numbers, the id a page starts after, and a page's limit.
const read_command_bytes_max = 1600;

/// The longest line the database answers: an id, two positions, two '|' and its end.
const line_bytes_max = safe.id_size_max + 2 * std.fmt.count("{d}", .{std.math.maxInt(u32)}) + 3;
/// A page of the answer: as many records as it holds at their longest, and the end mark.
pub const Page = [64 * 1024]u8;
pub const page_rows = (@sizeOf(Page) - end_line.len) / line_bytes_max;
const end_line = end_mark ++ "\n";
/// Pages read at most for one book, one kind: more than any book's notes.
const pages_max = std.math.maxInt(u32) / page_rows;
const book_match_bytes_max = annotations.book_match_bytes_max;

/// Runs the SQL in `paths.annotation_sql` on the database, saying "ok" if it all took.
const write_command = find_database ++ "sqlite3 -bail -cmd '.timeout 3000' \"$db\" < " ++
    paths.annotation_sql ++ " && echo ok";

comptime {
    assert(read_format.len + 2 * record_fields.len + 4 * book_match_bytes_max +
        safe.id_size_max + 3 * 10 < read_command_bytes_max);
    assert(page_rows > 0);
    assert(page_rows * line_bytes_max + end_line.len <= @sizeOf(Page));
    const needs_quotes = std.mem.indexOfAny(u8, paths.annotation_sql, " '\"$;|&") != null;
    assert(!needs_quotes);
    assert(paths.annotation_sql[0] == '/');
    assert(std.mem.indexOfScalar(u8, end_mark, '|') == null);
    assert(std.mem.indexOfScalar(u8, none_mark, '|') == null);
    assert(!std.mem.eql(u8, none_mark, end_mark));
}

/// A book's highlights or bookmarks, their ids in `alloc`, or null when the database gave no
/// whole answer: never taken for none. `NotKept` when there's no database at all.
pub fn read_notes(
    alloc: std.mem.Allocator,
    key: []const u8,
    kind: notes_model.Kind,
) error{ OutOfMemory, NotKept }!?[]const Note {
    var page: Page = undefined;
    var after: After = .{};
    var notes: std.ArrayList(Note) = .empty;
    for (0..pages_max) |_| {
        const read = try read_page(key, kind, &page, &after) orelse return null;
        try parse_notes(alloc, read.lines, &notes);
        const last_page = read.rows < page_rows;
        if (last_page) break;
    }
    for (notes.items) |note| assert(note.id.len > 0);
    const all: []const Note = try notes.toOwnedSlice(alloc);
    return all;
}

/// The database's "id|start|end" lines as notes, onto `notes`; a line that isn't one
/// is skipped.
pub fn parse_notes(alloc: std.mem.Allocator, lines: []const u8, notes: *std.ArrayList(Note)) !void {
    const before = notes.items.len;
    var it = std.mem.tokenizeScalar(u8, lines, '\n');
    while (it.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '|');
        const id = fields.next() orelse continue;
        const start = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        const end = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        if (id.len == 0) continue;
        try notes.append(alloc, .{ .id = try alloc.dupe(u8, id), .start = start, .end = end });
    }
    assert(notes.items.len - before <= lines.len);
}

/// One page of the database's answer: its "id|start|end" lines, and how many rows they are,
/// so a page holding fewer than `page_rows` is the last.
pub const Read = struct { lines: []const u8, rows: u64 };

/// Where the next page starts: after the last id read, none at first, never by row number, as
/// stock's sync may add or remove a note between two pages.
pub const After = struct {
    bytes: [safe.id_size_max]u8 = undefined,
    len: u32 = 0,

    fn id(a: *const After) []const u8 {
        assert(a.len <= a.bytes.len);
        return a.bytes[0..a.len];
    }

    /// Moves to the last id of a page's `lines`: false when that can't be named in the next
    /// page's command, or isn't past where this page started.
    fn move_past(a: *After, lines: []const u8) bool {
        assert(lines.len > 0);
        assert(lines[lines.len - 1] == '\n');
        const body = lines[0 .. lines.len - 1];
        const last_end = std.mem.lastIndexOfScalar(u8, body, '\n');
        const last_line = if (last_end) |at| body[at + 1 ..] else body;
        const last_id = last_line[0 .. std.mem.indexOfScalar(u8, last_line, '|') orelse 0];
        if (!safe.safe_id(last_id)) return false;
        if (!std.mem.lessThan(u8, a.id(), last_id)) return false;
        @memcpy(a.bytes[0..last_id.len], last_id);
        a.len = @intCast(last_id.len);
        return true;
    }
};

/// The page of a book's highlights or bookmarks after `after`, which it moves to its last.
/// Null when there's no whole answer; `NotKept` when the Kindle has no database at all.
pub fn read_page(
    key: []const u8,
    kind: notes_model.Kind,
    page: *Page,
    after: *After,
) error{NotKept}!?Read {
    const named_here = safe.safe_id(key);
    if (!named_here) return null;
    var match_buf: [book_match_bytes_max]u8 = undefined;
    const book = annotations.book_match(&match_buf, key) catch return null;
    var buf: [read_command_bytes_max]u8 = undefined;
    const dataset = annotations.dataset(kind);
    const command = std.fmt.bufPrintSentinel(&buf, read_format, .{
        record_fields, dataset, book, book, record_fields, dataset, book, after.id(), page_rows,
    }, 0) catch return null;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", command };
    const output_size = process.run(&argv, page) orelse return null;
    assert(output_size <= page.len);
    const answer = page[0..output_size];
    if (std.mem.eql(u8, answer, none_line)) return error.NotKept;
    const lines = whole_lines(answer) orelse return null;
    const rows = std.mem.count(u8, lines, "\n");
    const more_than_asked = rows > page_rows;
    if (more_than_asked) return null;
    const another_page = rows == page_rows;
    if (another_page and !after.move_past(lines)) return null;
    return .{ .lines = lines, .rows = rows };
}

/// The lines of an answer sqlite3 gave whole, which ends with `end_mark` on a line of its
/// own; null for any other.
fn whole_lines(answer: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, answer, end_line)) return null;
    const lines = answer[0 .. answer.len - end_line.len];
    if (lines.len > 0 and lines[lines.len - 1] != '\n') return null;
    return lines;
}

/// How long a question waits for a database busy with a write, never longer: a reader that
/// holds it makes the stock reader's own saves fail.
const busy_wait_ms = "1000";
/// The shell command that asks the database `sql`, read-only, and says `end_mark` once
/// sqlite3 has answered whole.
const ask_format = find_database ++ "sqlite3 -separator '|' -cmd '.timeout " ++
    busy_wait_ms ++ "' " ++
    "\"file:$db?mode=ro\" \"{s}\" && echo " ++ end_mark;
/// Room for `ask_format` with the longest question asked through it.
pub const ask_command_bytes_max = 2048;

/// The database's answer to `sql`, which the shell must leave as it is, in whole lines, or
/// null when there's no whole answer by `deadline_us` (locked, missing, cut short, too slow).
pub fn ask(sql: []const u8, out: []u8, deadline_us: u64) ?[]const u8 {
    assert(sql.len > 0);
    check.that(shell_leaves(sql), "a question the shell leaves as it is");
    var buf: [ask_command_bytes_max]u8 = undefined;
    const command = std.fmt.bufPrintSentinel(&buf, ask_format, .{sql}, 0) catch return null;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", command };
    const output_size = process.run_until(&argv, out, deadline_us) orelse return null;
    assert(output_size <= out.len);
    return whole_lines(out[0..output_size]);
}

/// Whether text inside the shell's double quotes reaches sqlite3 as it is. A `$` before what
/// can't start a name, as in a JSON path's `'$.position'`, the shell leaves.
pub fn shell_leaves(text: []const u8) bool {
    if (std.mem.indexOfAny(u8, text, "\"`\\") != null) return false;
    for (text, 0..) |c, i| {
        if (c != '$') continue;
        const next = if (i + 1 < text.len) text[i + 1] else return false;
        const starts_a_name = std.ascii.isAlphanumeric(next) or next == '_';
        const shell_sign = std.mem.indexOfScalar(u8, "{(@*#?!$-", next) != null;
        if (starts_a_name or shell_sign) return false;
    }
    return true;
}

test "the shell leaves a JSON path's dollar, and nothing it would expand" {
    try std.testing.expect(shell_leaves("select json_extract(p, '$.book_data') from t"));
    try std.testing.expect(!shell_leaves("select $HOME"));
    try std.testing.expect(!shell_leaves("select ${x}"));
    try std.testing.expect(!shell_leaves("select $(id)"));
    try std.testing.expect(!shell_leaves("select \"x\""));
    try std.testing.expect(!shell_leaves("ends in $"));
}

/// Runs a SQL statement against the annotation database.
pub fn run_annotation_sql(sql: []const u8) bool {
    assert(sql.len > 0);
    const path = paths.annotation_sql;
    const result = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    if (failed(result)) return false;
    const fd: i32 = @intCast(result);
    const written = linux.write(fd, sql.ptr, sql.len);
    os.close(fd);
    if (failed(written) or written != sql.len) return false;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", write_command };
    var out: [8]u8 = undefined;
    const output_size = process.run(&argv, &out) orelse return false;
    assert(output_size <= out.len);
    return std.mem.startsWith(u8, out[0..output_size], "ok");
}

test "reads and writes each work on the newest database, never on all the glob names" {
    for ([_][]const u8{ read_format, write_command }) |command| {
        try std.testing.expectEqual(1, std.mem.count(u8, command, database_glob));
        try std.testing.expectEqual(1, std.mem.count(u8, command, "$(ls -t "));
        try std.testing.expect(std.mem.indexOf(u8, command, "| head -n 1)") != null);
    }
}

test "with no database there, a write does nothing, and a read says so and stops" {
    try std.testing.expect(std.mem.startsWith(u8, write_command, find_database));
    try std.testing.expect(std.mem.indexOf(u8, write_command, "[ -n \"$db\" ] && sqlite3") != null);
    try std.testing.expect(std.mem.startsWith(u8, read_format, find_database_or_none));
    const says_none = "[ -n \"$db\" ] || {{ echo " ++ none_mark ++ "; exit 0; }}; sqlite3";
    try std.testing.expect(std.mem.indexOf(u8, read_format, says_none) != null);
}

test "a read opens the database read-only, and a write waits for one that's busy" {
    try std.testing.expect(std.mem.indexOf(u8, read_format, "\"file:$db?mode=ro\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, write_command, "'.timeout 3000' \"$db\" <") != null);
}

test "database lines become notes, and lines that aren't are skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lines = "kindle.h-101|101|104\nbad line\n|1|2\nx|7|9\n";
    var list: std.ArrayList(Note) = .empty;
    try parse_notes(arena.allocator(), lines, &list);
    const notes = list.items;
    try std.testing.expectEqual(@as(usize, 2), notes.len);
    try std.testing.expectEqualStrings("kindle.h-101", notes[0].id);
    try std.testing.expectEqual(@as(u32, 104), notes[0].end);
    try std.testing.expectEqual(@as(u32, 7), notes[1].start);
}
