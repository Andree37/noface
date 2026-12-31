//! Writes the book list (library.tsv) from a copy of the Kindle's catalog, so sqlite3 never
//! holds Amazon's own open: `noface-launch export`, run before noface starts and by noface
//! itself to refresh (src/kindle/catalog.zig).
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../base/path.zig").path_in;
const log = std.log.scoped(.catalog_export);
const process = @import("../sys/process.zig");
const paths = @import("paths.zig");
const own_paths = @import("../sys/paths.zig");
const service = @import("../sys/service.zig");
const calls = @import("../sys/calls.zig");
const file = @import("../sys/file.zig");
const test_paths = @import("../sys/test_paths.zig");
const os = @import("../sys/os.zig");

const failed = os.failed;

/// The book list, where the launcher has noface read it: the data folder's
/// (src/launch.zig `device_folders`).
pub const library_path = paths.data_dir ++ "/" ++ own_paths.data.library;
const library_tmp = library_path ++ file.Beside.suffix;
/// Where sqlite3 may be: busybox sh's own search path when none is set.
const sqlite_places = [_][*:0]const u8{
    "/sbin/sqlite3",
    "/usr/sbin/sqlite3",
    "/bin/sqlite3",
    "/usr/bin/sqlite3",
};
/// Longest the whole export may take, the copy and the query, before sqlite3 is stopped; one
/// of thousands of books takes well under a second.
pub const time_max_ms = 60_000;

/// One line per book, of `columns` and what the attached copies add, which
/// src/kindle/catalog.zig reads. A copy that isn't there leaves its columns as for none.
pub fn query(comptime with: Attached) [:0]const u8 {
    const attach_assets = "attach '" ++ paths.assets_copy ++ "' as assets; ";
    const attach_notes = "attach '" ++ paths.annotations_copy ++ "' as notes; ";
    const sql = (if (with.assets) attach_assets else "") ++
        (if (with.notes) attach_notes else "") ++
        columns ++ ", " ++
        (if (with.assets) sideloaded_from_assets else bought_or_sent) ++ ", " ++
        (if (with.notes) outside_from_notes else no_place) ++ from_entries;
    @setEvalBranchQuota(2 * sql.len);
    const first = if (with.assets) attach_assets else if (with.notes) attach_notes else columns;
    comptime assert(std.mem.startsWith(u8, sql, first));
    comptime assert(std.mem.endsWith(u8, sql, from_entries));
    return sql;
}

/// Which copies the export made, to attach: the stock library's record, Amazon's places.
pub const Attached = struct { assets: bool, notes: bool };

/// What stands in for `sideloaded_from_assets`: Amazon names all but a copied book.
const bought_or_sent = "0";
/// What stands in for `outside_from_notes`: its two columns, both empty.
const no_place = "char(9)";
/// Whether a book was copied onto the Kindle (1) or bought or sent (0), by the stock
/// library's own flag, read from the copy attached as `assets`.
const sideloaded_from_assets = "coalesce((select SIDELOAD from assets.Nodes " ++
    "where ASIN = p_cdeKey limit 1), 0)";
/// Amazon's latest place for a book from any device (reading_place.zig), from the copy
/// attached as `notes`: its position, a tab and its time in ms, or a tab alone for none.
const outside_from_notes = "coalesce((select " ++
    "json_extract(serialized_payload, '$.position.shortPosition') || char(9) || " ++
    "modified_time from notes.server_view where dataset = 4 and p_cdeKey != '' and " ++
    "substr(dataset_id, 1, length(p_cdeKey) + 1) = p_cdeKey || '-' " ++
    "order by modified_time desc limit 1), char(9))";
/// The books listed: every KFX file, every book in the cloud the home screen shows, and a PDF
/// the store sent, once downloaded, told by the archived row the catalog keeps of its key.
const from_entries = " from Entries where p_location like '%.kfx'" ++
    " or (p_isArchived = 1 and p_isVisibleInHome = 1 and p_type = 'Entry:Item')" ++
    " or (p_location like '%.pdf' and p_type = 'Entry:Item' and p_cdeKey != '' and " ++
    "exists (select 1 from Entries sent where sent.p_cdeKey = Entries.p_cdeKey and " ++
    "sent.p_isArchived = 1))";
const columns = "select " ++
    one_line("coalesce(p_location, '')") ++ ", " ++
    one_line("p_titles_0_nominal") ++ ", " ++
    one_line("coalesce(json_extract(j_credits, '$[0].name.display'), '')") ++ ", " ++
    "coalesce(p_percentFinished, 0), coalesce(p_lastAccess, 0), " ++
    "coalesce(p_readState, 0), " ++
    one_line("coalesce(p_thumbnail, '')") ++ ", " ++
    added_date ++ ", " ++ where_it_is ++ ", " ++
    one_line("coalesce(p_cdeKey, '')") ++ ", " ++
    one_line("coalesce(p_cdeType, '')") ++ ", " ++
    one_line("coalesce(p_guid, '')");

/// Whether a book is on the Kindle (0), in the cloud (1) or downloading (2).
const where_it_is = "case when p_isDownloading = 1 then 2 " ++
    "when coalesce(p_location, '') = '' then 1 else 0 end";

/// When a book was added, in seconds since 1970: to the account, by the store's own date, or
/// for one it never had, when the device first listed it. The device's moves on a download.
const added_date = "coalesce(" ++ positive("p_purchaseDate") ++ ", " ++
    positive("p_modificationTime") ++ ", 0)";

/// `column` when it's above 0, else null, for `coalesce` to pass over: a catalog may hold 0
/// or below where it has no date.
fn positive(comptime column: []const u8) []const u8 {
    return "case when " ++ column ++ " > 0 then " ++ column ++ " end";
}

/// A text column with its tabs and line breaks made spaces: sqlite3 writes values as they
/// are, and a tab would shift every column after it, a line break split a book in two.
fn one_line(comptime column: []const u8) []const u8 {
    const tab = "char(9)";
    const line_feed = "char(10)";
    const carriage_return = "char(13)";
    return "replace(replace(replace(" ++ column ++ ", " ++ tab ++ ", ' '), " ++ line_feed ++
        ", ' '), " ++ carriage_return ++ ", ' ')";
}

/// The most copied to /tmp, which holds /var too, is 64 MB with about 55 free, and must
/// leave Amazon's services room there.
const copy_to_ram_bytes_max: u64 = 8 << 20;
const copy_in_ram: [*:0]const u8 = paths.catalog_copy;
const copy_on_drive: [*:0]const u8 = paths.data_dir ++ "/kf-cc.db";

/// What sqlite3 may leave beside a database it opened.
const sqlite_sidecars = [_][]const u8{ "-journal", "-wal", "-shm" };

comptime {
    assert(std.mem.startsWith(u8, paths.catalog_copy, "/tmp/"));
    assert(std.mem.endsWith(u8, library_tmp, file.Beside.suffix));
    assert(copy_to_ram_bytes_max < 64 << 20);
}

/// Writes library.tsv afresh. A catalog that can't be read leaves the old list.
pub fn run() void {
    const deadline = os.now_us() + time_max_ms * std.time.us_per_ms;
    const sqlite = find_sqlite() orelse {
        log.info("export: no sqlite3", .{});
        return;
    };
    const copy = copy_place(file.size_of(paths.catalog));
    if (!file.copy_file(paths.catalog, copy)) {
        log.info("export: couldn't copy {s}", .{paths.catalog});
        return;
    }
    defer remove_copy(copy);
    const with: Attached = .{
        .assets = copy_small(paths.assets, paths.assets_copy),
        .notes = copy_annotations(),
    };
    defer if (with.assets) remove_copy(paths.assets_copy);
    defer if (with.notes) remove_copy(paths.annotations_copy);
    const sql: [*:0]const u8 = switch (with.assets) {
        inline else => |assets| switch (with.notes) {
            inline else => |notes| query(.{ .assets = assets, .notes = notes }),
        },
    };
    const argv = [_:null]?[*:0]const u8{ sqlite, "-separator", "\t", copy, sql };
    const envp = [_:null]?[*:0]const u8{};
    const finished = finished: {
        const pid = service.spawn_to_file(&argv, &envp, library_tmp, .replace, false) orelse
            break :finished false;
        const ended = process.wait_until(pid, deadline) != null;
        break :finished ended;
    };
    if (!finished) {
        log.info("export: sqlite3 didn't finish", .{});
        os.remove(library_tmp);
        return;
    }
    put_in_place();
}

/// Puts the list sqlite3 wrote in the old one's place, if it has something in it and isn't
/// the same: one left as it was tells the library nothing changed.
fn put_in_place() void {
    comptime assert(std.mem.startsWith(u8, library_tmp, library_path));
    comptime assert(library_tmp.len > library_path.len);
    if (file.size_of(library_tmp) == 0) return;
    if (same_contents(library_tmp, library_path)) {
        os.remove(library_tmp);
        return;
    }
    if (!file.sync(library_tmp)) {
        log.info("export: couldn't put {s} on the drive", .{library_tmp});
        os.remove(library_tmp);
        return;
    }
    if (failed(calls.rename(library_tmp, library_path))) {
        log.info("export: couldn't replace {s}", .{library_path});
    }
}

/// Copies the database at `source` into RAM at `target`, when it's there and small
/// enough. Whether it did.
fn copy_small(source: [*:0]const u8, target: [*:0]const u8) bool {
    assert(std.mem.startsWith(u8, std.mem.sliceTo(target, 0), "/tmp/"));
    const fits_in_ram = copy_place(file.size_of(source)) == copy_in_ram;
    return fits_in_ram and file.copy_file(source, target);
}

/// Copies Amazon's places, the current account's database: the one changed last, as an
/// earlier account's folder can be there too. Whether it did.
fn copy_annotations() bool {
    var newest: Newest = .{};
    const listed = calls.each_entry(paths.annotations_dir, &newest, Newest.entry);
    if (listed == .cut_short) log.info("export: {s} not listed whole", .{paths.annotations_dir});
    const found = newest.found() orelse return false;
    return copy_small(found, paths.annotations_copy);
}

/// The database in the account folders changed last, as they're listed.
const Newest = struct {
    buffer: [annotations_path_bytes_max]u8 = undefined,
    len: u32 = 0,
    modified_s: i64 = std.math.minInt(i64),

    fn entry(n: *Newest, name: []const u8, is_dir: bool) void {
        assert(name.len > 0);
        if (!is_dir) return;
        const itself_or_above = name[0] == '.';
        if (itself_or_above) return;
        var folder_buffer: [annotations_path_bytes_max]u8 = undefined;
        const folder = path_in(&folder_buffer, paths.annotations_dir, name) catch return;
        var buffer: [annotations_path_bytes_max]u8 = undefined;
        const path = path_in(&buffer, folder, paths.annotations_name) catch return;
        const facts = calls.facts_at(path) orelse return;
        if (facts.modified_s <= n.modified_s) return;
        @memcpy(n.buffer[0 .. path.len + 1], path[0 .. path.len + 1]);
        n.len = @intCast(path.len);
        n.modified_s = facts.modified_s;
        assert(n.buffer[n.len] == 0);
    }

    fn found(n: *const Newest) ?[*:0]const u8 {
        if (n.len == 0) return null;
        assert(n.buffer[n.len] == 0);
        return n.buffer[0..n.len :0];
    }
};

/// Room for an account folder's database: the folder's name is Amazon's account id.
const annotations_path_bytes_max = 256;

/// Where a catalog of `catalog_bytes` (0: not measured) is copied.
fn copy_place(catalog_bytes: u64) [*:0]const u8 {
    if (catalog_bytes == 0) return copy_on_drive;
    if (catalog_bytes > copy_to_ram_bytes_max) return copy_on_drive;
    return copy_in_ram;
}

/// Removes the copy and whatever sqlite3 left beside it.
fn remove_copy(copy: [*:0]const u8) void {
    assert(copy[0] == '/');
    const name = std.mem.sliceTo(copy, 0);
    os.remove(copy);
    for (sqlite_sidecars) |suffix| {
        var buffer: [128]u8 = undefined;
        const beside = std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ name, suffix }, 0) catch
            continue;
        assert(std.mem.startsWith(u8, beside, name));
        os.remove(beside);
    }
}

/// Whether the files at `a` and `b` hold the same bytes; false when either can't be read.
fn same_contents(a: [*:0]const u8, b: [*:0]const u8) bool {
    assert(a[0] == '/');
    assert(b[0] == '/');
    const data_a = file.map(a) catch return false;
    defer file.unmap(data_a);
    const data_b = file.map(b) catch return false;
    defer file.unmap(data_b);
    return std.mem.eql(u8, data_a, data_b);
}

fn find_sqlite() ?[*:0]const u8 {
    for (sqlite_places) |place| {
        assert(place[0] == '/');
        if (file.exists(place)) return place;
    }
    return null;
}

test "a small catalog is copied to RAM, a large or unmeasured one to the user drive" {
    try std.testing.expectEqual(copy_in_ram, copy_place(1 << 20));
    try std.testing.expectEqual(copy_in_ram, copy_place(copy_to_ram_bytes_max));
    try std.testing.expectEqual(copy_on_drive, copy_place(copy_to_ram_bytes_max + 1));
    try std.testing.expectEqual(copy_on_drive, copy_place(0));
}

/// The columns the library reads (catalog.zig), the last two, a place and its time, made
/// by one of the query's.
const columns_read = 15;
const columns_selected = columns_read - 1;

test "every query lists the columns the library reads, the last two in one" {
    const queries = [_][]const u8{
        query(.{ .assets = true, .notes = true }),
        query(.{ .assets = true, .notes = false }),
        query(.{ .assets = false, .notes = true }),
        query(.{ .assets = false, .notes = false }),
    };
    for (queries) |q| {
        const start = std.mem.indexOf(u8, q, "select ").?;
        const select = q[start..std.mem.indexOf(u8, q, " from Entries").?];
        var count: u32 = 1;
        var depth: u32 = 0;
        for (select) |c| {
            if (c == '(') depth += 1;
            if (c == ')') depth -= 1;
            const parts_columns = c == ',' and depth == 0;
            if (parts_columns) count += 1;
        }
        try std.testing.expectEqual(@as(u32, columns_selected), count);
    }
}

test "a title with a tab or a line break stays one line of the columns the library reads" {
    var out: [1024]u8 = undefined;
    const rows = try test_export(&out, "insert into Entries (p_location, p_titles_0_nominal) " ++
        "values ('/mnt/us/documents/a.kfx', 'One' || char(9) || 'Two' || char(10) || 'Three');");
    const books = 1 + std.mem.count(u8, rows, "\n");
    const columns_made = 1 + std.mem.count(u8, rows, "\t");
    try std.testing.expectEqual(@as(usize, 1), books);
    try std.testing.expectEqual(@as(usize, columns_read), columns_made);
    try std.testing.expect(std.mem.indexOf(u8, rows, "One Two Three") != null);
}

test "a book is added when the account had it, not when it came down" {
    const in_the_cloud = "(null, null, 1780160239, 1780760436, 0, 1, 1, 'Entry:Item')";
    const coming_down = "('/mnt/us/documents/b.kfx', 1796321661, 1780160239, 1796321662, " ++
        "1, 0, 1, 'Entry:Item')";
    try expect_added(in_the_cloud ++ ", " ++ coming_down, &.{ "1780160239", "1780160239" });
}

test "a book the store has no date for is added when the device listed it, never in 1970" {
    const never_sold = "('/mnt/us/documents/c.kfx', 1764614178, null, 1764614178, " ++
        "0, 0, 1, 'Entry:Item')";
    const dated_zero = "('/mnt/us/documents/d.kfx', 1764614178, 0, 1764614178, " ++
        "0, 0, 1, 'Entry:Item')";
    const dated_below = "('/mnt/us/documents/e.kfx', 1764614178, -1, 1764614178, " ++
        "0, 0, 1, 'Entry:Item')";
    const listed = "1764614178";
    const books = never_sold ++ ", " ++ dated_zero ++ ", " ++ dated_below;
    try expect_added(books, &.{ listed, listed, listed });
}

/// Checks that the books of a catalog made of `books`, rows of its shape with the dates in
/// seconds a Kindle's have, are listed as added at `expected`.
fn expect_added(comptime books: []const u8, expected: []const []const u8) !void {
    comptime assert(books.len > 0);
    assert(expected.len > 0);
    var out: [1024]u8 = undefined;
    const rows = try test_export(&out, "insert into Entries (p_location, " ++
        "p_modificationTime, p_purchaseDate, p_lastAccess, p_isDownloading, " ++
        "p_isArchived, p_isVisibleInHome, p_type) values " ++ books ++ ";");
    const added_column = 7;
    var lines = std.mem.splitScalar(u8, rows, '\n');
    for (expected) |added| {
        var fields = std.mem.splitScalar(u8, lines.next().?, '\t');
        for (0..added_column) |_| _ = fields.next().?;
        try std.testing.expectEqualStrings(added, fields.next().?);
    }
    try std.testing.expectEqual(null, lines.next());
}

test "a PDF the store sent is listed once downloaded, by its key; one copied on isn't" {
    var out: [1024]u8 = undefined;
    const sent_and_downloaded = "('/mnt/us/documents/Sent.pdf', 'KEYSENT', 'PDOC', 0, 1, " ++
        "'Entry:Item')";
    const its_archived_row = "(null, 'KEYSENT', 'PDOC', 1, 0, 'Entry:Item')";
    const copied_by_cable = "('/mnt/us/documents/Copied.pdf', '*KEYCOPIED', 'PDOC', 0, 1, " ++
        "'Entry:Item')";
    const rows = try test_export(&out, "insert into Entries (p_location, p_cdeKey, " ++
        "p_cdeType, p_isArchived, p_isVisibleInHome, p_type) values " ++
        sent_and_downloaded ++ ", " ++ its_archived_row ++ ", " ++ copied_by_cable ++ ";");
    var lines = std.mem.splitScalar(u8, rows, '\n');
    const sent = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, sent, "/mnt/us/documents/Sent.pdf\t"));
    try std.testing.expect(std.mem.indexOf(u8, sent, "\tKEYSENT\tPDOC\t") != null);
    try std.testing.expectEqual(null, lines.next());
}

/// The export's rows, without the last line break, into `out`, from a catalog of Amazon's
/// columns with books made by `insert`; the test is skipped where there's no sqlite3.
fn test_export(out: []u8, comptime insert: []const u8) ![]const u8 {
    comptime assert(std.mem.startsWith(u8, insert, "insert into Entries "));
    const sqlite = for (sqlite_places) |place| {
        if (file.exists(place)) break place;
    } else return error.SkipZigTest;
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const db = try test_paths.file_path(&path_buffer, "catalog-test");
    defer os.remove(db);
    const schema = "create table Entries (p_location, p_titles_0_nominal, j_credits, " ++
        "p_percentFinished, p_lastAccess, p_readState, p_thumbnail, p_modificationTime, " ++
        "p_purchaseDate, p_isDownloading, p_cdeKey, p_cdeType, p_guid, p_isArchived, " ++
        "p_isVisibleInHome, p_type);" ++ insert;
    const made = [_:null]?[*:0]const u8{ sqlite, db, schema };
    _ = process.run(&made, out) orelse return error.CantMake;
    const sql = query(.{ .assets = false, .notes = false });
    const asked = [_:null]?[*:0]const u8{ sqlite, "-separator", "\t", db, sql };
    const length = process.run(&asked, out) orelse return error.CantQuery;
    assert(length <= out.len);
    return std.mem.trimEnd(u8, out[0..length], "\n");
}
