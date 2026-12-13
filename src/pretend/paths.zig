//! Where the pretend reader keeps noface, its data and its books: under a folder of its
//! own, never a Kindle's. Conforms to platform/contracts.zig `Storage`.
const own_paths = @import("../sys/paths.zig");

/// The app: the program and its launcher.
pub const app_dir: [:0]const u8 = "/opt/pretend/noface";
/// What the reader keeps, apart from the app.
pub const data_dir: [:0]const u8 = "/opt/pretend/noface-data";
/// The reader's books.
pub const documents: [:0]const u8 = "/opt/pretend/books";
/// No folders of its own among them.
pub const skipped_folders: []const []const u8 = &.{};
/// The app itself.
pub const reader: [:0]const u8 = app_dir ++ "/noface";
/// Starts the app.
pub const launcher: [:0]const u8 = app_dir ++ "/noface-launch";
/// No files of its own besides its fonts.
pub const checked_files: []const own_paths.Checked = &.{};
