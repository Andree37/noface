//! What noface asks of the device's own software, for the family the build is for
//! (model/families.zig `Family`): one module per family, chosen here at build time, so
//! the reader and the library never ask which device they're on. Every family's module
//! conforms to its part's contract (platform/contracts.zig), checked below for all of
//! them, not only the one built, so a family missing one, or with one of another shape,
//! fails every build. The app's one place that switches on a family (the scenarios' is
//! scenarios/family.zig, the build's build.zig).
const std = @import("std");
const families = @import("model/families.zig");
const device = @import("model/device.zig");
const conforms = @import("platform/conforms.zig").conforms;
const contracts = @import("platform/contracts.zig");
const kindle_reading_place = @import("kindle/reading_place.zig");
const kindle_hwtcon = @import("panels/kindle_hwtcon.zig");
const epd = @import("epd/screen.zig");
const input = @import("input/input.zig");
const kindle_events = @import("kindle/events.zig");
const kindle_books = @import("kindle/books.zig");
const epub_format = @import("epub/format.zig");

/// A book's reading place as the device keeps it.
pub const reading_place = reading_place_of(families.family(device.target));

/// The screen, its refreshes sent by the family's panel driver.
pub const Screen = epd.Screen(panel_of(families.family(device.target)));

/// The family's own book formats, covers and pictures, as tables (src/formats.zig).
pub const books = books_of(families.family(device.target));

fn books_of(comptime family: families.Family) type {
    return switch (family) {
        .kindle => kindle_books,
    };
}

/// Touch input with the family's own event sources.
pub const Input = input.Input(events_of(families.family(device.target)));

/// The device's own event sources: its lock and wake, a charger, a computer.
fn events_of(comptime family: families.Family) type {
    return switch (family) {
        .kindle => kindle_events,
    };
}

/// The panel driver, for what asks it directly (the doctor, whether it's the one there).
pub const panel = panel_of(families.family(device.target));

/// The panel driver: by family, as every Kindle noface knows has the same.
fn panel_of(comptime family: families.Family) type {
    return switch (family) {
        .kindle => kindle_hwtcon,
    };
}

fn reading_place_of(comptime family: families.Family) type {
    return switch (family) {
        .kindle => kindle_reading_place,
    };
}

comptime {
    // Every family's module, not only the one built, has what its contract asks
    conforms(epub_format, contracts.Format(epub_format));
    for (std.enums.values(families.Family)) |family| {
        const M = reading_place_of(family);
        conforms(M, contracts.ReadingPlace(M));
        contracts.reading_place_invariants(M);
        const P = panel_of(family);
        conforms(P, contracts.Panel(P));
        const E = events_of(family);
        conforms(E, contracts.Events(E));
        contracts.events_invariants(E);
        const B = books_of(family);
        for (B.natives) |F| conforms(F, contracts.Format(F));
        for (B.covers) |C| conforms(C, contracts.Cover(C));
        for (B.pictures) |D| conforms(D, contracts.Picture(D));
    }
}
