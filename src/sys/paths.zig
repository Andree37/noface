//! The names noface gives its own things, on any device: the files it keeps in its data
//! folder, the arguments it's started with, and its heartbeat in RAM. Where the data
//! folder and the books are is the device's (its family's storage, src/platform.zig).
const std = @import("std");
const assert = std.debug.assert;

/// What the reader is started with after its own name, by position: what src/main.zig
/// reads and the launcher (supervisor.zig) gives. Its fonts it knows (font_files.zig).
pub const ReaderArg = enum(u8) { library = 1, data = 2 };
/// The reader's whole command line: its own name, then each `ReaderArg`.
pub const reader_args_count = 1 + @typeInfo(ReaderArg).@"enum".field_names.len;

comptime {
    // Positions 1 to N, each once: argv's own after the program's name
    for (std.enums.values(ReaderArg), 1..) |arg, position| assert(@backingInt(arg) == position);
}
/// The names of what noface keeps in the data folder.
pub const data = struct {
    pub const settings = "settings";
    pub const speed = "speed";
    pub const journal = "journal";
    pub const battery = "battery";
    /// There while noface has Wi-Fi off for reading, so it's put back after a crash.
    pub const wifi_paused = "wifi-paused";
    /// The book list, from the device's catalog.
    pub const library = "library.tsv";
    /// What noface prints, and the copy kept from before it last grew too large.
    pub const log = "noface.log";
    pub const log_old = "noface.log.old";
    /// The PIN the hidden books are kept behind (model/hidden_pin.zig): deleting it
    /// resets it.
    pub const hidden_pin = "hidden-pin";
    /// What the launcher prints.
    pub const launch_log = "launch.log";
    /// Boots in a row that started noface without it running a minute.
    pub const boot_attempts = "boot-attempts";
    /// What `noface doctor` found on the first launch of each version, which a device
    /// report attaches (launcher/first_run.zig).
    pub const doctor_report = "doctor.txt";
    /// The version whose first launch found the device can run it, so later launches of
    /// it start at once (launcher/first_run.zig).
    pub const doctor_passed = "doctor-passed";
};

/// The names of what noface carries beside its program, in the device's folder for
/// the app (build.zig packs them there).
pub const app = struct {
    /// Which noface this is, as its package says ("noface 1.2.3 for <model>"): written
    /// by tools/package.zig, read by `noface doctor` and the first launch's check.
    pub const version = "VERSION";
    /// The face PDF text in Chinese, Japanese and Korean is drawn in where its font
    /// isn't embedded (render/stand_in.zig).
    pub const cjk_face = "NotoSansCJKjp-Regular.otf";
    /// The face a font of dingbats is drawn in where it isn't embedded
    /// (render/stand_in.zig).
    pub const symbols_face = "NotoSansSymbols2-Regular.ttf";
};

/// The variable naming a test run's books (`noface-launch e2e`): set only for a run on
/// a test folder, never the reader's own.
pub const test_documents_env: [:0]const u8 = "NOFACE_DOCUMENTS";

/// A file of the device's own that noface needs, which the self-test looks for, by
/// what it is to the reader ("picture helper (jxr2pgm)").
pub const Checked = struct { what: []const u8, path: [:0]const u8 };

/// While this file is there, noface writes nothing into the device's own records and
/// asks no sync of them (sys/dry_run.zig): device tests make it.
pub const dry_run: [:0]const u8 = "/tmp/noface-dry-run";

/// There once the launcher has looked at starting noface this boot: /tmp is in RAM, so
/// it's gone by the next (launcher/boot_guard.zig).
pub const boot_mark: [:0]const u8 = "/tmp/noface-autostart-ran";

/// Where a run of noface keeps what it writes (its data, its log, the boot count) and
/// finds its books: the device's own, from its family's storage, or a test's
/// (`noface-launch e2e <folder>`), so a test run never touches the reader's places,
/// settings or books.
pub const Folders = struct {
    data: []const u8,
    library: []const u8, // The book list noface reads
    documents: ?[]const u8 = null, // The EPUBs, when not the device's own folder
};

/// Refreshed every 30 s while noface's loop runs; the launcher's watchdog reads it.
pub const heartbeat = "/tmp/noface-alive";
