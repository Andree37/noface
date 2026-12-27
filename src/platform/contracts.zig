//! What a device family declares (`Parts`, in src/<family>/family.zig), and what each
//! part's module must have, one contract per part: each a function of the module,
//! giving the type every declaration must have (`conforms`), and any rule its types
//! must keep beyond that (`invariants`). A family-only feature's are named beside its
//! stand-in in src/platform.zig `feature_of`. A part is given a contract only once its
//! shape doesn't depend on the one family there is.
const std = @import("std");
const assert = std.debug.assert;
const conforms = @import("conforms.zig").conforms;
const book_model = @import("../model/book.zig");
const catalog = @import("../model/catalog.zig");
const place = @import("../model/place.zig");
const epd = @import("../epd/screen.zig");
const input = @import("../input/input.zig");
const inputs = @import("../sys/inputs.zig");
const linux = @import("../sys/calls.zig");
const memory = @import("../base/memory.zig");
const gray = @import("../base/gray.zig");
const offers = @import("../model/offers.zig");
const notes = @import("../model/notes.zig");
const highlights = @import("../model/highlights.zig");
const own_paths = @import("../sys/paths.zig");
const quick = @import("../model/quick.zig");
const power = @import("../model/power.zig");
const wifi_pause = @import("../model/wifi_pause.zig");
const sync_health = @import("../model/sync_health.zig");
const sync_repair = @import("../model/sync_repair.zig");
const NotePath = @import("../sys/wifi_note.zig").NotePath;
const report = @import("../sys/report.zig");
const fetched = @import("../model/fetched.zig");

/// What a device family provides, as its src/<family>/family.zig declares it: every
/// part a module, each conforming to its contract below. No field has a default, so a
/// family writes every line.
pub const Parts = struct {
    panel: type,
    events: type,
    books: type,
    storage: type,
    system_fonts: type,
    status: type,
    power: type,
    lights: type,
    launch: type,
    diagnosis: type,
    downloads: type,
    features: Features,
};

/// A family's own features, each its module or a written `null` for a family without
/// it: one field per `offers.Feature` tag, in its order.
pub const Features = struct {
    reading_place: ?type,
    notes: ?type,
    catalog: ?type,
    store: ?type,
    cloud_sync: ?type,
    sync_health: ?type,
    sync_services: ?type,
    radio: ?type,
    bluetooth: ?type,
    warmth_schedule: ?type,
    home: ?type,
    start_at_boot: ?type,
};

comptime {
    // The features declared are exactly those the screens can be offered, in order
    const info = @typeInfo(Features).@"struct";
    const tags = std.enums.values(offers.Feature);
    assert(info.field_names.len == tags.len);
    for (info.field_names, info.field_types, tags) |name, field_type, tag| {
        assert(std.mem.eql(u8, name, @tagName(tag)));
        assert(field_type == ?type);
    }
}

/// A family's own book formats, covers and pictures, as tuples of modules
/// src/formats.zig walks: each member conforms to `Format`, `Cover` or `Picture`
/// (`books_invariants`). A family with none of one kind writes an empty tuple.
pub fn Books(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const natives = @TypeOf(M.natives);
        pub const covers = @TypeOf(M.covers);
        pub const pictures = @TypeOf(M.pictures);
    };
}

/// Every member of a family's book tables keeps its own contract.
pub fn books_invariants(comptime M: type) void {
    comptime {
        assert(@typeInfo(@TypeOf(M.natives)) == .@"struct");
        assert(@typeInfo(@TypeOf(M.covers)) == .@"struct");
        assert(@typeInfo(@TypeOf(M.pictures)) == .@"struct");
        for (M.natives) |F| conforms(F, Format(F));
        for (M.covers) |C| conforms(C, Cover(C));
        for (M.pictures) |P| conforms(P, Picture(P));
    }
}

/// Where noface and the reader's things are on the device: the app's folder, which an
/// update replaces whole; the data folder, which none touches; the books, and the
/// device's own folders among them that the walk for books passes over, by how their
/// names end; the program and its launcher; and the device's own files the self-test
/// looks for.
pub fn Storage(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const app_dir = [:0]const u8;
        pub const data_dir = [:0]const u8;
        pub const documents = [:0]const u8;
        pub const skipped_folders = []const []const u8;
        pub const reader = [:0]const u8;
        pub const launcher = [:0]const u8;
        pub const checked_files = []const own_paths.Checked;
    };
}

/// Every place is absolute; the data folder is outside the app's, so an update keeps
/// it; the program and its launcher are inside it, so an update brings them.
pub fn storage_invariants(comptime M: type) void {
    comptime {
        for ([_][:0]const u8{ M.app_dir, M.data_dir, M.documents, M.reader, M.launcher }) |p| {
            assert(std.fs.path.isAbsolutePosix(p));
        }
        for (M.skipped_folders) |suffix| {
            assert(suffix.len > 0);
            assert(std.mem.indexOfScalar(u8, suffix, '/') == null); // A name's end
        }
        for (M.checked_files) |checked| {
            assert(checked.what.len > 0);
            assert(std.fs.path.isAbsolutePosix(checked.path));
        }
        const inside = M.app_dir ++ "/";
        assert(!std.mem.eql(u8, M.data_dir, M.app_dir));
        assert(!std.mem.startsWith(u8, M.data_dir, inside));
        assert(std.mem.startsWith(u8, M.reader, inside));
        assert(std.mem.startsWith(u8, M.launcher, inside));
    }
}

/// The device's own typefaces: each one's four files (regular, bold, italic and bold
/// italic), in the order model/device.zig `typeface_names` names them; the one a book is
/// set in before the reader chooses, and the interface's; a typeface for characters
/// they haven't got, and the folder of the reader's own, where the device has them.
pub fn SystemFonts(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const faces = []const [4][:0]const u8;
        pub const book_face = u32;
        pub const ui_face = u32;
        pub const fallback = ?[:0]const u8;
        pub const own_dir = ?[:0]const u8;
    };
}

/// A file for each typeface a model of the family names (`typefaces`), every one
/// absolute; the book's typeface among them, and the interface's the first, which the
/// settings always offer (model/settings.zig `Families`).
pub fn system_fonts_invariants(comptime M: type, comptime typefaces: []const []const u8) void {
    comptime {
        assert(M.faces.len == typefaces.len);
        assert(M.book_face < M.faces.len);
        assert(M.ui_face == 0);
        for (M.faces) |files| {
            for (files) |path| assert(std.fs.path.isAbsolutePosix(path));
        }
        if (M.fallback) |path| assert(std.fs.path.isAbsolutePosix(path));
        if (M.own_dir) |path| assert(std.fs.path.isAbsolutePosix(path));
    }
}

/// What the status bar and quick panel show, as the device's own software says it:
/// `read` gives every value at once, one that can't be read kept as `previous` had it;
/// `read_offset` the offset from UTC alone at a moment, without running a program, the
/// rest as `previous` had it, for a screen that shows only the clock, each minute;
/// `network_name` the Wi-Fi network's name into the buffer, empty when not connected;
/// `wifi_connected` null when it can't be asked. `answer_us` is as long as a reading
/// waits for its answer, which is what a setting is given to take.
pub fn Status(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const read = fn (quick.Quick) quick.Quick;
        /// The same reading, begun now and looked at later, never waited for: null
        /// from `ended` while the device may still answer.
        pub const Reading = type;
        pub const begin = fn (*M.Reading, quick.Quick) void;
        pub const ended = fn (*M.Reading) ?quick.Quick;
        pub const read_offset = fn (quick.Quick, u64) quick.Quick;
        pub const network_name = fn ([]u8) []const u8;
        pub const wifi_connected = fn () ?bool;
        pub const answer_us = u64;
    };
}

/// A reading is waited for, however briefly.
pub fn status_invariants(comptime M: type) void {
    comptime assert(M.answer_us > 0);
}

/// Whether the device is awake, keeping it so, and letting it sleep. `state` asks now,
/// null when it can't say; `awake_argv` is the command that asks, whose answer
/// `state_of` reads, so the launcher's watchdog asks without waiting the same way;
/// `hold_awake` keeps the device from sleeping while noface moves on by itself, and
/// lets it again. `sleep` is called by the lock screen (screens/lock.zig) once its last
/// drawing is sent: a device whose own software suspends it does nothing; one that
/// noface suspends waits for its panel's refresh first (its panel's `wait_idle`), and
/// returns once it wakes, its events then saying `.unlock`. `wake` asks the device to
/// wake as a press of its power key would, for the device tests (tools/e2e.zig).
pub fn Power(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const state = fn () ?power.PowerState;
        pub const hold_awake = fn (bool) void;
        pub const sleep = fn () void;
        pub const wake = fn () void;
        pub const awake_argv = [*:null]const ?[*:0]const u8;
        pub const state_of = fn ([]const u8) ?power.PowerState;
    };
}

/// The command that asks names its program by its path, as every program noface starts
/// is named; and no answer is never read as awake, nor as locked.
pub fn power_invariants(comptime M: type) void {
    comptime {
        const program = M.awake_argv[0].?; // A command names its program
        assert(std.fs.path.isAbsolutePosix(std.mem.span(program)));
        assert(M.state_of("") == null);
    }
}

/// The device's lights: the front light's level, and its warmth's, `scheduled` when
/// the warmth schedule is on, which a device may keep a level of its own for. A model
/// with no warmth (model/device.zig `light_levels`) never has it set.
pub fn Lights(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const set_brightness = fn (u32) void;
        pub const set_warmth = fn (u32, bool) void;
    };
}

/// Nothing beyond their types.
pub fn lights_invariants(comptime M: type) void {
    comptime assert(@typeInfo(M) == .@"struct");
}

/// How the launcher (src/launch.zig) starts noface on the device: `start_wait_ms` after
/// the device's own launcher asks, once that has drawn its screen; `before_start`,
/// what the device stops first so it doesn't compete for the screen, and readies (its
/// own ways to open noface, kept current); and `notice`, a
/// few short lines shown over the device's own screen by the device's own means, as
/// noface may not be able to drive that screen: the launcher's word that noface can't
/// run here. And `with_rights`, first: the device's own launcher may run noface's
/// without the rights noface needs (the screen's, the touch panel's), which it gets the
/// device's way (`Rights`).
pub fn Launch(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const start_wait_ms = u32;
        pub const before_start = fn () void;
        pub const notice = fn ([]const [:0]const u8) void;
        pub const with_rights = fn () Rights;
    };
}

/// What `Launch.with_rights` found: the launcher has the rights noface needs already,
/// and goes on; a copy of it run with them took over (started noface, or said why it
/// couldn't), so this one ends; or none could be had, which it said where the
/// device's launcher shows what it prints, so this one ends having failed.
pub const Rights = enum { here, handed_over, refused };

/// Nothing beyond their types.
pub fn launch_invariants(comptime M: type) void {
    comptime assert(@typeInfo(M) == .@"struct");
}

/// How the device fetches a file from the web and unpacks a zip, for a download noface
/// runs in the background (src/dict_download.zig): `tools`, shell text defining two
/// functions its script calls, `fetch <file> <address>`, which writes what's at the
/// address into the file and fails on any error, and `unpack <zip> <folder>`, which
/// unpacks the zip into the folder; `fetch_s_max` the longest one fetch may take; and
/// `failure_of`, what a script that fetched and failed with an exit code came to, read
/// from its tool's own codes (a script's last `test -s`, on nothing fetched, gives 1).
pub fn Downloads(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const tools = []const u8;
        pub const fetch_s_max = u32;
        pub const failure_of = fn (u32) fetched.Failure;
    };
}

/// The three functions defined, each on lines of its own, and a fetch given time.
pub fn downloads_invariants(comptime M: type) void {
    comptime {
        assert(std.mem.startsWith(u8, M.tools, "fetch() {"));
        assert(std.mem.indexOf(u8, M.tools, "\nfetch_most() {") != null);
        assert(std.mem.indexOf(u8, M.tools, "\nunpack() {") != null);
        assert(std.mem.endsWith(u8, M.tools, "\n"));
        assert(M.fetch_s_max > 0);
    }
}

/// What `noface doctor` (src/doctor.zig) says of the device beside what every device
/// has, each written into the report: `identify`, which model and software it is,
/// after noface's version; `answers`, whether its own services answer, after the
/// battery.
pub fn Diagnosis(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const identify = fn (*report.Report) void;
        pub const answers = fn (*report.Report) void;
    };
}

/// Nothing beyond their types.
pub fn diagnosis_invariants(comptime M: type) void {
    comptime assert(@typeInfo(M) == .@"struct");
}

/// The device's own screens, paused while noface runs and always put back after: by
/// the launcher, however noface ends, and by its panic handler. `name` is the quick
/// panel's way back to them (model/offers.zig `home_name`); `pause` takes the screen
/// and the touch panel from them; `restore` puts them back, drawn whole and the panel
/// flashed by the function given, and does nothing unless they're paused, nor again
/// while it runs; `paused` whether they are.
pub fn Home(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const name = []const u8;
        pub const pause = fn () void;
        pub const restore = fn (*const fn () void) void;
        pub const paused = fn () bool;
    };
}

/// Its name is one plain word or two the panel puts under its tile.
pub fn home_invariants(comptime M: type) void {
    comptime assert(std.mem.indexOfAny(u8, M.name, "\n{}") == null);
}

/// Opening noface as the device starts, by a startup file noface ships and the device's
/// own startup runs (`noface-launch autostart`): `installed` whether the device's copy
/// is the one shipped; `install` puts it there, true once it is; `keep_current` puts
/// the shipped one back where the device's is another version's, saying so in the log.
/// `boot_wait_ms` is how long into a boot noface waits for the device's home to finish
/// drawing before it opens over it: longer than a launched start's (`Launch`
/// `start_wait_ms`), as the device has more to draw first (checked in src/platform.zig).
pub fn StartAtBoot(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const boot_wait_ms = u32;
        pub const installed = fn () bool;
        pub const install = fn () bool;
        pub const keep_current = fn () void;
    };
}

/// Nothing beyond their types.
pub fn start_at_boot_invariants(comptime M: type) void {
    comptime assert(@typeInfo(M) == .@"struct");
}

/// A book's reading place as the device keeps it. `Book` is the family's own name for a
/// book, copied as it opens; an empty struct for a device that names none. Places are in
/// noface's own numbering, but for `position` and `end`, which turn a place and the
/// book's end into the device's own, as `keep` takes it and the library reads it.
pub fn ReadingPlace(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    comptime assert(@typeInfo(M.Book) == .@"struct");
    return struct {
        pub const look = fn (*const catalog.Entry, []const book_model.Paragraph) M.Found;
        pub const position = fn ([]const book_model.Paragraph, book_model.Pos) ?u32;
        pub const keep = fn (*const M.Book, u32, u64) bool;
        pub const start_over = fn (*const catalog.Entry, u64) bool;
        pub const end = fn ([]const book_model.Paragraph) ?u32;
    };
}

/// What a reading place's `Found` holds: the place's answer, and the book as named.
pub fn reading_place_invariants(comptime M: type) void {
    comptime {
        if (@FieldType(M.Found, "answer") != place.Answer) {
            @compileError(@typeName(M) ++ ".Found.answer isn't a place.Answer");
        }
        if (@FieldType(M.Found, "book") != ?M.Book) {
            @compileError(@typeName(M) ++ ".Found.book isn't an optional Book");
        }
        assert(@typeInfo(M.Book) == .@"struct");
    }
}

/// Highlights and bookmarks as the device keeps them, and sends on. `Book` is the
/// family's own name for a book, copied as it opens; `name` gives it for a book whose
/// notes the device keeps, and null for one whose notes noface keeps in its own file
/// (screens/reader/note_store.zig). `read` gives a book's notes of one kind into the
/// caller's allocator, which owns the slice and its ids; `Unavailable` is no whole
/// answer, never taken for none. `put` replaces a note with the same id; `remove` is
/// true once it's gone, there or not. The device's own sync sends what was written.
/// Every note made here is named `<kind's prefix><number>` (model/highlights.zig
/// `free_id`), in noface's own file too.
pub fn Notes(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    comptime assert(@typeInfo(M.Book) == .@"struct");
    return struct {
        pub const name = fn (*const catalog.Entry) ?M.Book;
        pub const read = fn (
            std.mem.Allocator,
            *const M.Book,
            notes.Kind,
        ) notes.ReadError![]const highlights.Note;
        pub const put = fn (*const M.Book, notes.Kind, []const u8, notes.Point, notes.Point) bool;
        pub const remove = fn (*const M.Book, notes.Kind, []const u8) bool;
        pub const highlight_prefix = []const u8;
        pub const bookmark_prefix = []const u8;
    };
}

/// Each kind's ids apart from the other's, and each one word of plain characters, as
/// noface's own notes file keeps an id between spaces and a format makes it.
pub fn notes_invariants(comptime M: type) void {
    comptime {
        const prefixes = [_][]const u8{ M.highlight_prefix, M.bookmark_prefix };
        for (prefixes) |prefix| {
            assert(prefix.len > 0);
            assert(std.mem.indexOfAny(u8, prefix, " \n{}") == null);
        }
        assert(!std.mem.startsWith(u8, M.highlight_prefix, M.bookmark_prefix));
        assert(!std.mem.startsWith(u8, M.bookmark_prefix, M.highlight_prefix));
        assert(@typeInfo(M.Book) == .@"struct");
    }
}

/// The device's own list of its books, which the library reads beside the EPUBs it
/// finds (library/builder.zig, given it as a `catalog.Source`): the list file is the one
/// the launcher names (src/launch.zig) and noface is started with, a line of it read
/// into a book by `parse_row`; `refresh` has the app ask for the list written afresh,
/// `export_now` writes it (the launcher, before noface starts); `watched` the device's
/// files whose change says the list is out of date; and `downloaded` whether a book's
/// file being downloaded is whole. `lists_cloud` when `parse_row` may give a book in
/// the cloud, which only a family with a store may (checked in src/platform.zig), the
/// one way such a book is had.
pub fn Catalog(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const lists_cloud = bool;
        pub const refresh = fn () void;
        pub const export_now = fn () void;
        pub const parse_row = catalog.ParseRow;
        pub const watched = []const [:0]const u8;
        pub const downloaded = fn ([:0]const u8) bool;
    };
}

/// Every file named is absolute, never one where noface runs.
pub fn catalog_invariants(comptime M: type) void {
    comptime {
        for (M.watched) |p| assert(std.fs.path.isAbsolutePosix(p));
    }
}

/// The store the device's books are bought from and kept in, by the catalog's names
/// for them: `library_name` what the screens call the reader's books there;
/// `keeps_mark` whether it keeps a book's read mark, else noface keeps it with the
/// book's place; `mark_read` tells it; `download` asks for a book in the cloud, by its
/// key and its kind; `remove_download` takes a book's copy off the device, leaving it in
/// the store.
pub fn Store(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const library_name = []const u8;
        pub const keeps_mark = fn (*const catalog.Entry) bool;
        pub const mark_read = fn (*const catalog.Entry, bool) void;
        pub const download = fn (key: []const u8, kind: []const u8) void;
        pub const remove_download = fn (*const catalog.Entry) void;
    };
}

/// Its name, if any, is one plain phrase the screens put in a sentence.
pub fn store_invariants(comptime M: type) void {
    comptime assert(std.mem.indexOfAny(u8, M.library_name, "\n{}") == null);
}

/// The device's own sync with its maker's service, as its own Sync button asks it:
/// `sync_now` asks for one; `syncing` whether one asked for is still under way, null
/// when it can't be asked.
pub fn CloudSync(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const sync_now = fn () void;
        pub const syncing = fn () ?bool;
    };
}

/// Nothing beyond their types.
pub fn cloud_sync_invariants(comptime M: type) void {
    comptime assert(@typeInfo(M) == .@"struct");
}

/// The device's own account of its downloads and syncs: `look` reads what it has said
/// since the last look, by `Reader`, the App's, into the App's `Health`, as much at a
/// time as never keeps a screen waiting, and says whether there's more. It only reads,
/// and asks nothing of the device's services. `look_us` is how often to look while
/// downloads are watched, and `behind_us` how soon again while there's more to read. The
/// downloads are the store's and the syncs the device's own, so a family with it has
/// both (checked in src/platform.zig).
pub fn SyncHealth(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    comptime assert(@typeInfo(M.Reader) == .@"struct");
    return struct {
        pub const look = fn (*M.Reader, *sync_health.Health) sync_health.Look;
        pub const look_us = u64;
        pub const behind_us = u64;
    };
}

/// Looked at within the time downloads are watched; its reader new as it's declared.
pub fn sync_health_invariants(comptime M: type) void {
    comptime {
        assert(M.behind_us > 0);
        assert(M.behind_us <= M.look_us);
        assert(M.look_us <= wifi_pause.download_watch_us);
        const new: M.Reader = .{};
        assert(@TypeOf(new) == M.Reader);
    }
}

/// The device's services a sync is done by, restarted when they fail it
/// (model/sync_repair.zig). `running_s` is how long its transfer service has been running,
/// in the run its transfers are numbered by (model/sync_health.zig `TransferId`), null when
/// that can't be read. A `Restart`, the App's, restarts them, never keeping the screen loop
/// waiting: its `begin` starts it, of what it's asked to, false when it won't (device
/// tests); its `look`, made every `look_us`, or later, says how it ended, null while under
/// way. Each of its steps has a time of its own, so it ends. It's the account a family
/// gives of its syncs that calls for one, so a family with it has that (checked in
/// src/platform.zig).
pub fn SyncServices(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    comptime assert(@typeInfo(M.Restart) == .@"struct");
    comptime assert(@TypeOf(M.Restart.begin) == fn (*M.Restart, sync_repair.What) bool);
    comptime assert(@TypeOf(M.Restart.look) == fn (*M.Restart) ?sync_repair.Ended);
    return struct {
        pub const running_s = fn (u32) ?u64;
        pub const look_us = u64;
    };
}

/// Looked at far more often than Wi-Fi is kept on for it; its restart new as it's declared.
pub fn sync_services_invariants(comptime M: type) void {
    comptime {
        assert(M.look_us > 0);
        assert(M.look_us < wifi_pause.connect_us_max);
        const new: M.Restart = .{};
        assert(@TypeOf(new) == M.Restart);
    }
}

/// The wireless radio's switch, as the reader's airplane mode: `off` whether it's off,
/// null when the device can't say; `set_off` turns it off or on. `cuts_bluetooth` when
/// turning it off takes Bluetooth with it, so the family has Bluetooth too (checked in
/// src/platform.zig). `ready_ms` is how long into a boot the radio's manager takes to
/// come up, which the launcher waits before putting back a radio noface left off.
pub fn Radio(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const off = fn () ?bool;
        pub const set_off = fn (bool) void;
        pub const cuts_bluetooth = bool;
        pub const ready_ms = u32;
    };
}

/// Nothing beyond their types.
pub fn radio_invariants(comptime M: type) void {
    comptime assert(@typeInfo(M) == .@"struct");
}

/// Bluetooth's switch: `on` whether it's on, null when the device can't say; `set`
/// turns it on or off.
pub fn Bluetooth(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const on = fn () ?bool;
        pub const set = fn (bool) void;
    };
}

/// Nothing beyond their types.
pub fn bluetooth_invariants(comptime M: type) void {
    comptime assert(@typeInfo(M) == .@"struct");
}

/// The front light's warmth following a schedule the device keeps, turned on or off.
/// Offered only on a model with warmth (src/platform.zig).
pub fn WarmthSchedule(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const set = fn (bool) void;
    };
}

/// Nothing beyond their types.
pub fn warmth_schedule_invariants(comptime M: type) void {
    comptime assert(@typeInfo(M) == .@"struct");
}

/// Wi-Fi off while reading (src/wifi_saver.zig), over the family's radio, or its
/// stand-in for a family with none: whose airplane mode is on; the radio off a while
/// into a book; whether noface has it off by its note, and back on; the reader's
/// choice taken as theirs. `check_us` is how long after asking it's looked at again.
pub fn WifiSaver(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const check_us = u64;
        pub const airplane = fn (*const NotePath) wifi_pause.Airplane;
        pub const pause = fn (*const NotePath, bool) wifi_pause.Outcome;
        pub const marked = fn (*const NotePath) bool;
        pub const restore = fn (*const NotePath) void;
        pub const forget = fn (*const NotePath) void;
    };
}

/// An ask is looked at again, however soon.
pub fn wifi_saver_invariants(comptime M: type) void {
    comptime assert(M.check_us > 0);
}

/// A panel driver: whether the framebuffer's driver is it (by the name it gives); how
/// the framebuffer `fd` is put in the form noface draws before its size and depth are
/// read (`prepare`: a byte a pixel, held upright, its depth and rotation set where the
/// driver keeps others, false when it can't be; the family's home puts the device's
/// own back), and how a refresh is sent to it and waited for, each by a marker counted from its
/// `marker_first`, and the markers of updates done that it keeps for whoever reads them
/// collected: whether it keeps them now (`keeps_done`, never waiting), and a collect of
/// up to `done_kept_max` (`collect`, how many, or an error, never taken for none). Every
/// Linux e-ink driver takes an update of an area and waits on it; which waveform does
/// each refresh is its own.
pub fn Panel(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    comptime assert(M.marker_first > 0); // A marker the driver keeps for none is never sent
    return struct {
        pub const marker_first = u32;
        pub const accepts = fn ([]const u8) bool;
        pub const prepare = fn (i32) bool;
        pub const send = fn (i32, epd.Area, epd.Refresh, u32) bool;
        pub const wait = fn (i32, u32) epd.Waited;
        pub const wait_idle = fn (i32) void;
        pub const done_kept_max = u32;
        pub const CollectError = type;
        pub const keeps_done = fn (i32) bool;
        pub const collect = fn (i32) M.CollectError!u32;
    };
}

/// A device's own event sources, besides touches: its lock and wake, a charger, a
/// computer, its page-turn keys if it has them, and what it's owed while noface waits.
/// `Sources` is their state, owned by the input by value, which may hold devices its
/// `open` finds itself besides the touch panel and power button found; `slots` the poll
/// slots `poll_fds` fills; the verbs run at the input's two points each turn, before the
/// wait and after it (input/input.zig), where `after_wait` says what the device did:
/// `.lock`, `.unlock`, `.page_key`, `.charger` or `.computer`, as many as one read
/// brought, in order (`input.Told`).
pub fn Events(comptime M: type) type {
    comptime assert(@typeInfo(M.Sources) == .@"struct");
    comptime assert(@typeInfo(M.OpenError) == .error_set);
    return struct {
        pub const slots = u32;
        pub const lock_repaints = input.LockRepaints;
        pub const find_inputs = fn () inputs.Found;
        pub const touch_path = fn (*inputs.InputPath, inputs.Found) [:0]const u8;
        pub const open = fn (inputs.Found) M.OpenError!M.Sources;
        pub const scripted = fn () M.Sources;
        pub const release = fn (*M.Sources) void;
        pub const poll_fds = fn (*const M.Sources, input.Moment, []linux.pollfd) void;
        pub const locked_wait_ms = fn (*const M.Sources) i32;
        pub const before_wait = fn (*M.Sources, input.Moment) void;
        pub const after_wait = fn (*M.Sources, input.Moment) input.Told;
        pub const news_waiting = fn (*const M.Sources) bool;
    };
}

/// What an event source's numbers must keep: a poll slot at least, and repaints, if
/// any, apart in time.
pub fn events_invariants(comptime M: type) void {
    comptime {
        assert(M.slots >= 1);
        if (M.lock_repaints.count > 0) assert(M.lock_repaints.gap_us > 0);
    }
}

/// A book format: whether a file's first bytes are its, and the book read from them,
/// with its own errors. `scratch` is a bump region a format may read parts through.
pub fn Format(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    comptime assert(@typeInfo(M.ParseError) == .error_set);
    return struct {
        pub const sniff = fn ([]const u8) bool;
        pub const parse = fn (
            std.mem.Allocator,
            *memory.Region,
            []const u8,
        ) M.ParseError!book_model.Book;
    };
}

/// Where a book's own cover is: a picture inside the book's bytes, never a copy.
pub fn Cover(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const cover = fn ([]const u8) ?[]const u8;
    };
}

/// A picture decoder besides noface's own: whether it takes a picture, and the picture
/// decoded at exactly the size asked, in an allocator that frees all at once.
pub fn Picture(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const is_mine = fn ([]const u8) bool;
        pub const decode_at = fn (std.mem.Allocator, []const u8, u32, u32) ?gray.Gray;
    };
}
