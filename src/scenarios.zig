//! The scenario tests, noface-scenarios: plays scripted touches through the real app,
//! on a screen in memory and a clock it moves itself, and checks what came of them.
//! Each scenario gets its own folder under /tmp and a generated book, so nothing of the
//! reader's is read or written, and the screen is never touched.
//!
//! Built for Linux: GitHub runs it on every change, and on the device it's the
//! self-test (`noface-scenarios`), done in seconds.
const std = @import("std");
const crash = @import("sys/crash.zig");
const assert = std.debug.assert;
const folders = @import("sys/dir.zig");
const hyphen = @import("layout/hyphen.zig");
const languages = @import("languages.zig");
const file = @import("sys/file.zig");
const font_files = @import("font_files.zig");
const Font = @import("gfx/font.zig").Font;
const settings_model = @import("model/settings.zig");
const dictionary = @import("model/dictionary.zig");
const platform = @import("platform.zig");
const storage = platform.storage;
const harness = @import("scenarios/harness.zig");
const logging = @import("logging.zig");
const RealBook = harness.RealBook;
const play_on = harness.play_on;
const real_ms = harness.real_ms;
const selftest_books_opened_max = harness.selftest_books_opened_max;
const selftest_books_tried_max = harness.selftest_books_tried_max;
const write_snapshots = harness.write_snapshots;
const reading = @import("scenarios/reading.zig");
const words = @import("scenarios/words.zig");
const sheets = @import("scenarios/sheets.zig");
const library = @import("scenarios/library.zig");
const looks = @import("scenarios/looks.zig");
const running = @import("scenarios/running.zig");
const resilience = @import("scenarios/resilience.zig");
const pdf = @import("scenarios/pdf.zig");
const catalogs = @import("scenarios/catalogs.zig");
const family = @import("scenarios/family.zig");

/// Shown a crash's message even mid-scenario (main.zig's panic handler calls it).
pub const show_crashes = harness.show_crashes;

/// Every scenario, by what it's about, whose needs the family offers.
const scenarios = harness.runnable(&(reading.all ++ words.all ++ sheets.all ++ library.all ++
    looks.all ++ running.all ++ resilience.all ++ pdf.all ++ catalogs.all ++
    family.all[0..family.all.len].*));

comptime {
    // Each scenario is reported by its name, so no two may share one
    @setEvalBranchQuota(100_000);
    for (scenarios, 0..) |s, index| {
        assert(s.name.len > 0);
        for (scenarios[index + 1 ..]) |other| assert(!std.mem.eql(u8, s.name, other.name));
    }
}

/// What the app logs, plain, as noface writes it on the device (logging.zig): the
/// scenarios read the very lines the device's log has.
pub const std_options: std.Options = .{ .logFn = logging.plain, .log_level = logging.level };

/// The panic handler for noface-scenarios: the message reaches the terminal even
/// when it happens mid-scenario.
pub const panic = std.debug.FullPanic(struct {
    fn crash(msg: []const u8, first: ?usize) noreturn { // usize: Zig's panic handler signature
        show_crashes();
        std.debug.defaultPanic(msg, first);
    }
}.crash);

/// Runs every scenario, printing a line for each. The number that failed.
fn run_scenarios() u32 {
    comptime assert(scenarios.len > 0);
    var failed: u32 = 0;
    for (scenarios) |s| {
        const t0 = real_ms();
        harness.calls_begin();
        if (s.run()) {
            // What it asked of the device, as well as what it did
            if (harness.calls_end(s.name)) {
                std.debug.print("ok    {s} ({d} ms)\n", .{ s.name, real_ms() - t0 });
            } else {
                failed += 1;
                std.debug.print("FAIL  {s}: CallsDiffer\n", .{s.name});
            }
        } else |err| {
            failed += 1;
            std.debug.print("FAIL  {s}: {s}\n", .{ s.name, @errorName(err) });
        }
    }
    harness.calls_write();
    assert(failed <= scenarios.len);
    const passed = scenarios.len - failed;
    std.debug.print("{d} of {d} scenarios passed\n", .{ passed, scenarios.len });
    return failed;
}

pub fn main(init: std.process.Init.Minimal) !void {
    harness.write_snapshots = init.environ.getPosix("NOFACE_WRITE_SNAPSHOTS");
    if (run_scenarios() > 0) std.process.exit(1);
}

/// `noface selftest`, on the reader's device: the scenarios, then this device's own
/// fonts, dictionaries and a few of its books, opened in memory with nothing saved
/// where the reader's things are. True when everything passed.
pub fn selftest() bool {
    comptime assert(scenarios.len > 0);
    comptime assert(selftest_books_opened_max <= selftest_books_tried_max);
    var ok = run_scenarios() == 0;
    std.debug.print("\nthis {s}\n", .{platform.device_word});
    ok = selftest_files() and ok;
    ok = selftest_books() and ok;
    const result = if (ok) "everything passed" else "something failed (see FAIL above)";
    std.debug.print("\nselftest: {s}\n", .{result});
    return ok;
}

/// This device's own fonts, the dictionaries if installed, and the files its family
/// checks (`storage.checked_files`).
fn selftest_files() bool {
    comptime assert(settings_model.builtin_families.len > 0);
    var ok = true;
    for (settings_model.builtin_families, 0..) |name, i| {
        const path = (font_files.Offered{}).path(@intCast(i), false, false);
        const usable = if (file.map(path)) |data| usable: {
            defer file.unmap(data);
            break :usable Font.usable(data);
        } else |_| false;
        std.debug.print("{s}  font {s}\n", .{ if (usable) "ok  " else "FAIL", name });
        ok = ok and usable;
    }
    // A crash's report names the build, to read it in that build's symbols
    var id_buffer: [crash.build_id_bytes_max]u8 = undefined;
    const id = crash.build_id(&id_buffer);
    std.debug.print("{s}  build ID, {d} bytes\n", .{ if (id.len > 0) "ok  " else "FAIL", id.len });
    ok = ok and id.len > 0;
    // Each language's, by the name the app looks it up by
    for (std.enums.values(hyphen.Lang)) |lang| {
        const name = languages.dictionary_file(lang);
        var buf: [file.own_path_bytes_max]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(
            &buf,
            storage.data_dir ++ "/{s}",
            .{name},
            0,
        ) catch continue;
        const data = file.map(path) catch {
            std.debug.print("--    {s} not installed\n", .{name});
            continue;
        };
        defer file.unmap(data); // Tens of MB each, in an address space the scenarios crowd
        const readable = dictionary.Dictionary.open(data) != null;
        std.debug.print("{s}  {s}\n", .{ if (readable) "ok  " else "FAIL", name });
        ok = ok and readable;
    }
    for (storage.checked_files) |checked| {
        const there = file.exists(checked.path);
        std.debug.print("{s}  {s}\n", .{ if (there) "ok  " else "FAIL", checked.what });
        ok = ok and there;
    }
    return ok;
}

/// A few of the reader's books, each opened to its first page with its own highlights
/// and bookmarks: they come from outside noface, and must never stop a book opening.
// Assertions: it lists the reader's own books, outside data, and reports on them
fn selftest_books() bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A list that can't be read opens no book: said, and failed, so a run that opened
    // none never reports everything passed
    var ok = true;
    if (selftest_epubs(alloc)) |epubs| {
        ok = selftest_open("epub", epubs) and ok;
    } else |err| {
        std.debug.print("FAIL  listing epub books: {s}\n", .{@errorName(err)});
        ok = false;
    }
    const own = family.selftest;
    if (own.books(alloc)) |device_books| {
        ok = selftest_open(own.kind, device_books) and ok;
    } else |err| {
        std.debug.print("FAIL  listing {s} books: {s}\n", .{ own.kind, @errorName(err) });
        ok = false;
    }
    return ok;
}

/// The first EPUBs in the documents folder. Their notes are in noface's own files,
/// beside places a run never reads, so they open without any.
fn selftest_epubs(alloc: std.mem.Allocator) ![]const RealBook {
    const skipped = storage.skipped_folders;
    const found = try folders.find_files(alloc, storage.documents, ".epub", skipped);
    const books = try alloc.alloc(RealBook, @min(found.len, selftest_books_tried_max));
    assert(books.len <= selftest_books_tried_max);
    for (books, found[0..books.len]) |*book, path| {
        assert(std.fs.path.isAbsolute(path));
        const name = std.fs.path.stem(path);
        book.* = .{
            .entry = .{
                .path = path,
                .title = name,
                .author = "",
                .percent = 0,
                .last = 0,
                // Found in the documents folder, as noface's walk finds it
                .origin = .{ .walked = .epub },
            },
        };
    }
    return books;
}

/// Opens up to `selftest_books_opened_max` of `books`. Protected ones (most bought from
/// a store) open in the device's own reader instead, so they're passed over, not failed.
fn selftest_open(kind: []const u8, books: []const RealBook) bool {
    assert(books.len <= selftest_books_tried_max);
    if (books.len == 0) {
        // Said, so a run with nothing of this kind to open is told from one that passed
        std.debug.print("--    no {s} books to open\n", .{kind});
        return true;
    }
    var ok = true;
    var opened: u32 = 0;
    // Named by kind and number, not title: this report is pasted into public issues
    for (books, 1..) |book, number| {
        assert(opened <= selftest_books_opened_max);
        if (opened == selftest_books_opened_max) break;
        const opening: harness.World = .{
            .real_book = book.entry,
            .device = .{ .notes = book.notes },
        };
        if (play_on(opening, &.{})) |r| {
            const highlights = std.mem.count(u8, book.notes.highlights, "\n");
            const line = "ok    opened {s} book {d} ({d} ms, {d} highlights)\n";
            std.debug.print(line, .{ kind, number, r.ms, highlights });
            opened += 1;
        } else |err| {
            if (family.selftest.refused(err)) {
                const why = @errorName(err);
                const line = "--    {s} book {d}: not one noface opens ({s})\n";
                std.debug.print(line, .{ kind, number, why });
            } else {
                const line = "FAIL  opened {s} book {d}: {s}\n";
                std.debug.print(line, .{ kind, number, @errorName(err) });
                ok = false;
            }
        }
    }
    return ok;
}
