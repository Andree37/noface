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
const input = @import("../input/input.zig");
const inputs = @import("../sys/inputs.zig");
const linux = @import("../sys/calls.zig");
const memory = @import("../base/memory.zig");
const gray = @import("../base/gray.zig");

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
    comptime assert(M.marker_first > 0); // A marker the driver keeps for none is never sent
    return struct {
        pub const marker_first = u32;
        pub const accepts = fn ([]const u8) bool;
        pub const send = fn (i32, epd.Area, epd.Refresh, u32) bool;
        pub const wait = fn (i32, u32) bool;
    };
}

/// A device's own event sources, besides touches: its lock and wake, a charger, a
/// computer, and what it's owed while noface waits. `Sources` is their state, owned by
/// the input by value; `slots` the poll slots `poll_fds` fills; the verbs run at the
/// input's two points each turn, before the wait and after it (input/input.zig).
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
        pub const after_wait = fn (*M.Sources, input.Moment) ?input.Action;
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
