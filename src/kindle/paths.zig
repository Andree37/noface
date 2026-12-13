//! Every place on the Kindle noface reads or writes, in one list, for the app and its
//! launcher alike: the family's storage (platform/contracts.zig `Storage`), and the
//! Kindle's own places besides. The two files that start the launcher, KPM's launch.sh
//! and the startup file, name it too; a test below checks they agree.
//!
//! The app sits in `app_dir`, which an update replaces whole. What the reader keeps
//! (settings, places, stats, notes, dictionaries) sits in `data_dir`, which no update
//! touches. Scratch files go in /tmp, which is in RAM and empty after a reboot.
const std = @import("std");
const assert = std.debug.assert;
const own_paths = @import("../sys/paths.zig");

/// The app: the program, its launcher and helpers. Replaced whole by an update.
pub const app_dir: [:0]const u8 = "/mnt/us/noface";
/// What the reader keeps. The app is told this folder when started (src/launch.zig).
pub const data_dir: [:0]const u8 = "/mnt/us/noface-data";
/// The Kindle's books, and EPUBs copied over USB.
pub const documents: [:0]const u8 = "/mnt/us/documents";
/// The Kindle's own folders beside its books, passed over by the walk for books: each
/// book's sidecar, "<book>.sdr", where the stock reader keeps its notes and places.
pub const skipped_folders: []const []const u8 = &.{".sdr"};
/// Typefaces the reader adds.
pub const own_fonts: [:0]const u8 = "/mnt/us/fonts";

/// The app itself.
pub const reader: [:0]const u8 = app_dir ++ "/noface";
/// Starts the app, puts the Kindle's own screens back after it, starts it at boot and
/// writes the book list for the library (src/launch.zig).
pub const launcher: [:0]const u8 = app_dir ++ "/noface-launch";
/// Decodes a JPEG XR picture with the Kindle's own library.
pub const jxr_helper = app_dir ++ "/jxr2pgm";
/// The startup file shipped with the app, copied into /etc when autostart is on.
pub const autostart_conf = app_dir ++ "/noface-autostart.conf";

/// The Kindle's own files noface needs besides its fonts, which the self-test looks for.
pub const checked_files: []const own_paths.Checked = &.{
    .{ .what = "picture helper (jxr2pgm)", .path = jxr_helper },
};

/// The zone its C library reads when `TZ` names none (sys/zone.zig): a link to the one
/// chosen in the Kindle's settings, or missing, which is UTC.
pub const zone_file: [:0]const u8 = "/etc/localtime";

/// The Kindle's own typefaces, which noface sets its text in.
pub const kindle_fonts: [:0]const u8 = "/usr/java/lib/fonts";
/// The Kindle's Chinese typeface: a serif, as the reading fonts mostly are.
pub const fallback_font: [:0]const u8 = kindle_fonts ++ "/STSongMedium.ttf";
/// Amazon's catalog of books, and the copy read so Amazon's own is never held open.
pub const catalog = "/var/local/cc.db";
pub const catalog_copy = "/tmp/kf-cc.db";
/// The stock library's own record of each book, which says which were copied onto the
/// Kindle rather than bought or sent (`SIDELOAD`); and where the export copies it.
pub const assets = "/var/local/ksdk.asset.db";
pub const assets_copy = "/tmp/kf-assets.db";
/// Amazon's notes and reading places: a folder per account, each with its database
/// (src/kindle/annotation_db.zig); and where the export copies the current one.
pub const annotations_dir = "/mnt/us/system/ksdk/.annotations";
pub const annotations_name = "ksdk_annotation_v1.db";
pub const annotations_copy = "/tmp/kf-notes.db";

/// Scratch: the SQL handed to sqlite3, and a picture handed to jxr2pgm.
pub const annotation_sql = "/tmp/noface-annotation.sql";
pub const jxr_input = "/tmp/noface-picture.jxr";

test "KPM's launch.sh and the startup file start the launcher named here" {
    const starters = [_][]const u8{ @embedFile("launch_sh"), @embedFile("autostart_conf") };
    for (starters) |starter| {
        if (std.mem.indexOf(u8, starter, launcher) == null) {
            std.debug.print("a starter doesn't name {s}:\n{s}\n", .{ launcher, starter });
            return error.TestExpectedEqual;
        }
    }
}

test "KPM's launch.sh gives the launcher no argument, which it takes as launched" {
    // No argument is the way in of the device's own launcher (src/launch.zig `mode_of`)
    const launch_sh: []const u8 = @embedFile("launch_sh");
    const exec_line = "exec " ++ launcher ++ "\n";
    try std.testing.expect(std.mem.endsWith(u8, launch_sh, exec_line));
}
