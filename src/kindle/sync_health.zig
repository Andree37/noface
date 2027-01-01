//! How the Kindle's downloads and syncs are doing (platform/contracts.zig `SyncHealth`), read
//! from its system log, the one place its services say so; nothing is asked of a service. The
//! log is outside data: a line cut, too long or of another form says nothing, and what's lost
//! as it's moved aside is said to be missed.
const std = @import("std");
const assert = std.debug.assert;
const book_downloads = @import("../model/book_downloads.zig");
const catalog = @import("../model/catalog.zig");
const model = @import("../model/sync_health.zig");
const dry_run = @import("../sys/dry_run.zig");
const log_reader = @import("../sys/log_reader.zig");
const os = @import("../sys/os.zig");
const process = @import("../sys/process.zig");
const zone = @import("../sys/zone.zig");
const paths = @import("paths.zig");
const CurlExit = @import("curl.zig").Exit;
const safe = @import("safe.zig");
const calls = @import("../sys/calls.zig");
const file = @import("../sys/file.zig");
const test_paths = @import("../sys/test_paths.zig");

const Event = model.Event;
const Reason = model.Reason;

/// The most pieces of the log one look reads, 128 KB: under half a millisecond on a computer,
/// so a few on a Kindle, which a page turn waiting on it never shows.
const look_pieces = 8;
const look_bytes = look_pieces * log_reader.buffer_bytes;

/// The fastest the log was seen to grow, as a sync brought books down: 755 KB in 7 s.
const busy_bytes = 755_000;
const busy_us = 7 * std.time.us_per_s;
/// The size at which the Kindle moves the log aside when it next checks it (its tinyrot, every
/// 15 minutes, and at other times): no cap, as one of 6.5 MB was seen.
const rotated_bytes = 2048 << 10;

/// How often to look: as long as the log takes, at its fastest, to grow by what a few looks
/// read.
pub const look_us: u64 = 4 * look_bytes * busy_us / busy_bytes;
/// How soon to look again while there's more to read: a log large enough to be moved aside is
/// read in the time between two looks, and a larger one in a few times that.
pub const behind_us: u64 = look_us / (rotated_bytes / look_bytes);

comptime {
    assert(paths.system_log[0] == '/');
    const read_faster_than_it_grows = look_bytes * busy_us > busy_bytes * behind_us;
    assert(read_faster_than_it_grows);
}

/// Where reading the log has got to: the App's, one for as long as it runs.
pub const Reader = struct {
    log: log_reader.LogReader = .{},
    parser: Parser = .{},
    /// When all of it was last read, since the device booted.
    caught_up_s: u64 = 0,
    /// How long it was when a look last found it longer: all of it up to there was written by
    /// `seen_s`, however many looks read it.
    seen_bytes: u64 = 0,
    /// When that was, since the device booted.
    seen_s: u64 = 0,

    /// What's new in the log at `path`, up to a look's worth, into `health`, at `boot_s`
    /// since the device booted and `unix_s` by the wall clock.
    fn read(
        r: *Reader,
        path: [:0]const u8,
        health: *model.Health,
        boot_s: u64,
        unix_s: u64,
    ) model.Look {
        assert(boot_s >= r.caught_up_s);
        const opened = r.log.open(path) orelse return .unread;
        defer opened.close();
        const from = r.log.offset;
        if (opened.fresh) {
            r.parser.forget_name();
            health.missed_some();
        }
        if (opened.fresh or from >= r.seen_bytes) {
            r.seen_bytes = opened.size;
            r.seen_s = boot_s;
        }
        const ahead_s = clock_ahead_s(&opened, boot_s, unix_s);
        for (0..look_pieces) |_| {
            const piece = r.log.next(&opened) orelse break;
            const by_s = if (r.log.offset <= r.seen_bytes) r.seen_s else boot_s;
            var lines = std.mem.tokenizeScalar(u8, piece, '\n');
            while (lines.next()) |line| {
                const event = r.parser.event_of(line) orelse continue;
                health.hear(event, r.since_boot(r.parser.at_s, ahead_s, by_s));
            }
        }
        assert(r.log.offset - from <= look_bytes);
        if (r.log.behind(&opened)) return .behind;
        r.caught_up_s = boot_s;
        health.caught_up(boot_s);
        return .caught_up;
    }

    /// How far the log's clock, whatever zone it's in, is ahead of the one since the device
    /// booted: its last line was written as its file last changed. Null for no line that says.
    fn clock_ahead_s(opened: *const log_reader.LogReader.Opened, boot_s: u64, unix_s: u64) ?i64 {
        const last_line_s = last_time(opened) orelse return null;
        const changed_ago_s = @as(i64, @intCast(unix_s)) - opened.modified_s;
        const changed_s = @as(i64, @intCast(boot_s)) - changed_ago_s;
        return last_line_s - changed_s;
    }

    /// When a line that says `said_s` was written, since the device booted, the log's clock
    /// `ahead_s` of that one, or not known: never before all was last read, nor after `by_s`.
    fn since_boot(r: *const Reader, said_s: i64, ahead_s: ?i64, by_s: u64) u64 {
        assert(r.caught_up_s <= by_s);
        const at_s = said_s - (ahead_s orelse return by_s);
        if (at_s <= 0) return r.caught_up_s;
        return std.math.clamp(@as(u64, @intCast(at_s)), r.caught_up_s, by_s);
    }
};

/// When the last line of the log was written, as it says; null for none that says.
fn last_time(opened: *const log_reader.LogReader.Opened) ?i64 {
    var buffer: [tail_bytes]u8 = undefined;
    var lines = std.mem.splitBackwardsScalar(u8, opened.tail(&buffer), '\n');
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        return time_of(line[0..space]) orelse continue;
    }
    return null;
}

/// The end of the log its last line is looked for in: many lines.
const tail_bytes = 4 << 10;

/// Reads what's new in the log into `health`. In device tests, which ask nothing of the
/// Kindle, its log is left alone too.
pub fn look(reader: *Reader, health: *model.Health) model.Look {
    if (dry_run.on()) return .caught_up;
    const path = process.device_file(paths.system_log) orelse return .unread;
    assert(path[0] == '/');
    return reader.read(path, health, os.boot_s(), os.unix_time());
}

/// Reads the log a line at a time, each "<YYMMDD>:<HHMMSS.mmm> <program>[<pid>]: <what it
/// says>", keeping between them what a later one needs.
const Parser = struct {
    /// The book tmd has named the file of, a line before the transfer's number, which alone tells
    /// how each try at it ended (model/sync_health.zig `Health`).
    named: ?catalog.Id = null,
    /// When the last line was written, in seconds since 1970 as the Kindle wrote it, in its zone or
    /// UTC, which isn't known: compared only with other lines' times (`Reader.read`).
    at_s: i64 = 0,

    const path_mark = "TMD download request:received:";
    const path_field = "download file path = ";
    const request_mark = "request_download:received:";
    const end_mark = "end_transfer:";
    const progress_mark = "Publish Download Progress:DownloadState[";
    const sync_failed_mark = "archive_sync_metadata:DownloadArchiveItemsFailed:";
    const sync_worked_mark = "archive:ProcessArchivedItems:status=success";

    /// The number after a name may be another's, once lines between them may be lost.
    fn forget_name(p: *Parser) void {
        p.named = null;
    }

    /// What a line says; null for nothing noface asks of the log.
    fn event_of(p: *Parser, line: []const u8) ?Event {
        assert(p.at_s >= 0);
        const colon = std.mem.indexOf(u8, line, ": ") orelse return null;
        const head = line[0..colon];
        const space = std.mem.indexOfScalar(u8, head, ' ') orelse return null;
        p.at_s = time_of(head[0..space]) orelse return null;
        assert(p.at_s > 0);
        const program = head[space + 1 ..];
        const said = line[colon + ": ".len ..];
        if (run_of("tmd", program)) |run| return p.transfer_event(run, said);
        if (run_of("archive", program) != null) return sync_event(said);
        if (!std.mem.eql(u8, program, "KPPMainApp")) return null;
        return progress_of(after(said, progress_mark) orelse return null);
    }

    /// What tmd, the transfer daemon, says of a transfer, in its process `run`.
    fn transfer_event(p: *Parser, run: u32, said: []const u8) ?Event {
        assert(p.at_s > 0);
        if (after(said, path_mark)) |rest| {
            p.named = book_of(after(rest, path_field) orelse "");
            return null;
        }
        if (after(said, request_mark)) |rest| {
            const book = p.named orelse return null;
            assert(book.len == 0 or safe.safe_guid(book.slice()));
            p.named = null;
            const number = number_of(field(rest, "id") orelse return null) orelse return null;
            return .{ .requested = .{ .id = .{ .run = run, .number = number }, .book = book } };
        }
        return ended(run, after(said, end_mark) orelse return null);
    }

    /// What archive, which gets the list of the reader's books in a sync, says of one: that it has
    /// taken it in, or couldn't get it.
    fn sync_event(said: []const u8) ?Event {
        if (after(said, sync_worked_mark) != null) return .sync_worked;
        const reason = field(after(said, sync_failed_mark) orelse return null, "reason") orelse "";
        const timed_out = std.mem.eql(u8, reason, "timeout");
        return .{ .sync_failed = if (timed_out) .timed_out else .other };
    }
};

/// The century the Kindle's clock starts in, which its log leaves out.
const century = 2000;

/// When a line was written, by its start, "YYMMDD:HHMMSS" and maybe a fraction.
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
    return zone.days_from_civil(century + date / 10_000, month, day) * std.time.s_per_day + clock;
}

/// The seconds from midnight of a time of day, "HHMMSS".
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
fn digits(text: *const [6]u8) ?u32 {
    var value: u32 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    assert(value <= 999_999);
    return value;
}

/// The process `name` runs as, when it's the `program` that says a line, "<name>[<pid>]"; null
/// for any other program.
fn run_of(comptime name: []const u8, program: []const u8) ?u32 {
    comptime assert(name.len > 0);
    if (!std.mem.startsWith(u8, program, name ++ "[")) return null;
    if (!std.mem.endsWith(u8, program, "]")) return null;
    return std.fmt.parseInt(u32, program[name.len + 1 .. program.len - 1], 10) catch null;
}

/// How a try at a transfer ended: "<how>:id=<number>,...,on=<network>,curl=<code>,err=<tmd's
/// own>,srv=<status>,...".
fn ended(run: u32, rest: []const u8) ?Event {
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    const how = rest[0..colon];
    const fields = rest[colon + 1 ..];
    const number = number_of(field(fields, "id") orelse return null) orelse return null;
    const waiting_or_offline = "none";
    const on = field(fields, "on") orelse waiting_or_offline;
    const Word = enum { COMPLETED, DEFERRED, FAILED };
    const word = std.meta.stringToEnum(Word, how) orelse return null;
    return .{ .ended = .{
        .id = .{ .run = run, .number = number },
        .end = switch (word) {
            .COMPLETED => .completed,
            .DEFERRED => .{ .put_off = .{ .why = why_of(fields), .retry = retry_of(fields) } },
            .FAILED => .{ .failed = reason_of(fields) },
        },
        .on_network = !std.mem.eql(u8, on, waiting_or_offline),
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

/// The error tmd gives a transfer taken back by whoever asked for it ("obliterated by the
/// client").
const tmd_taken_back = 10;

/// Why a transfer failed: by curl's code for it (curl's manual, "EXIT CODES"), else the
/// server's answer (RFC 9110, 15), else tmd's own error.
fn reason_of(fields: []const u8) Reason {
    const carried = 0;
    const code = number_of(field(fields, "curl") orelse "") orelse carried;
    const no_answer = 0;
    const status = number_of(field(fields, "srv") orelse "") orelse no_answer;
    const refused_by_server = status >= 400;
    const own = number_of(field(fields, "err") orelse "") orelse 0;
    if (code == carried) {
        if (refused_by_server) return .refused;
        return if (own == tmd_taken_back) .given_up else .other;
    }
    const exit: CurlExit = @fromBackingInt(code);
    return switch (exit) {
        .proxy_not_found, .host_not_found => .no_address,
        .not_connected => .no_connection,
        .http_error => .refused,
        .timed_out => .timed_out,
        else => .other,
    };
}

/// When a transfer put off is tried again, by how long tmd leaves it, "intvl=<how long>": its
/// "retry=@<HHMMSS.ss>" is by a clock whose zone isn't known. Null for no time, behind others.
fn retry_of(fields: []const u8) ?model.Retry {
    const after_s = duration_s(field(fields, "intvl") orelse return null) orelse return null;
    if (after_s == 0) return null;
    return .{ .after_s = after_s };
}

/// A length of time as tmd writes one, "5m" or "0m32s", in seconds; null for another form, or a
/// day or more, which no transfer is left.
fn duration_s(text: []const u8) ?u32 {
    var total: u32 = 0;
    var rest = text;
    if (rest.len == 0) return null;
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

/// The book a transfer's file is of, by the file's name: its catalog key (`.tmp_manifest`) or
/// its GUID (`.temp_content`). Empty for any other file (a cover, a list).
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

/// A book's progress, as KPPMainApp, the stock app, tells it by its key: "<key>|<kind>]
/// Status:<how> Percent:<n> ...".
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
fn only_event(p: *Parser, lines: []const u8) !?Event {
    assert(lines.len > 0);
    assert(lines[lines.len - 1] == '\n');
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
    const new_years_day = zone.days_from_civil(2026, 1, 1);
    const start_s = new_years_day * std.time.s_per_day + 12 * std.time.s_per_hour;
    const asked = (try only_event(&p, manifest_path ++ manifest_asked)).?.requested;
    try testing.expectEqualStrings("TESTKEY0001", asked.book.slice());
    try testing.expectEqual(model.TransferId{ .run = 77, .number = 858 }, asked.id);
    try testing.expectEqual(@as(i64, start_s), p.at_s);
    const off = (try only_event(&p, put_off)).?.ended;
    try testing.expect(off.on_network);
    try testing.expectEqual(Reason.timed_out, off.end.put_off.why.network);
    const retry = off.end.put_off.retry.?;
    try testing.expectEqual(@as(u32, 5 * std.time.s_per_min), retry.after_s);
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
        h.hear(event, @intCast(p.at_s));
        h.caught_up(@intCast(p.at_s));
        try testing.expectEqual(model.Problem.downloads_stuck, h.problem);
    }
    try testing.expectEqual(Reason.timed_out, h.stuck.?);
}

test "a book down whose request is then taken back isn't one that failed" {
    const written_10_ms_apart_on_2026_12_27 = tmd ++
        "end_transfer:COMPLETED:id=858,dir=down,net=wan,on=wifi,curl=0,err=0,srv=200,len=64\n" ++
        "260101:120000.133 tmd[77]: I end_transfer:FAILED:id=858,dir=down,net=wan,on=wifi," ++
        "curl=0,err=10,srv=200,len=64\n" ++
        "260101:120000.133 tmd[77]: I moreinfo:FAILED:id=858,curl=0 \"No error\",err=10 " ++
        "(The specified transfer request has been obliterated by the client)\n";
    var p: Parser = .{};
    var h: model.Health = .{};
    const lines = manifest_path ++ manifest_asked ++ written_10_ms_apart_on_2026_12_27;
    var each = std.mem.tokenizeScalar(u8, lines, '\n');
    while (each.next()) |line| h.hear(p.event_of(line) orelse continue, @intCast(p.at_s));
    h.caught_up(@intCast(p.at_s));
    const heard = h.heard_of("TESTKEY0001", "", @intCast(p.at_s));
    try testing.expectEqual(@as(?model.Heard, null), heard);
    try testing.expectEqual(@as(u32, 1), h.landed);
    try testing.expectEqual(model.Problem.none, h.problem);
    try testing.expectEqual(@as(?u64, null), h.failing_since_s);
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
    const no_books_id = path_start ++ "/mnt/us/a'b.tmp_manifest\n";
    const named = (try only_event(&p, no_books_id ++ manifest_asked)).?.requested;
    try testing.expectEqual(@as(u8, 0), named.book.len);
}

test "lines of another form, damaged, or quoted by another program, say nothing" {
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
}

test "a retry after no length of time is none" {
    const retries = [_][]const u8{
        "retry=@120000.00",         "retry=@120000.00,intvl=",    "retry=@120000.00,intvl=5d",
        "retry=@120000.00,intvl=m", "retry=@120000.00,intvl=5m3", "retry=@120000.00,intvl=9h99999h",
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
                if (p.event_of(part)) |event| h.hear(event, @intCast(p.at_s));
            }
        }
        var changed: [512]u8 = undefined;
        for (0..2000) |_| {
            @memcpy(changed[0..line.len], line);
            for (0..3) |_| {
                changed[random.random().uintLessThan(u32, @intCast(line.len))] =
                    random.random().int(u8);
            }
            if (p.event_of(changed[0..line.len])) |event| h.hear(event, @intCast(p.at_s));
        }
    }
    h.caught_up(@intCast(p.at_s));
}

test "a name read in one look has its number in the next, and none is there without a log" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "sync-health-log");
    defer _ = calls.unlink(path);
    var r: Reader = .{};
    var h: model.Health = .{};
    try testing.expectEqual(model.Look.unread, r.read(path, &h, 5000, 1_800_000_000));
    file.append_file(path, manifest_path);
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h, 5000, 1_800_000_000));
    file.append_file(path, manifest_asked);
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h, 5000, 1_800_000_000));
    try testing.expectEqual(@as(u32, 1), h.count);
}

test "a log longer than a look reads settles nothing till it's all read" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "sync-health-long");
    defer _ = calls.unlink(path);
    var r: Reader = .{};
    var h: model.Health = .{};
    file.append_file(path, manifest_path ++ manifest_asked);
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h, 5000, 1_800_000_000));
    const chatter = start ++ "java[9]: I something else\n";
    file.append_file(path, completed ++ list_failed);
    for (0..2 * look_bytes / chatter.len) |_| file.append_file(path, chatter);
    try testing.expectEqual(model.Look.behind, r.read(path, &h, 5000, 1_800_000_000));
    try testing.expectEqual(model.Problem.none, h.problem);
    for (0..2) |_| _ = r.read(path, &h, 5000, 1_800_000_000);
    try testing.expectEqual(model.Problem.sync_failing, h.problem);
    try testing.expectEqual(@as(u32, 0), h.count);
}

test "a log moved aside as a name waits has its number not guessed, and a success still counts" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "sync-health-moved");
    defer _ = calls.unlink(path);
    var r: Reader = .{};
    var h: model.Health = .{};
    const sync_failed_on_a_network = manifest_path ++ manifest_asked ++ completed ++ list_failed;
    file.append_file(path, sync_failed_on_a_network ++ manifest_path);
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h, 5000, 1_800_000_000));
    try testing.expectEqual(model.Problem.sync_failing, h.problem);
    _ = calls.unlink(path);
    file.append_file(path, manifest_asked ++ list_taken_in);
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h, 5000, 1_800_000_000));
    try testing.expectEqual(@as(u32, 0), h.count);
    try testing.expectEqual(model.Problem.none, h.problem);
}

test "a log moved aside with more to read, the fresh one not there yet, settles nothing" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "sync-health-gone");
    defer _ = calls.unlink(path);
    file.append_file(path, manifest_path ++ manifest_asked);
    const filler = start ++ "powerd[401]: I def:state::active, said over and over\n";
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(testing.allocator);
    while (lines.items.len <= look_bytes) try lines.appendSlice(testing.allocator, filler);
    file.append_file(path, lines.items);
    var r: Reader = .{};
    var h: model.Health = .{};
    const now_s = 1_800_000_000;
    try testing.expectEqual(model.Look.behind, r.read(path, &h, 5000, now_s));
    try testing.expect(h.unsettled);
    _ = calls.unlink(path);
    try testing.expectEqual(model.Look.unread, r.read(path, &h, 5001, now_s + 1));
    try testing.expect(h.unsettled);
    file.append_file(path, list_taken_in);
    try testing.expectEqual(model.Look.caught_up, r.read(path, &h, 5002, now_s + 2));
    try testing.expect(!h.unsettled);
    try testing.expect(h.sync == .worked);
}

/// A Kindle's clocks and its log, and noface reading it, for the tests.
const Kindle = struct {
    path: [:0]const u8,
    boot_s: u64 = 100_000,
    wall_s: i64 = 1_800_000_000,
    /// What the log's times are east of the wall clock's UTC.
    zone_s: i64 = 0,
    reader: Reader = .{},
    health: model.Health = .{},
    downloads: book_downloads.Downloads = .{},

    const book: catalog.Entry = .{
        .path = "",
        .title = "T",
        .author = "",
        .percent = 0,
        .last = 0,
        .availability = .cloud,
        .key = "TESTKEY0001",
    };

    fn pass(k: *Kindle, for_s: u64) void {
        k.boot_s += for_s;
        k.wall_s += @intCast(for_s);
    }

    /// A line of tmd's saying `text`, written now.
    fn says(k: *Kindle, text: []const u8) !void {
        assert(text.len > 0);
        assert(std.mem.indexOfScalar(u8, text, '\n') == null);
        const local: std.time.epoch.EpochSeconds = .{ .secs = @intCast(k.wall_s + k.zone_s) };
        const day = local.getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        const clock = local.getDaySeconds();
        var line: [512]u8 = undefined;
        file.append_file(k.path, try std.fmt.bufPrint(
            &line,
            "{d:0>2}{d:0>2}{d:0>2}:{d:0>2}{d:0>2}{d:0>2}.500 tmd[77]: I {s}\n",
            .{
                day.year % 100,          month.month.numeric(),      month.day_index + 1,
                clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
                text,
            },
        ));
        try test_paths.date_file(k.path, @intCast(k.wall_s));
    }

    /// The book's transfer asked for by tmd, then ended as `how`.
    fn transfer(k: *Kindle, how: []const u8) !void {
        try k.says(manifest_path[tmd.len .. manifest_path.len - 1]);
        try k.says(manifest_asked[tmd.len .. manifest_asked.len - 1]);
        try k.says(how);
    }

    fn look(k: *Kindle) void {
        const result = k.read();
        const all_read_in_one = result != .behind;
        assert(all_read_in_one);
    }

    fn read(k: *Kindle) model.Look {
        assert(k.wall_s >= 0);
        const result = k.reader.read(k.path, &k.health, k.boot_s, @intCast(k.wall_s));
        k.downloads.looked(&k.health, k.boot_s);
        return result;
    }

    fn ask(k: *Kindle) void {
        assert(k.downloads.count <= 1);
        k.downloads.asked(&k.health, &book, k.boot_s);
        k.downloads.sent(&k.health, book.key, k.boot_s);
        k.look();
    }

    fn state(k: *const Kindle) ?book_downloads.Transfer {
        return k.downloads.of(&k.health, &book, k.boot_s);
    }
};

const refused = "end_transfer:FAILED:id=858,on=wifi,curl=0,err=5,srv=403,try=2:";
const waits = "end_transfer:DEFERRED:id=858,curl=28,err=0,srv=0,on=wifi,defby=NETWORK_ERROR," ++
    "retry=@031407.214,intvl=30m";

test "the wall clock set back before anything is read tells of no download" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "sync-health-set-back");
    defer _ = calls.unlink(path);
    var k: Kindle = .{ .path = path };
    k.look();
    k.wall_s -= 600;
    k.look();
    try testing.expectEqual(@as(?book_downloads.Transfer, null), k.state());
}

test "the wall clock set to 1970 with nothing said since, then on again, keeps a failure" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "sync-health-1970");
    defer _ = calls.unlink(path);
    var k: Kindle = .{ .path = path };
    k.ask();
    k.pass(10);
    try k.transfer(refused);
    k.pass(4);
    k.look();
    for ([_]i64{ 0, 60, 1_900_000_000 }) |wall_s| {
        k.wall_s = wall_s;
        k.pass(5);
        k.look();
        try testing.expect(k.state().? == .failed);
    }
}

test "a wait is as long from now as it was, however the wall clock is set" {
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "sync-health-wait");
    defer _ = calls.unlink(path);
    var k: Kindle = .{ .path = path };
    k.ask();
    k.pass(10);
    try k.transfer(waits);
    const due_s = k.boot_s + 30 * std.time.s_per_min;
    for ([_]i64{ 0, -900, 7200 }) |set_s| {
        k.wall_s += set_s;
        k.pass(5);
        k.look();
        const next_s = k.state().?.waiting.next_s.?;
        const off_by_s = @max(next_s, due_s) - @min(next_s, due_s);
        const rounded_s = 1;
        try testing.expect(off_by_s <= rounded_s);
    }
}

test "a book asked for after the clock was set, none looking, is told of as any" {
    for ([_]i64{ 900, 30, -900 }) |set_s| {
        var path_buffer: [64]u8 = undefined;
        const path = try test_paths.file_path(&path_buffer, "sync-health-between");
        defer _ = calls.unlink(path);
        var k: Kindle = .{ .path = path };
        try k.transfer(refused);
        k.look();
        k.pass(1000);
        k.wall_s += set_s;
        k.pass(std.time.s_per_hour);
        k.ask();
        const asked_s = k.boot_s;
        k.pass(5);
        k.look();
        try testing.expectEqual(asked_s, k.state().?.downloading.?.at_s);
        k.pass(3);
        try k.says(refused);
        k.pass(2);
        k.look();
        try testing.expect(k.state().? == .failed);
    }
}

test "the log's zone changed, as summer time does, and a night asleep, leave times right" {
    for ([_]i64{ 3600, -3600, 5 * 3600 + 1800 }) |zone_s| {
        var path_buffer: [64]u8 = undefined;
        const path = try test_paths.file_path(&path_buffer, "sync-health-zone");
        defer _ = calls.unlink(path);
        var k: Kindle = .{ .path = path };
        k.ask();
        k.pass(10);
        try k.transfer(refused);
        k.pass(2);
        k.look();
        k.zone_s += zone_s;
        k.pass(2);
        try k.says("something else");
        k.look();
        try testing.expect(k.state().? == .failed);
        k.ask();
        k.pass(10);
        try k.says(waits);
        const said_s = k.boot_s;
        const a_night_s = 8 * std.time.s_per_hour;
        k.pass(a_night_s);
        k.look();
        const heard = k.health.heard_of(Kindle.book.key, "", k.boot_s).?;
        try testing.expectEqual(said_s, heard.at_s);
        const next_try_long_past = heard.state == .asked;
        try testing.expect(next_try_long_past);
    }
}

test "a line from before the clock was set, read after it, is from since the last look" {
    for ([_]i64{ 900, -900 }) |set_s| {
        var path_buffer: [64]u8 = undefined;
        const path = try test_paths.file_path(&path_buffer, "sync-health-unread");
        defer _ = calls.unlink(path);
        var k: Kindle = .{ .path = path };
        try k.says("something");
        k.look();
        const looked_s = k.boot_s;
        k.pass(10);
        try k.transfer(refused);
        k.wall_s += set_s;
        k.pass(10);
        k.look();
        const heard = k.health.heard_of(Kindle.book.key, "", k.boot_s).?;
        try testing.expect(heard.at_s >= looked_s);
        try testing.expect(heard.at_s <= k.boot_s);
    }
}

test "a backlog read over several looks is timed by when it was written, not by them" {
    for ([_]i64{ 0, -900 }) |set_s| {
        var path_buffer: [64]u8 = undefined;
        const path = try test_paths.file_path(&path_buffer, "sync-health-backlog");
        defer _ = calls.unlink(path);
        var k: Kindle = .{ .path = path };
        const chatter: [400]u8 = @splat('x');
        for (0..2 * look_bytes / chatter.len) |_| try k.says(&chatter);
        k.pass(60);
        try k.transfer(refused);
        const said_s = k.boot_s;
        k.pass(30);
        try k.says("something else");
        k.wall_s += set_s;
        k.pass(30);
        k.downloads.asked(&k.health, &Kindle.book, k.boot_s);
        k.downloads.sent(&k.health, Kindle.book.key, k.boot_s);
        const asked_s = k.boot_s;
        var looks: u32 = 0;
        while (k.read() == .behind) : (looks += 1) k.pass(20);
        try testing.expect(looks > 1);
        const failed_before_it_was_asked = k.state().? == .downloading;
        try testing.expect(failed_before_it_was_asked);
        const heard = k.health.heard_of(Kindle.book.key, "", k.boot_s).?;
        const as_late_as_it_can_be_s = asked_s;
        const at_s = if (set_s == 0) said_s else as_late_as_it_can_be_s;
        try testing.expectEqual(at_s, heard.at_s);
    }
}
