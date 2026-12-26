//! Every place on the Kindle noface reads or writes, in one list, for the app and its
//! launcher alike: the family's storage (platform/contracts.zig `Storage`), and the
//! Kindle's own places besides. The two files that start the launcher, noface.sh (the
//! library's item, and KPM's launch.sh) and the startup file, name it too; a test below
//! checks they agree. The release's zip holds the app's folder, its paths those on the
//! drive (build.zig `family_builds`), and the starter loose, for documents.
//!
//! The app sits in `app_dir`, which an update replaces whole. What the reader keeps
//! (settings, places, stats, notes, dictionaries) sits in `data_dir`, which no update
//! touches. Scratch files go in /tmp, which is in RAM and empty after a reboot.
const std = @import("std");
const assert = std.debug.assert;
const own_paths = @import("../sys/paths.zig");

/// The Kindle's drive, the folder it shows a computer over USB: the release's zip is
/// copied onto it whole, so everything noface brings sits below it.
pub const drive: [:0]const u8 = "/mnt/us";
/// The app: the program, its launcher and helpers. Replaced whole by an update.
pub const app_dir: [:0]const u8 = drive ++ "/noface";
/// What the reader keeps. The app is told this folder when started (src/launch.zig).
pub const data_dir: [:0]const u8 = drive ++ "/noface-data";
/// The Kindle's books, and EPUBs copied over USB.
pub const documents: [:0]const u8 = drive ++ "/documents";
/// The Kindle's own folders beside its books, passed over by the walk for books: each
/// book's sidecar, "<book>.sdr", where the stock reader keeps its notes and places.
pub const skipped_folders: []const []const u8 = &.{".sdr"};
/// Typefaces the reader adds.
pub const own_fonts: [:0]const u8 = drive ++ "/fonts";

/// The app itself.
pub const reader: [:0]const u8 = app_dir ++ "/noface";
/// Starts the app, puts the Kindle's own screens back after it, starts it at boot and
/// writes the book list for the library (src/launch.zig).
pub const launcher: [:0]const u8 = app_dir ++ "/noface-launch";
/// Decodes a JPEG XR picture with the Kindle's own library.
pub const jxr_helper = app_dir ++ "/jxr2pgm";
/// The startup file shipped with the app, copied into /etc when autostart is on.
pub const autostart_conf = app_dir ++ "/noface-autostart.conf";
/// The shell file that opens noface (device/kindle/noface.sh), shipped with the app, which
/// keeps its copies below current on every start (launch_host.zig `before_start`).
pub const starter = app_dir ++ "/noface.sh";
/// What opens noface from the Kindle's library: the starter among the books, which the
/// library lists by the name in its header and runs when tapped. The reader copies it
/// there from the zip the first time.
pub const library_item = documents ++ "/noface.sh";
/// KPM's packages, there where KPM is installed, and noface's among them: the starter
/// again, for `;kpm launch noface` where a jailbreak's library doesn't list shell files.
pub const kpm_packages = drive ++ "/kmc/kpm/packages";
pub const kpm_package = kpm_packages ++ "/noface";
pub const kpm_item = kpm_package ++ "/launch.sh";
/// KPM's package as the zip ships it, in the app's folder: the starter again, as
/// launch.sh in a folder named as noface's in KPM's packages, which the reader copies
/// there whole where the library lists no shell files, as noface makes its own copy
/// only once it has run.
pub const kpm_shipped = app_dir ++ "/kpm/noface/launch.sh";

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
pub const annotations_dir = drive ++ "/system/ksdk/.annotations";
pub const annotations_name = "ksdk_annotation_v1.db";
pub const annotations_copy = "/tmp/kf-notes.db";

/// The log every service of the Kindle's writes in, moved aside when it's full.
pub const system_log: [:0]const u8 = "/var/log/messages";

/// Scratch: the SQL handed to sqlite3, and a picture handed to jxr2pgm.
pub const annotation_sql = "/tmp/noface-annotation.sql";
pub const jxr_input = "/tmp/noface-picture.jxr";

/// The lines the library reads a shell file's name from, in order from its first; then
/// its icon's, a PNG in base64.
const item_header = [_][]const u8{ "#!/bin/sh", "# Name: noface", "# Author: noface" };
const item_icon = "# Icon: data:image/png;base64,";

test "noface.sh and the startup file start the launcher named here" {
    const starting = [_][]const u8{ @embedFile("noface_sh"), @embedFile("autostart_conf") };
    for (starting) |text| {
        if (std.mem.indexOf(u8, text, launcher) == null) {
            std.debug.print("a starting file doesn't name {s}:\n{s}\n", .{ launcher, text });
            return error.TestExpectedEqual;
        }
    }
}

test "noface.sh gives the launcher no argument, which it takes as launched" {
    // No argument is the way in of the device's own launcher (src/launch.zig `mode_of`)
    const noface_sh: []const u8 = @embedFile("noface_sh");
    const exec_line = "exec " ++ launcher ++ "\n";
    try std.testing.expect(std.mem.endsWith(u8, noface_sh, exec_line));
}

test "noface.sh opens with the header the library lists it by, its icon a PNG" {
    var lines = std.mem.splitScalar(u8, @embedFile("noface_sh"), '\n');
    for (item_header) |expected| try std.testing.expectEqualStrings(expected, lines.next().?);
    const icon_line = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, icon_line, item_icon));
    const encoded = icon_line[item_icon.len..];
    const decoder = std.base64.standard.Decoder;
    // Decoded whole, so a damaged character anywhere in it fails
    const png = try std.testing.allocator.alloc(u8, try decoder.calcSizeForSlice(encoded));
    defer std.testing.allocator.free(png);
    try decoder.decode(png, encoded);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
}

test "the starter ships in the app's folder, and its copies go among the books and KPM's" {
    for ([_][]const u8{ app_dir, data_dir, documents, library_item, kpm_item }) |path| {
        try std.testing.expect(std.mem.startsWith(u8, path, drive ++ "/"));
    }
    try std.testing.expectEqualStrings(app_dir, std.fs.path.dirname(starter).?);
    try std.testing.expectEqualStrings(documents, std.fs.path.dirname(library_item).?);
    // The zip's loose copy, which the reader puts in documents, is named as the item
    try std.testing.expectEqualStrings(
        std.fs.path.basename(starter),
        std.fs.path.basename(library_item),
    );
    try std.testing.expectEqualStrings(kpm_package, std.fs.path.dirname(kpm_item).?);
    try std.testing.expectEqualStrings(kpm_packages, std.fs.path.dirname(kpm_package).?);
    try std.testing.expect(std.mem.endsWith(u8, kpm_item, "/launch.sh"));
}

test "KPM's package ships in the app's folder as the folder it is copied in as" {
    try std.testing.expect(std.mem.startsWith(u8, kpm_shipped, app_dir ++ "/"));
    const shipped_package = std.fs.path.dirname(kpm_shipped).?;
    try std.testing.expectEqualStrings(
        std.fs.path.basename(kpm_package),
        std.fs.path.basename(shipped_package),
    );
    try std.testing.expectEqualStrings(
        std.fs.path.basename(kpm_item),
        std.fs.path.basename(kpm_shipped),
    );
}
