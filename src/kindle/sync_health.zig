//! How the Kindle's downloads and syncs are doing, read from the end of its system log,
//! the one place its services say so. Conforms to platform/contracts.zig `SyncHealth`.
//! It only reads: nothing is asked of a service. The lines read (`Parser`):
//!
//! - tmd, the transfer daemon, names the file a transfer downloads to, then the
//!   transfer's number, a line each: the file's name is the book's catalog key
//!   (`.tmp_manifest`) or its GUID (`.temp_content`). How it ended is told by the number
//!   alone, maybe much later, so the match is kept in the model's table of transfers
//!   (model/sync_health.zig `Health`), and the name waiting for its number here.
//! - The stock app tells a book's progress by its key.
//! - archive, which gets the list of the reader's books in a sync, says when it couldn't.
//!
//! The log is outside data of a fixed size: its end is read whole each look, and what
//! follows the last bytes seen before (`Reader.seam`) is new, whatever the log did in
//! between (moved aside, cut short, started afresh). Those bytes gone, some of it was
//! missed, and is said to be. A line cut, too long or of another form says nothing.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("../model/catalog.zig");
const model = @import("../model/sync_health.zig");
const dry_run = @import("../sys/dry_run.zig");
const file = @import("../sys/file.zig");
const process = @import("../sys/process.zig");
const paths = @import("paths.zig");
const safe = @import("safe.zig");

const Event = model.Event;
const Reason = model.Reason;

/// The most of the log read: all of it, as the Kindle keeps about 120 KB before it moves
/// it aside.
const log_bytes_max = 128 << 10;

/// How fast the log grew while a book came down, the most seen: 338 KB, in 3707 lines,
/// in two and a half minutes.
const busy_bytes = 338_000;
const busy_lines = 3707;
const busy_us = 150 * std.time.us_per_s;

/// What's written as the log is moved aside is missed, half the time between looks on
/// average: with this many looks for each time it fills, a sixteenth of it.
const looks_a_log = 8;

/// How often to look: `looks_a_log` times while the log fills at its fastest.
pub const look_us: u64 = busy_us * log_bytes_max / busy_bytes / looks_a_log;

/// The bytes kept to find a look's place by: a few lines' worth, each with its time, so
/// they're found once.
const seam_bytes_max = 3 * (busy_bytes / busy_lines);

comptime {
    assert(paths.system_log[0] == '/');
    assert(seam_bytes_max < log_bytes_max);
}

/// Where reading the log has got to: the App's, one for as long as it runs.
pub const Reader = struct {
    /// The last bytes read, a line's end their last: none before the first look.
    seam: [seam_bytes_max]u8 = undefined,
    seam_len: u32 = 0,
    parser: Parser = .{},

    /// What of `log`, the log's end, wasn't read before, in whole lines, and whether
    /// some that wasn't is gone.
    fn unread(r: *Reader, log: []const u8) struct { lines: []const u8, missed: bool } {
        assert(r.seam_len <= r.seam.len);
        // A line still being written is left for the next look
        const end = if (std.mem.lastIndexOfScalar(u8, log, '\n')) |at| at + 1 else 0;
        const whole = log[0..end];
        if (whole.len == 0) return .{ .lines = whole, .missed = false };
        const seam = r.seam[0..r.seam_len];
        const found = if (seam.len > 0) std.mem.lastIndexOf(u8, whole, seam) else null;
        const lines = if (found) |at| whole[at + seam.len ..] else whole;
        const missed = seam.len > 0 and found == null;
        r.seam_len = @intCast(@min(whole.len, r.seam.len));
        @memcpy(r.seam[0..r.seam_len], whole[whole.len - r.seam_len ..]);
        assert(r.seam[r.seam_len - 1] == '\n');
        return .{ .lines = lines, .missed = missed };
    }

    /// `log`, the log's end, read on from the last look, into `health`.
    fn read(r: *Reader, log: []const u8, health: *model.Health, now_us: u64) model.Look {
        assert(log.len <= log_bytes_max);
        const new = r.unread(log);
        var result: model.Look = .{ .heard = new.lines.len > 0, .missed = new.missed };
        if (new.missed) r.parser = .{}; // The number after a name may be another's
        var lines = std.mem.tokenizeScalar(u8, new.lines, '\n');
        while (lines.next()) |line| {
            const event = r.parser.event_of(line) orelse continue;
            health.hear(event, now_us, &result);
        }
        assert(result.heard or !result.missed);
        return result;
    }
};

/// Reads what's new in the log into `health`, at `now_us`. In device tests, which ask
/// nothing of the Kindle, its log is left alone too.
pub fn look(reader: *Reader, health: *model.Health, now_us: u64) model.Look {
    assert(now_us > 0); // The device's clock, long since started
    if (dry_run.on()) return .{};
    var buffer: [log_bytes_max]u8 = undefined;
    const log = if (process.fake) |f|
        buffer[0..(f.read(f.ctx, paths.system_log, &buffer) orelse 0)]
    else
        file.read_end(paths.system_log, &buffer);
    assert(log.len <= buffer.len);
    return reader.read(log, health, now_us);
}

/// Reads the log a line at a time, keeping between them only the name tmd has given
/// whose number is still to come.
const Parser = struct {
    named: ?catalog.Id = null,

    const path_mark = "TMD download request:received:";
    const path_field = "download file path = ";
    const request_mark = "request_download:received:";
    const end_mark = "end_transfer:";
    const progress_mark = "Publish Download Progress:DownloadState[";
    const sync_failed_mark = "archive_sync_metadata:DownloadArchiveItemsFailed:";

    // Assertions: it reads a line of the log, outside data.
    fn event_of(p: *Parser, line: []const u8) ?Event {
        // "<time> <program>[<pid>]: <level> <what it says>"
        const colon = std.mem.indexOf(u8, line, ": ") orelse return null;
        const said = line[colon + ": ".len ..];
        if (run_of(line[0..colon])) |run| return p.transfer_event(run, said);
        if (after(said, progress_mark)) |rest| return progress_of(rest);
        const failed = after(said, sync_failed_mark) orelse return null;
        const reason = field(failed, "reason") orelse "";
        const timed_out = std.mem.eql(u8, reason, "timeout");
        return .{ .sync_failed = if (timed_out) .timed_out else .other };
    }

    /// What tmd says of a transfer, in its process `run`.
    // Assertions: it reads a line of the log, outside data.
    fn transfer_event(p: *Parser, run: u32, said: []const u8) ?Event {
        if (after(said, path_mark)) |rest| {
            p.named = book_of(after(rest, path_field) orelse "");
            return null; // Its number is to come
        }
        if (after(said, request_mark)) |rest| {
            const book = p.named orelse return null; // Its name was missed
            p.named = null;
            const number = number_of(field(rest, "id") orelse return null) orelse return null;
            return .{ .requested = .{ .id = .{ .run = run, .number = number }, .book = book } };
        }
        return ended(run, after(said, end_mark) orelse return null);
    }
};

/// The process tmd runs as, when it's the program that says a line, by what comes before
/// what it says; null for any other program.
// Assertions: it reads a line of the log, outside data.
fn run_of(head: []const u8) ?u32 {
    const from = if (std.mem.lastIndexOfScalar(u8, head, ' ')) |at| at + 1 else 0;
    const program = head[from..];
    const name = "tmd[";
    if (!std.mem.startsWith(u8, program, name)) return null;
    if (!std.mem.endsWith(u8, program, "]")) return null;
    return std.fmt.parseInt(u32, program[name.len .. program.len - 1], 10) catch null;
}

/// How a transfer ended: "<how>:id=<number>,...,curl=<code>,srv=<status>,...".
// Assertions: it reads a line of the log, outside data.
fn ended(run: u32, rest: []const u8) ?Event {
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    const how = rest[0..colon];
    const fields = rest[colon + 1 ..];
    const number = number_of(field(fields, "id") orelse return null) orelse return null;
    const id: model.TransferId = .{ .run = run, .number = number };
    if (std.mem.eql(u8, how, "COMPLETED")) return .{ .completed = id };
    const reason = reason_of(fields);
    if (std.mem.eql(u8, how, "DEFERRED")) {
        const by = field(fields, "defby") orelse "";
        var why: model.Why = .other;
        if (std.mem.eql(u8, by, "HIGHER_PRIORITY_REQUEST")) why = .behind_others;
        if (std.mem.eql(u8, by, "NETWORK_ERROR")) why = .{ .network = reason orelse .other };
        return .{ .put_off = .{ .id = id, .why = why, .retry = retry_of(fields) } };
    }
    // Ended some other way: failed where it gives an error, else not known, and forgotten
    // in its time (model/sync_health.zig)
    return .{ .failed = .{ .id = id, .reason = reason orelse return null } };
}

/// Why a transfer failed, by curl's code for it (curl's manual, "EXIT CODES") and the
/// server's (RFC 9110, 15: 4xx and 5xx are refusals); null when neither says it did.
// Assertions: it reads a line of the log, outside data.
fn reason_of(fields: []const u8) ?Reason {
    const code = number_of(field(fields, "curl") orelse "") orelse 0;
    const status = number_of(field(fields, "srv") orelse "") orelse 0;
    return switch (code) {
        0 => if (status >= 400) .refused else null,
        5, 6 => .no_address, // The proxy's, or the host's, not resolved
        7 => .no_connection,
        22 => .refused,
        28 => .timed_out,
        42 => null, // Stopped by the program itself: no failure
        else => .other,
    };
}

/// When a transfer put off is tried again: "retry=@<HHMMSS.ss>,intvl=<n><s|m|h>".
// Assertions: it reads a line of the log, outside data.
fn retry_of(fields: []const u8) ?model.Retry {
    const at = field(fields, "retry") orelse return null;
    const clock_len = "@HHMMSS".len;
    if (at.len < clock_len) return null;
    if (at[0] != '@') return null;
    const clock = std.fmt.parseInt(u32, at[1..clock_len], 10) catch return null;
    const hours = clock / 10_000;
    const minutes = clock / 100 % 100;
    const seconds = clock % 100;
    if (hours >= std.time.s_per_day / std.time.s_per_hour) return null;
    if (minutes >= 60 or seconds >= 60) return null;
    const interval = field(fields, "intvl") orelse return null;
    if (interval.len == 0) return null;
    const unit_s: u32 = switch (interval[interval.len - 1]) {
        's' => 1,
        'm' => std.time.s_per_min,
        'h' => std.time.s_per_hour,
        else => return null,
    };
    const count = std.fmt.parseInt(u32, interval[0 .. interval.len - 1], 10) catch return null;
    // No transfer is left a day: a longer time is no time of this form
    if (count > std.time.s_per_day / unit_s) return null;
    return .{
        .at_s = hours * std.time.s_per_hour + minutes * std.time.s_per_min + seconds,
        .after_s = count * unit_s,
    };
}

/// The book a transfer's file is of, by the file's name: its key or its GUID. Empty for
/// any other file (a cover, a list).
fn book_of(path: []const u8) catalog.Id {
    const name = std.mem.trim(u8, std.fs.path.basenamePosix(path), " \r");
    for ([_][]const u8{ ".tmp_manifest", ".temp_content" }) |suffix| {
        if (!std.mem.endsWith(u8, name, suffix)) continue;
        const id = name[0 .. name.len - suffix.len];
        assert(id.len < name.len);
        return if (safe.safe_guid(id)) .of(id) else .{};
    }
    const none: catalog.Id = .{};
    assert(none.len == 0);
    return none;
}

/// A book's progress: "<key>|<kind>] Status:<how> Percent:<n> ...".
// Assertions: it reads a line of the log, outside data.
fn progress_of(rest: []const u8) ?Event {
    const bar = std.mem.indexOfScalar(u8, rest, '|') orelse return null;
    if (!safe.safe_id(rest[0..bar])) return null;
    const book: catalog.Id = .of(rest[0..bar]);
    const status = after(rest[bar..], "] Status:") orelse return null;
    const how = status[0 .. std.mem.indexOfScalar(u8, status, ' ') orelse status.len];
    if (std.mem.eql(u8, how, "COMPLETED")) return .{ .arrived = book };
    if (!std.mem.eql(u8, how, "IN_PROGRESS")) return null;
    const percent = number_of(after(status, " Percent:") orelse return null) orelse return null;
    if (percent > 100) return null;
    return .{ .progress = .{ .book = book, .percent = @intCast(percent) } };
}

/// What follows the first `mark` in `text`; null without it.
fn after(text: []const u8, comptime mark: []const u8) ?[]const u8 {
    comptime assert(mark.len > 0);
    const at = std.mem.indexOf(u8, text, mark) orelse return null;
    return text[at + mark.len ..];
}

/// The value of "<name>=<value>" among `fields`, separated by commas.
// Assertions: it reads a line of the log, outside data.
fn field(fields: []const u8, comptime name: []const u8) ?[]const u8 {
    comptime assert(name.len > 0);
    var each = std.mem.splitScalar(u8, fields, ',');
    while (each.next()) |one| {
        if (std.mem.startsWith(u8, one, name ++ "=")) return one[name.len + 1 ..];
    }
    return null;
}

/// The number `text` starts with, whatever follows it; null for none, or one too large.
fn number_of(text: []const u8) ?u32 {
    const end = std.mem.indexOfNone(u8, text, "0123456789") orelse text.len;
    return std.fmt.parseInt(u32, text[0..end], 10) catch null;
}

const testing = std.testing;

/// The log's lines in the forms seen, of a made-up book.
const start = "260101:120000 ";
const manifest_path = start ++ "tmd[77]: I TMD download request:received:client uid = 9000:" ++
    "download file path = /mnt/us/documents/Downloads/Items01/TESTKEY0001.tmp_manifest\n";
const manifest_asked = start ++ "tmd[77]: I request_download:received:id=858,pri=605,pc=x," ++
    "net=wan,at=2026/01/01-Thu-12.00.00.:\n";
const put_off = start ++ "tmd[77]: I end_transfer:DEFERRED:id=858,pri=605,curl=28,srv=0," ++
    "defby=NETWORK_ERROR,len=0,retry=@235930.25,intvl=5m\n";
const completed = start ++ "tmd[77]: I end_transfer:COMPLETED:id=858,curl=0,srv=200,len=64\n";
const progress = start ++ "KPPMainApp: [1] [KSDKLibraryDownloadState:INFO] Publish Download " ++
    "Progress:DownloadState[TESTKEY0001|PDOC] Status:IN_PROGRESS Percent:41 File Location: " ++
    "/mnt/us/a Error Message Data: {\"code\":\"\"}\n";
const archive_failed = start ++ "archive[5]: E archive_sync_metadata:" ++
    "DownloadArchiveItemsFailed:reason=timeout,error=110\n";

/// The one event `lines` come to, read by `p`; null for none.
fn only_event(p: *Parser, lines: []const u8) !?Event {
    var found: ?Event = null;
    var each = std.mem.tokenizeScalar(u8, lines, '\n');
    while (each.next()) |line| {
        const event = p.event_of(line) orelse continue;
        try testing.expect(found == null);
        found = event;
    }
    return found;
}

test "each line read says what it says" {
    var p: Parser = .{};
    const asked = (try only_event(&p, manifest_path ++ manifest_asked)).?.requested;
    try testing.expectEqualStrings("TESTKEY0001", asked.book.slice());
    try testing.expectEqual(model.TransferId{ .run = 77, .number = 858 }, asked.id);
    const off = (try only_event(&p, put_off)).?.put_off;
    try testing.expectEqual(Reason.timed_out, off.why.network);
    try testing.expectEqual(@as(u32, 5 * std.time.s_per_min), off.retry.?.after_s);
    try testing.expectEqual(@as(u32, std.time.s_per_day - 30), off.retry.?.at_s);
    try testing.expectEqual(asked.id, (try only_event(&p, completed)).?.completed);
    const coming = (try only_event(&p, progress)).?.progress;
    try testing.expectEqualStrings("TESTKEY0001", coming.book.slice());
    try testing.expectEqual(@as(u8, 41), coming.percent);
    try testing.expectEqual(Reason.timed_out, (try only_event(&p, archive_failed)).?.sync_failed);
}

test "a file that is no book's names none, and a number whose name was missed says nothing" {
    var p: Parser = .{};
    const cover = start ++ "tmd[77]: I TMD download request:received:client uid = 9000:" ++
        "download file path = /tmp/cover.jpg\n";
    const asked = (try only_event(&p, cover ++ manifest_asked)).?.requested;
    try testing.expectEqual(@as(u8, 0), asked.book.len);
    try testing.expectEqual(@as(?Event, null), try only_event(&p, manifest_asked));
    // A name that could be no book's id
    const odd = start ++ "tmd[77]: I TMD download request:received:client uid = 9000:" ++
        "download file path = /mnt/us/a'b.tmp_manifest\n";
    const named = (try only_event(&p, odd ++ manifest_asked)).?.requested;
    try testing.expectEqual(@as(u8, 0), named.book.len);
}

test "lines of another form, or damaged, say nothing" {
    var p: Parser = .{};
    const nothing = [_][]const u8{
        "",
        ": ",
        "tmd[77]: ",
        "end_transfer:COMPLETED:id=1,curl=0",
        start ++ "tmd[x]: I end_transfer:COMPLETED:id=1",
        start ++ "tmd[77]: I end_transfer:COMPLETED",
        start ++ "tmd[77]: I end_transfer:COMPLETED:id=",
        start ++ "tmd[77]: I end_transfer:COMPLETED:id=99999999999999999999",
        start ++ "tmd[77]: I end_transfer:CANCELLED:id=1,curl=42,srv=0",
        start ++ "tmd[77]: I moreinfo:DEFERRED:id=1,curl=28 \"Timeout was reached\"",
        // Another program's, quoting tmd's
        start ++ "other[77]: I end_transfer:COMPLETED:id=1,curl=0",
        start ++ "KPPMainApp: Publish Download Progress:DownloadState[TESTKEY0001",
        start ++ "KPPMainApp: Publish Download Progress:DownloadState[A|B] Status:IN_PROGRESS",
        start ++ "KPPMainApp: Publish Download Progress:DownloadState[A|B] " ++
            "Status:IN_PROGRESS Percent:900 ",
        start ++ "KPPMainApp: Publish Download Progress:DownloadState[|B] Status:COMPLETED ",
    };
    for (nothing) |line| try testing.expectEqual(@as(?Event, null), p.event_of(line));
    // A retry of no time, or of no length, is none
    const retries = [_][]const u8{
        "retry=@250000.00,intvl=5m", "retry=@126100.00,intvl=5m",     "retry=@12,intvl=5m",
        "retry=120000.00,intvl=5m",  "retry=@120000.00,intvl=5d",     "retry=@120000.00,intvl=",
        "retry=@120000.00",          "retry=@120000.00,intvl=99999h",
    };
    for (retries) |fields| try testing.expectEqual(@as(?model.Retry, null), retry_of(fields));
}

test "every cut of every line is read without a fault" {
    var p: Parser = .{};
    const all = manifest_path ++ manifest_asked ++ put_off ++ completed ++ progress ++
        archive_failed;
    var lines = std.mem.tokenizeScalar(u8, all, '\n');
    while (lines.next()) |line| {
        for (0..line.len) |cut| {
            _ = p.event_of(line[0..cut]);
            _ = p.event_of(line[cut..]);
        }
    }
}

test "each line of the log is read once, however it's moved aside between looks" {
    var r: Reader = .{};
    var h: model.Health = .{};
    // A line still being written waits for its end
    const first = manifest_path ++ manifest_asked ++ put_off;
    var seen = r.read(first ++ completed[0..20], &h, 0);
    try testing.expectEqual(@as(u32, 1), seen.network_failures);
    try testing.expect(!seen.missed);
    seen = r.read(first ++ completed[0..20], &h, 0);
    try testing.expectEqual(model.Look{}, seen); // Nothing new
    seen = r.read(first ++ completed, &h, 0);
    try testing.expect(seen.completed);
    try testing.expectEqual(@as(u32, 0), seen.network_failures); // Not read again
    // Moved aside: all that's there is new, and what came before it was missed
    seen = r.read(put_off, &h, 0);
    try testing.expect(seen.missed);
    try testing.expectEqual(@as(u32, 1), seen.network_failures);
    // Empty for a moment, its place is kept
    try testing.expectEqual(model.Look{}, r.read("", &h, 0));
    seen = r.read(put_off ++ archive_failed, &h, 0);
    try testing.expect(!seen.missed);
    try testing.expectEqual(@as(?Reason, .timed_out), seen.sync_failed);
}

test "a name and its number read in two looks are matched, but never across lines missed" {
    var r: Reader = .{};
    var h: model.Health = .{};
    _ = r.read(manifest_path, &h, 0);
    _ = r.read(manifest_path ++ manifest_asked, &h, 0);
    try testing.expectEqual(@as(u32, 1), h.count);
    _ = r.read(manifest_path ++ manifest_asked ++ manifest_path, &h, 0);
    const other = start ++ "tmd[77]: I request_download:received:id=900,pri=1\n";
    try testing.expect(r.read(other, &h, 0).missed);
    try testing.expectEqual(@as(u32, 1), h.count); // The number's name isn't guessed
}

test "a log of one huge line, or of any bytes, is read without a fault" {
    const log = try testing.allocator.alloc(u8, log_bytes_max);
    defer testing.allocator.free(log);
    var r: Reader = .{};
    var h: model.Health = .{};
    @memset(log, 'a');
    try testing.expectEqual(model.Look{}, r.read(log, &h, 0));
    log[log.len - 1] = '\n';
    try testing.expect(r.read(log, &h, 0).heard);
    var random = std.Random.DefaultPrng.init(7);
    // Lines of the forms read, with bytes of them changed
    const all = manifest_path ++ manifest_asked ++ put_off ++ progress ++ archive_failed;
    for (0..200) |round| {
        for (log, 0..) |*byte, i| byte.* = all[i % all.len];
        for (0..1 + round) |_| {
            log[random.random().uintLessThan(u32, log_bytes_max)] = random.random().int(u8);
        }
        _ = r.read(log, &h, round);
    }
}
