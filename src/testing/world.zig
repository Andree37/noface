//! A fake device's part of a scenario's world (scenarios/harness.zig `World`): how its own
//! software starts, and what it saw noface do, each keyed by the family-only feature it
//! belongs to (model/offers.zig `Feature`). A fake reads the fields of the features its family
//! declares, so a scenario of a feature runs on every family that has it.
const std = @import("std");
const wifi_pause = @import("../model/wifi_pause.zig");
const assert = std.debug.assert;
const catalog = @import("../model/catalog.zig");
const offers = @import("../model/offers.zig");
const file = @import("../sys/file.zig");
const os = @import("../sys/os.zig");
const path_in = @import("../base/path.zig").path_in;
const fetched_model = @import("../model/fetched.zig");

/// Why a fake couldn't start as the world says: no memory for it, or a file of the
/// device's own it writes into the scenario's folder not written.
pub const StartError = error{ OutOfMemory, CantWrite };
comptime {
    @setEvalBranchQuota(10_000);
    for (@typeInfo(Device).@"struct".field_names) |name| {
        assert(std.meta.stringToEnum(offers.Feature, name) != null);
    }
}

/// How the device starts.
pub const Device = struct {
    radio: RadioStart = .{},
    bluetooth: BluetoothStart = .{},
    catalog: CatalogStart = .{},
    cloud_sync: CloudSyncStart = .{},
    sync_health: SyncHealthStart = .{},
    sync_services: SyncServicesStart = .{},
    reading_place: ReadingPlaceStart = .{},
    notes: NotesStart = .{},
};

/// Its radio: off, as in airplane mode, unanswered for a while once switched, or connected,
/// and how soon it connects once turned back on.
pub const RadioStart = struct {
    off: bool = false,
    slow: bool = false,
    online: bool = false,
    connects: Connects = .at_once,
    /// The while it takes to `after_a_while`.
    lag_us: u64 = connect_lag_us,
};

/// How soon Wi-Fi connects once the radio is turned back on: at once, after a while (as
/// a network takes to be found), or never (none in reach).
pub const Connects = enum { at_once, after_a_while, never };

/// The while Wi-Fi takes to connect `after_a_while`, by default: well within what noface gives it.
pub const connect_lag_us: u64 = wifi_pause.connect_us_max / 2;

/// Bluetooth on.
pub const BluetoothStart = struct { on: bool = false };

/// The device's own books, as its catalog lists them for the library: such as books
/// in the cloud. Its fake writes them as its device's list. None by default.
pub const CatalogStart = struct {
    books: []const catalog.Entry = &.{},
    /// What it lists some time after a sync is first asked for, as a book lands:
    /// written the next time noface has the list written out.
    later: ?Later = null,

    pub const Later = struct { after_sync_us: u64, books: []const catalog.Entry };
};

/// The job that lists new books stopped, as after the device restarted it, so a sync
/// must start it again first.
pub const CloudSyncStart = struct {
    stopped: bool = false,
    /// What the job itself runs on is stopped too (`dpmd` on a Kindle).
    base_stopped: bool = false,
    /// The device refuses to start the job.
    start_refused: bool = false,
    /// How long the device takes to answer as it's asked to sync.
    answers_us: u64 = 0,
};

/// What the device's own software says of its downloads and syncs, in its family's words (on
/// a Kindle, lines of its system log, kindle/sync_health.zig), in order.
pub const SyncHealthStart = struct {
    said: []const Said = &.{},

    pub const Said = struct {
        /// How long after a sync is first asked for it's said.
        after_sync_us: u64,
        lines: []const u8,
        /// Its log moved aside just before, and these the first of a fresh one.
        log_afresh: bool = false,
    };
};

/// The device's sync services: how long they've run as the scenario starts, long enough for
/// noface to restart them, one of them found stopped, and how a restart goes.
pub const SyncServicesStart = struct {
    running_s: u64 = 12 * std.time.s_per_day,
    restart: Restart = .works,
    /// The one that asks for the transfers stopped as they're restarted.
    asker_stopped: bool = false,

    /// `unfinished` when the command never ends in its time, `unanswered` when the services
    /// restart but don't answer, waited for the longest, `left_stopped` when none starts again.
    pub const Restart = enum { works, refused, unfinished, unanswered, left_stopped };
};

/// The device's own places for the first book, as its database answers, in its family's
/// format: on a Kindle "<dataset>|<position>|<time ms>|<device>" (kindle/reading_place.zig).
pub const ReadingPlaceStart = struct { places: []const u8 = "" };

/// The device's own notes for the book opened, as its database answers, in its family's
/// format: on a Kindle "id|start|end" lines of each kind (kindle/annotation_db.zig).
pub const NotesStart = struct {
    highlights: []const u8 = "",
    bookmarks: []const u8 = "",
    /// The database locked, every read of it failing.
    unreadable: bool = false,
    /// No notes database at all, as on a device never signed in to an account.
    absent: bool = false,
};

/// What the device saw noface do in a run, for the checks.
pub const Seen = struct {
    radio: RadioSeen = .{},
    cloud_sync: CloudSyncSeen = .{},
    sync_services: SyncServicesSeen = .{},
    store: StoreSeen = .{},
    /// Writes queued for the device's own sync: a place kept outside noface, or a note.
    writes: u32 = 0,
    /// Every setting noface changed on the device, in order, in the device's own words
    /// ("service property value" on a Kindle): the fake's, kept while it lives.
    sets: []const []const u8 = &.{},
};

/// Whether noface asked for the radio off at some point, and whether it was off at the
/// end.
pub const RadioSeen = struct { asked_off: bool = false, off_at_end: bool = false };

/// Whether noface started the job a sync needs, found stopped.
pub const CloudSyncSeen = struct { restarted: bool = false };

/// How often noface asked for the sync services' restart, and for that of all of them; whether
/// all run at the end, and whether a book was asked of the store as they were restarted.
pub const SyncServicesSeen = struct {
    restarts: u32 = 0,
    whole_restarts: u32 = 0,
    all_run: bool = false,
    download_meanwhile: bool = false,
};

/// Books asked of the store to download, how many of them with Wi-Fi not connected, and to
/// mark read.
pub const StoreSeen = struct {
    downloads_asked: u32 = 0,
    asked_unconnected: u32 = 0,
    marks_read_asked: u32 = 0,
};

/// The web a scenario's fetches reach, whichever the family: each address's page, its
/// body as a server sends it. An address not here is a site with no such page.
pub const Web = struct {
    pages: []const Page = &.{},

    pub const Page = struct { address: []const u8, body: []const u8 };

    /// What a script started under the fake comes to at once, by its arguments: a fetch
    /// writes its page or ends with `missing`, a pictures' ends well; null for any other.
    pub fn ran(web: Web, argv: []const []const u8, missing: u32) ?u32 {
        assert(argv.len > 0);
        assert(missing > 0);
        if (argv.len < 4) return null;
        if (std.mem.eql(u8, argv[3], "pictures")) return 0;
        if (!std.mem.eql(u8, argv[3], "fetch")) return null;
        assert(argv.len >= fetch_arguments_min);
        const found = web.page_at(argv[5]) orelse return missing;
        return if (fetched_into(argv[4], found.body)) 0 else missing;
    }

    /// A shell, its flag and its script, the script's name, then its folder and address.
    const fetch_arguments_min = 6;

    fn page_at(web: Web, address: []const u8) ?Page {
        assert(address.len > 0);
        for (web.pages) |p| {
            if (std.mem.eql(u8, p.address, address)) return p;
        }
        return null;
    }
};

/// `body` written as what a fetch into `folder` brought, the folder made first: false
/// when it couldn't be.
fn fetched_into(folder: []const u8, body: []const u8) bool {
    assert(folder.len > 0);
    var folder_buffer: [file.own_path_bytes_max]u8 = undefined;
    if (folder.len >= folder_buffer.len) return false;
    @memcpy(folder_buffer[0..folder.len], folder);
    folder_buffer[folder.len] = 0;
    os.make_folder(folder_buffer[0..folder.len :0]);
    var path_buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = path_in(&path_buffer, folder, fetched_model.fetched_name) catch return false;
    return file.write_small(path, body);
}
