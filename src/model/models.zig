//! The devices noface knows, by name: one declaration, read by the app (device.zig)
//! and by build.zig, which lays the interface out for each. It imports nothing but std,
//! so the build can read it. Which family each is in is model/families.zig's.

/// The devices noface knows the screens of: the Kindles, and the pretend reader, the
/// tests' second family, which never ships.
pub const Model = enum { paperwhite_12, basic_11, scribe, basic_10, pretend_reader };
