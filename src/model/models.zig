//! The devices noface knows, by name: one declaration, read by the app (device.zig)
//! and by build.zig, which lays the interface out for each. It imports nothing but std,
//! so the build can read it. Which family each is in is model/families.zig's.

/// The devices noface knows the screens of: the Kindles, and the pretend reader, the
/// tests' second family, which never ships.
pub const Model = enum { paperwhite_12, basic_11, scribe, basic_10, pretend_reader };

/// The models a release carries a zip for, each only once `e2e all` has passed on a
/// real one (docs/DEVELOPING.md, "Which devices"); a model that merely builds
/// (`zig build layouts`) isn't one. Read by build.zig, which packs them, and by
/// tools/zip_table.zig, which lists them in a release's notes and in docs/DEVICES.md.
pub const shipped = [_]Model{.paperwhite_12};
