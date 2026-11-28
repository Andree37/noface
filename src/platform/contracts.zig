//! What a family's module must have, one contract per part: each a function of the
//! module, giving the type every declaration must have (`conforms`), and any rule its
//! types must keep beyond that (`invariants`). A part is given a contract only once its
//! shape doesn't depend on the one family there is.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../model/book.zig");
const catalog = @import("../model/catalog.zig");
const place = @import("../model/place.zig");
const epd = @import("../epd/screen.zig");

/// A book's reading place as the device keeps it. `Book` is the family's own name for a
/// book, copied as it opens. Places are in noface's own numbering, but for `position`
/// and `end`, which turn a place and the book's end into the device's own, as `keep`
/// takes it and the library reads it.
pub fn ReadingPlace(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    comptime assert(@typeInfo(M.Book) == .@"struct");
    return struct {
        pub const look = fn (*const catalog.Entry, []const book_model.Paragraph) M.Found;
        pub const position = fn ([]const book_model.Paragraph, book_model.Pos) ?u32;
        pub const keep = fn (*const M.Book, u32, u64) bool;
        pub const send = fn () void;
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

/// A panel driver: whether the framebuffer's driver is it (by the name it gives), and
/// how a refresh is sent to it and waited for, each by a marker counted from its
/// `marker_first`. Every Linux e-ink driver takes an update of an area and waits on it;
/// which waveform does each refresh is its own.
pub fn Panel(comptime M: type) type {
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    return struct {
        pub const marker_first = u32;
        pub const accepts = fn ([]const u8) bool;
        pub const send = fn (i32, epd.Area, epd.Refresh, u32) bool;
        pub const wait = fn (i32, u32) bool;
    };
}
