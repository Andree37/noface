//! What noface asks of the device's own software, for the family the build is for
//! (model/families.zig `Family`). Each family declares its parts once, in
//! src/<family>/family.zig: the parts every family has, each a module, and its own
//! features, each a module or a written `null`. This file picks the declaration
//! (`declared_of`, the app's one switch on a family; the scenarios' is
//! scenarios/family.zig, the build's build.zig), resolves each feature to the family's
//! module or its stand-in in platform/absent/ (`feature_of`), and makes `offers`, what
//! the screens may show. Every family's parts conform to their contracts
//! (platform/contracts.zig), checked below for all of them, not only the one built, so a
//! family missing one, or with one of another shape, fails every build. Only here is a
//! feature's absence looked at: the app calls every verb, and a stand-in answers.
const std = @import("std");
const assert = std.debug.assert;
const families = @import("model/families.zig");
const device = @import("model/device.zig");
const offers_model = @import("model/offers.zig");
const conforms = @import("platform/conforms.zig").conforms;
const contracts = @import("platform/contracts.zig");
const absent_reading_place = @import("platform/absent/reading_place.zig");
const absent_notes = @import("platform/absent/notes.zig");
const kindle_family = @import("kindle/family.zig");
const pretend_family = @import("pretend/family.zig");
const epd = @import("epd/screen.zig");
const input = @import("input/input.zig");
const epub_format = @import("epub/format.zig");
/// The developer's guide, docs/DEVELOPING.md, whose table of what each family provides
/// is checked below: the unit tests are given it (build.zig).
const developing = @embedFile("developing_md");

const Feature = offers_model.Feature;
const Family = families.Family;

/// A family's declaration: the one switch on a family the app has.
fn declared_of(comptime f: Family) type {
    return switch (f) {
        .kindle => kindle_family,
        .pretend => pretend_family,
    };
}

/// The declaration of the family the build is for.
const declared = declared_of(families.family(device.target));
const parts = declared.parts;

/// What a family-only feature is besides its contract: its stand-in for a family that
/// writes `null`, and the line docs/DEVELOPING.md's table says of it. Its contract is
/// platform/contracts.zig's declaration named as the tag in TitleCase, its invariants
/// the tag with `_invariants` (`contract_name`).
const FeaturePart = struct { absent: type, what: []const u8 };

fn feature_of(comptime f: Feature) FeaturePart {
    const part: FeaturePart = switch (f) {
        .reading_place => .{
            .absent = absent_reading_place,
            .what = "Reading places kept and synced by the device's own software",
        },
        .notes => .{
            .absent = absent_notes,
            .what = "Highlights and bookmarks kept and sent by the device's own software",
        },
    };
    comptime assert(part.what.len > 0); // A line in the table
    comptime assert(std.mem.indexOfScalar(u8, part.what, '|') == null); // One cell of it
    return part;
}

/// The family's own module for feature `f`, or its stand-in when the family has none.
fn resolved(comptime f: Feature) type {
    const M = @field(parts.features, @tagName(f)) orelse feature_of(f).absent;
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    comptime assert(offers.has.contains(f) == (M != feature_of(f).absent));
    return M;
}

/// A book's reading place as the device keeps it.
pub const reading_place = resolved(.reading_place);

/// A book's highlights and bookmarks as the device keeps them.
pub const notes = resolved(.notes);

/// The screen, its refreshes sent by the family's panel driver.
pub const Screen = epd.Screen(parts.panel);

/// The panel driver, for what asks it directly (the doctor, whether it's the one there).
pub const panel = parts.panel;

/// The family's own book formats, covers and pictures, as tables (src/formats.zig).
pub const books = parts.books;

/// Where noface, the reader's things and the books are on the device.
pub const storage = parts.storage;

/// The device's own typefaces, and where the reader's own are.
pub const system_fonts = parts.system_fonts;

/// What the status bar and quick panel show, as the device says it.
pub const status = parts.status;

/// Whether the device is awake, and keeping it so.
pub const power = parts.power;

/// The front light and its warmth.
pub const lights = parts.lights;

/// The device's own event sources: its lock and wake, a charger, a computer.
pub const events = parts.events;

/// Touch input with the family's own event sources.
pub const Input = input.Input(parts.events);

/// The device as the screens name it: "this Kindle".
pub const device_word: []const u8 = declared.device_word;

/// The family's own unit tests, run on its layouts alone (src/tests.zig).
pub const family_tests = declared.tests;

/// What the family offers the screens: each feature it declares, and its name.
pub const offers: offers_model.Offers = offers_of(declared);

fn offers_of(comptime D: type) offers_model.Offers {
    comptime {
        var has: std.EnumSet(Feature) = .empty;
        for (std.enums.values(Feature)) |f| {
            if (@field(D.parts.features, @tagName(f)) != null) has.insert(f);
        }
        const result: offers_model.Offers = .{ .has = has, .device_word = D.device_word };
        result.invariants();
        assert(result.has.count() <= std.enums.values(Feature).len);
        return result;
    }
}

/// The name of feature `f`'s contract in platform/contracts.zig: its tag in TitleCase.
fn contract_name(comptime f: Feature) []const u8 {
    comptime {
        const tag = @tagName(f);
        var name: []const u8 = "";
        var upper = true;
        for (tag) |c| {
            if (c == '_') {
                upper = true;
                continue;
            }
            name = name ++ &[1]u8{if (upper) std.ascii.toUpper(c) else c};
            upper = false;
        }
        assert(name.len > 0);
        assert(name.len <= tag.len); // Each underscore gone, no letter added
        return name;
    }
}

/// Feature `f`'s module (or stand-in) `M` keeps its contract and invariants.
fn feature_conforms(comptime f: Feature, comptime M: type) void {
    comptime {
        assert(@typeInfo(M) == .@"struct"); // A module
        const Contract = @field(contracts, contract_name(f));
        assert(@typeInfo(Contract(M)) == .@"struct");
        conforms(M, Contract(M));
        @field(contracts, @tagName(f) ++ "_invariants")(M);
    }
}

comptime {
    @setEvalBranchQuota(20_000);
    conforms(epub_format, contracts.Format(epub_format));
    // Every family's parts, not only the one built, have what their contracts ask
    for (std.enums.values(Family)) |f| {
        const D = declared_of(f);
        assert(D.device_word.len > 0);
        const p: contracts.Parts = D.parts;
        conforms(p.panel, contracts.Panel(p.panel));
        conforms(p.events, contracts.Events(p.events));
        contracts.events_invariants(p.events);
        conforms(p.books, contracts.Books(p.books));
        contracts.books_invariants(p.books);
        conforms(p.storage, contracts.Storage(p.storage));
        contracts.storage_invariants(p.storage);
        conforms(p.system_fonts, contracts.SystemFonts(p.system_fonts));
        conforms(p.status, contracts.Status(p.status));
        contracts.status_invariants(p.status);
        conforms(p.power, contracts.Power(p.power));
        contracts.power_invariants(p.power);
        conforms(p.lights, contracts.Lights(p.lights));
        contracts.lights_invariants(p.lights);
        for (std.enums.values(device.Model)) |m| {
            if (families.family(m) != f) continue;
            contracts.system_fonts_invariants(p.system_fonts, device.typeface_names(m));
        }
        for (std.enums.values(Feature)) |feature| {
            const M = @field(p.features, @tagName(feature)) orelse continue;
            feature_conforms(feature, M);
        }
    }
    // Every stand-in, used by a family or not
    for (std.enums.values(Feature)) |feature| {
        feature_conforms(feature, feature_of(feature).absent);
    }
}

/// The table of what each family provides, in docs/DEVELOPING.md, as the code has it: a
/// row a feature, a column a family.
fn provides_table() []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var table: []const u8 = "| feature | what | contract | when absent";
        for (std.enums.values(Family)) |f| table = table ++ " | " ++ @tagName(f);
        table = table ++ " |\n|---|---|---|---";
        for (std.enums.values(Family)) |_| table = table ++ "|---";
        table = table ++ "|\n";
        for (std.enums.values(Feature)) |feature| {
            const tag = @tagName(feature);
            table = table ++ "| " ++ tag ++ " | " ++ feature_of(feature).what ++ " | `" ++
                contract_name(feature) ++ "` | `src/platform/absent/" ++ tag ++ ".zig`";
            for (std.enums.values(Family)) |f| {
                const has = @field(declared_of(f).parts.features, tag) != null;
                table = table ++ " | " ++ (if (has) "yes" else "none");
            }
            table = table ++ " |\n";
        }
        assert(table.len > 0);
        assert(table[table.len - 1] == '\n');
        return table;
    }
}

test "docs/DEVELOPING.md lists what each family provides, as the code declares it" {
    const table = comptime provides_table();
    if (std.mem.indexOf(u8, developing, table) == null) {
        std.debug.print("docs/DEVELOPING.md's table is out of date; paste:\n{s}", .{table});
        return error.TableOutOfDate;
    }
}

test "the family built offers exactly the features it declares" {
    inline for (comptime std.enums.values(Feature)) |f| {
        const declares = @field(parts.features, @tagName(f)) != null;
        try std.testing.expectEqual(declares, offers.has.contains(f));
    }
    try std.testing.expect(offers.device_word.len > 0);
}
