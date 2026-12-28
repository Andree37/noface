//! A pretend Kindle for the scenario tests: it answers the Kindle's system tools (lipc,
//! date, the catalog and sync scripts) the way a healthy Kindle would, remembers what
//! was set, and starts nothing. With it the self-test can run on the reader's own
//! Kindle and change nothing on it, and a test can check what noface asked for.
const std = @import("std");
const assert = std.debug.assert;
const path_in = @import("../../base/path.zig").path_in;
const paths = @import("../../kindle/paths.zig");
const process = @import("../../sys/process.zig");
const annotation_db = @import("../../kindle/annotation_db.zig");
const status = @import("../../kindle/status.zig");
const sync_services = @import("../../kindle/sync_services.zig");
const sync_repair = @import("../../model/sync_repair.zig");
const world = @import("../world.zig");
const annotations = @import("../../kindle/annotations.zig");
const notes_model = @import("../../model/notes.zig");
const catalog = @import("../../model/catalog.zig");
const own_paths = @import("../../sys/paths.zig");
const file = @import("../../sys/file.zig");
const test_paths = @import("../../sys/test_paths.zig");
const os = @import("../../sys/os.zig");
const linux = @import("../../sys/calls.zig");

const Prop = struct { key: []const u8, value: []const u8 };

/// The radio's switch, as airplane mode turns it: "0" while off.
const radio_key = "com.lab126.cmd wirelessEnable";
/// Wi-Fi's connection, and what wifid says of it with the radio off.
const wifi_state_key = "com.lab126.wifid cmState";
const wifi_state_radio_off = "NA";
const wifi_state_connected = "CONNECTED";
/// What wifid says while the radio is on but no network has been joined yet.
const wifi_state_connecting = "CONNECTING";
const bluetooth_key = "com.lab126.btfd BTstate";
const awake_key = "com.lab126.powerd preventScreenSaver";
const sync_call = "com.lab126.quickactions syncAndCheck 1";
/// The code curl gives for an HTTP error, as for an address with no page (curl's manual,
/// "EXIT CODES").
const curl_http_error: u32 = 22;
const lights_service = "com.lab126.powerd";
const download_action = "com.lab126.readnow kppDownloadAction";
const mark_action = "com.lab126.readnow kppMarkAsReadAction";
const marked_read = "kppMAR = \"actionRead\"";

/// The program that writes the book list out (kindle/catalog.zig `refresh`).
const launcher = std.fs.path.basename(paths.launcher);

/// What `date` prints as a scenario starts, the same every run so tests see the same
/// screen: its clock then moves on a minute for each the test clock runs, as a Kindle's
/// does (`date_now`), so a strip read under a minute in shows it still; the day as it
/// began, which the status strip doesn't show.
const date_start = "12:00";
const date_start_minute = 12 * minutes_per_hour;
const date_after_clock = " - 01 Jan 2026 +0000";
const date_bytes = date_start.len + date_after_clock.len;
const minutes_per_hour = std.time.s_per_hour / std.time.s_per_min;
const minutes_per_day = std.time.s_per_day / std.time.s_per_min;

pub const FakeKindle = struct {
    /// How a book in the scenario's own folder is named in the device's list
    /// (`World.Device.catalog`): this, then its file's name.
    pub const run_book = "$RUN/";

    alloc: std.mem.Allocator,
    props: std.ArrayList(Prop) = .empty,
    /// Every "service prop value" set, in order.
    sets: std.ArrayList([]const u8) = .empty,
    /// Every other program noface asked to run, by name.
    ran: std.ArrayList([]const u8) = .empty,
    /// A property that stops answering once it's been set once, as cmd can while it
    /// takes the radio down: reads time out, though the set went through.
    busy_after_set: ?[]const u8 = null,
    busy: bool = false,
    /// How soon Wi-Fi connects once the radio is turned back on, and when it was, on the
    /// test clock: null while it hasn't been since the start.
    connects: world.Connects = .at_once,
    connect_lag_us: u64 = world.connect_lag_us,
    radio_on_us: ?u64 = null,
    /// The annotation database's answers for the book opened, as "id|start|end" lines
    /// (annotation_db.read_lines): none unless a test gives some.
    highlights: []const u8 = "",
    bookmarks: []const u8 = "",
    /// The notes database locked: every read of it fails, as sqlite3 does then.
    notes_unreadable: bool = false,
    /// No notes database at all, as on a Kindle never signed in: a read says so.
    notes_absent: bool = false,
    /// The database's answer to the question of a book's places as it opens
    /// (kindle/reading_place.zig): "<dataset>|<position>|<time ms>|<device>" lines.
    places: []const u8 = "",
    /// Writes to the annotation database: noted, as they're only queued for Amazon.
    writes: u32 = 0,
    /// The `archive` job stopped, as it is after dpmd restarted (kindle/archive.zig);
    /// and whether noface started it.
    archive_stopped: bool = false,
    archive_started: bool = false,
    /// The `dpmd` job stopped, which archive runs on; and upstart refusing to start
    /// archive.
    dpmd_stopped: bool = false,
    archive_start_refused: bool = false,
    /// How long it takes to answer as it's asked to sync.
    sync_answers_us: u64 = 0,
    /// What its services say in its system log after a sync is asked for, and when, on the
    /// test clock, the first was: null till then.
    said: []const world.SyncHealthStart.Said = &.{},
    sync_asked_us: ?u64 = null,
    /// What its catalog lists some time after that.
    listed_later: ?world.CatalogStart.Later = null,
    /// How many of them are written in its log, which is at `log_path`.
    said_count: u32 = 0,
    log_path: [:0]const u8 = "",
    /// How a restart of its sync services goes, and what noface asked of them.
    services: world.SyncServicesStart = .{},
    restarts: u32 = 0,
    whole_restarts: u32 = 0,
    /// Tmd and todo stopped; and when tmd was last started by noface, on the test clock,
    /// null for not since the start.
    tmd_stopped: bool = false,
    todo_stopped: bool = false,
    tmd_started_us: ?u64 = null,
    /// Its services being restarted, from the first of them asked for to the last; and
    /// whether a book was asked of the store meanwhile, which may lose it.
    mid_restart: bool = false,
    download_mid_restart: bool = false,
    /// Books asked of the store to download (kindle/store.zig `download`).
    downloads_asked: u32 = 0,
    asked_unconnected: u32 = 0,
    /// Books asked of the store to mark read (kindle/store.zig `mark_read`).
    marks_read_asked: u32 = 0,
    /// Every command asked of it, a line each, its arguments as given, the scenario's
    /// folder written `$RUN` (it differs every run): what calls.txt compares.
    transcript: std.ArrayList(u8) = .empty,
    /// The scenario's folder, as it appears in arguments: written `$RUN` in `calls`.
    run_dir: []const u8 = "",
    /// The web its fetches reach.
    web: world.Web = .{},
    /// The test clock as it started (`os.unix_time`), which `date` counts on from.
    started_unix: u64 = 0,
    /// More was asked than `calls_bytes_max` holds: the scenario fails, rather than
    /// compare a transcript cut short.
    calls_overflow: bool = false,

    /// A Kindle awake, on Wi-Fi, Bluetooth off, not in airplane mode.
    pub fn init(alloc: std.mem.Allocator) error{OutOfMemory}!FakeKindle {
        var k = FakeKindle{ .alloc = alloc };
        // What the status bar reads, as status.zig's own table says a healthy Kindle answers
        for (status.readings) |r| {
            var buf: [96]u8 = undefined;
            const key = r.key(&buf);
            if (key.len > 0) try k.put(key, r.healthy);
        }
        // And what's asked on its own, elsewhere
        const others = [_][2][]const u8{
            .{ "com.lab126.powerd state", "active" },
            .{ "com.lab126.volumd useUsbForNetwork", "0" },
            // Never under way: a sync asked for shows as such until the panel gives up
            .{ "com.lab126.quickactions getSyncState", "0" },
        };
        for (others) |d| try k.put(d[0], d[1]);
        // Each key once: a later put of the same key replaces it
        assert(k.props.items.len >= others.len);
        assert(k.props.items.len <= status.readings.len + others.len);
        assert(k.sets.items.len == 0); // Nothing set yet
        return k;
    }

    pub fn put(k: *FakeKindle, key: []const u8, value: []const u8) error{OutOfMemory}!void {
        assert(key.len > 0);
        assert(std.mem.indexOfScalar(u8, key, ' ') != null); // "service prop"
        for (k.props.items) |*p| {
            if (std.mem.eql(u8, p.key, key)) {
                p.value = try k.alloc.dupe(u8, value);
                return;
            }
        }
        try k.props.append(k.alloc, .{
            .key = try k.alloc.dupe(u8, key),
            .value = try k.alloc.dupe(u8, value),
        });
    }

    pub fn get(k: *const FakeKindle, key: []const u8) []const u8 {
        assert(key.len > 0);
        assert(std.mem.indexOfScalar(u8, key, ' ') != null); // "service prop"
        for (k.props.items) |p| {
            if (std.mem.eql(u8, p.key, key)) return p.value;
        }
        return "";
    }

    /// Whether anything set matched "service prop value" exactly.
    pub fn was_set(k: *const FakeKindle, call: []const u8) bool {
        assert(call.len > 0);
        assert(std.mem.count(u8, call, " ") >= 2); // "service prop value"
        for (k.sets.items) |s| {
            if (std.mem.eql(u8, s, call)) return true;
        }
        return false;
    }

    pub fn did_run(k: *const FakeKindle, program: []const u8) bool {
        assert(program.len > 0);
        assert(std.mem.indexOfScalar(u8, program, '/') == null); // By name, as `ran` keeps them
        for (k.ran.items) |r| {
            if (std.mem.eql(u8, r, program)) return true;
        }
        return false;
    }

    /// Starts in airplane mode.
    pub fn start_in_airplane_mode(k: *FakeKindle) error{OutOfMemory}!void {
        try k.put(radio_key, "0");
        assert(k.radio_off());
    }

    /// Starts with Bluetooth on.
    pub fn start_with_bluetooth(k: *FakeKindle) error{OutOfMemory}!void {
        try k.put(bluetooth_key, "1");
        assert(std.mem.eql(u8, k.get(bluetooth_key), "1"));
    }

    /// The radio stops answering once it's switched, as cmd can while it goes down.
    pub fn radio_slow(k: *FakeKindle) void {
        k.busy_after_set = radio_key;
        assert(!k.busy);
    }

    /// Whether Wi-Fi has joined its network, the radio on: as `connects` says, since the
    /// radio was turned back on; on since the start, joined all along.
    // Assertions: it reads the test clock against what the scenario's world set.
    fn joined(k: *const FakeKindle) bool {
        const on_us = k.radio_on_us orelse return k.connects != .never;
        return switch (k.connects) {
            .at_once => true,
            .after_a_while => os.now_us() >= on_us + k.connect_lag_us,
            .never => false,
        };
    }

    /// Whether noface asked for the radio off.
    pub fn radio_asked_off(k: *const FakeKindle) bool {
        return k.was_set(radio_key ++ " 0");
    }

    /// Whether the radio is off now.
    pub fn radio_off(k: *const FakeKindle) bool {
        return std.mem.eql(u8, k.get(radio_key), "0");
    }

    /// Whether noface holds the Kindle awake now.
    pub fn held_awake(k: *const FakeKindle) bool {
        return std.mem.eql(u8, k.get(awake_key), "1");
    }

    /// Starts as the scenario's world says: its radio, Bluetooth, sync job, its book
    /// list written into `run_dir`, and the database's places and notes; `run_dir`
    /// written `$RUN` in the transcript.
    pub fn start(
        k: *FakeKindle,
        device: *const world.Device,
        web: world.Web,
        run_dir: []const u8,
    ) world.StartError!void {
        assert(k.sets.items.len == 0); // Nothing asked of it yet
        assert(!k.busy);
        if (device.radio.off) try k.start_in_airplane_mode();
        if (device.bluetooth.on) try k.start_with_bluetooth();
        if (device.radio.slow) k.radio_slow();
        k.connects = device.radio.connects;
        k.connect_lag_us = device.radio.lag_us;
        if (device.radio.online) try k.put(wifi_state_key, wifi_state_connected);
        k.places = device.reading_place.places;
        k.archive_stopped = device.cloud_sync.stopped;
        k.dpmd_stopped = device.cloud_sync.base_stopped;
        k.archive_start_refused = device.cloud_sync.start_refused;
        k.sync_answers_us = device.cloud_sync.answers_us;
        // Upstart stops archive with dpmd, and only a stopped job's start is refused here
        assert(k.archive_stopped or !(k.dpmd_stopped or k.archive_start_refused));
        k.said = device.sync_health.said;
        k.services = device.sync_services;
        k.todo_stopped = device.sync_services.asker_stopped;
        k.listed_later = device.catalog.later;
        k.highlights = device.notes.highlights;
        k.bookmarks = device.notes.bookmarks;
        k.notes_unreadable = device.notes.unreadable;
        k.notes_absent = device.notes.absent;
        k.run_dir = run_dir;
        k.log_path = try std.fmt.allocPrintSentinel(k.alloc, "{s}/messages", .{run_dir}, 0);
        k.web = web;
        k.started_unix = os.unix_time();
        try k.write_list(device.catalog.books, run_dir);
    }

    /// The device's `books` as the export writes them for the library: library.tsv in
    /// `run_dir`, a line each in the columns kindle/catalog.zig reads.
    fn write_list(
        k: *const FakeKindle,
        books: []const catalog.Entry,
        run_dir: []const u8,
    ) world.StartError!void {
        assert(run_dir.len > 0);
        var rows: std.ArrayList(u8) = .empty;
        for (books) |*b| try list_row(k.alloc, &rows, b, run_dir);
        if (rows.items.len == 0) try rows.append(k.alloc, '\n'); // None: the folder's alone
        assert(rows.items.len > 0); // Never an empty file, which isn't written
        const name = own_paths.data.library;
        var path_buffer: [file.path_bytes_max]u8 = undefined;
        // A folder too deep to name the list in is one it can't be written to
        const path = path_in(&path_buffer, run_dir, name) catch return error.CantWrite;
        if (!file.write_small(path, rows.items)) return error.CantWrite;
    }

    /// Every command asked of it, or null once more was asked than a transcript holds.
    pub fn calls(k: *const FakeKindle) ?[]const u8 {
        assert(k.transcript.items.len <= calls_bytes_max);
        if (k.calls_overflow) return null;
        return k.transcript.items;
    }

    /// What it saw noface do, its `sets` its own, kept while it lives.
    pub fn seen(k: *const FakeKindle) world.Seen {
        assert(k.sets.items.len <= k.sets.capacity);
        return .{
            .radio = .{ .asked_off = k.radio_asked_off(), .off_at_end = k.radio_off() },
            .cloud_sync = .{ .restarted = k.archive_started },
            .sync_services = .{
                .restarts = k.restarts,
                .whole_restarts = k.whole_restarts,
                .download_meanwhile = k.download_mid_restart,
                .all_run = !(k.tmd_stopped or k.todo_stopped or k.archive_stopped),
            },
            .store = .{
                .downloads_asked = k.downloads_asked,
                .asked_unconnected = k.asked_unconnected,
                .marks_read_asked = k.marks_read_asked,
            },
            .writes = k.writes,
            .sets = k.sets.items,
        };
    }

    /// Whether a sync was asked for, among `sets` kept of a run.
    pub fn sync_asked_in(sets: []const []const u8) bool {
        for (sets) |set| {
            if (std.mem.eql(u8, set, sync_call)) return true;
        }
        return false;
    }

    /// What noface asked of Wi-Fi and of the sync, in order, among `sets`: the radio
    /// off (airplane mode on) or on again, and a sync.
    pub const WifiStep = enum { radio_off, radio_on, sync };

    pub fn wifi_steps_in(alloc: std.mem.Allocator, sets: []const []const u8) ![]const WifiStep {
        const asked = [_]struct { []const u8, WifiStep }{
            .{ radio_key ++ " 0", .radio_off },
            .{ radio_key ++ " 1", .radio_on },
            .{ sync_call, .sync },
        };
        assert(asked.len == std.enums.values(WifiStep).len); // Each step, by its call
        var steps: std.ArrayList(WifiStep) = .empty;
        for (sets) |set| {
            for (asked) |call| {
                if (std.mem.eql(u8, set, call[0])) try steps.append(alloc, call[1]);
            }
        }
        assert(steps.items.len <= sets.len); // One a set at most
        return steps.items;
    }

    /// The values light `level` (brightness, warmth) was set to, in order, among `sets`.
    pub fn light_levels_set(
        alloc: std.mem.Allocator,
        sets: []const []const u8,
        level: []const u8,
    ) ![]const u32 {
        assert(level.len > 0);
        var values: std.ArrayList(u32) = .empty;
        for (sets) |set| {
            var words = std.mem.tokenizeScalar(u8, set, ' ');
            const service = words.next() orelse continue;
            if (!std.mem.eql(u8, service, lights_service)) continue;
            if (!std.mem.eql(u8, words.next() orelse continue, level)) continue;
            try values.append(alloc, try std.fmt.parseInt(u32, words.next().?, 10));
        }
        assert(values.items.len <= sets.len); // One a set at most
        return values.items;
    }

    /// Routes every program noface starts to this Kindle, until `release`.
    pub fn install(k: *FakeKindle) void {
        assert(process.fake == null); // One pretend Kindle at a time
        process.fake = .{
            .ctx = k,
            .answer = answer,
            .read = read_file,
            .file = device_file,
            .list = list_dir,
            .spawned = spawned,
        };
        assert(process.fake.?.ctx == @as(*anyopaque, k));
    }

    pub fn release(_: *FakeKindle) void {
        assert(process.fake != null); // Released once, after install
        process.fake = null;
    }

    /// The most a scenario's transcript holds, all its runs together.
    pub const calls_bytes_max: u32 = 4 << 20;

    /// Adds `argv` to the transcript as a line, the scenario's folder written `$RUN`.
    fn record(k: *FakeKindle, argv: []const []const u8) void {
        assert(argv.len > 0);
        const before = k.transcript.items.len;
        for (argv, 0..) |argument, i| {
            if (i > 0) k.record_bytes(" ");
            var rest = argument;
            // Bounded: each pass takes at least the folder's length, or ends
            for (0..argument.len + 1) |_| {
                const at = if (k.run_dir.len > 0) std.mem.indexOf(u8, rest, k.run_dir) else null;
                const found = at orelse break;
                k.record_line_bytes(rest[0..found]);
                k.record_bytes("$RUN");
                rest = rest[found + k.run_dir.len ..];
            }
            k.record_line_bytes(rest);
        }
        k.record_bytes("\n");
        assert(k.calls_overflow or k.transcript.items.len > before);
    }

    /// `bytes` kept on the one line: a line break in them (a script's) written as a
    /// backslash and an n, so no command reads as two, nor as a section's heading.
    fn record_line_bytes(k: *FakeKindle, bytes: []const u8) void {
        const before = k.transcript.items.len;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        k.record_bytes(lines.first());
        while (lines.next()) |line| {
            k.record_bytes("\\n");
            k.record_bytes(line);
        }
        // Each byte kept, a line break as two: never fewer than were given
        assert(k.calls_overflow or k.transcript.items.len >= before + bytes.len);
        const kept = k.transcript.items[before..];
        if (!k.calls_overflow) assert(std.mem.indexOfScalar(u8, kept, '\n') == null);
    }

    fn record_bytes(k: *FakeKindle, bytes: []const u8) void {
        assert(k.transcript.items.len <= calls_bytes_max);
        if (k.calls_overflow) return;
        if (k.transcript.items.len + bytes.len > calls_bytes_max) {
            k.calls_overflow = true;
            return;
        }
        k.transcript.appendSlice(k.alloc, bytes) catch {
            k.calls_overflow = true;
        };
        assert(k.calls_overflow or k.transcript.items.len <= calls_bytes_max);
    }

    // Assertions: it answers whatever command noface runs, and each answer checks its own
    fn answer(ctx: *anyopaque, argv: []const []const u8, out: []u8) ?u32 {
        const k: *FakeKindle = @ptrCast(@alignCast(ctx));
        if (argv.len == 0) return null;
        if (kept_in_transcript(argv)) k.record(argv);
        const program = std.fs.path.basename(argv[0]);
        var args = argv[1..];
        if (args.len > 0 and std.mem.eql(u8, args[0], "-s")) args = args[1..];
        if (std.mem.eql(u8, program, "lipc-get-prop") and args.len >= 2) {
            return k.answer_get(args, out) orelse return null;
        }
        if (std.mem.eql(u8, program, "lipc-set-prop") and args.len >= 3) {
            return k.answer_set(args) orelse return null;
        }
        if (std.mem.eql(u8, program, "date")) {
            var printed: [date_bytes]u8 = undefined;
            return answer_copy(k.date_now(&printed), out);
        }
        if (std.mem.eql(u8, program, "initctl") and args.len == 2) return k.answer_job(args, out);
        if (std.mem.eql(u8, program, "lipc-probe") and args.len == 1) {
            // A service there lists its properties; the archive's, while it runs
            const listed = std.mem.eql(u8, args[0], "com.lab126.archive") and !k.archive_stopped;
            if (!listed) return 0; // Not there: nothing printed
            if (k.restarts > 0 and k.services.restart == .unanswered) return 0;
            return answer_copy("\tw\tStr\thandleToDoItem\n", out);
        }
        if (std.mem.eql(u8, program, launcher) and args.len == 1) {
            if (std.mem.eql(u8, args[0], "export")) k.export_list() catch return null;
        }
        if (std.mem.eql(u8, program, "sh") and args.len == 2) {
            if (k.answer_notes(args[1], out)) |n| return n;
            if (answer_places(k, args[1], out)) |n| return n;
            if (is_write(args[1])) k.writes += 1;
            if (std.mem.indexOf(u8, args[1], download_action) != null) {
                k.downloads_asked += 1;
                if (k.radio_off() or !k.joined()) k.asked_unconnected += 1;
                if (k.mid_restart) k.download_mid_restart = true;
            }
            const marks = std.mem.indexOf(u8, args[1], mark_action) != null;
            const read_it = std.mem.indexOf(u8, args[1], marked_read) != null;
            if (marks and read_it) k.marks_read_asked += 1;
        }
        k.ran.append(k.alloc, k.alloc.dupe(u8, program) catch return null) catch return null;
        return 0;
    }

    /// `noface-launch export`: the list written out afresh, once its catalog lists other
    /// books than it started with.
    fn export_list(k: *FakeKindle) world.StartError!void {
        const later = k.listed_later orelse return;
        assert(k.run_dir.len > 0); // Started, its first list written
        const asked_us = k.sync_asked_us orelse return;
        if (os.now_us() < asked_us + later.after_sync_us) return;
        k.listed_later = null;
        try k.write_list(later.books, k.run_dir);
        assert(k.listed_later == null);
    }

    /// `initctl status|start|restart <job>`, as upstart answers: every job running but those
    /// stopped; a start starts one stopped, unless it's archive's and refused; and a restart
    /// of one running goes as the scenario says.
    fn answer_job(k: *FakeKindle, args: []const []const u8, out: []u8) ?u32 {
        assert(args.len == 2);
        const asked = std.meta.stringToEnum(enum { status, start, restart }, args[0]).?;
        const tmd = std.mem.eql(u8, args[1], "tmd");
        const archive = std.mem.eql(u8, args[1], "archive");
        const stopped = k.stopped_job(args[1]);
        switch (asked) {
            .status => {},
            .start => {
                const s = stopped orelse return 0;
                if (!s.*) return 0; // "Job is already running", on stderr
                if (archive and k.archive_start_refused) return 0; // "Job failed to start"
                s.* = false;
                if (archive) k.archive_started = true;
                if (tmd) k.tmd_started_us = os.now_us();
            },
            .restart => {
                if (tmd) k.restarts += 1; // The first of them
                if (archive) k.whole_restarts += 1;
                k.mid_restart = !archive; // And the last
                const s = stopped orelse return 0;
                if (s.*) return 0; // "Unknown instance", on stderr
                switch (k.services.restart) {
                    .works, .unanswered => if (tmd) {
                        k.tmd_started_us = os.now_us();
                    },
                    .refused => return 0,
                    .unfinished => return null,
                    .left_stopped => {
                        s.* = true;
                        return 0; // "Job failed to start"
                    },
                }
            },
        }
        const is_stopped = if (stopped) |s| s.* else false;
        const state = if (is_stopped) "stop/waiting" else "start/running, process 1";
        var line_buffer: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buffer, "{s} {s}\n", .{ args[1], state }) catch
            return null;
        assert(line.len > args[1].len);
        return answer_copy(line, out);
    }

    /// Whether `job` is stopped, to read or change; null for one that always runs.
    fn stopped_job(k: *FakeKindle, job: []const u8) ?*bool {
        assert(job.len > 0);
        const jobs = [_]struct { []const u8, *bool }{
            .{ "tmd", &k.tmd_stopped },
            .{ "todo", &k.todo_stopped },
            .{ "archive", &k.archive_stopped },
            .{ "dpmd", &k.dpmd_stopped },
        };
        for (jobs) |j| {
            if (std.mem.eql(u8, job, j[0])) return j[1];
        }
        return null;
    }

    /// `lipc-get-prop service prop`: its value, or null for one never set, as lipc fails.
    fn answer_get(k: *FakeKindle, args: []const []const u8, out: []u8) ?u32 {
        assert(args.len >= 2);
        var key_buf: [128]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s} {s}", .{ args[0], args[1] }) catch return null;
        assert(key.len == args[0].len + 1 + args[1].len); // "service prop"
        if (k.busy) {
            if (k.busy_after_set) |b| {
                if (std.mem.eql(u8, b, key)) {
                    k.busy = false; // Answers again next time
                    return null;
                }
            }
        }
        // The radio down, nothing is connected, whatever wifid said before, as on a Kindle
        if (std.mem.eql(u8, key, wifi_state_key) and k.radio_off()) {
            return answer_copy(wifi_state_radio_off, out);
        }
        if (std.mem.eql(u8, key, wifi_state_key) and !k.joined()) {
            return answer_copy(wifi_state_connecting, out);
        }
        const value = k.get(key);
        if (value.len == 0) return null; // An unknown property: lipc fails
        return answer_copy(value, out);
    }

    /// `lipc-set-prop service prop value`: kept, and noted as set.
    fn answer_set(k: *FakeKindle, args: []const []const u8) ?u32 {
        assert(args.len >= 3);
        var key_buf: [128]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s} {s}", .{ args[0], args[1] }) catch return null;
        assert(key.len == args[0].len + 1 + args[1].len); // "service prop"
        k.put(key, args[2]) catch return null;
        if (std.mem.eql(u8, key, radio_key) and std.mem.eql(u8, args[2], "1")) {
            k.radio_on_us = os.now_us();
        }
        if (k.busy_after_set) |b| {
            if (std.mem.eql(u8, b, key)) k.busy = true;
        }
        const call = std.fmt.allocPrint(k.alloc, "{s} {s}", .{ key, args[2] }) catch return null;
        const sets_before = k.sets.items.len;
        k.sets.append(k.alloc, call) catch return null;
        if (std.mem.eql(u8, call, sync_call)) {
            k.sync_asked_us = k.sync_asked_us orelse os.now_us();
            if (k.sync_answers_us > 0) os.fake_us.? += k.sync_answers_us;
            k.mid_restart = false; // Asked only once one is over
        }
        assert(k.sets.items.len == sets_before + 1);
        return 0;
    }

    /// A read of the annotation database: the notes of the dataset it asks for. Null
    /// for any other command.
    fn answer_notes(k: *const FakeKindle, command: []const u8, out: []u8) ?u32 {
        assert(out.len > 0); // Room for an answer, as every command's
        if (std.mem.indexOf(u8, command, "sqlite3") == null) return null;
        if (std.mem.indexOf(u8, command, "select ") == null) return null; // A write
        // No database: the read says so, as its shell does finding none
        const says_none = "echo " ++ annotation_db.none_mark;
        if (k.notes_absent and std.mem.indexOf(u8, command, says_none) != null) {
            return answer_parts(&.{annotation_db.none_mark ++ "\n"}, out);
        }
        inline for (.{ notes_model.Kind.highlight, notes_model.Kind.bookmark }) |kind| {
            const dataset = comptime annotations.dataset(kind);
            const needle = std.fmt.comptimePrint("dataset={d} ", .{dataset});
            if (std.mem.indexOf(u8, command, needle) != null) {
                const lines = switch (kind) {
                    .highlight => k.highlights,
                    .bookmark => k.bookmarks,
                };
                // Locked: sqlite3 fails, and the mark after its success never comes
                if (k.notes_unreadable) return 0;
                // Whole lines, as the database prints them
                if (lines.len > 0) assert(lines[lines.len - 1] == '\n');
                const page = if (lines.len == 0) "" else rows_asked(lines, command);
                // Then the end mark, when the command asks for one, as the shell says it
                const mark = annotation_db.end_mark ++ "\n";
                const said = "echo " ++ annotation_db.end_mark;
                const asks = std.mem.indexOf(u8, command, said) != null;
                return answer_parts(&.{ page, if (asks) mark else "" }, out);
            }
        }
        return null;
    }

    /// The question of a book's places: the places given, then the end mark the
    /// command asks for. Null for any other command.
    fn answer_places(k: *const FakeKindle, command: []const u8, out: []u8) ?u32 {
        if (std.mem.indexOf(u8, command, "sqlite3") == null) return null;
        if (std.mem.indexOf(u8, command, "dataset in (4, 9)") == null) return null;
        if (k.places.len > 0) assert(k.places[k.places.len - 1] == '\n'); // Whole lines
        const said = "echo " ++ annotation_db.end_mark;
        const asks = std.mem.indexOf(u8, command, said) != null;
        const mark = annotation_db.end_mark ++ "\n";
        const n = answer_parts(&.{ k.places, if (asks) mark else "" }, out);
        assert(n <= out.len);
        return n;
    }

    /// Whether the transcript keeps a command: what changes the Kindle (a setting set,
    /// a job started or stopped, a store action, a database written, noface started),
    /// and every read of the annotation database, which the Kindle's own reader shares:
    /// read too often, its saves fail with "database is locked". Not what only reads
    /// the Kindle's state (a property, the time, a job's status, a service listed),
    /// which a run asks over and over as it waits.
    fn kept_in_transcript(argv: []const []const u8) bool {
        assert(argv.len > 0);
        const program = std.fs.path.basename(argv[0]);
        const reads = [_][]const u8{ "lipc-get-prop", "date", "lipc-probe" };
        for (reads) |r| {
            if (std.mem.eql(u8, program, r)) return false;
        }
        if (std.mem.eql(u8, program, "initctl") and argv.len > 1) {
            return !std.mem.eql(u8, argv[1], "status");
        }
        if (std.mem.eql(u8, program, "sh") and argv.len > 2) {
            assert(argv[2].len > 0); // A shell is given something to run
            return true;
        }
        return true;
    }

    /// A program noface would have started: kept in the transcript, as noface's asking
    /// for it is; a fetch ends at once from the scenario's web, an address with no page
    /// as curl's HTTP error (22, kindle/downloads.zig `failure_of`).
    fn spawned(ctx: *anyopaque, argv: []const []const u8) ?u32 {
        const k: *FakeKindle = @ptrCast(@alignCast(ctx));
        assert(argv.len > 0);
        k.record_bytes("spawn ");
        k.record(argv);
        return k.web.ran(argv, curl_http_error);
    }

    /// A command that writes to the annotation database, from the SQL file.
    fn is_write(command: []const u8) bool {
        assert(command.len > 0);
        return std.mem.indexOf(u8, command, "sqlite3 -bail") != null;
    }

    /// The rows of `lines` a command's "annotation_id > '<id>' ... limit N" asks for,
    /// as sqlite gives them: all of them when it asks for none in particular.
    fn rows_asked(lines: []const u8, command: []const u8) []const u8 {
        assert(lines.len > 0);
        const limit = number_after(command, " limit ") orelse return lines;
        assert(limit > 0); // A page holds a row at least
        // The rows past the id the page starts after, as sqlite orders ids: `lines` in
        // that order, as the database answers them
        const opening = "annotation_id > '";
        const at = (std.mem.indexOf(u8, command, opening) orelse return lines) + opening.len;
        const after = command[at .. at + (std.mem.indexOfScalar(u8, command[at..], '\'') orelse 0)];
        var first: ?usize = null; // usize: an index into `lines`, as `for` counts them
        var line_start: usize = 0; // usize: as `first`
        var taken: u64 = 0;
        // A row a line, each passed once
        for (lines, 0..) |c, i| {
            if (c != '\n') continue;
            const line = lines[line_start..i];
            const id = line[0 .. std.mem.indexOfScalar(u8, line, '|') orelse line.len];
            if (first == null and std.mem.lessThan(u8, after, id)) first = line_start;
            if (first != null) taken += 1;
            line_start = i + 1;
            if (taken == limit) return lines[first.? .. i + 1];
        }
        return lines[first orelse lines.len ..];
    }

    fn number_after(text: []const u8, word: []const u8) ?u64 {
        assert(word.len > 0);
        assert(std.mem.endsWith(u8, word, " ")); // The number right after its word
        const at = std.mem.indexOf(u8, text, word) orelse return null;
        const rest = text[at + word.len ..];
        var end: u32 = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
    }

    /// The power supplies a Kindle lists: its battery, and its USB port.
    const supplies_dir = "/sys/class/power_supply";
    const supplies = [_][]const u8{ "battery", "usb" };

    fn list_dir(_: *anyopaque, dir: []const u8) []const []const u8 {
        assert(dir.len > 0);
        assert(dir[0] == '/'); // sysfs.zig asks for no relative folder
        if (!std.mem.eql(u8, dir, supplies_dir)) return &.{};
        return &supplies;
    }

    /// The Kindle's file at `path` as a scenario has it: its system log alone, in the
    /// scenario's folder, with what its services have said since a sync was asked for,
    /// each written as it falls due.
    fn device_file(ctx: *anyopaque, path: []const u8) ?[:0]const u8 {
        const k: *FakeKindle = @ptrCast(@alignCast(ctx));
        assert(path.len > 0);
        if (!std.mem.eql(u8, path, paths.system_log)) return null;
        const asked_us = k.sync_asked_us orelse return null;
        assert(k.said_count <= k.said.len);
        for (k.said[k.said_count..]) |said| {
            if (os.now_us() < asked_us + said.after_sync_us) break; // In order
            if (said.log_afresh) _ = linux.unlink(k.log_path); // Ignored: none is as fresh
            file.append_file(k.log_path, said.lines);
            // Written as they were said, by the test clock, not as they're read
            const ago_us = os.now_us() - asked_us - said.after_sync_us;
            const said_s = os.unix_time() - ago_us / std.time.us_per_s;
            test_paths.date_file(k.log_path, said_s) catch return null;
            k.said_count += 1;
        }
        return k.log_path;
    }

    /// The kernel's account of how long the Kindle has been up, and tmd, whichever process
    /// it's asked about as: as long as the scenario says, or since noface restarted it.
    fn read_proc(k: *const FakeKindle, path: []const u8, out: []u8) ?u32 {
        assert(std.mem.startsWith(u8, path, "/proc/"));
        const at_start_s = k.services.running_s; // The Kindle up as long as tmd
        const up_s = at_start_s + os.now_us() / std.time.us_per_s;
        var line: [128]u8 = undefined;
        if (std.mem.eql(u8, path, "/proc/uptime")) {
            const uptime = std.fmt.bufPrint(&line, "{d}.00 0.00\n", .{up_s}) catch return null;
            return answer_copy(uptime, out);
        }
        if (!std.mem.endsWith(u8, path, "/stat")) return null;
        if (k.tmd_stopped) return null; // No such process
        const started_us = k.tmd_started_us;
        const started_s = if (started_us) |us| at_start_s + us / std.time.us_per_s else 0;
        const before = "812 (tmd) S 1 812 812 0 -1 0 0 0 0 0 0 0 0 0 20 0 9 0 ";
        const stat = std.fmt.bufPrint(&line, before ++ "{d} 0 0\n", .{started_s * 100}) catch
            return null;
        assert(started_s <= up_s);
        return answer_copy(stat, out);
    }

    /// A power supply's file as a Kindle's reads: the battery at powerd's level, and the
    /// USB port online as powerd's usbState says, as the two agree on a Kindle; or the
    /// kernel's own (`read_proc`).
    fn read_file(ctx: *anyopaque, path: []const u8, out: []u8) ?u32 {
        const k: *FakeKindle = @ptrCast(@alignCast(ctx));
        assert(path.len > 0);
        assert(path[0] == '/'); // sysfs.zig reads no relative path
        if (std.mem.startsWith(u8, path, "/proc/")) return k.read_proc(path, out);
        const name = std.fs.path.basename(path);
        const supply = std.fs.path.basename(std.fs.path.dirname(path) orelse return null);
        if (!std.mem.startsWith(u8, path, supplies_dir)) return null;
        const battery = std.mem.eql(u8, supply, "battery");
        const kind = if (battery) "Battery" else "USB";
        if (std.mem.eql(u8, name, "type")) return answer_copy(kind, out);
        if (battery and std.mem.eql(u8, name, "capacity")) {
            return answer_copy(k.get("com.lab126.powerd battLevel"), out);
        }
        if (!battery and std.mem.eql(u8, name, "online")) {
            const usb = k.get("com.lab126.powerd usbState");
            return answer_copy(if (std.mem.eql(u8, usb, "0")) "0" else "1", out);
        }
        return null;
    }

    /// Copies an answer into `out`, cut short when it doesn't fit, as a pipe would be.
    /// Copies `parts` one after another into `out`, cut short when they don't fit, as a
    /// pipe would be.
    fn answer_parts(parts: []const []const u8, out: []u8) u32 {
        assert(parts.len > 0);
        var n: u32 = 0;
        for (parts) |part| {
            const room = @min(part.len, out.len - n);
            @memcpy(out[n..][0..room], part[0..room]);
            n += @intCast(room);
        }
        assert(n <= out.len);
        return n;
    }

    /// What `date` prints now, into `printed`: `date_start` as the scenario started, on
    /// by each whole minute the test clock has run since, so every run prints the same
    /// at each step.
    fn date_now(k: *const FakeKindle, printed: *[date_bytes]u8) []const u8 {
        const now = os.unix_time();
        assert(now >= k.started_unix); // Started first, on a test clock that goes on
        const ran_minutes = (now - k.started_unix) / std.time.s_per_min;
        const minutes = (date_start_minute + ran_minutes) % minutes_per_day;
        const hour: u8 = @intCast(minutes / minutes_per_hour);
        const minute: u8 = @intCast(minutes % minutes_per_hour);
        const decimal = 10;
        printed[0..date_start.len].* = .{
            '0' + hour / decimal,
            '0' + hour % decimal,
            ':',
            '0' + minute / decimal,
            '0' + minute % decimal,
        };
        @memcpy(printed[date_start.len..], date_after_clock);
        assert(hour < minutes_per_day / minutes_per_hour);
        return printed;
    }

    fn answer_copy(value: []const u8, out: []u8) u32 {
        assert(value.len > 0); // An empty answer is a failure, said with null
        const n = @min(value.len, out.len);
        @memcpy(out[0..n], value[0..n]);
        assert(n <= out.len);
        return @intCast(n);
    }
};

/// Book `b` as a line of the export's list (src/kindle/catalog_export.zig): its file,
/// title, author, percent, last opened, the Kindle's read mark, cover, when added,
/// where it is (here 0, in the cloud 1, coming down 2), its ids, whether it was copied
/// on, and Amazon's latest place, its position and time in ms (empty for none).
fn list_row(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList(u8),
    b: *const catalog.Entry,
    run_dir: []const u8,
) error{OutOfMemory}!void {
    assert(b.percent <= 100);
    assert(run_dir.len > 0);
    // A book in the scenario's own folder, whose name differs every run, is given as
    // `run_book` and its name: written where it is
    const in_run = std.mem.startsWith(u8, b.path, FakeKindle.run_book);
    if (in_run) try rows.appendSlice(alloc, run_dir);
    const path = if (in_run) b.path[FakeKindle.run_book.len - 1 ..] else b.path;
    const read_mark: u32 = if (b.finished) 2 else 0;
    const where: u32 = switch (b.availability) {
        .local => 0,
        .cloud => 1,
        .downloading => 2,
    };
    try rows.print(alloc, "{s}\t{s}\t{s}\t{d}\t{d}\t{d}\t{s}\t{d}\t{d}\t{s}\t{s}\t{s}\t{d}\t", .{
        path,                       b.title, b.author,
        b.percent,                  b.last,  read_mark,
        b.thumbnail orelse "",      b.added, where,
        b.key,                      b.kind,  b.guid,
        @intFromBool(b.sideloaded),
    });
    if (b.outside) |o| {
        try rows.print(alloc, "{d}\t{d}", .{ o.short, o.last * std.time.ms_per_s });
    } else {
        try rows.append(alloc, '\t');
    }
    try rows.append(alloc, '\n');
    assert(rows.items[rows.items.len - 1] == '\n');
}

test "the fake Kindle answers and remembers lipc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var k = try FakeKindle.init(arena.allocator());
    var out: [32]u8 = undefined;
    const get_argv = [_][]const u8{ "/usr/bin/lipc-get-prop", "com.lab126.cmd", "wirelessEnable" };
    const n = FakeKindle.answer(&k, &get_argv, &out).?;
    try std.testing.expectEqualStrings("1", out[0..n]);
    const set_argv = [_][]const u8{
        "/usr/bin/lipc-set-prop",
        "com.lab126.cmd",
        "wirelessEnable",
        "0",
    };
    _ = FakeKindle.answer(&k, &set_argv, &out);
    try std.testing.expect(k.was_set("com.lab126.cmd wirelessEnable 0"));
    try std.testing.expectEqualStrings("0", k.get("com.lab126.cmd wirelessEnable"));
    _ = FakeKindle.answer(&k, &.{ paths.launcher, "export" }, &out);
    try std.testing.expect(k.did_run("noface-launch"));
}

test "the fake Kindle's date starts at its fixed time and moves on a minute a minute" {
    defer os.fake_us = null;
    os.fake_us = std.time.s_per_hour * std.time.us_per_s;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var k = try FakeKindle.init(arena.allocator());
    k.started_unix = os.unix_time(); // As `start` sets it
    var out: [date_bytes]u8 = undefined;
    const date = [_][]const u8{"/bin/date"};
    const n = FakeKindle.answer(&k, &date, &out).?;
    try std.testing.expectEqualStrings("12:00 - 01 Jan 2026 +0000", out[0..n]);
    // The same minute till a whole one has run, then the next
    os.fake_us.? += (std.time.s_per_min - 1) * std.time.us_per_s;
    try std.testing.expectEqual(n, FakeKindle.answer(&k, &date, &out).?);
    try std.testing.expectEqualStrings("12:00", out[0..date_start.len]);
    os.fake_us.? += std.time.us_per_s;
    try std.testing.expectEqual(n, FakeKindle.answer(&k, &date, &out).?);
    try std.testing.expectEqualStrings("12:01", out[0..date_start.len]);
    os.fake_us.? += std.time.s_per_hour * std.time.us_per_s;
    try std.testing.expectEqual(n, FakeKindle.answer(&k, &date, &out).?);
    try std.testing.expectEqualStrings("13:01", out[0..date_start.len]);
}

test "the fake Kindle answers the annotation database's reads with the notes given" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var k = try FakeKindle.init(arena.allocator());
    k.highlights = "kindle.highlight-101|101|104\n";
    var out: [64]u8 = undefined;
    const read = "sqlite3 db \"select a from server_view where dataset=1 and b\"";
    const n = FakeKindle.answer(&k, &.{ "/bin/sh", "-c", read }, &out).?;
    try std.testing.expectEqualStrings(k.highlights, out[0..n]);
    const bookmarks = "sqlite3 db \"select a from server_view where dataset=2 and b\"";
    try std.testing.expectEqual(0, FakeKindle.answer(&k, &.{ "/bin/sh", "-c", bookmarks }, &out));
    const write = "sqlite3 -bail db < /tmp/noface-annotation.sql";
    _ = FakeKindle.answer(&k, &.{ "/bin/sh", "-c", write }, &out);
    try std.testing.expect(k.did_run("sh")); // A write is only noted
}

test "a book's notes are read a page at a time, however many there are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var k = try FakeKindle.init(alloc);
    // Two full pages and a few over: more than one page's room ever held
    const count = 2 * annotation_db.page_rows + 3;
    var lines: std.ArrayList(u8) = .empty;
    for (0..count) |i| try lines.print(alloc, "kindle.h-{d:0>8}|{d}|{d}\n", .{ i, i, i + 1 });
    k.highlights = lines.items;
    k.install();
    defer k.release();
    const notes = (try annotation_db.read_notes(alloc, "B000TEST01", .highlight)).?;
    try std.testing.expectEqual(@as(usize, count), notes.len);
    try std.testing.expectEqual(@as(u32, count - 1), notes[count - 1].start); // The last
    // None is none, read whole: never taken for unreadable
    const bookmarks = (try annotation_db.read_notes(alloc, "B000TEST01", .bookmark)).?;
    try std.testing.expectEqual(@as(usize, 0), bookmarks.len);
    // Locked, the database gives no whole answer: unreadable, never none
    k.notes_unreadable = true;
    try std.testing.expect(try annotation_db.read_notes(alloc, "B000TEST01", .highlight) == null);
}

/// A restart of `what` in `k` looked at every `every_us` till it's over: how it ended.
fn restarted(k: *FakeKindle, what: sync_repair.What, every_us: u64) !sync_repair.Ended {
    k.install();
    defer k.release();
    var restart: sync_services.Restart = .{};
    try std.testing.expect(restart.begin(what));
    const looks_max = 1000; // Far past every step's time
    return for (0..looks_max) |_| {
        os.fake_us.? += every_us;
        if (restart.look()) |ended| break ended;
    } else error.NeverOver;
}

test "a restart of the sync services goes through them all and ends, however it's looked at" {
    defer os.fake_us = null;
    os.fake_us = std.time.s_per_hour * std.time.us_per_s;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { world.SyncServicesStart, sync_repair.Ended };
    const cases = [_]Case{
        .{ .{}, .restarted },
        .{ .{ .asker_stopped = true }, .restarted },
        .{ .{ .restart = .refused }, .incomplete },
        .{ .{ .restart = .unfinished }, .incomplete },
        .{ .{ .restart = .unanswered }, .incomplete },
        .{ .{ .restart = .left_stopped }, .incomplete },
    };
    // As often as the loop looks, and as after a lock that outlasts every step's time
    for ([_]u64{ sync_services.look_us, std.time.us_per_hour }) |every_us| {
        for (cases) |case| {
            var k = try FakeKindle.init(arena.allocator());
            k.services = case[0];
            k.todo_stopped = case[0].asker_stopped;
            try std.testing.expectEqual(case[1], try restarted(&k, .all, every_us));
            try std.testing.expectEqual(@as(u32, 1), k.restarts);
            try std.testing.expect(k.seen().sync_services.all_run);
        }
    }
    // Without dpmd archive is left as it is, the others restarted
    var k = try FakeKindle.init(arena.allocator());
    k.dpmd_stopped = true;
    k.archive_stopped = true;
    try std.testing.expectEqual(.incomplete, try restarted(&k, .all, sync_services.look_us));
    try std.testing.expect(k.archive_stopped);
    try std.testing.expect(k.tmd_started_us != null);
}

test "with the downloads alone, tmd is restarted, todo only started if it had stopped" {
    defer os.fake_us = null;
    os.fake_us = std.time.s_per_hour * std.time.us_per_s;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |asker_stopped| {
        var k = try FakeKindle.init(arena.allocator());
        k.todo_stopped = asker_stopped;
        k.archive_stopped = true; // Never looked at
        try std.testing.expectEqual(.restarted, try restarted(&k, .downloads, 1));
        const seen = k.seen().sync_services;
        try std.testing.expectEqual(@as(u32, 1), seen.restarts);
        try std.testing.expectEqual(@as(u32, 0), seen.whole_restarts);
        try std.testing.expect(!k.todo_stopped);
        try std.testing.expect(k.archive_stopped);
    }
}
