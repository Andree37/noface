//! A fake device's part of a scenario's world (scenarios/harness.zig `World`): how its
//! own software starts, and what it saw noface do, each keyed by the family-only
//! feature it belongs to (model/offers.zig `Feature`), not by a family. A fake reads
//! the fields of the features its family declares, in its own device's words, and
//! leaves the rest; so a scenario of a feature runs on every family that has it.
/// How the device starts.
pub const Device = struct {
    radio: RadioStart = .{},
    bluetooth: BluetoothStart = .{},
    catalog: CatalogStart = .{},
    cloud_sync: CloudSyncStart = .{},
    reading_place: ReadingPlaceStart = .{},
    notes: NotesStart = .{},
};

/// Its radio: off, as in airplane mode, and whether it goes unanswered for a while
/// once switched, as a radio going down can.
pub const RadioStart = struct { off: bool = false, slow: bool = false };

/// Bluetooth on.
pub const BluetoothStart = struct { on: bool = false };

/// The device's own books, as its catalog lists them for the library (lines of the
/// library's list file, kindle/catalog.zig's columns): such as books in the cloud.
/// None by default.
pub const CatalogStart = struct { rows: []const u8 = "" };

/// The job that lists new books stopped, as after the device restarted it, so a sync
/// must start it again first.
pub const CloudSyncStart = struct { stopped: bool = false };

/// The device's own places for the first book, as its database answers as the book
/// opens: "<dataset>|<position>|<time ms>|<device>" lines (kindle/reading_place.zig).
/// Only a book the device names is asked about.
pub const ReadingPlaceStart = struct { places: []const u8 = "" };

/// The device's own notes for the book opened, as its database answers: "id|start|end"
/// lines of each kind (kindle/annotation_db.zig); and whether its database is locked,
/// every read of it failing.
pub const NotesStart = struct {
    highlights: []const u8 = "",
    bookmarks: []const u8 = "",
    unreadable: bool = false,
};

/// What the device saw noface do in a run, for the checks.
pub const Seen = struct {
    radio: RadioSeen = .{},
    cloud_sync: CloudSyncSeen = .{},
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

/// Books asked of the store to download.
pub const StoreSeen = struct { downloads_asked: u32 = 0 };
