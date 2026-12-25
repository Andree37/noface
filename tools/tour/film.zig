//! The tour's GIF made from a recording of the Kindle's screen and the marks the tour's
//! script wrote (recording.zig): each part of the recording under its caption's band, in
//! the panel's 16 grays, at the speed it was recorded at, but for a still screen, shown
//! no longer than `hold_us_max`, or `last_hold_us_max` for the screen a part ends on,
//! and a part marked to be shown faster. A part where a
//! still screen was a wait for the web, cut short, says so in its band, as does one shown
//! faster, so the GIF never passes off a wait or a speed as noface's.
const std = @import("std");
const assert = std.debug.assert;
const gif = @import("gif.zig");
const recording = @import("recording.zig");
const caption = @import("caption.zig");
const Mark = recording.Mark;

/// The longest a still screen is shown: time to take it in, a part's caption staying
/// over the several screens it shows, not the pauses between the script's taps.
const hold_us_max = 1_000 * std.time.us_per_ms;
/// The longest the still screen a part ends on is shown: its result, held long enough to
/// read with its caption before the next part's.
const last_hold_us_max = 1_800 * std.time.us_per_ms;
/// A still screen longer than this is a wait for the web, cut short, which its band says:
/// tools/e2e/tour.e2e waits on a still screen for less.
const waited_us_min = 4_000 * std.time.us_per_ms;
/// The shortest a frame is shown: browsers show a GIF frame of under two hundredths of a
/// second for a tenth, so a shorter one gives its place to the next.
const frame_us_min = 20 * std.time.us_per_ms;
const us_per_cs = 10 * std.time.us_per_ms;
/// Read from the recording at a time: a few frames.
const read_buffer_bytes = 4 << 20;
const write_buffer_bytes = 1 << 20;

comptime {
    assert(hold_us_max / us_per_cs <= std.math.maxInt(u16)); // A hold fits a frame's delay
    assert(frame_us_min >= 2 * us_per_cs);
    assert(last_hold_us_max > hold_us_max);
    assert(waited_us_min > last_hold_us_max);
    assert(last_hold_us_max / us_per_cs <= std.math.maxInt(u16));
}

/// Makes the GIF at `out_path` from the recording at `recording_path` and the marks at
/// `marks_path`, and says how long it plays and how large it is.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    recording_path: []const u8,
    marks_path: []const u8,
    out_path: []const u8,
) !void {
    assert(recording_path.len > 0);
    assert(out_path.len > 0);
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(io, marks_path, gpa, .limited(recording.marks_bytes_max));
    var mark_list: [recording.marks_max]Mark = undefined;
    const marks = try recording.read_marks(text, &mark_list);
    var cut: [recording.marks_max]bool = @splat(false);
    try find_cuts(gpa, io, recording_path, marks, &cut);
    const made = try write(gpa, io, .{
        .recording_path = recording_path,
        .out_path = out_path,
        .marks = marks,
        .cut = &cut,
    });
    const said = .{ out_path, made.frames, made.us / std.time.us_per_ms, made.bytes };
    std.debug.print("{s}: {d} frames, {d} ms, {d} bytes\n", said);
}

/// The recording at `path` opened, its frames read through `buffer`.
const Opened = struct {
    file: std.Io.File,
    reader: std.Io.File.Reader,

    fn of(io: std.Io, path: []const u8, buffer: []u8) !Opened {
        assert(buffer.len > 0);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        return .{ .file = file, .reader = file.reader(io, buffer) };
    }
};

/// Notes in `cut` each part with a wait for the web in it, cut short: a first
/// pass over the recording, as each part's band says so from its first frame.
fn find_cuts(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    marks: []const Mark,
    cut: *[recording.marks_max]bool,
) !void {
    assert(marks.len > 0);
    assert(marks.len <= cut.len);
    const buffer = try gpa.alloc(u8, read_buffer_bytes);
    defer gpa.free(buffer);
    var opened = try Opened.of(io, path, buffer);
    defer opened.file.close(io);
    var pieces = try Pieces.init(gpa, &opened.reader.interface, marks);
    defer pieces.deinit(gpa);
    while (try pieces.next()) |piece| {
        if (shown(piece, marks).cut) cut[piece.part] = true;
    }
}

/// What `write` makes the GIF of.
const Plan = struct {
    recording_path: []const u8,
    out_path: []const u8,
    marks: []const Mark,
    cut: *const [recording.marks_max]bool,
};

/// What the GIF came to.
const Made = struct { frames: u32, us: u64, bytes: u64 };

/// Writes the GIF: each piece of the recording's parts, its frame and its part's band.
fn write(gpa: std.mem.Allocator, io: std.Io, plan: Plan) !Made {
    assert(plan.marks.len > 0);
    const buffer = try gpa.alloc(u8, read_buffer_bytes);
    defer gpa.free(buffer);
    var opened = try Opened.of(io, plan.recording_path, buffer);
    defer opened.file.close(io);
    var pieces = try Pieces.init(gpa, &opened.reader.interface, plan.marks);
    defer pieces.deinit(gpa);
    const width = pieces.frames.width;
    var band = try caption.Band.init(gpa, width);
    const out_file = try std.Io.Dir.cwd().createFile(io, plan.out_path, .{});
    defer out_file.close(io);
    const write_buffer = try gpa.alloc(u8, write_buffer_bytes);
    var file_writer = out_file.writer(io, write_buffer);
    const height = pieces.frames.height + band.height;
    var sequence = try Sequence.init(gpa, &file_writer.interface, width, height);
    try gif.begin(sequence.out, @intCast(width), @intCast(height));
    const canvas = try gpa.alloc(u8, width * height);
    const screen = canvas[0 .. width * pieces.frames.height];
    var band_part: ?u32 = null;
    var frame_drawn: ?u32 = null;
    while (try pieces.next()) |piece| {
        if (band_part != piece.part) {
            try draw_band(&band, plan.marks[piece.part], plan.cut[piece.part]);
            @memcpy(canvas[screen.len..], band.indices);
            band_part = piece.part;
        }
        if (frame_drawn != pieces.frame_number) {
            for (pieces.shown, screen) |gray, *index| index.* = gif.index_of(gray);
            frame_drawn = pieces.frame_number;
        }
        try sequence.add(canvas, shown(piece, plan.marks).us);
    }
    try sequence.finish();
    try gif.end(sequence.out);
    try sequence.out.flush();
    assert(sequence.emitted > 0);
    return .{ .frames = sequence.emitted, .us = sequence.now_us, .bytes = file_writer.pos };
}

/// Draws `mark`'s caption in the band, with a note of how its time was changed.
fn draw_band(band: *caption.Band, mark: Mark, cut: bool) !void {
    assert(!mark.left_out);
    assert(mark.speed >= 1);
    var note_buffer: [64]u8 = undefined;
    const faster = mark.speed > 1;
    var note: []const u8 = if (cut) "waits cut" else "";
    if (faster and cut) {
        note = try std.fmt.bufPrint(&note_buffer, "{d}× speed, waits cut", .{mark.speed});
    } else if (faster) {
        note = try std.fmt.bufPrint(&note_buffer, "{d}× speed", .{mark.speed});
    }
    try band.draw(mark.caption, note);
}

/// How long a piece is shown: its time over its part's speed, held no longer than
/// `hold_us_max`, or `last_hold_us_max` when it ends its part, and whether it was a wait
/// for the web, cut short: told by its real
/// time, as the script's waits are, never by its time sped up, which would hide one.
fn shown(piece: Piece, marks: []const Mark) struct { us: u64, cut: bool } {
    assert(piece.real_us > 0);
    const speed = marks[piece.part].speed;
    assert(speed >= 1);
    const fast_us = piece.real_us / speed;
    const hold_us: u64 = if (piece.last) last_hold_us_max else hold_us_max;
    return .{ .us = @min(fast_us, hold_us), .cut = piece.real_us > waited_us_min };
}

/// A stretch of the recording: one frame on screen, within one part shown.
/// `last` when it runs to where its part ends: the screen the part ends on.
const Piece = struct { part: u32, real_us: u64, last: bool };

/// The recording's pieces in order: each frame's time on screen, split where a part
/// starts, the parts before the first mark and those left out passed over.
const Pieces = struct {
    frames: recording.Frames,
    marks: []const Mark,
    /// The frame on screen, its number in the recording, and the one after it.
    shown: []u8,
    frame_number: u32 = 0,
    upcoming: []u8,
    upcoming_at: ?u64,
    /// Up to when the frame on screen was given out.
    cursor_us: u64,

    fn init(gpa: std.mem.Allocator, reader: *std.Io.Reader, marks: []const Mark) !Pieces {
        assert(marks.len > 0);
        var frames = try recording.Frames.open(reader);
        const shown_pixels = try gpa.alloc(u8, frames.width * frames.height);
        const upcoming = try gpa.alloc(u8, frames.width * frames.height);
        const first_us = try frames.next(shown_pixels) orelse return error.NoFrames;
        const pieces: Pieces = .{
            .frames = frames,
            .marks = marks,
            .shown = shown_pixels,
            .upcoming = upcoming,
            .upcoming_at = try frames.next(upcoming),
            .cursor_us = first_us,
        };
        assert(pieces.shown.len == pieces.upcoming.len);
        return pieces;
    }

    fn deinit(p: *Pieces, gpa: std.mem.Allocator) void {
        gpa.free(p.shown);
        gpa.free(p.upcoming);
    }

    /// The next piece, its frame in `shown`; null once the recording ends.
    fn next(p: *Pieces) !?Piece {
        assert(p.shown.len == p.upcoming.len);
        while (p.upcoming_at) |until_us| {
            if (p.cursor_us >= until_us) {
                std.mem.swap([]u8, &p.shown, &p.upcoming);
                p.frame_number += 1;
                p.upcoming_at = try p.frames.next(p.upcoming);
                if (p.upcoming_at) |after_us| {
                    if (after_us < until_us) return error.FramesOutOfOrder;
                }
                continue;
            }
            const part = part_at(p.marks, p.cursor_us);
            const part_end_us = part_end(p.marks, part);
            const end_us = @min(until_us, part_end_us);
            assert(end_us > p.cursor_us);
            const piece_us = end_us - p.cursor_us;
            p.cursor_us = end_us;
            const shown_part = part orelse continue; // Before the first mark
            if (p.marks[shown_part].left_out) continue;
            return .{ .part = shown_part, .real_us = piece_us, .last = end_us == part_end_us };
        }
        return null;
    }
};

/// The part `at_us` is in: the last mark at or before it, null before the first.
fn part_at(marks: []const Mark, at_us: u64) ?u32 {
    assert(marks.len > 0);
    var part: ?u32 = null;
    for (marks, 0..) |mark, i| {
        if (mark.at_us <= at_us) part = @intCast(i);
    }
    if (part) |j| assert(marks[j].at_us <= at_us);
    return part;
}

/// Where `part` ends: the next mark, or never for the last; the first mark for none.
fn part_end(marks: []const Mark, part: ?u32) u64 {
    assert(marks.len > 0);
    const j = part orelse return marks[0].at_us;
    assert(j < marks.len);
    return if (j + 1 < marks.len) marks[j + 1].at_us else std.math.maxInt(u64);
}

/// The frames written: each canvas given, shown for the time given, the same canvas
/// again shown on, and one shown too briefly for a browser to show it giving its place
/// to the next. Each frame draws the rectangle that changed since the one before.
const Sequence = struct {
    out: *std.Io.Writer,
    lzw: *gif.Lzw,
    width: u32,
    /// The canvas as the frames written so far leave it, and the one to write next, from
    /// `pending_us` on.
    written: []u8,
    pending: []u8,
    pending_us: ?u64 = null,
    now_us: u64 = 0,
    emitted: u32 = 0,

    fn init(gpa: std.mem.Allocator, out: *std.Io.Writer, width: u32, height: u32) !Sequence {
        assert(width > 0);
        assert(height > 0);
        const s: Sequence = .{
            .out = out,
            .lzw = try gpa.create(gif.Lzw),
            .width = width,
            .written = try gpa.alloc(u8, width * height),
            .pending = try gpa.alloc(u8, width * height),
        };
        // No entry of the palette's: the first frame draws the whole canvas
        @memset(s.written, gif.colors);
        return s;
    }

    fn add(s: *Sequence, canvas: []const u8, us: u64) !void {
        assert(canvas.len == s.pending.len);
        if (s.pending_us) |since_us| {
            if (std.mem.eql(u8, canvas, s.pending)) {
                s.now_us += us;
                return;
            }
            if (s.now_us - since_us >= frame_us_min) {
                try s.emit(since_us, s.now_us);
                s.pending_us = s.now_us;
            }
        } else {
            s.pending_us = s.now_us;
        }
        @memcpy(s.pending, canvas);
        s.now_us += us;
        assert(s.pending_us.? <= s.now_us);
    }

    fn finish(s: *Sequence) !void {
        const since_us = s.pending_us orelse return error.NothingShown;
        s.now_us = @max(s.now_us, since_us + frame_us_min);
        try s.emit(since_us, s.now_us);
        s.pending_us = null;
    }

    /// Writes the pending canvas, shown from `from_us` to `to_us`: its delay in
    /// hundredths, rounded where the whole run is, so the rounding never adds up.
    fn emit(s: *Sequence, from_us: u64, to_us: u64) !void {
        assert(to_us - from_us >= frame_us_min);
        const delay = (to_us + us_per_cs / 2) / us_per_cs - (from_us + us_per_cs / 2) / us_per_cs;
        assert(delay >= 2); // At least the shortest a browser shows as given
        const delay_cs = std.math.cast(u16, delay) orelse return error.FrameTooLong;
        const rect = changed(s.written, s.pending, s.width);
        try gif.frame(s.out, s.lzw, s.pending, s.width, rect, delay_cs);
        @memcpy(s.written, s.pending);
        s.emitted += 1;
    }
};

/// The rectangle where `after` differs from `before`, canvases `width` wide; a pixel's
/// for none, so a frame that changes nothing still holds its time.
fn changed(before: []const u8, after: []const u8, width: u32) gif.Rect {
    assert(before.len == after.len);
    assert(before.len % width == 0);
    const height: u32 = @intCast(before.len / width);
    var left: u32 = width;
    var right: u32 = 0;
    var top: u32 = height;
    var bottom: u32 = 0;
    for (0..height) |y| {
        const row = y * width;
        const a = before[row..][0..width];
        const b = after[row..][0..width];
        if (std.mem.eql(u8, a, b)) continue;
        const first: u32 = @intCast(std.mem.indexOfDiff(u8, a, b).?);
        var last: u32 = width - 1;
        while (a[last] == b[last]) last -= 1;
        left = @min(left, first);
        right = @max(right, last + 1);
        top = @min(top, @as(u32, @intCast(y)));
        bottom = @as(u32, @intCast(y)) + 1;
    }
    if (top == height) return .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    assert(left < right);
    assert(top < bottom);
    const rect: gif.Rect = .{
        .x = @intCast(left),
        .y = @intCast(top),
        .width = @intCast(right - left),
        .height = @intCast(bottom - top),
    };
    return rect;
}

test "a piece is shown for its time over its part's speed, a long still one held shorter" {
    const marks = [_]Mark{
        .{ .at_us = 0, .caption = "a" },
        .{ .at_us = 10, .caption = "b", .speed = 4 },
    };
    const turn = shown(.{ .part = 0, .real_us = 90_000, .last = false }, &marks);
    try std.testing.expectEqual(@as(u64, 90_000), turn.us);
    try std.testing.expect(!turn.cut);
    const wait = shown(.{ .part = 0, .real_us = 30 * std.time.us_per_s, .last = false }, &marks);
    try std.testing.expectEqual(@as(u64, hold_us_max), wait.us);
    // The screen a part ends on is held longer, still no longer than its own time
    const result = shown(.{ .part = 0, .real_us = 30 * std.time.us_per_s, .last = true }, &marks);
    try std.testing.expectEqual(@as(u64, last_hold_us_max), result.us);
    const brief = shown(.{ .part = 0, .real_us = 300_000, .last = true }, &marks);
    try std.testing.expectEqual(@as(u64, 300_000), brief.us);
    try std.testing.expect(wait.cut);
    // A pause between taps held shorter isn't said to be a wait cut
    const pause = shown(.{ .part = 0, .real_us = waited_us_min, .last = true }, &marks);
    try std.testing.expect(!pause.cut);
    const typing = shown(.{ .part = 1, .real_us = 400_000, .last = false }, &marks);
    try std.testing.expectEqual(@as(u64, 100_000), typing.us);
    try std.testing.expect(!typing.cut);
    // A wait for the web in a part shown faster is still said to be cut
    const fetch = shown(.{ .part = 1, .real_us = 3 * waited_us_min, .last = false }, &marks);
    try std.testing.expect(fetch.cut);
    try std.testing.expectEqual(@as(u64, hold_us_max), fetch.us);
}

test "the pieces split frames where parts start, and leave out what isn't shown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Frames at 0, 100 and 300, one pixel each, the last the recording's end
    const bytes = "FBREC 1 1\n" ++ [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 7 } ++
        [_]u8{ 100, 0, 0, 0, 0, 0, 0, 0, 8 } ++ [_]u8{ 44, 1, 0, 0, 0, 0, 0, 0, 8 };
    const marks = [_]Mark{
        .{ .at_us = 50, .caption = "first" },
        .{ .at_us = 150, .caption = "-", .left_out = true },
        .{ .at_us = 250, .caption = "last" },
    };
    var reader: std.Io.Reader = .fixed(bytes);
    var pieces = try Pieces.init(arena.allocator(), &reader, &marks);
    const expected = [_]Piece{
        .{ .part = 0, .real_us = 50, .last = false }, // The first frame, from the first mark
        .{ .part = 0, .real_us = 50, .last = true }, // The second, to the part left out
        .{ .part = 2, .real_us = 50, .last = false }, // From where the last starts to the end
    };
    for (expected) |want| try std.testing.expectEqual(want, (try pieces.next()).?);
    try std.testing.expectEqual(@as(?Piece, null), try pieces.next());
}

test "only what changed is drawn again" {
    const before = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const after = [_]u8{ 0, 0, 0, 0, 5, 6, 0, 0, 0 };
    const rect = changed(&before, &after, 3);
    try std.testing.expectEqual(gif.Rect{ .x = 1, .y = 1, .width = 2, .height = 1 }, rect);
    const none = changed(&before, &before, 3);
    try std.testing.expectEqual(gif.Rect{ .x = 0, .y = 0, .width = 1, .height = 1 }, none);
}
