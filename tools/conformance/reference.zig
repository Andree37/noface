//! The reference the suites' pictures are compared with: macOS's own CoreGraphics,
//! which draws a PDF's page and decodes a PNG with code that is neither noface's nor
//! under the GPL. A small Swift program, kept here as its source, is built into the
//! cache the first time it's needed (`swiftc`, from Xcode's command line tools) and run
//! once for each picture. It writes the width and height, then two bytes a pixel: its
//! gray, made from the colour with the weights noface uses, and whether that gray is
//! known (a pixel CoreGraphics only gave premultiplied by a small alpha isn't).
const std = @import("std");
const common = @import("common.zig");
const driver = @import("driver.zig");
const assert = std.debug.assert;

/// How long building the reference may take: the Swift compiler's first run is slow.
const build_timeout_ms = 300_000;
/// How long the reference may take for one picture.
const run_timeout_ms = 60_000;
/// The largest picture file read back.
const picture_bytes_max = 64 << 20;

/// The reference program. A PNG's samples are read as the file holds them, before any
/// colour management, as noface reads them: gray from colour by 77, 150 and 29 out of
/// 256, 16 bits taken to 8 by their high byte, alpha dropped. A PDF's page is drawn
/// whole in RGB on white and made gray by the same 77, 150 and 29 out of 256, as noface
/// makes every colour gray (gfx/decoded.zig `luma`), its fraction dropped.
const swift_source =
    \\import Foundation
    \\import CoreGraphics
    \\import ImageIO
    \\
    \\func fail(_ why: String) -> Never {
    \\    FileHandle.standardError.write((why + "\n").data(using: .utf8)!)
    \\    exit(1)
    \\}
    \\
    \\func save(_ path: String, _ w: Int, _ h: Int, _ pixels: [UInt8]) {
    \\    var out = Data("\(w) \(h)\n".utf8)
    \\    out.append(contentsOf: pixels)
    \\    if !FileManager.default.createFile(atPath: path, contents: out) { fail("cannot write") }
    \\}
    \\
    \\func sample(_ p: [UInt8], _ at: Int, _ bpc: Int, _ little: Bool) -> Int {
    \\    if bpc == 8 { return Int(p[at]) }
    \\    let hi = little ? p[at + 1] : p[at]
    \\    let lo = little ? p[at] : p[at + 1]
    \\    return Int(hi) << 8 | Int(lo)
    \\}
    \\
    \\func png(_ input: String, _ output: String) {
    \\    let url = URL(fileURLWithPath: input) as CFURL
    \\    guard let src = CGImageSourceCreateWithURL(url, nil),
    \\          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fail("refused") }
    \\    let w = img.width, h = img.height, bpc = img.bitsPerComponent, bpp = img.bitsPerPixel
    \\    guard bpc == 8 || bpc == 16 else { fail("depth \(bpc)") }
    \\    guard let data = img.dataProvider?.data, let base = CFDataGetBytePtr(data) else {
    \\        fail("no data")
    \\    }
    \\    let info = img.bitmapInfo
    \\    if info.contains(.floatComponents) { fail("float") }
    \\    let order = info.intersection(.byteOrderMask)
    \\    let little = order == .byteOrder16Little || order == .byteOrder32Little
    \\    let alpha = img.alphaInfo
    \\    let first = alpha == .first || alpha == .premultipliedFirst || alpha == .noneSkipFirst
    \\    let premul = alpha == .premultipliedFirst || alpha == .premultipliedLast
    \\    let model = img.colorSpace?.model ?? .unknown
    \\    let colours = model == .rgb ? 3 : 1
    \\    let hasAlpha = bpp / bpc > colours
    \\    var table = [UInt8]()
    \\    if model == .indexed, let space = img.colorSpace {
    \\        table = space.colorTable ?? []
    \\    } else if model != .rgb && model != .monochrome { fail("model \(model.rawValue)") }
    \\    let top = bpc == 8 ? 255 : 65535
    \\    let size = bpp / 8
    \\    var pixels = [UInt8](repeating: 0, count: w * h * 2)
    \\    for y in 0..<h {
    \\        for x in 0..<w {
    \\            let at = y * img.bytesPerRow + x * size
    \\            var p = [UInt8](repeating: 0, count: size)
    \\            for k in 0..<size { p[k] = base[at + k] }
    \\            if little && bpc == 8 && bpp == 32 { p.reverse() }
    \\            let wide = little && bpc == 16
    \\            let start = (hasAlpha && first) ? 1 : 0
    \\            var a = top
    \\            if hasAlpha { a = sample(p, (first ? 0 : colours) * bpc / 8, bpc, wide) }
    \\            var c = [Int](repeating: 0, count: colours)
    \\            for k in 0..<colours {
    \\                var v = sample(p, (start + k) * bpc / 8, bpc, wide)
    \\                if premul && a > 0 { v = min(top, v * top / a) }
    \\                c[k] = v
    \\            }
    \\            var gray: Int
    \\            if model == .indexed {
    \\                let i = c[0] * 3
    \\                let r = Int(table[i]), g = Int(table[i + 1]), b = Int(table[i + 2])
    \\                gray = (r * 77 + g * 150 + b * 29) >> 8
    \\            } else if colours == 3 {
    \\                let l = (c[0] * 77 + c[1] * 150 + c[2] * 29) >> 8
    \\                gray = bpc == 8 ? l : l >> 8
    \\            } else {
    \\                gray = bpc == 8 ? c[0] : c[0] >> 8
    \\            }
    \\            let known = !premul || a * 2 >= top
    \\            pixels[(y * w + x) * 2] = UInt8(gray)
    \\            pixels[(y * w + x) * 2 + 1] = known ? 1 : 0
    \\        }
    \\    }
    \\    save(output, w, h, pixels)
    \\}
    \\
    \\func pdf(_ input: String, _ page: Int, _ w: Int, _ h: Int, _ output: String) {
    \\    let url = URL(fileURLWithPath: input) as CFURL
    \\    guard let doc = CGPDFDocument(url), let pg = doc.page(at: page) else { fail("refused") }
    \\    let box = pg.getBoxRect(.cropBox)
    \\    let space = CGColorSpaceCreateDeviceRGB()
    \\    let bits = CGImageAlphaInfo.premultipliedLast.rawValue
    \\    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
    \\                              bytesPerRow: w * 4, space: space, bitmapInfo: bits) else {
    \\        fail("no context")
    \\    }
    \\    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    \\    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    \\    ctx.scaleBy(x: CGFloat(w) / box.width, y: CGFloat(h) / box.height)
    \\    ctx.translateBy(x: -box.minX, y: -box.minY)
    \\    ctx.drawPDFPage(pg)
    \\    guard let raw = ctx.data else { fail("no pixels") }
    \\    let p = raw.bindMemory(to: UInt8.self, capacity: w * h * 4)
    \\    var pixels = [UInt8](repeating: 0, count: w * h * 2)
    \\    for i in 0..<(w * h) {
    \\        let r = Double(p[i * 4]), g = Double(p[i * 4 + 1]), b = Double(p[i * 4 + 2])
    \\        pixels[i * 2] = UInt8(min(255.0, ((r * 77 + g * 150 + b * 29) / 256).rounded(.down)))
    \\        pixels[i * 2 + 1] = 1
    \\    }
    \\    save(output, w, h, pixels)
    \\}
    \\
    \\let args = CommandLine.arguments
    \\if args.count == 4 && args[1] == "png" {
    \\    png(args[2], args[3])
    \\} else if args.count == 7 && args[1] == "pdf" {
    \\    pdf(args[2], Int(args[3]) ?? 1, Int(args[4]) ?? 1, Int(args[5]) ?? 1, args[6])
    \\} else {
    \\    fail("usage: noface-ref png <in> <out> | pdf <in> <page> <w> <h> <out>")
    \\}
;

/// The reference program's path in the cache, built from `swift_source` when it's
/// missing or its source has changed since.
pub fn built(ctx: *const common.Context) ![]const u8 {
    assert(ctx.cache.len > 0);
    assert(swift_source.len > 0);
    const source = try ctx.path(&.{ "bin", "coregraphics.swift" });
    const program = try ctx.path(&.{ "bin", "coregraphics" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(ctx.io, try ctx.path(&.{"bin"}));
    const kept = cwd.readFileAlloc(ctx.io, source, ctx.gpa, .limited(1 << 20)) catch "";
    const current = std.mem.eql(u8, kept, swift_source);
    if (current and exists(ctx, program)) return program;
    try cwd.writeFile(ctx.io, .{ .sub_path = source, .data = swift_source });
    std.debug.print("building the CoreGraphics reference (swiftc)\n", .{});
    try driver.must(ctx, .{
        .argv = &.{ "swiftc", "-O", source, "-o", program },
        .timeout_ms = build_timeout_ms,
    });
    assert(exists(ctx, program));
    return program;
}

fn exists(ctx: *const common.Context, path: []const u8) bool {
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch return false;
    return true;
}

/// A picture the reference wrote: its size and, for each pixel, its gray and whether
/// that's known.
pub const Picture = struct {
    width: u32,
    height: u32,
    pairs: []const u8,

    pub fn gray(p: *const Picture, index: u32) u8 {
        assert(index < p.width * p.height);
        return p.pairs[index * 2];
    }

    pub fn known(p: *const Picture, index: u32) bool {
        assert(index < p.width * p.height);
        return p.pairs[index * 2 + 1] != 0;
    }
};

/// Runs the reference with `arguments` (after the program), which writes its picture
/// to `out`, the last of them, and reads that back. Null when it refused the file
/// (the reason in `why`) or wrote something unreadable.
pub fn picture(
    ctx: *const common.Context,
    program: []const u8,
    arguments: []const []const u8,
    why: *[]const u8,
) !?Picture {
    assert(arguments.len > 1);
    assert(program.len > 0);
    const argv = try std.mem.concat(ctx.gpa, []const u8, &.{ &.{program}, arguments });
    const outcome = driver.run_one(ctx, &.{ .argv = argv, .timeout_ms = run_timeout_ms });
    if (!outcome.succeeded()) {
        why.* = std.mem.trim(u8, outcome.stderr, " \n");
        if (why.*.len == 0) why.* = @tagName(outcome.ending);
        return null;
    }
    const out = arguments[arguments.len - 1];
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(ctx.io, out, ctx.gpa, .limited(picture_bytes_max));
    // Ignored: a reference file left behind is only space in the cache
    cwd.deleteFile(ctx.io, out) catch {};
    return parsed(bytes);
}

/// The picture in `bytes`: "width height\n", then two bytes a pixel.
fn parsed(bytes: []const u8) ?Picture {
    const line_end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, bytes[0..line_end], ' ');
    const width = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
    const height = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
    const pairs = bytes[line_end + 1 ..];
    if (@as(u64, width) * height * 2 != pairs.len) return null;
    const p: Picture = .{ .width = width, .height = height, .pairs = pairs };
    assert(p.pairs.len == @as(u64, p.width) * p.height * 2);
    return p;
}

/// How far noface's gray picture is from the reference's, pixel by pixel, over the
/// pixels the reference knows.
pub const Pixels = struct {
    compared: u32 = 0,
    /// Pixels further from the reference's than the tolerance.
    off: u32 = 0,
    most: u8 = 0,
};

pub fn compare_pixels(ours: []const u8, theirs: *const Picture, tolerance: u8) Pixels {
    assert(ours.len == @as(u64, theirs.width) * theirs.height);
    assert(tolerance < 255);
    var result: Pixels = .{};
    for (ours, 0..) |value, index| {
        if (!theirs.known(@intCast(index))) continue;
        const other = theirs.gray(@intCast(index));
        const apart: u8 = if (value > other) value - other else other - value;
        result.compared += 1;
        result.most = @max(result.most, apart);
        if (apart > tolerance) result.off += 1;
    }
    assert(result.off <= result.compared);
    return result;
}

/// How far two pages are apart, as an eye sees them: each picture averaged in square
/// blocks (so dithering and a pixel's shift don't count), and the blocks compared for
/// whether either has ink at all, and for grays far apart. noface draws text darker
/// than it's given, on purpose (render/page.zig `text_gray`), and in its own face
/// where a font isn't embedded, so a block's gray alone would flag every page of text.
pub const Blocks = struct {
    count: u32 = 0,
    /// Blocks with ink in either drawing.
    inked: u32 = 0,
    /// Of those, the blocks with ink in one drawing and none in the other, or grays
    /// further apart than `block_far`.
    off: u32 = 0,
    /// The mean difference of a block's gray over all blocks, 0 to 255.
    mean: f32 = 0,

    /// The share of inked blocks that differ, 0 to 1.
    pub fn off_share(b: *const Blocks) f32 {
        assert(b.off <= b.inked);
        assert(b.inked <= b.count);
        if (b.inked == 0) return 0;
        return @as(f32, @floatFromInt(b.off)) / @as(f32, @floatFromInt(b.inked));
    }
};

/// A block's side in pixels; the lightest a block's mean may be and still hold ink;
/// how far two blocks' grays may be before they differ, black and white past halfway.
pub const block_side = 12;
pub const block_ink_below = 235;
pub const block_far = 128;

pub fn compare_blocks(ours: []const u8, theirs: *const Picture) Blocks {
    assert(ours.len == @as(u64, theirs.width) * theirs.height);
    assert(theirs.width > 0);
    var result: Blocks = .{};
    var total: f64 = 0;
    const across = theirs.width / block_side;
    const down = theirs.height / block_side;
    for (0..down) |by| {
        for (0..across) |bx| {
            const x: u32 = @intCast(bx * block_side);
            const y: u32 = @intCast(by * block_side);
            const ours_mean = block_mean_ours(ours, theirs.width, x, y);
            const theirs_mean = block_mean_theirs(theirs, x, y);
            const apart = @abs(ours_mean - theirs_mean);
            total += apart;
            result.count += 1;
            const ours_inked = ours_mean < block_ink_below;
            const theirs_inked = theirs_mean < block_ink_below;
            if (!ours_inked and !theirs_inked) continue;
            result.inked += 1;
            if (ours_inked != theirs_inked or apart > block_far) result.off += 1;
        }
    }
    if (result.count > 0) result.mean = @floatCast(total / @as(f64, @floatFromInt(result.count)));
    assert(result.off <= result.inked);
    return result;
}

fn block_mean_ours(pixels: []const u8, width: u32, x: u32, y: u32) f32 {
    assert(x + block_side <= width);
    var sum: u32 = 0;
    for (0..block_side) |row| {
        const start = (y + row) * width + x;
        for (pixels[start..][0..block_side]) |value| sum += value;
    }
    assert(sum <= 255 * block_side * block_side);
    return @as(f32, @floatFromInt(sum)) / (block_side * block_side);
}

fn block_mean_theirs(p: *const Picture, x: u32, y: u32) f32 {
    assert(x + block_side <= p.width);
    var sum: u32 = 0;
    for (0..block_side) |row| {
        for (0..block_side) |column| {
            sum += p.gray(@intCast((y + row) * p.width + x + column));
        }
    }
    assert(sum <= 255 * block_side * block_side);
    return @as(f32, @floatFromInt(sum)) / (block_side * block_side);
}

test "a picture is read back as the reference writes it" {
    const bytes = "2 1\n" ++ [_]u8{ 10, 1, 200, 0 };
    const p = parsed(bytes).?;
    try std.testing.expectEqual(@as(u32, 2), p.width);
    try std.testing.expectEqual(@as(u8, 200), p.gray(1));
    try std.testing.expect(!p.known(1));
    const near = compare_pixels(&.{ 12, 0 }, &p, 4);
    try std.testing.expectEqual(@as(u32, 1), near.compared);
    try std.testing.expectEqual(@as(u32, 0), near.off);
    try std.testing.expect(parsed("2 1\n\x00") == null);
}
