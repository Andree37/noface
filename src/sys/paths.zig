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
    /// The book list, from the Kindle's catalog.
    pub const library = "library.tsv";
    /// What noface prints, and the copy kept from before it last grew too large.
    pub const log = "noface.log";
    pub const log_old = "noface.log.old";
    /// What the launcher prints.
    pub const launch_log = "launch.log";
    /// Boots in a row that started noface without it running a minute.
    pub const boot_attempts = "boot-attempts";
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

/// Refreshed every 30 s while noface's loop runs; the launcher's watchdog reads it.
pub const heartbeat = "/tmp/noface-alive";
