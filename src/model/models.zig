//! The devices noface knows, by name, for the app (device.zig) and for build.zig, which lays
//! the interface out for each. It imports nothing but std, so the build can read it.

/// The devices noface knows the screens of: the Kindles, and the pretend reader, the
/// tests' second family, which never ships.
pub const Model = enum { paperwhite_12, basic_11, scribe, basic_10, pretend_reader };

/// The models a release carries a zip for (build.zig, tools/zip_table.zig): each only once
/// `e2e all` has passed on a real one (docs/DEVELOPING.md, "Which devices").
pub const shipped = [_]Model{.paperwhite_12};
