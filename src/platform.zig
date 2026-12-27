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
const absent_catalog = @import("platform/absent/catalog.zig");
const absent_store = @import("platform/absent/store.zig");
const absent_cloud_sync = @import("platform/absent/cloud_sync.zig");
const absent_sync_health = @import("platform/absent/sync_health.zig");
const absent_sync_services = @import("platform/absent/sync_services.zig");
const absent_radio = @import("platform/absent/radio.zig");
const absent_bluetooth = @import("platform/absent/bluetooth.zig");
const absent_warmth_schedule = @import("platform/absent/warmth_schedule.zig");
const absent_home = @import("platform/absent/home.zig");
const absent_start_at_boot = @import("platform/absent/start_at_boot.zig");
const absent_wifi_saver = @import("platform/absent/wifi_saver.zig");
const saver = @import("wifi_saver.zig");
const kindle_family = @import("kindle/family.zig");
const pretend_family = @import("pretend/family.zig");
const epd = @import("epd/screen.zig");
const input = @import("input/input.zig");
const epub_format = @import("epub/format.zig");
const pdf_format = @import("pdf/format.zig");
/// How noface is built, docs/ARCHITECTURE.md, whose table of what each family provides
/// is checked below: the unit tests are given it (build.zig).
const architecture = @embedFile("architecture_md");
/// The folder the family's package holds the app in (build.zig `family_builds`).
const package_root = @import("layout").package_root;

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

/// What a family-only feature is: its contract and its invariants in
/// platform/contracts.zig, its stand-in for a family that writes `null`, the line
/// docs/ARCHITECTURE.md's table says of it, and whether it's offered only on a model with
/// warmth (model/device.zig `light_levels`), as a model without has nothing for it to set.
const FeaturePart = struct {
    contract: fn (comptime type) type,
    invariants: fn (comptime type) void,
    absent: type,
    what: []const u8,
    warmth_only: bool,
};

const reading_place_part: FeaturePart = .{
    .contract = contracts.ReadingPlace,
    .invariants = contracts.reading_place_invariants,
    .absent = absent_reading_place,
    .what = "Reading places kept and synced by the device's own software",
    .warmth_only = false,
};

const notes_part: FeaturePart = .{
    .contract = contracts.Notes,
    .invariants = contracts.notes_invariants,
    .absent = absent_notes,
    .what = "Highlights and bookmarks kept and sent by the device's own software",
    .warmth_only = false,
};

const catalog_part: FeaturePart = .{
    .contract = contracts.Catalog,
    .invariants = contracts.catalog_invariants,
    .absent = absent_catalog,
    .what = "The device's own list of its books, read beside the EPUBs found",
    .warmth_only = false,
};

const store_part: FeaturePart = .{
    .contract = contracts.Store,
    .invariants = contracts.store_invariants,
    .absent = absent_store,
    .what = "A store's cloud books: download, remove a download, mark read",
    .warmth_only = false,
};

const cloud_sync_part: FeaturePart = .{
    .contract = contracts.CloudSync,
    .invariants = contracts.cloud_sync_invariants,
    .absent = absent_cloud_sync,
    .what = "The device's own sync: the quick panel's Sync tile, on waking and as a book closes",
    .warmth_only = false,
};

const sync_health_part: FeaturePart = .{
    .contract = contracts.SyncHealth,
    .invariants = contracts.sync_health_invariants,
    .absent = absent_sync_health,
    .what = "How the device's own downloads and syncs are doing, as its software says",
    .warmth_only = false,
};

const sync_services_part: FeaturePart = .{
    .contract = contracts.SyncServices,
    .invariants = contracts.sync_services_invariants,
    .absent = absent_sync_services,
    .what = "The services a sync is done by, restarted when nothing they ask for gets through",
    .warmth_only = false,
};

const radio_part: FeaturePart = .{
    .contract = contracts.Radio,
    .invariants = contracts.radio_invariants,
    .absent = absent_radio,
    .what = "Airplane mode, its tiles, and Wi-Fi off while reading",
    .warmth_only = false,
};

const bluetooth_part: FeaturePart = .{
    .contract = contracts.Bluetooth,
    .invariants = contracts.bluetooth_invariants,
    .absent = absent_bluetooth,
    .what = "Bluetooth's tile",
    .warmth_only = false,
};

const warmth_schedule_part: FeaturePart = .{
    .contract = contracts.WarmthSchedule,
    .invariants = contracts.warmth_schedule_invariants,
    .absent = absent_warmth_schedule,
    .what = "The warmth's schedule switch, on a model with warmth",
    .warmth_only = true,
};

const home_part: FeaturePart = .{
    .contract = contracts.Home,
    .invariants = contracts.home_invariants,
    .absent = absent_home,
    .what = "The device's own screens, paused while noface runs, and the way back",
    .warmth_only = false,
};

const start_at_boot_part: FeaturePart = .{
    .contract = contracts.StartAtBoot,
    .invariants = contracts.start_at_boot_invariants,
    .absent = absent_start_at_boot,
    .what = "Opening noface as the device starts, from the Aa sheet's switch",
    .warmth_only = false,
};

/// Feature `f`'s contract, stand-in and line, as declared above.
fn feature_of(comptime f: Feature) FeaturePart {
    const part: FeaturePart = switch (f) {
        .reading_place => reading_place_part,
        .notes => notes_part,
        .catalog => catalog_part,
        .store => store_part,
        .cloud_sync => cloud_sync_part,
        .sync_health => sync_health_part,
        .sync_services => sync_services_part,
        .radio => radio_part,
        .bluetooth => bluetooth_part,
        .warmth_schedule => warmth_schedule_part,
        .home => home_part,
        .start_at_boot => start_at_boot_part,
    };
    comptime assert(part.what.len > 0); // A line in the table
    comptime assert(std.mem.indexOfScalar(u8, part.what, '|') == null); // One cell of it
    return part;
}

/// The family's own module for feature `f` where it's offered, else its stand-in.
fn resolved(comptime f: Feature) type {
    if (!offers.has.contains(f)) return feature_of(f).absent;
    const M = @field(parts.features, @tagName(f)).?; // Offered only where declared
    comptime assert(@typeInfo(M) == .@"struct"); // A module
    comptime assert(M != feature_of(f).absent);
    return M;
}

/// A book's reading place as the device keeps it.
pub const reading_place = resolved(.reading_place);

/// A book's highlights and bookmarks as the device keeps them.
pub const notes = resolved(.notes);

/// The device's own list of its books, for the library.
pub const catalog = resolved(.catalog);

/// The store the device's books are bought from and kept in.
pub const store = resolved(.store);

/// The device's own sync with its maker's service.
pub const cloud_sync = resolved(.cloud_sync);

/// How the device's own downloads and syncs are doing.
pub const sync_health = resolved(.sync_health);

/// The services a sync is done by, restarted when nothing they ask for gets through.
pub const sync_services = resolved(.sync_services);

/// The radio's switch: airplane mode.
pub const radio = resolved(.radio);

/// Bluetooth's switch.
pub const bluetooth = resolved(.bluetooth);

/// The warmth's schedule.
pub const warmth_schedule = resolved(.warmth_schedule);

/// The device's own screens, paused while noface runs and handed back after.
pub const home = resolved(.home);

/// Opening noface as the device starts.
pub const start_at_boot = resolved(.start_at_boot);

/// Wi-Fi off while reading, over the family's radio and Bluetooth: src/wifi_saver.zig,
/// or its stand-in for a family with no radio.
pub const wifi_saver = wifi_saver_of(parts);

/// The Wi-Fi saver of a family with parts `p`.
fn wifi_saver_of(comptime p: contracts.Parts) type {
    const answer_us = p.status.answer_us;
    const R = p.features.radio orelse return absent_wifi_saver.Saver(answer_us);
    const B = p.features.bluetooth orelse feature_of(.bluetooth).absent;
    return saver.Saver(R, B, answer_us);
}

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

/// How the launcher starts noface on the device.
pub const launch = parts.launch;

/// What `noface doctor` says of the device beside what every device has.
pub const diagnosis = parts.diagnosis;

/// How the device fetches a file from the web and unpacks a zip.
pub const downloads = parts.downloads;

/// The device's own event sources: its lock and wake, a charger, a computer.
pub const events = parts.events;

/// Touch input with the family's own event sources.
pub const Input = input.Input(parts.events);

/// The device as the screens name it: "this Kindle".
pub const device_word: []const u8 = declared.device_word;

/// The family's own unit tests and its panel driver's, run on its layouts alone
/// (src/tests.zig).
pub const family_tests = struct {
    test {
        _ = declared.tests;
        _ = parts.panel;
    }
};

/// What the family offers the screens: each feature it declares (one that needs warmth
/// only on a model with it), its name, its store's, and its way out's.
pub const offers: offers_model.Offers = offers_of(declared);

fn offers_of(comptime D: type) offers_model.Offers {
    comptime {
        const warmth = device.light_levels(device.target).warmth_max > 0;
        var has: std.EnumSet(Feature) = .empty;
        for (std.enums.values(Feature)) |f| {
            if (@field(D.parts.features, @tagName(f)) == null) continue;
            if (feature_of(f).warmth_only and !warmth) continue;
            has.insert(f);
        }
        const S = if (has.contains(.store)) D.parts.features.store.? else absent_store;
        const H = if (has.contains(.home)) D.parts.features.home.? else absent_home;
        const result: offers_model.Offers = .{
            .has = has,
            .device_word = D.device_word,
            .store_library = S.library_name,
            .home_name = H.name,
        };
        result.invariants();
        assert(result.has.count() <= std.enums.values(Feature).len);
        return result;
    }
}

/// Feature `f`'s module (or stand-in) `M` keeps its contract and invariants.
fn feature_conforms(comptime f: Feature, comptime M: type) void {
    comptime {
        assert(@typeInfo(M) == .@"struct"); // A module
        const part = feature_of(f);
        assert(@typeInfo(part.contract(M)) == .@"struct");
        conforms(M, part.contract(M));
        part.invariants(M);
    }
}

/// The name of feature `f`'s contract, as platform/contracts.zig declares it, for the
/// table: read off the type it gives its stand-in, `contracts.<Name>(<module>)`.
fn contract_label(comptime f: Feature) []const u8 {
    comptime {
        const part = feature_of(f);
        const full = @typeName(part.contract(part.absent));
        const open = std.mem.indexOfScalar(u8, full, '(').?; // A function's type
        const dot = std.mem.lastIndexOfScalar(u8, full[0..open], '.').?; // In contracts
        const name = full[dot + 1 .. open];
        assert(name.len > 0);
        assert(@field(contracts, name) == part.contract); // The very one
        return name;
    }
}

comptime {
    @setEvalBranchQuota(20_000);
    conforms(epub_format, contracts.Format(epub_format));
    conforms(pdf_format, contracts.Format(pdf_format));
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
        conforms(p.launch, contracts.Launch(p.launch));
        contracts.launch_invariants(p.launch);
        conforms(p.diagnosis, contracts.Diagnosis(p.diagnosis));
        contracts.diagnosis_invariants(p.diagnosis);
        conforms(p.downloads, contracts.Downloads(p.downloads));
        contracts.downloads_invariants(p.downloads);
        for (std.enums.values(device.Model)) |m| {
            if (families.family(m) != f) continue;
            contracts.system_fonts_invariants(p.system_fonts, device.typeface_names(m));
        }
        for (std.enums.values(Feature)) |feature| {
            const M = @field(p.features, @tagName(feature)) orelse continue;
            feature_conforms(feature, M);
        }
        // A way back the quick panel names under its tile
        if (p.features.home) |H| assert(H.name.len > 0);
        // A start at boot waits longer than a launched one: the device has more to draw
        if (p.features.start_at_boot) |S| assert(p.launch.start_wait_ms < S.boot_wait_ms);
        // A store's books come only from the catalog, which lists those in the cloud
        if (p.features.store != null) assert(p.features.catalog != null);
        // A book is deleted from a store on the device's own screens: the hide note
        // (ui/book_actions.zig) sends the reader there
        if (p.features.store != null) assert(p.features.home != null);
        // Books in the cloud only where a store can download them
        if (p.features.catalog) |C| {
            if (C.lists_cloud) assert(p.features.store != null);
        }
        // A place kept by the device is sent by its own sync (screens/reader.zig `Leaving`)
        if (p.features.reading_place != null) assert(p.features.cloud_sync != null);
        // So are its notes (screens/reader/note_store.zig `sync`)
        if (p.features.notes != null) assert(p.features.cloud_sync != null);
        // The downloads it tells of are the store's, and the syncs the device's own
        if (p.features.sync_health != null) {
            assert(p.features.store != null);
            assert(p.features.cloud_sync != null);
        }
        // What calls for a restart is what the device says of its syncs
        if (p.features.sync_services != null) assert(p.features.sync_health != null);
        // Airplane mode that cuts Bluetooth is a family's with Bluetooth to cut
        if (p.features.radio) |R| {
            if (R.cuts_bluetooth) assert(p.features.bluetooth != null);
        }
        const W = wifi_saver_of(p);
        conforms(W, contracts.WifiSaver(W));
        contracts.wifi_saver_invariants(W);
    }
    // Every stand-in, used by a family or not
    for (std.enums.values(Feature)) |feature| {
        feature_conforms(feature, feature_of(feature).absent);
    }
    // The package's folder is the app's on the device, by its last part
    assert(std.mem.endsWith(u8, parts.storage.app_dir, "/" ++ package_root));
    const no_radio = absent_wifi_saver.Saver(parts.status.answer_us);
    conforms(no_radio, contracts.WifiSaver(no_radio));
    contracts.wifi_saver_invariants(no_radio);
}

/// The table of what each family provides, in docs/ARCHITECTURE.md, as the code has it: a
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
                contract_label(feature) ++ "` | `src/platform/absent/" ++ tag ++ ".zig`";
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

test "docs/ARCHITECTURE.md lists what each family provides, as the code declares it" {
    const table = comptime provides_table();
    if (std.mem.indexOf(u8, architecture, table) == null) {
        std.debug.print("docs/ARCHITECTURE.md's table is out of date; paste:\n{s}", .{table});
        return error.TableOutOfDate;
    }
}

test "the family built offers exactly the features it declares" {
    const warmth = device.light_levels(device.target).warmth_max > 0;
    inline for (comptime std.enums.values(Feature)) |f| {
        const declares = @field(parts.features, @tagName(f)) != null;
        const shown = declares and (warmth or !feature_of(f).warmth_only);
        try std.testing.expectEqual(shown, offers.has.contains(f));
    }
    try std.testing.expect(offers.device_word.len > 0);
}
