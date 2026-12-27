//! How the Kindle's downloads and syncs are doing, read from its system log, the one
//! place its services say so. Conforms to platform/contracts.zig `SyncHealth`. It only
//! reads: nothing is asked of a service. The lines read (`Parser`), each
//! "<YYMMDD>:<HHMMSS.mmm> <program>[<pid>]: <what it says>":
//!
//! - tmd, the transfer daemon, names the file a transfer downloads to, then the
//!   transfer's number, a line each: the file's name is the book's catalog key
//!   (`.tmp_manifest`) or its GUID (`.temp_content`). How each try at it ended is told by
//!   the number alone, maybe much later, so the match is kept in the model's table of
//!   transfers (model/sync_health.zig `Health`), and the name waiting for its number here.
//! - KPPMainApp, the stock app, tells a book's progress by its key.
//! - archive, which gets the list of the reader's books in a sync, says when it has taken
//!   it in, and when it couldn't get it.
//!
//! The log is outside data, and grows by up to 100 KB a second as a sync brings books
//! down: all of it since the last look is read (sys/log_reader.zig), so much at a time.
//! What's lost as it's moved aside is said to be missed. A line cut, too long or of
//! another form says nothing.
const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("../model/catalog.zig");
const model = @import("../model/sync_health.zig");
const dry_run = @import("../sys/dry_run.zig");
const log_reader = @import("../sys/log_reader.zig");
const process = @import("../sys/process.zig");
const zone = @import("../sys/zone.zig");
const paths = @import("paths.zig");
const safe = @import("safe.zig");
const calls = @import("../sys/calls.zig");
const file = @import("../sys/file.zig");
const test_paths = @import("../sys/test_paths.zig");

const Event = model.Event;
const Reason = model.Reason;

/// The most pieces of the log one look reads, 128 KB: under half a millisecond on a
/// computer, so a few on a Kindle, which a page turn waiting on it never shows.
const look_pieces = 8;
const look_bytes = look_pieces * log_reader.buffer_bytes;

/// The fastest the log was seen to grow, as a sync brought books down: 755 KB in 7 s.
const busy_bytes = 755_000;
const busy_us = 7 * std.time.us_per_s;
/// The size at which the Kindle moves the log aside when it next checks it (its tinyrot,
/// every 15 minutes, and at other times): no cap, as one of 6.5 MB was seen.
const rotated_bytes = 2048 << 10;

/// How often to look: as long as the log takes, at its fastest, to grow by what a few
/// looks read.
pub const look_us: u64 = 4 * look_bytes * busy_us / busy_bytes;
/// How soon to look again while there's more to read: a log large enough to be moved
/// aside is read in the time between two looks, and a larger one in a few times that.
pub const behind_us: u64 = look_us / (rotated_bytes / look_bytes);

comptime {
    assert(paths.system_log[0] == '/');
    // Read faster than it grows, so a look that's behind catches up
    assert(look_bytes * busy_us > busy_bytes * behind_us);
}

/// Where reading the log has got to: the App's, one for as long as it runs.
pub const Reader = struct {
    log: log_reader.LogReader = .{},
    parser: Parser = .{},

    /// What's new in the log at `path`, up to a look's worth, into `health`.
    fn read(r: *Reader, path: [:0]const u8, health: *model.Health) model.Look {
        const opened = r.log.open(path) orelse return .caught_up; // Nothing to read
        defer opened.close();
        const from = r.log.offset;
        if (opened.fresh) {
            r.parser.named = null; // The number after a name may be another's
            health.missed_some();
        }
        for (0..look_pieces) |_| {
            const piece = r.log.next(&opened) orelse break;
            var lines = std.mem.tokenizeScalar(u8, piece, '\n');
            while (lines.next()) |line| {
                const event = r.parser.event_of(line) orelse continue;
                health.hear(event, r.parser.at_s);
            }
        }
        assert(r.log.offset - from <= look_bytes);
        assert(r.parser.at_s >= 0); // Since 2000, or none read yet
        if (r.log.behind(&opened)) return .behind;
        health.caught_up(r.parser.at_s);
        return .caught_up;
    }
};

/// Reads what's new in the log into `health`. In device tests, which ask nothing of the
/// Kindle, its log is left alone too.
pub fn look(reader: *Reader, health: *model.Health) model.Look {
    if (dry_run.on()) return .caught_up;
    const path = process.device_file(paths.system_log) orelse return .caught_up;
    assert(path[0] == '/');
    return reader.read(path, health);
}

/// Reads the log a line at a time, keeping between them the name tmd has given whose
/// number is still to come, and the time the last line was written.
const Parser = struct {
    named: ?catalog.Id = null,
    /// In seconds since 1970 by the Kindle's own clock, its zone's: compared only with
    /// other lines' times.
    at_s: i64 = 0,

    const path_mark = "TMD download request:received:";
    const path_field = "download file path = ";
    const request_mark = "request_download:received:";
    const end_mark = "end_transfer:";
    const progress_mark = "Publish Download Progress:DownloadState[";
    const sync_failed_mark = "archive_sync_metadata:DownloadArchiveItemsFailed:";
    const sync_worked_mark = "archive:ProcessArchivedItems:status=success";

    // Assertions: it reads a line of the log, outside data.
    fn event_of(p: *Parser, line: []const u8) ?Event {
        const colon = std.mem.indexOf(u8, line, ": ") orelse return null;
        const head = line[0..colon];
        const space = std.mem.indexOfScalar(u8, head, ' ') orelse return null;
        p.at_s = time_of(head[0..space]) orelse return null;
        const program = head[space + 1 ..];
        const said = line[colon + ": ".len ..];
        if (run_of("tmd", program)) |run| return p.transfer_event(run, said);
        if (run_of("archive", program) != null) return sync_event(said);
        if (!std.mem.eql(u8, program, "KPPMainApp")) return null;
        return progress_of(after(said, progress_mark) orelse return null);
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

    /// What archive says of a sync.
    fn sync_event(said: []const u8) ?Event {
        if (after(said, sync_worked_mark) != null) return .sync_worked;
        const reason = field(after(said, sync_failed_mark) orelse return null, "reason") orelse "";
        const timed_out = std.mem.eql(u8, reason, "timeout");
        return .{ .sync_failed = if (timed_out) .timed_out else .other };
    }
};

/// When a line was written, by its start, "YYMMDD:HHMMSS" and maybe a fraction.
// Assertions: it reads a line of the log, outside data.
fn time_of(text: []const u8) ?i64 {
    const day_len = "YYMMDD".len;
    const len = "YYMMDD:HHMMSS".len;
    if (text.len < len) return null;
    if (text[day_len] != ':') return null;
    const date = digits(text[0..day_len]) orelse return null;
    const clock = clock_s(text[day_len + 1 .. len]) orelse return null;
    const month = date / 100 % 100;
    const day = date % 100;
    if (month < 1 or month > 12) return null;
    if (day < 1 or day > 31) return null;
    const century = 2000; // The Kindle's clock starts in it
    return zone.days_from_civil(century + date / 10_000, month, day) * std.time.s_per_day + clock;
}

/// The seconds from midnight of a time of day, "HHMMSS".
// Assertions: it reads a line of the log, outside data.
fn clock_s(text: *const [6]u8) ?u32 {
    const clock = digits(text) orelse return null;
    const hours = clock / 10_000;
    const minutes = clock / 100 % 100;
    const seconds = clock % 100;
    if (hours >= std.time.s_per_day / std.time.s_per_hour) return null;
    if (minutes >= 60 or seconds >= 60) return null;
    return hours * std.time.s_per_hour + minutes * std.time.s_per_min + seconds;
}

/// The number all of `text` is, six digits as the log writes a date and a time.
// Assertions: it reads a line of the log, outside data.
fn digits(text: *const [6]u8) ?u32 {
    var value: u32 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    assert(value <= 999_999);
    return value;
}

/// The process `name` runs as, when it's the `program` that says a line, "<name>[<pid>]";
/// null for any other program.
fn run_of(comptime name: []const u8, program: []const u8) ?u32 {
    comptime assert(name.len > 0);
    if (!std.mem.startsWith(u8, program, name ++ "[")) return null;
    if (!std.mem.endsWith(u8, program, "]")) return null;
    return std.fmt.parseInt(u32, program[name.len + 1 .. program.len - 1], 10) catch null;
}

/// How a try at a transfer ended: "<how>:id=<number>,...,on=<network>,curl=<code>,
/// err=<tmd's own>,srv=<status>,...".
// Assertions: it reads a line of the log, outside data.
fn ended(run: u32, rest: []const u8) ?Event {
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    const how = rest[0..colon];
    const fields = rest[colon + 1 ..];
    const number = number_of(field(fields, "id") orelse return null) orelse return null;
    // "none" for one that ended waiting its turn, or with no network there
    const on = field(fields, "on") orelse "none";
    const Word = enum { COMPLETED, DEFERRED, FAILED };
    const word = std.meta.stringToEnum(Word, how) orelse return null;
    return .{ .ended = .{
        .id = .{ .run = run, .number = number },
        .end = switch (word) {
            .COMPLETED => .completed,
            .DEFERRED => .{ .put_off = .{ .why = why_of(fields), .retry = retry_of(fields) } },
            .FAILED => .{ .failed = reason_of(fields) },
        },
        .on_network = !std.mem.eql(u8, on, "none"),
    } };
}

/// Why tmd put a transfer off, by what it names it deferred by.
fn why_of(fields: []const u8) model.Why {
    const by = field(fields, "defby") orelse return .other;
    if (std.mem.eql(u8, by, "HIGHER_PRIORITY_REQUEST")) return .behind_others;
    if (std.mem.eql(u8, by, "NETWORK_ERROR")) return .{ .network = reason_of(fields) };
    if (std.mem.eql(u8, by, "SERVER_ERROR")) return .server;
    return .other;
}

/// Why a transfer failed: by curl's code for it (curl's manual, "EXIT CODES"), else the
/// server's answer (RFC 9110, 15: 4xx and 5xx are refusals; an address out of date is a
/// 403), else tmd's own error, 10 for one taken back by whoever asked for it.
// Assertions: it reads a line of the log, outside data.
fn reason_of(fields: []const u8) Reason {
    const code = number_of(field(fields, "curl") orelse "") orelse 0;
    const status = number_of(field(fields, "srv") orelse "") orelse 0; // -1 for no answer
    const own = number_of(field(fields, "err") orelse "") orelse 0;
    return switch (code) {
        0 => if (status >= 400) .refused else if (own == 10) .given_up else .other,
        5, 6 => .no_address, // The proxy's, or the host's, not resolved
        7 => .no_connection,
        22 => .refused,
        28 => .timed_out,
        else => .other,
    };
}

/// When a transfer put off is tried again: "retry=@<HHMMSS.ss>,intvl=<how long>". Null
/// for one put off for no time, behind others, whose time of day says nothing.
// Assertions: it reads a line of the log, outside data.
fn retry_of(fields: []const u8) ?model.Retry {
    const at = field(fields, "retry") orelse return null;
    if (at.len < "@HHMMSS".len) return null;
    if (at[0] != '@') return null;
    const at_s = clock_s(at[1.."@HHMMSS".len]) orelse return null;
    const after_s = duration_s(field(fields, "intvl") orelse return null) orelse return null;
    if (after_s == 0) return null;
    return .{ .at_s = at_s, .after_s = after_s };
}

/// A length of time as tmd writes one, "5m" or "0m32s", in seconds; null for another
/// form, or a day or more, which no transfer is left.
fn duration_s(text: []const u8) ?u32 {
    var total: u32 = 0;
    var rest = text;
    if (rest.len == 0) return null;
    // Each pass takes a number and its unit, or returns
    while (rest.len > 0) {
        const unit_at = std.mem.indexOfNone(u8, rest, "0123456789") orelse return null;
        const unit_s: u32 = switch (rest[unit_at]) {
            's' => 1,
            'm' => std.time.s_per_min,
            'h' => std.time.s_per_hour,
            else => return null,
        };
        const count = number_of(rest[0..unit_at]) orelse return null;
        assert(unit_at > 0);
        if (count >= std.time.s_per_day / unit_s) return null;
        total += count * unit_s;
        if (total >= std.time.s_per_day) return null;
        rest = rest[unit_at + 1 ..];
    }
    assert(total < std.time.s_per_day);
    return total;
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
const start = "260101:120000.123 ";
const tmd = start ++ "tmd[77]: I ";
const path_start = tmd ++ "TMD download request:received:client uid = 9000:download file path = ";
const manifest_path = path_start ++
    "/mnt/us/documents/Downloads/Items01/TESTKEY0001.tmp_manifest\n";
const manifest_asked = tmd ++ "request_download:received:id=858,pri=605,pc=x,net=wan," ++
    "at=2026/01/01-Thu-12.00.00.:\n";
const put_off = tmd ++ "end_transfer:DEFERRED:id=858,curl=28,err=0,srv=0,dir=down,pri=605," ++
    "net=wan,on=wifi,defby=NETWORK_ERROR,was=STARTING,try=3,retry=@235930.25,intvl=5m,len=0\n";
const completed = tmd ++ "end_transfer:COMPLETED:id=858,on=wifi,curl=0,srv=200,len=64\n";
const progress = start ++ "KPPMainApp: [1:2] [KSDKLibraryDownloadState:INFO] Publish Download " ++
    "Progress:DownloadState[TESTKEY0001|PDOC] Status:IN_PROGRESS Percent:41 File Location: " ++
    "/mnt/us/a Error Message Data: {\"code\":\"\"}\n";
const list_failed = start ++ "archive[5]: E archive_sync_metadata:" ++
    "DownloadArchiveItemsFailed:reason=timeout,error=110:\n";
const list_taken_in = start ++ "archive[5]: I archive:ProcessArchivedItems:status=success:" ++
    "Processed archive items\n";
const all_lines = manifest_path ++ manifest_asked ++ put_off ++ completed ++ progress ++
    list_failed ++ list_taken_in;

/// The one event `lines` come to, read by `p`; null for none.
// Assertions: a test's, which says what must hold with `expect`.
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

test "each line read says what it says, and when" {
    var p: Parser = .{};
    const asked = (try only_event(&p, manifest_path ++ manifest_asked)).?.requested;
    try testing.expectEqualStrings("TESTKEY0001", asked.book.slice());
    try testing.expectEqual(model.TransferId{ .run = 77, .number = 858 }, asked.id);
    try testing.expectEqual(@as(i64, 1_767_268_800), p.at_s); // 2026-01-01 12:00:00
    const off = (try only_event(&p, put_off)).?.ended;
    try testing.expect(off.on_network);
    try testing.expectEqual(Reason.timed_out, off.end.put_off.why.network);
    const retry = off.end.put_off.retry.?;
    try testing.expectEqual(@as(u32, 5 * std.time.s_per_min), retry.after_s);
    try testing.expectEqual(@as(u32, std.time.s_per_day - 30), retry.at_s);
    const done = (try only_event(&p, completed)).?.ended;
    try testing.expectEqual(asked.id, done.id);
    try testing.expectEqual(model.End.completed, done.end);
    const coming = (try only_event(&p, progress)).?.progress;
    try testing.expectEqualStrings("TESTKEY0001", coming.book.slice());
    try testing.expectEqual(@as(u8, 41), coming.percent);
    try testing.expectEqual(Reason.timed_out, (try only_event(&p, list_failed)).?.sync_failed);
    try testing.expectEqual(Event.sync_worked, (try only_event(&p, list_taken_in)).?);
}

test "the lines of 2026-12-26, their transfers of no book, say downloads that keep failing" {
    var p: Parser = .{};
    const lines = "261226:155105.456 tmd[3193]: I end_transfer:DEFERRED:id=1604,curl=28,err=0," ++
        "srv=0,dir=down,pri=605,net=wan,on=wifi,defby=NETWORK_ERROR,was=STARTING,try=5," ++
        "retry=@155605.06,intvl=5m,flags=17175,resumes=0\n" ++
        "261226:155145.616 tmd[3193]: I end_transfer:DEFERRED:id=1606,curl=28,err=0,srv=0," ++
        "dir=down,pri=1700,net=wan,on=wifi,defby=NETWORK_ERROR,was=STARTING,try=3," ++
        "retry=@155345.22,intvl=2m,flags=793,resumes=0,\n";
    var h: model.Health = .{};
    var each = std.mem.tokenizeScalar(u8, lines, '\n');
    for ([_]u32{ 5, 2 }) |minutes| {
        const event = p.event_of(each.next().?).?;
        const retry = event.ended.end.put_off.retry.?;
        try testing.expectEqual(minutes * std.time.s_per_min, retry.after_s);
        h.hear(event, p.at_s);
        h.caught_up(p.at_s);
        try testing.expectEqual(model.Problem.downloads_stuck, h.problem);
    }
    try testing.expectEqual(Reason.timed_out, h.stuck.?);
}

test "a book down whose request is then taken back isn't one that failed" {
    // As a Kindle wrote them on 2026-12-27, ids and names made up: 10 ms apart
    const again = tmd ++ "end_transfer:COMPLETED:id=858,dir=down,net=wan,on=wifi,curl=0," ++
        "err=0,srv=200,len=64\n" ++
        "260101:120000.133 tmd[77]: I end_transfer:FAILED:id=858,dir=down,net=wan,on=wifi," ++
        "curl=0,err=10,srv=200,len=64\n" ++
        "260101:120000.133 tmd[77]: I moreinfo:FAILED:id=858,curl=0 \"No error\",err=10 " ++
        "(The specified transfer request has been obliterated by the client)\n";
    var p: Parser = .{};
    var h: model.Health = .{};
    var each = std.mem.tokenizeScalar(u8, manifest_path ++ manifest_asked ++ again, '\n');
    while (each.next()) |line| h.hear(p.event_of(line) orelse continue, p.at_s);
    h.caught_up(p.at_s);
    const heard = h.heard_of("TESTKEY0001", "", p.at_s);
    try testing.expectEqual(@as(?model.Heard, null), heard);
    try testing.expectEqual(@as(u32, 1), h.landed);
    try testing.expectEqual(model.Problem.none, h.problem);
    try testing.expectEqual(@as(?i64, null), h.failing_since_s);
}

test "a try that ended is told apart by its error: given up, refused, or put off" {
    var p: Parser = .{};
    const given_up = tmd ++ "end_transfer:FAILED:id=1,dir=down,pri=1200,net=wan,on=none,curl=0," ++
        "err=10,srv=-1,try=0,resumes=0:";
    const waited = p.event_of(given_up).?.ended;
    try testing.expectEqual(Reason.given_up, waited.end.failed);
    try testing.expect(!waited.on_network);
    const expired = tmd ++ "end_transfer:FAILED:id=1,on=wifi,curl=0,err=5,srv=403,try=2:";
    try testing.expectEqual(Reason.refused, p.event_of(expired).?.ended.end.failed);
    const server = tmd ++ "end_transfer:DEFERRED:id=1,curl=0,err=0,srv=400,on=wifi," ++
        "defby=SERVER_ERROR,retry=@120032.50,intvl=0m32s,flags=1:";
    const later = p.event_of(server).?.ended.end.put_off;
    try testing.expectEqual(model.Why.server, later.why);
    try testing.expectEqual(@as(u32, 32), later.retry.?.after_s);
    const behind = tmd ++ "end_transfer:DEFERRED:id=1,curl=0,srv=0,on=wifi," ++
        "defby=HIGHER_PRIORITY_REQUEST,retry=@031407.214,intvl=0m,flags=535:";
    const queued = p.event_of(behind).?.ended.end.put_off;
    try testing.expectEqual(model.Why.behind_others, queued.why);
    try testing.expectEqual(@as(?model.Retry, null), queued.retry);
}

test "a file that is no book's names none, and a number whose name was missed says nothing" {
    var p: Parser = .{};
    const cover = path_start ++ "/tmp/cover.jpg\n";
    const asked = (try only_event(&p, cover ++ manifest_asked)).?.requested;
    try testing.expectEqual(@as(u8, 0), asked.book.len);
    try testing.expectEqual(@as(?Event, null), try only_event(&p, manifest_asked));
    // A name that could be no book's id
    const odd = path_start ++ "/mnt/us/a'b.tmp_manifest\n";
    const named = (try only_event(&p, odd ++ manifest_asked)).?.requested;
    try testing.expectEqual(@as(u8, 0), named.book.len);
}

test "lines of another form or program, or damaged, say nothing" {
    var p: Parser = .{};
    const app = start ++ "KPPMainApp: Publish Download Progress:";
    const nothing = [_][]const u8{
        "",
        ": ",
        "tmd[77]: ",
        "tmd[77]: I end_transfer:COMPLETED:id=1,curl=0",
        "261301:120000 tmd[77]: I end_transfer:COMPLETED:id=1",
        "260101:126000 tmd[77]: I end_transfer:COMPLETED:id=1",
        "26010+:120000 tmd[77]: I end_transfer:COMPLETED:id=1",
        start ++ "tmd[x]: I end_transfer:COMPLETED:id=1",
        tmd ++ "end_transfer:COMPLETED",
        tmd ++ "end_transfer:COMPLETED:id=",
        tmd ++ "end_transfer:COMPLETED:id=99999999999999999999",
        tmd ++ "end_transfer:SOMETHING:id=1,curl=28",
        tmd ++ "moreinfo:DEFERRED:id=1,curl=28 \"Timeout was reached\"",
        // Another program's, quoting them
        start ++ "other[77]: I end_transfer:COMPLETED:id=1,curl=0",
        start ++ "java[9]: I payload=archive_sync_metadata:DownloadArchiveItemsFailed:reason=x",
        start ++ "java[9]: I archive:ProcessArchivedItems:status=success:",
        start ++ "java[9]: I Publish Download Progress:DownloadState[A|B] Status:COMPLETED ",
        start ++ "archive[5]: I archive:ProcessArchivedItemsToDo:status=success,id=archive",
        app ++ "DownloadState[TESTKEY0001",
        app ++ "DownloadState[A|B] Status:IN_PROGRESS",
        app ++ "DownloadState[A|B] Status:IN_PROGRESS Percent:900 ",
        app ++ "DownloadState[|B] Status:COMPLETED ",
    };
    for (nothing) |line| try testing.expectEqual(@as(?Event, null), p.event_of(line));
    // A retry of no time, or of no length, is none
    const retries = [_][]const u8{
        "retry=@250000.00,intvl=5m",  "retry=@126100.00,intvl=5m",       "retry=@12,intvl=5m",
        "retry=120000.00,intvl=5m",   "retry=@120000.00,intvl=5d",       "retry=@120000.00,intvl=",
        "retry=@120000.00",           "retry=@120000.00,intvl=9h99999h", "retry=@120000.00,intvl=m",
        "retry=@120000.00,intvl=5m3",
    };
    for (retries) |fields| try testing.expectEqual(@as(?model.Retry, null), retry_of(fields));
}

test "every cut of every line, and lines with any bytes changed, are read without a fault" {
    var p: Parser = .{};
    var h: model.Health = .{};
    var random = std.Random.DefaultPrng.init(7);
    var lines = std.mem.tokenizeScalar(u8, all_lines, '\n');
    while (lines.next()) |line| {
        for (0..line.len) |cut| {
            for ([_][]const u8{ line[0..cut], line[cut..] }) |part| {
                if (p.event_of(part)) |event| h.hear(event, p.at_s);
            }
        }
        var changed: [512]u8 = undefined;
        for (0..2000) |_| {
            @memcpy(changed[0..line.len], line);
            for (0..3) |_| {
                changed[random.random().uintLessThan(u32, @intCast(line.len))] =
                    random.random().int(u8);
            }
            if (p.event_of(changed[0..line.len])) |event| h.hear(event, p.at_s);
        }
    }
    h.caught_up(p.at_s);
}

test "the log is read on from the last look, a large one over several, and a fresh one" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "sync-health-log");
    defer _ = calls.unlink(path);
    var r: Reader = .{};
    var h: model.Health = .{};
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h)); // No log
    // A name read in one look, its number in the next
    file.append_file(path, manifest_path);
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h));
    file.append_file(path, manifest_asked);
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h));
    try testing.expectEqual(@as(u32, 1), h.count);
    // More than a look reads: nothing is settled till it's all read
    const chatter = start ++ "java[9]: I something else\n";
    file.append_file(path, completed ++ list_failed);
    for (0..2 * look_bytes / chatter.len) |_| file.append_file(path, chatter);
    try testing.expectEqual(model.Look.behind, r.read(path, &h));
    try testing.expectEqual(model.Problem.none, h.problem);
    for (0..2) |_| _ = r.read(path, &h);
    try testing.expectEqual(model.Problem.sync_failing, h.problem);
    try testing.expectEqual(@as(u32, 0), h.count);
    // Moved aside as a name waits for its number, which is then not guessed; a success
    // in the fresh one still counts
    file.append_file(path, manifest_path);
    _ = r.read(path, &h);
    _ = calls.unlink(path);
    file.append_file(path, manifest_asked ++ list_taken_in);
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h));
    try testing.expectEqual(@as(u32, 0), h.count);
    try testing.expectEqual(model.Problem.none, h.problem);
}
