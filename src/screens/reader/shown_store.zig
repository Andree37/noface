//! The page a book laid out by its file (a PDF) was left on, as its view drew it, saved
//! beside its state as it closes, so opening it again shows the page from the drive:
//! drawing it makes every letter afresh. What it depends on is in docs/SAVED_DATA.md.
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

/// Raised when what a saved page holds, or how it's written, changes.
const version: u32 = 2;

/// A saved page's kind and version, keyed by `Store.key`.
const file_format: saved_file.Format = .{ .magic = "NFSP".*, .version = version };

/// The print of the test PDFs' pages as shown and saved (`print_of`) by the code that made
/// `version`'s files, recorded with `version` and raised with it.
const made_by_print: u64 = 0x1565a36e594e9935;

/// Pixels are packed as tokens. One below this has that many bytes and one more after it as
/// they are; one from it up repeats the byte after it, that many past this and one more.
const literal_most: u8 = 1 << 7;
/// The most bytes one token stands for, either way.
const token_bytes_most: u32 = literal_most;
/// The fewest repeated bytes packed as a run: two take a run's two bytes either way.
const run_least: u32 = 3;

comptime {
    assert(token_bytes_most + literal_most - 1 <= std.math.maxInt(u8) + 1);
    assert(run_least > 1);
}

/// Where a book's saved page is, the key it's saved under, and which page the file on the
/// drive holds: null while none is known for this key.
pub const Store = struct {
    path: [:0]const u8,
    key: u64,
    held: ?u32 = null,
};

/// A page as saved: which page it is, its size, and its pixels packed, in memory the book
/// keeps while it's open.
pub const Shown = struct {
    index: u32,
    width: u32,
    height: u32,
    /// How its pixels were placed (`render_view.Placed.device`).
    device: Matrix,
    packed_bytes: []const u8,
};

/// A file's start: the page it holds, its size, and the matrix it was placed by, from a to
/// f. Its pixels' packed bytes follow.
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

/// What a saved page depends on but `version`: the book and its screen, the stand-in faces,
/// the renderer's version and the program's build (none off Linux).
fn key(book_key: u64, faces_print: u64) u64 {
    var id_buffer: [crash.build_id_bytes_max]u8 = undefined;
    const build = std.hash.Wyhash.hash(0, crash.build_id(&id_buffer));
    return digest.of_numbers(0, &.{ book_key, faces_print, cover.drawn_by, build });
}

/// The page saved under `store`'s key, read whole into `alloc`, which keeps it: null
/// when there's none, or it's damaged.
pub fn load(store: *Store, alloc: std.mem.Allocator) ?Shown {
    assert(store.path.len > 0);
    assert(store.held == null);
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

/// Saves page `index` as `view` shows it, drawn in `budget` and packed in `alloc`, once,
/// and only drawn whole. Unsaved, it's drawn at the next opening.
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
    if (store.held == index) return;
    const pixels = alloc.alloc(u8, size.width * size.height) catch return;
    defer alloc.free(pixels);
    const page: Page = .{
        .buf = pixels,
        .width = size.width,
        .height = size.height,
        .stride = size.width,
    };
    const showing = view.show(budget, index, page);
    if (showing.drawn) |drawn| _ = drawn catch return;
    const packed_bytes = pack(alloc, pixels) catch return;
    defer alloc.free(packed_bytes);
    const header: Header = .{
        .head = file_format.head(store.key),
        .index = index,
        .width = size.width,
        .height = size.height,
        .packed_len = @intCast(packed_bytes.len),
        .device = showing.device.numbers(),
    };
    if (!file.write_parts(store.path, &.{ std.mem.asBytes(&header), packed_bytes })) return;
    store.held = index;
}

/// The pixels of a page saved and shown: its width and height.
pub const Size = struct { width: u32, height: u32 };

/// Page `index` put into `page` from `shown`, and where `view` places it, for its words.
/// Null when `shown` isn't that page as it's placed now, for it to be drawn.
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
    const placed_as_saved = std.meta.eql(placed.device, shown.device);
    if (!placed_as_saved) return null;
    if (!unpack(shown, page)) return null;
    return placed;
}

/// `shown`'s pixels unpacked into `page`: false for one of another size, or packed bytes
/// that don't make its pixels exactly, `page` then left as it may be.
fn unpack(shown: Shown, page: Page) bool {
    if (shown.width != page.width or shown.height != page.height) return false;
    if (page.stride != page.width) return false;
    const pixels = page.buf[0 .. page.width * page.height];
    const source = shown.packed_bytes;
    var from: u32 = 0;
    var at: u32 = 0;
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

/// `pixels` packed in tokens into `alloc`: `run_least` or more of one byte as a run, the
/// bytes between as they are.
fn pack(alloc: std.mem.Allocator, pixels: []const u8) error{OutOfMemory}![]u8 {
    assert(pixels.len > 0);
    assert(pixels.len <= std.math.maxInt(u32));
    const literal_tokens_most = pixels.len / token_bytes_most + 1;
    const most = pixels.len + literal_tokens_most;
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

/// How many bytes from `at` repeat `pixels[at]`, it among them, up to `token_bytes_most`.
fn run_at(pixels: []const u8, at: u32) u32 {
    assert(at < pixels.len);
    const end: u32 = @intCast(@min(pixels.len, @as(u64, at) + token_bytes_most));
    var to = at + 1;
    while (to < end and pixels[to] == pixels[at]) to += 1;
    assert(to - at <= token_bytes_most);
    return to - at;
}

/// Puts `bytes`, `token_bytes_most` at most, as they are into `out` at `length`, and
/// answers where they end.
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

/// The area the print's pages are shown in, no device's, so every layout's tests agree.
const print_area: render_view.Area = .{ .width = 300, .height = 400, .side = 8, .top = 24 };

/// Page `index` of the PDF `data` shown in `print_area` as the reader shows it, its view
/// opened in `alloc`, its work in `budget`, packed as `save` packs it.
fn shown_packed(
    alloc: std.mem.Allocator,
    budget: *memory.Budget,
    data: []const u8,
    index: u32,
) ![]u8 {
    assert(data.len > 0);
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
    defer _ = calls.unlink(path);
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
    try std.testing.expect(put(back, &view, &budget, 0, page) != null);
    var moved = back;
    moved.device.e += 1;
    try std.testing.expect(put(moved, &view, &budget, 0, page) == null);
    var stale: Store = .{ .path = path, .key = 8 };
    try std.testing.expect(load(&stale, alloc) == null);
}
