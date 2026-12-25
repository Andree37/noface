//! Times a PDF page's content walk (src/pdf/walk.zig) on this computer or on the
//! device, for the work it charges a page (`turn_work`, `byte_work`): pages each of
//! one kind of operator that draws nothing, made in memory, each read for its text
//! (pdf/text.zig `chars`) and drawn as the reader shows it (render/view.zig `show`).
//! For each kind it prints the turns and bytes the page walks, and the nanoseconds a
//! turn takes read and drawn, past an empty page's, then what a piece of a page's work
//! is on the device (model/device.zig `draw_work_per_ms`): a turn's and a byte's cost
//! are those turned into pieces. Nothing is read from or written to a file.
//!
//! Usage: walk_bench
//! Built by `zig build tools`: zig-out/bin/walk_bench_host for this computer, and
//! zig-out/bin/walk_bench_safe for the device with the app's own safety checks, as the
//! app is built and as the walk's costs are measured.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;

const pdf = struct {
    const document = core.pdf_document;
    const text = core.pdf_text;
    const place = core.pdf_place;
    const view = core.pdf_view;
    const files = core.pdf_test_files;
};
const memory = core.memory;
const Page = core.page.Page;

/// The content of each kind's page, past its last line: a page's worth on the device in
/// a fraction of its time, within what a page's walk may do, so the walk reads it to
/// its end, read and drawn, in a few megabytes.
const page_bytes = 256 << 10;
/// Each page read and drawn this many times, the quickest kept: the first may fault
/// its memory in.
const runs = 3;
/// What every page ends with, the last character a whole walk places.
const last_line = "BT /F1 12 Tf 3 Tr (z) Tj ET\n";
const last_char = 'z';

/// A kind of page: the line its content repeats, and the turns the walk takes on one.
const Kind = struct { name: []const u8, line: []const u8, turns: u32 };

/// The glyphs of a line of invisible text: placed and collected, none drawn.
const glyphs_a_line = 100;
const glyphs_line: [glyphs_a_line]u8 = @splat('a');

const kinds = [_]Kind{
    .{ .name = "q Q", .line = "q Q\n", .turns = 2 },
    .{ .name = "BT ET", .line = "BT ET\n", .turns = 2 },
    .{ .name = "cm", .line = "1 0 0 1 0 0 cm\n", .turns = 1 },
    .{ .name = "w", .line = "1 w\n", .turns = 1 },
    .{ .name = "g", .line = "0.5 g\n", .turns = 1 },
    .{ .name = "m n", .line = "0 0 m n\n", .turns = 2 },
    .{ .name = "l (decimals)", .line = "432.12 567.89 m 401.5 12.25 l n\n", .turns = 3 },
    .{ .name = "unknown", .line = "xx\n", .turns = 1 },
    .{
        .name = "32 numbers q",
        .line = "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 " ++
            "28 29 30 31 32 q\n",
        .turns = 1,
    },
    .{
        .name = "glyphs",
        .line = "BT /F1 12 Tf 3 Tr (" ++ glyphs_line ++ ") Tj ET\n",
        .turns = 5 + glyphs_a_line, // BT, Tf, Tr, Tj and ET, and a turn a glyph
    },
};

/// What one page took: its turns and bytes, and the quickest of its runs, read and
/// drawn, in nanoseconds.
const Timed = struct { turns: u64, bytes: u64, text_ns: u64, draw_ns: u64 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    core.decoder_memory.use(try core.setup.decoders());
    // Reserved once and kept to the end, as noface keeps its regions
    var region = try memory.Region.reserve("pages", .bump, core.setup.region_bytes.pages);
    const limit = region.bytes.len;
    var budget: memory.Budget = .{ .name = "pdf page", .region = &region, .limit = limit };
    const area = pdf.place.device_area();
    const screen = try gpa.alloc(u8, area.width * area.height);
    assert(region.empty());
    var buffer: [1 << 12]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const w = &writer.interface;
    const empty = try timed_page(&budget, screen, "", 0);
    const work_per_ms = core.device.draw_work_per_ms(core.device.target);
    const piece_ns = std.time.ns_per_ms / @as(f64, @floatFromInt(work_per_ms));
    assert(piece_ns > 0);
    try w.print("walk_bench: {d} KB a page, the quickest of {d} runs, past an empty page's " ++
        "{d:.2} ms read and {d:.2} ms drawn\n\n", .{
        page_bytes >> 10, runs, ns_ms(empty.text_ns), ns_ms(empty.draw_ns),
    });
    try w.print("{s:<14} {s:>8} {s:>9} {s:>10} {s:>12} {s:>12}\n", .{
        "kind", "turns", "bytes", "bytes/turn", "read ns/turn", "drawn ns/turn",
    });
    for (kinds) |kind| {
        const timed = try timed_page(&budget, screen, kind.line, kind.turns);
        try print_kind(w, kind, timed, empty);
    }
    try w.print("\na piece of a page's work on this device: {d:.1} ns " ++
        "(model/device.zig draw_work_per_ms)\n", .{piece_ns});
    try w.flush();
}

/// The page of `line` over and over, to `page_bytes`, then `last_line`, read and drawn
/// `runs` times each in `budget`, on `screen`: each walked whole, its last character
/// placed, its quickest times kept. `turns` is the walk's turns on one `line`.
fn timed_page(budget: *memory.Budget, screen: []u8, line: []const u8, turns: u32) !Timed {
    assert(line.len <= page_bytes);
    assert(turns > 0 or line.len == 0);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const lines: u32 = if (line.len == 0) 0 else @intCast(page_bytes / line.len);
    const content = try alloc.alloc(u8, lines * line.len + last_line.len);
    for (0..lines) |i| @memcpy(content[i * line.len ..][0..line.len], line);
    @memcpy(content[content.len - last_line.len ..], last_line);
    const data = try pdf.files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R " ++
            "/Resources << /Font << /F1 << /Type /Font /Subtype /Type1 " ++
            "/BaseFont /Courier >> >> >> >>",
        try std.fmt.allocPrint(alloc, "<< /Length {d} >>\nstream\n{s}\nendstream", .{
            content.len, content,
        }),
    });
    const doc = try pdf.document.Document.open(alloc, data, "");
    budget.reset(.keep);
    const no_ink = try alloc.alloc(?core.page_ink.Shape, doc.pages.len);
    @memset(no_ink, null);
    const area = pdf.place.device_area();
    const lent = core.decoder_memory.lent();
    var view = try pdf.view.View.open(alloc, lent, doc, .{}, no_ink, null, area, budget);
    if (view.book == null) view.find_book(budget);
    _ = view.measure(budget, 0); // Measured once, as the reader does, never timed
    const page: Page = .{
        .buf = screen,
        .width = area.width,
        .height = area.height,
        .stride = area.width,
    };
    var timed: Timed = .{
        .turns = @as(u64, lines) * turns + 5, // `last_line`'s turns
        .bytes = content.len,
        .text_ns = std.math.maxInt(u64),
        .draw_ns = std.math.maxInt(u64),
    };
    for (0..runs) |_| {
        budget.reset(.keep);
        const t0 = core.os.now_us();
        const read = try pdf.text.chars(&view.doc, budget.allocator(), view.doc.pages[0]);
        const t1 = core.os.now_us();
        if (read.len == 0 or read[read.len - 1].code_point != last_char) return error.NotWhole;
        budget.reset(.keep);
        const t2 = core.os.now_us();
        const showing = view.show(budget, 0, page);
        const t3 = core.os.now_us();
        const drawn = try (showing.drawn orelse return error.NotShown);
        if (drawn.len != read.len) return error.NotWhole; // Drawn as far as it's read
        timed.text_ns = @min(timed.text_ns, (t1 - t0) * std.time.ns_per_us);
        timed.draw_ns = @min(timed.draw_ns, (t3 - t2) * std.time.ns_per_us);
    }
    assert(timed.text_ns < std.math.maxInt(u64));
    return timed;
}

/// Kind `kind`'s line of the table: its page's times past the empty page's, `empty`,
/// a turn at a time.
fn print_kind(w: *std.Io.Writer, kind: Kind, timed: Timed, empty: Timed) !void {
    assert(timed.turns > empty.turns);
    assert(timed.bytes > empty.bytes);
    const turns: f64 = @floatFromInt(timed.turns - empty.turns);
    const bytes: f64 = @floatFromInt(timed.bytes - empty.bytes);
    const text_ns: f64 = @floatFromInt(timed.text_ns -| empty.text_ns);
    const draw_ns: f64 = @floatFromInt(timed.draw_ns -| empty.draw_ns);
    try w.print("{s:<14} {d:>8} {d:>9} {d:>10.2} {d:>12.1} {d:>12.1}\n", .{
        kind.name, timed.turns, timed.bytes, bytes / turns, text_ns / turns, draw_ns / turns,
    });
}

fn ns_ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}
