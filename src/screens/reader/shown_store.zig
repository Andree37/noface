//! The page a book laid out by its file (a PDF) was left on, as its view showed it,
//! saved beside the book's state as the book closes, so opening
//! the book again shows that page from the drive instead of drawing it: drawing it
//! makes every letter on it afresh, the most of a book's opening.
//!
//! What's saved is the page as `render/view.zig` `show` draws it, before anything the
//! reader puts over it (highlights' underlines, the bookmark's ribbon, the footer), so
//! it's the page itself, the same pixels, whatever the reader's marks are by the time
//! it's opened again. It depends on the file, the screen, the stand-in faces its fonts
//! may be drawn in and the code that draws it, and on nothing the reader sets: a PDF's
//! page is shown whole, in an area worked out from the screen alone (pdf_place.zig),
//! never zoomed, turned or tinted; a night mode is the panel driver's, past the pixels.
//! The head's key is the book's fixed store's (fixed_store.zig `key`, the file's print
//! and the screen), with the faces' print, the renderer's own version
//! (render/cover.zig `drawn_by`) and the program's build (sys/crash.zig `build_id`),
//! so a page drawn by another noface is never shown; and it's read only with the
//! pages' measures it was shown by (book_open.zig). `version` is raised by hand when
//! what's written changes, as the test "what the test PDFs show is what saved pages
//! were made by" fails until it is.
//!
//! It's saved as the book closes, not as the device locks: written to the user drive,
//! a page takes a tenth of a second and more, which the lock screen would wait for. A
//! book left locked and opened again after noface stopped shows the page saved when it
//! last closed, if that's the page, else draws it.
//!
//! Its pixels are packed in runs (`pack`), as a page is mostly paper: a byte below
//! `literal_most` says that many and one more bytes follow as they are, one from it up
//! that the next byte repeats its count past it and one more times. The file is read
//! with read(), never mapped, as fixed_store.zig's: one renamed over while mapped faults
//! the program. A book opened with a password has none: its page would lie on the
//! drive unlocked.
const std = @import("std");
const assert = std.debug.assert;
const digest = @import("../../base/digest.zig");
const saved_file = @import("../../base/saved_file.zig");
const memory = @import("../../base/memory.zig");
const file = @import("../../sys/file.zig");
const state = @import("../../sys/state.zig");
const calls = @import("../../sys/calls.zig");
const crash = @import("../../sys/crash.zig");
const test_paths = @import("../../sys/test_paths.zig");
const cover = @import("../../render/cover.zig");
const render_view = @import("../../render/view.zig");
const stand_in_faces = @import("../../render/stand_in.zig");
const pdf_document = @import("../../pdf/document.zig");
const Matrix = @import("../../pdf/matrix.zig").Matrix;
const page_ink = @import("../../model/page_ink.zig");
const Page = @import("../../gfx/page.zig").Page;
const fixed_store = @import("fixed_store.zig");
const workspace = @import("../../gfx/workspace.zig");

/// Raised by hand when what a saved page holds, or how it's written, changes in a way
/// the key doesn't say; `made_by_print` says when.
/// 1: the first.
/// 2: the matrix the page was placed on the screen by is saved with it, and the page is
/// shown only where it's placed so again (`put`): one saved while its measure failed,
/// shown whole, and measured on opening again, is drawn, never shown with its words
/// where the page is placed now.
const version: u32 = 2;

/// A saved page's kind and version, keyed by `Store.key`.
const file_format: saved_file.Format = .{ .magic = "NFSP".*, .version = version };

/// The print of the test PDFs' pages as shown and saved (`print_of`) by the code that
/// made `version`'s files. Recorded by hand with `version`, raised with it.
const made_by_print: u64 = 0x1565a36e594e9935;

/// A token below this says the bytes after it are as they are: its value and one more
/// of them. One from it up says the byte after it repeats, as many times as it's past
/// this and one more.
const literal_most: u8 = 1 << 7;
/// The most bytes one token stands for, either way.
const token_bytes_most: u32 = literal_most;
/// The fewest repeated bytes packed as a run: two take a run's two bytes either way.
const run_least: u32 = 3;

comptime {
    assert(token_bytes_most + literal_most - 1 <= std.math.maxInt(u8) + 1);
    assert(run_least > 1);
}

/// Where a book's saved page is, the key it's saved under, and which page the file on
/// the drive holds (null while none for this key is known).
pub const Store = struct {
    path: [:0]const u8,
    key: u64,
    held: ?u32 = null,
};

/// A page as saved: which page it is, its size, and its pixels packed, in memory the
/// book keeps while it's open.
pub const Shown = struct {
    index: u32,
    width: u32,
    height: u32,
    /// How its pixels were placed (`render_view.Placed.device`).
    device: Matrix,
    packed_bytes: []const u8,
};

/// A file's start: the head, the page it holds, its size, the matrix it was placed by
/// (a, b, c, d, e, f), and its pixels' packed bytes, which follow.
const Header = extern struct {
    head: saved_file.Head,
    index: u32,
    width: u32,
    height: u32,
    packed_len: u32,
    device: [device_numbers]f32,
};

/// The numbers a placing matrix holds.
const device_numbers = 6;

const header_len: u32 = @sizeOf(Header);

comptime {
    assert(header_len == saved_file.head_bytes + 16 + device_numbers * @sizeOf(f32));
    assert(@typeInfo(Matrix).@"struct".field_names.len == device_numbers);
}

fn numbers_of(matrix: Matrix) [device_numbers]f32 {
    return .{ matrix.a, matrix.b, matrix.c, matrix.d, matrix.e, matrix.f };
}

fn matrix_of(numbers: [device_numbers]f32) Matrix {
    return .{
        .a = numbers[0],
        .b = numbers[1],
        .c = numbers[2],
        .d = numbers[3],
        .e = numbers[4],
        .f = numbers[5],
    };
}

/// The store beside the book's fixed store `fixed`, its state `state_path`'s, its path in
/// `alloc`: what's saved depends on all `fixed`'s key does, and on the faces it draws in.
pub fn store_at(
    alloc: std.mem.Allocator,
    state_path: []const u8,
    fixed: *const fixed_store.Store,
) !Store {
    assert(state_path.len > 0);
    assert(fixed.path.len > 0);
    var buffer: [file.own_path_bytes_max]u8 = undefined;
    const path = try state.sibling(&buffer, state_path, .shown);
    return .{
        .path = try alloc.dupeSentinel(u8, path, 0),
        .key = key(fixed.key, fixed.faces_print),
    };
}

/// What a saved page depends on but `version`: the book and its screen (`book_key`, the
/// fixed store's), the stand-in faces it may be drawn in (`faces_print`), the
/// renderer's own version, and the build of the program drawing it (none off Linux).
fn key(book_key: u64, faces_print: u64) u64 {
    var id_buffer: [crash.build_id_bytes_max]u8 = undefined;
    const build = std.hash.Wyhash.hash(0, crash.build_id(&id_buffer));
    return digest.of_numbers(0, &.{ book_key, faces_print, cover.drawn_by, build });
}

/// The page saved under `store`'s key, read whole into `alloc`, which keeps it: null
/// when there's none, or it's damaged.
pub fn load(store: *Store, alloc: std.mem.Allocator) ?Shown {
    assert(store.path.len > 0);
    assert(store.held == null); // Read once, as the book opens
    const data = file.read_whole(alloc, store.path) catch return null;
    const shown = decode(data, store.key) orelse {
        alloc.free(data);
        return null;
    };
    store.held = shown.index;
    return shown;
}

/// The page saved in `data` under `want_key`: null when it's another's, or its lengths
/// don't add up. Its pixels are checked as they're unpacked (`unpack`).
// Assertions: it reads a file from the drive, outside data.
fn decode(data: []const u8, want_key: u64) ?Shown {
    if (data.len < header_len) return null;
    if (!file_format.holds(data, want_key)) return null;
    const header = std.mem.bytesToValue(Header, data[0..header_len]);
    if (data.len - header_len != header.packed_len) return null;
    if (header.width == 0 or header.height == 0) return null;
    return .{
        .index = header.index,
        .width = header.width,
        .height = header.height,
        .device = matrix_of(header.device),
        .packed_bytes = data[header_len..],
    };
}

/// Page `index` of `view`'s book saved under `store`, as `view` shows it on a page
/// `width` by `height`, drawn in `budget` and packed in `alloc`, let go of after: when
/// the file on the drive holds another, and the page is drawn whole. Not saved only
/// costs drawing it when the book opens again.
pub fn save(
    store: *Store,
    alloc: std.mem.Allocator,
    view: *render_view.View,
    budget: *memory.Budget,
    index: u32,
    size: Size,
) void {
    assert(index < view.doc.pages.len);
    assert(size.width == view.area.width);
    if (store.held == index) return; // Saved already
    const pixels = alloc.alloc(u8, size.width * size.height) catch return;
    defer alloc.free(pixels);
    const page: Page = .{
        .buf = pixels,
        .width = size.width,
        .height = size.height,
        .stride = size.width,
    };
    const showing = view.show(budget, index, page);
    // Not drawn whole: drawn again when it's next shown, which may draw it all
    if (showing.drawn) |drawn| _ = drawn catch return;
    const packed_bytes = pack(alloc, pixels) catch return;
    defer alloc.free(packed_bytes);
    const header: Header = .{
        .head = file_format.head(store.key),
        .index = index,
        .width = size.width,
        .height = size.height,
        .packed_len = @intCast(packed_bytes.len),
        .device = numbers_of(showing.device),
    };
    if (!file.write_parts(store.path, &.{ std.mem.asBytes(&header), packed_bytes })) return;
    store.held = index;
}

/// The pixels of a page saved and shown: its width and height.
pub const Size = struct { width: u32, height: u32 };

/// Page `index` put into `page` as `shown` holds it, and where `view` shows it, worked
/// out in `budget`, for its words: null when `shown` is another page's, placed otherwise
/// than it's placed now, or doesn't unpack, or nothing of the page is on the screen, for
/// it to be drawn instead.
pub fn put(
    shown: Shown,
    view: *render_view.View,
    budget: *memory.Budget,
    index: u32,
    page: Page,
) ?render_view.Placed {
    assert(index < view.doc.pages.len);
    assert(page.width == view.area.width);
    if (shown.index != index) return null;
    const placed = view.place(budget, index);
    if (placed.held == null) return null;
    // Placed otherwise now, as a page measured since it was saved is: its words would
    // be looked for where they aren't
    if (!std.meta.eql(placed.device, shown.device)) return null;
    if (!unpack(shown, page)) return null;
    return placed;
}

/// `shown`'s pixels unpacked into `page`, whose size it must be: false for one of
/// another size, or packed bytes that don't make the page's pixels exactly, `page`
/// then left as it may be.
// Assertions: it reads a file from the drive, outside data.
fn unpack(shown: Shown, page: Page) bool {
    if (shown.width != page.width or shown.height != page.height) return false;
    if (page.stride != page.width) return false;
    const pixels = page.buf[0 .. page.width * page.height];
    const source = shown.packed_bytes;
    var from: u32 = 0;
    var at: u32 = 0;
    // Bounded: each token is a byte of the file at least
    while (from < source.len) {
        const token = source[from];
        from += 1;
        if (token < literal_most) {
            const count = @as(u32, token) + 1;
            if (source.len - from < count or pixels.len - at < count) return false;
            @memcpy(pixels[at..][0..count], source[from..][0..count]);
            from += count;
            at += count;
        } else {
            const count = @as(u32, token - literal_most) + 1;
            if (from == source.len or pixels.len - at < count) return false;
            @memset(pixels[at..][0..count], source[from]);
            from += 1;
            at += count;
        }
    }
    return at == pixels.len;
}

/// `pixels` packed in runs into `alloc`: a run of `run_least` or more of one byte as
/// one, the bytes between as they are.
fn pack(alloc: std.mem.Allocator, pixels: []const u8) error{OutOfMemory}![]u8 {
    assert(pixels.len > 0);
    assert(pixels.len <= std.math.maxInt(u32));
    // At worst every byte as it is, a token for each `token_bytes_most`
    const most = pixels.len + pixels.len / token_bytes_most + 1;
    const out = try alloc.alloc(u8, most);
    var length: u32 = 0;
    var at: u32 = 0;
    var literal_from: u32 = 0;
    const total: u32 = @intCast(pixels.len);
    while (at < total) {
        const run = run_at(pixels, at);
        if (run < run_least) {
            at += 1;
            if (at - literal_from == token_bytes_most) {
                length = put_literal(out, length, pixels[literal_from..at]);
                literal_from = at;
            }
            continue;
        }
        if (at > literal_from) length = put_literal(out, length, pixels[literal_from..at]);
        out[length] = @intCast(literal_most + run - 1);
        out[length + 1] = pixels[at];
        length += 2;
        at += run;
        literal_from = at;
    }
    if (at > literal_from) length = put_literal(out, length, pixels[literal_from..at]);
    assert(length <= most);
    return alloc.realloc(out, length) catch out[0..length];
}

/// How many bytes from `at` repeat `pixels[at]`, it among them: `token_bytes_most` at
/// most.
fn run_at(pixels: []const u8, at: u32) u32 {
    assert(at < pixels.len);
    const end: u32 = @intCast(@min(pixels.len, @as(u64, at) + token_bytes_most));
    var to = at + 1;
    while (to < end and pixels[to] == pixels[at]) to += 1;
    assert(to - at <= token_bytes_most);
    return to - at;
}

/// `bytes`, `token_bytes_most` at most, put as they are into `out` at `length`: where
/// what's put ends.
fn put_literal(out: []u8, length: u32, bytes: []const u8) u32 {
    assert(bytes.len > 0);
    assert(bytes.len <= token_bytes_most);
    out[length] = @intCast(bytes.len - 1);
    @memcpy(out[length + 1 ..][0..bytes.len], bytes);
    return length + 1 + @as(u32, @intCast(bytes.len));
}

/// The PDFs whose pages the print stands for.
const test_pdfs = [_][]const u8{
    @embedFile("../../pdf/testdata/plain.pdf"),
    @embedFile("../../testdata/pages.pdf"),
};

/// The area the print's pages are shown in: of no device in particular, so every
/// layout's tests agree. Its paper at the sides and the foot, and above.
const print_area: render_view.Area = .{ .width = 300, .height = 400, .side = 8, .top = 24 };

/// Page `index` of the PDF `data` shown in `print_area` as the reader shows it, its
/// view opened in `alloc`, its work in `budget`, packed as `save` packs it.
fn shown_packed(
    alloc: std.mem.Allocator,
    budget: *memory.Budget,
    data: []const u8,
    index: u32,
) ![]u8 {
    assert(data.len > 0);
    const doc = try pdf_document.Document.open(alloc, data, "");
    const ink = try alloc.alloc(?page_ink.Shape, doc.pages.len);
    @memset(ink, null); // None from its text: its box found from its pages drawn
    const faces: stand_in_faces.Faces = .{ .cjk = null };
    var view = try render_view.View.open(
        alloc,
        test_decoders,
        doc,
        faces,
        ink,
        null,
        print_area,
        budget,
    );
    const pixels = try alloc.alloc(u8, print_area.width * print_area.height);
    const page: Page = .{
        .buf = pixels,
        .width = print_area.width,
        .height = print_area.height,
        .stride = print_area.width,
    };
    _ = view.show(budget, index, page);
    assert(index < doc.pages.len);
    return pack(alloc, pixels);
}

/// What the test PDFs' first pages show, as one number: their packed pixels hashed.
fn print_of(alloc: std.mem.Allocator, budget: *memory.Budget) !u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (test_pdfs) |data| hasher.update(try shown_packed(alloc, budget, data, 0));
    return hasher.final();
}

/// The tests' decoders: the testing allocator, as large a workspace as the app's.
const test_decoders: workspace.Memory = .{
    .parent = std.testing.allocator,
    .limit = workspace.bytes_max,
};

/// A budget for a test's pages, in `region`.
fn test_budget(region: *memory.Region) memory.Budget {
    return .{ .name = "shown store test", .region = region, .limit = region.bytes.len };
}

test "what the test PDFs show is what saved pages were made by" {
    // A change to what a PDF's page shows changes this: raise `version`, so no page
    // saved by the code before is shown, and record the new print in `made_by_print`
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var region = try memory.Region.reserve("shown store test", .bump, 8 << 20);
    defer region.release();
    var budget = test_budget(&region);
    const print = try print_of(arena.allocator(), &budget);
    try saved_file.expect_print("shown_store", made_by_print, print);
}

test "pixels packed unpack to themselves; damaged ones, or another size, as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var prng = std.Random.DefaultPrng.init(0x73686f77);
    const random = prng.random();
    const width = 97;
    const height = 31;
    const pixels = try alloc.alloc(u8, width * height);
    // Runs of every length, paper and ink, and noise between
    for (pixels, 0..) |*pixel, i| {
        pixel.* = if (i % 300 < 200) 255 else if (i % 7 == 0) random.int(u8) else 0;
    }
    const packed_bytes = try pack(alloc, pixels);
    try std.testing.expect(packed_bytes.len < pixels.len);
    const out = try alloc.alloc(u8, width * height);
    const page: Page = .{ .buf = out, .width = width, .height = height, .stride = width };
    const shown: Shown = .{
        .index = 0,
        .width = width,
        .height = height,
        .device = .{},
        .packed_bytes = packed_bytes,
    };
    try std.testing.expect(unpack(shown, page));
    try std.testing.expectEqualSlices(u8, pixels, out);
    var short = shown;
    short.packed_bytes = packed_bytes[0 .. packed_bytes.len - 1];
    try std.testing.expect(!unpack(short, page));
    var wider = shown;
    wider.width = width + 1;
    try std.testing.expect(!unpack(wider, page));
}

test "a page saved reads back as shown, put where it's placed; under another key, none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var region = try memory.Region.reserve("shown store test", .bump, 8 << 20);
    defer region.release();
    var budget = test_budget(&region);
    var path_buffer: [64]u8 = undefined;
    const path = try test_paths.file_path(&path_buffer, "shown");
    defer _ = calls.unlink(path); // Ignored: only /tmp is left fuller
    const data = test_pdfs[1];
    const doc = try pdf_document.Document.open(alloc, data, "");
    const ink = try alloc.alloc(?page_ink.Shape, doc.pages.len);
    @memset(ink, null);
    const faces: stand_in_faces.Faces = .{ .cjk = null };
    var view = try render_view.View.open(
        alloc,
        test_decoders,
        doc,
        faces,
        ink,
        null,
        print_area,
        &budget,
    );
    var store: Store = .{ .path = path, .key = 7 };
    const size: Size = .{ .width = print_area.width, .height = print_area.height };
    save(&store, alloc, &view, &budget, 0, size);
    try std.testing.expectEqual(@as(?u32, 0), store.held);
    var again: Store = .{ .path = path, .key = 7 };
    const back = load(&again, alloc).?;
    try std.testing.expectEqual(@as(u32, 0), back.index);
    const out = try alloc.alloc(u8, size.width * size.height);
    const page: Page = .{
        .buf = out,
        .width = size.width,
        .height = size.height,
        .stride = size.width,
    };
    try std.testing.expect(unpack(back, page));
    const fresh = try alloc.alloc(u8, size.width * size.height);
    const drawn: Page = .{
        .buf = fresh,
        .width = size.width,
        .height = size.height,
        .stride = size.width,
    };
    _ = view.show(&budget, 0, drawn);
    try std.testing.expectEqualSlices(u8, fresh, out);
    // Put where it's placed as saved; placed otherwise now, as a page measured since,
    // drawn instead: once, its words were found where the page no longer was
    try std.testing.expect(put(back, &view, &budget, 0, page) != null);
    var moved = back;
    moved.device.e += 1;
    try std.testing.expect(put(moved, &view, &budget, 0, page) == null);
    var stale: Store = .{ .path = path, .key = 8 };
    try std.testing.expect(load(&stale, alloc) == null);
}
