//! The tour's GIF made from a recording of the Kindle's screen and the marks the tour's
//! script wrote (recording.zig): each part of the recording under its caption's band, in the
//! panel's 16 grays. What is shown shorter, faster or with a time, and what its band then
//! says, is in docs/DEVELOPING.md, "How the tour was recorded".
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const gif = @import("gif.zig");
const recording = @import("recording.zig");
const caption = @import("caption.zig");
const Mark = recording.Mark;
const Notes = recording.Notes;
const Time = recording.Time;
const style = core.style;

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
    const frame_delay_max = std.math.maxInt(u16);
    assert(frame_us_min >= 2 * us_per_cs);
    assert(last_hold_us_max > hold_us_max);
    assert(waited_us_min > last_hold_us_max);
    assert(last_hold_us_max / us_per_cs <= frame_delay_max);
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
    const buffers = try gpa.create(Notes.Buffers);
    const notes = try recording.read_notes(text, buffers);
    var cut: [recording.marks_max]bool = @splat(false);
    try find_cuts(gpa, io, recording_path, notes.marks, &cut);
    var shown_notes = notes;
    shown_notes.times = try whole_times(gpa, io, recording_path, notes);
    say_left_out(notes.times, shown_notes.times);
    const made = try write(gpa, io, .{
        .recording_path = recording_path,
        .out_path = out_path,
        .notes = shown_notes,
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

/// Says how many of the taps' times `all` are shown, `kept`, which is `all` in order with
/// some left out, and names those.
fn say_left_out(all: []const Time, kept: []const Time) void {
    assert(kept.len <= all.len);
    const said = .{ all.len, kept.len, all.len - kept.len };
    std.debug.print("taps timed: {d}, shown: {d}, drawn in stages and left out: {d}\n", said);
    var k: u32 = 0;
    for (all) |t| {
        if (k < kept.len and kept[k].down_us == t.down_us) {
            k += 1;
        } else {
            std.debug.print("  left out: {s} {d} ms\n", .{ t.label, t.ms });
        }
    }
    assert(k == kept.len);
}

/// The taps' times of `notes` whose screens the recording shows drawn once between the tap
/// and the next touch: one drawn in stages was timed to its first.
fn whole_times(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    notes: Notes,
) ![]const Time {
    const buffer = try gpa.alloc(u8, read_buffer_bytes);
    defer gpa.free(buffer);
    var opened = try Opened.of(io, path, buffer);
    defer opened.file.close(io);
    var frames = try recording.Frames.open(&opened.reader.interface);
    const changes = try screen_changes(gpa, &frames);
    const kept = try gpa.alloc(Time, notes.times.len);
    var count: u32 = 0;
    for (notes.times) |t| {
        if (!complete_in_time(changes, t, next_touch(notes.touches, t.down_us))) continue;
        kept[count] = t;
        count += 1;
    }
    assert(count <= notes.times.len);
    return kept[0..count];
}

/// When the recording's screen changed below the status strip, and the shortest time
/// between two frames: the recorder's own frame time.
const Changes = struct { at_us: []const u64, frame_us: u64 };

/// Reads every frame of `frames`, noting each change below the status strip. A recording of
/// fewer than two frames, or of two at one time, is damaged: refused.
fn screen_changes(gpa: std.mem.Allocator, frames: *recording.Frames) !Changes {
    const width = frames.width;
    const below = try strip_rows(width, frames.height) * width;
    const before = try gpa.alloc(u8, width * frames.height);
    const after = try gpa.alloc(u8, width * frames.height);
    var at: std.ArrayList(u64) = .empty;
    var last_us = try frames.next(before) orelse return error.NoFrames;
    var frame_us: ?u64 = null;
    while (try frames.next(after)) |now_us| {
        if (now_us <= last_us) return error.FramesOutOfOrder;
        frame_us = @min(frame_us orelse now_us - last_us, now_us - last_us);
        if (!std.mem.eql(u8, before[below..], after[below..])) try at.append(gpa, now_us);
        @memcpy(before, after);
        last_us = now_us;
    }
    const changes: Changes = .{
        .at_us = at.items,
        .frame_us = frame_us orelse return error.TooFewFrames,
    };
    assert(changes.frame_us > 0);
    return changes;
}

/// The rows of a recording `width` by `height` the status strip takes, scaled as the screen
/// was. One of another screen than this build's layout (`-Dlayout`) is refused.
fn strip_rows(width: u32, height: u32) !u32 {
    assert(width > 0);
    if (style.screen_width % width != 0) return error.OtherLayout;
    const scale = style.screen_width / width;
    if (style.screen_height / scale != height) return error.OtherLayout;
    const rows = (style.status_height + scale - 1) / scale;
    assert(rows < height);
    return rows;
}

/// The first touch after `down_us`, or never.
fn next_touch(touches: []const u64, down_us: u64) u64 {
    for (touches) |t| {
        if (t > down_us) return t;
    }
    return std.math.maxInt(u64);
}

/// Whether the recording confirms that `time`'s screen was complete by its time: drawn once
/// before the next touch at `next_us`, and by the time shown and one frame.
fn complete_in_time(changes: Changes, time: Time, next_us: u64) bool {
    assert(changes.frame_us > 0);
    const last_us = drawn_once(changes, time.down_us, next_us) orelse return false;
    assert(last_us > time.down_us);
    return last_us - time.down_us <= @as(u64, time.ms) * std.time.us_per_ms + changes.frame_us;
}

/// When the screen's one draw between a tap at `down_us` and the next touch at `next_us`
/// ended; null for none, or more than one. Changes in frames one after another are one.
fn drawn_once(changes: Changes, down_us: u64, next_us: u64) ?u64 {
    assert(down_us < next_us);
    assert(changes.frame_us > 0);
    const half_a_frames_slack = changes.frame_us / 2;
    const apart_us = changes.frame_us +| half_a_frames_slack;
    var draws: u32 = 0;
    var last: ?u64 = null;
    for (changes.at_us) |at_us| {
        if (at_us <= down_us) continue;
        if (at_us > next_us) break;
        if (last == null or at_us - last.? > apart_us) draws += 1;
        last = at_us;
    }
    if (draws != 1) return null;
    return last.?;
}

/// What `write` makes the GIF of.
const Plan = struct {
    recording_path: []const u8,
    out_path: []const u8,
    notes: Notes,
    cut: *const [recording.marks_max]bool,
};

/// What the GIF came to.
const Made = struct { frames: u32, us: u64, bytes: u64 };

/// What a band shows: its part's caption and note, and the time of the tap whose screens
/// it's under, as its index among the notes' times.
const BandShown = struct { part: u32, time: ?u32 };

/// Writes the GIF: each piece of the recording's parts, its frame and its part's band.
fn write(gpa: std.mem.Allocator, io: std.Io, plan: Plan) !Made {
    const marks = plan.notes.marks;
    assert(marks.len > 0);
    const buffer = try gpa.alloc(u8, read_buffer_bytes);
    defer gpa.free(buffer);
    var opened = try Opened.of(io, plan.recording_path, buffer);
    defer opened.file.close(io);
    var pieces = try Pieces.init(gpa, &opened.reader.interface, marks);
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
    var band_shown: ?BandShown = null;
    var frame_drawn: ?u32 = null;
    while (try pieces.next()) |piece| {
        const at_recorded_speed = marks[piece.part].speed == 1;
        const time = if (at_recorded_speed) time_of(plan.notes, pieces.shown_at_us) else null;
        const now: BandShown = .{ .part = piece.part, .time = time };
        if (!std.meta.eql(band_shown, now)) {
            const timed: ?Time = if (time) |t| plan.notes.times[t] else null;
            try draw_band(&band, marks[piece.part], plan.cut[piece.part], timed);
            @memcpy(canvas[screen.len..], band.indices);
            band_shown = now;
        }
        if (frame_drawn != pieces.frame_number) {
            for (pieces.shown, screen) |gray, *index| index.* = gif.index_of(gray);
            frame_drawn = pieces.frame_number;
        }
        try sequence.add(canvas, shown(piece, marks).us);
    }
    try sequence.finish();
    try gif.end(sequence.out);
    try sequence.out.flush();
    assert(sequence.emitted > 0);
    return .{ .frames = sequence.emitted, .us = sequence.now_us, .bytes = file_writer.pos };
}

/// Draws `mark`'s caption in the band, with a note of how its time was changed, or the
/// time of the tap whose screen it's under: a part shown faster has none.
fn draw_band(band: *caption.Band, mark: Mark, cut: bool, time: ?Time) !void {
    assert(!mark.left_out);
    assert(mark.speed >= 1);
    if (time != null) assert(mark.speed == 1);
    var note_buffer: [note_bytes_max]u8 = undefined;
    const note = try note_of(&note_buffer, mark.speed, cut, time);
    try band.draw(mark.caption, note);
}

/// A band's note at its longest: a label, a time and a cut.
const note_bytes_max = recording.caption_bytes_max + 64;

/// The note at a band's right: "Page turn · 94 ms" for a tap's time, "4× speed" for a
/// part shown faster, and "waits cut" after either, or alone, for a wait cut short.
fn note_of(buffer: *[note_bytes_max]u8, speed: u32, cut: bool, time: ?Time) ![]const u8 {
    assert(speed >= 1);
    var w: std.Io.Writer = .fixed(buffer);
    if (time) |t| {
        if (t.label.len > 0) try w.print("{s} · ", .{t.label});
        try w.print("{d} ms", .{t.ms});
    } else if (speed > 1) {
        try w.print("{d}× speed", .{speed});
    }
    if (cut) try w.writeAll(if (w.buffered().len > 0) ", waits cut" else "waits cut");
    return w.buffered();
}

/// The tap's time shown with a frame that began at `frame_us`, as its index among
/// `notes.times`: of the latest touch before the frame, null when that isn't a timed tap.
fn time_of(notes: Notes, frame_us: u64) ?u32 {
    var touch: ?u64 = null;
    for (notes.touches) |down_us| {
        if (down_us >= frame_us) break;
        touch = down_us;
    }
    const down_us = touch orelse return null;
    assert(down_us < frame_us);
    for (notes.times, 0..) |t, i| {
        if (t.down_us == down_us) return @intCast(i);
    }
    return null;
}

/// How long a piece is shown: its time over its part's speed, held to `hold_us_max`, or
/// `last_hold_us_max` when it ends its part; and whether it was a wait, in real time, cut.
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
    /// When the frame on screen began.
    shown_at_us: u64,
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
            .shown_at_us = first_us,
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
                p.shown_at_us = until_us;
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
            const shown_part = part orelse continue;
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

/// The frames written, each drawing the rectangle that changed since the one before. The
/// same canvas again is shown on; one shown too briefly gives its place to the next.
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
        const in_no_palette = gif.colors;
        @memset(s.written, in_no_palette);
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
        assert(delay * us_per_cs >= frame_us_min);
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
    const long_us = 30 * std.time.us_per_s;
    const part_ends_on = shown(.{ .part = 0, .real_us = long_us, .last = true }, &marks);
    try std.testing.expectEqual(@as(u64, last_hold_us_max), part_ends_on.us);
    const part_ends_on_briefly = shown(.{ .part = 0, .real_us = 300_000, .last = true }, &marks);
    try std.testing.expectEqual(@as(u64, 300_000), part_ends_on_briefly.us);
    try std.testing.expect(wait.cut);
    const tap_pause = shown(.{ .part = 0, .real_us = waited_us_min, .last = true }, &marks);
    try std.testing.expect(!tap_pause.cut);
    const typing = shown(.{ .part = 1, .real_us = 400_000, .last = false }, &marks);
    try std.testing.expectEqual(@as(u64, 100_000), typing.us);
    try std.testing.expect(!typing.cut);
    const web_wait_us = 3 * waited_us_min;
    const wait_shown_faster = shown(.{ .part = 1, .real_us = web_wait_us, .last = false }, &marks);
    try std.testing.expect(wait_shown_faster.cut);
    try std.testing.expectEqual(@as(u64, hold_us_max), wait_shown_faster.us);
}

/// A recording's frame of one pixel, for the tests.
fn pixel_frame(comptime at_us: u64, comptime gray: u8) [@sizeOf(u64) + 1]u8 {
    comptime var bytes: [@sizeOf(u64) + 1]u8 = undefined;
    comptime std.mem.writeInt(u64, bytes[0..@sizeOf(u64)], at_us, .little);
    bytes[@sizeOf(u64)] = gray;
    return bytes;
}

test "the pieces split frames where parts start, and leave out what isn't shown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const recording_end = pixel_frame(300, 8);
    const bytes = "FBREC 1 1\n" ++ pixel_frame(0, 7) ++ pixel_frame(100, 8) ++ recording_end;
    const marks = [_]Mark{
        .{ .at_us = 50, .caption = "first" },
        .{ .at_us = 150, .caption = "-", .left_out = true },
        .{ .at_us = 250, .caption = "last" },
    };
    var reader: std.Io.Reader = .fixed(bytes);
    var pieces = try Pieces.init(arena.allocator(), &reader, &marks);
    const from_the_first_mark: Piece = .{ .part = 0, .real_us = 50, .last = false };
    const to_the_part_left_out: Piece = .{ .part = 0, .real_us = 50, .last = true };
    const from_the_last_mark_to_the_end: Piece = .{ .part = 2, .real_us = 50, .last = false };
    const expected = [_]Piece{
        from_the_first_mark,
        to_the_part_left_out,
        from_the_last_mark_to_the_end,
    };
    for (expected) |want| try std.testing.expectEqual(want, (try pieces.next()).?);
    try std.testing.expectEqual(@as(?Piece, null), try pieces.next());
}

test "a tap's time is shown from the first screen it drew until the next touch" {
    const times = [_]Time{.{ .down_us = 100, .ms = 94, .label = "Page turn" }};
    const marks = [_]Mark{.{ .at_us = 0, .caption = "a" }};
    const notes: Notes = .{ .marks = &marks, .touches = &.{ 100, 300 }, .times = &times };
    const before_any_touch = 50;
    const not_yet_drawn = 100;
    const the_screen_it_drew = 190;
    const till_the_next_touch = 300;
    const an_untimed_touchs = 390;
    try std.testing.expectEqual(@as(?u32, null), time_of(notes, before_any_touch));
    try std.testing.expectEqual(@as(?u32, null), time_of(notes, not_yet_drawn));
    try std.testing.expectEqual(@as(?u32, 0), time_of(notes, the_screen_it_drew));
    try std.testing.expectEqual(@as(?u32, 0), time_of(notes, till_the_next_touch));
    try std.testing.expectEqual(@as(?u32, null), time_of(notes, an_untimed_touchs));
}

test "a band's note gives a tap's time, a speed, and a wait cut" {
    var buffer: [note_bytes_max]u8 = undefined;
    const turn: Time = .{ .down_us = 1, .ms = 94, .label = "Page turn" };
    try std.testing.expectEqualStrings("Page turn · 94 ms", try note_of(&buffer, 1, false, turn));
    const bare: Time = .{ .down_us = 1, .ms = 120, .label = "" };
    try std.testing.expectEqualStrings("120 ms, waits cut", try note_of(&buffer, 1, true, bare));
    try std.testing.expectEqualStrings("4× speed", try note_of(&buffer, 4, false, null));
    try std.testing.expectEqualStrings("waits cut", try note_of(&buffer, 1, true, null));
    try std.testing.expectEqualStrings("", try note_of(&buffer, 1, false, null));
}

test "a tap's screen drawn once keeps its time, one drawn in stages doesn't" {
    const changes: Changes = .{ .at_us = &.{ 100, 140, 600, 900, 2000, 2400 }, .frame_us = 40 };
    const drawn_over_two_frames = drawn_once(changes, 50, 500);
    try std.testing.expectEqual(@as(?u64, 140), drawn_over_two_frames);
    const drawn_twice = drawn_once(changes, 50, 1000);
    try std.testing.expectEqual(@as(?u64, null), drawn_twice);
    const never_drawn = drawn_once(changes, 1000, 1900);
    try std.testing.expectEqual(@as(?u64, null), never_drawn);
    try std.testing.expectEqual(@as(?u64, 2000), drawn_once(changes, 1900, 2300));
    try std.testing.expectEqual(@as(u64, 600), next_touch(&.{ 50, 600 }, 100));
}

test "a time is kept only when the screen was complete within it and a frame" {
    const us = std.time.us_per_ms;
    const at_us = [_]u64{ 1 * us, 41 * us, 81 * us, 121 * us };
    const filling: Changes = .{ .at_us = &at_us, .frame_us = 40 * us };
    const timed_to_its_first: Time = .{ .down_us = 0, .ms = 1, .label = "" };
    const timed_near_its_last: Time = .{ .down_us = 0, .ms = 81, .label = "" };
    try std.testing.expect(!complete_in_time(filling, timed_to_its_first, 1000 * us));
    try std.testing.expect(complete_in_time(filling, timed_near_its_last, 1000 * us));
}

/// An fbrec recording `width` by `height`, for the tests: `frames` frames 40 ms apart,
/// white, each row of `changes` turning black from the frame it names on.
fn test_recording(
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    changes: []const struct { frame: u32, row: u32 },
    frames: u32,
) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.print(gpa, "FBREC {d} {d}\n", .{ width, height });
    const pixels = try gpa.alloc(u8, width * height);
    @memset(pixels, 0xff);
    for (0..frames) |i| {
        for (changes) |c| {
            if (c.frame == i) @memset(pixels[c.row * width ..][0..width], 0);
        }
        var time: [8]u8 = undefined;
        std.mem.writeInt(u64, &time, (i + 1) * 40_000, .little);
        try bytes.appendSlice(gpa, &time);
        try bytes.appendSlice(gpa, pixels);
    }
    return bytes.items;
}

test "a change in the status strip is none, one a row below it is one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const scale = 2;
    const width = style.screen_width / scale;
    const height = style.screen_height / scale;
    const strip = try strip_rows(width, height);
    const strips_last_row = strip - 1;
    const row_under_it = strip;
    const bytes = try test_recording(gpa, width, height, &.{
        .{ .frame = 1, .row = strips_last_row },
        .{ .frame = 2, .row = row_under_it },
    }, 3);
    var reader: std.Io.Reader = .fixed(bytes);
    var frames = try recording.Frames.open(&reader);
    const changes = try screen_changes(gpa, &frames);
    try std.testing.expectEqualSlices(u64, &.{3 * 40_000}, changes.at_us);
    try std.testing.expectEqual(@as(u64, 40_000), changes.frame_us);
}

test "a recording of another screen than this build's is refused" {
    const width = style.screen_width / 2;
    const height = style.screen_height / 2;
    try std.testing.expect(try strip_rows(width, height) > 0);
    try std.testing.expectError(error.OtherLayout, strip_rows(width + 1, height));
}

test "a recording of one frame, or of two at one time, is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const width = style.screen_width / 2;
    const height = style.screen_height / 2;
    const one = try test_recording(gpa, width, height, &.{}, 1);
    var reader: std.Io.Reader = .fixed(one);
    var frames = try recording.Frames.open(&reader);
    try std.testing.expectError(error.TooFewFrames, screen_changes(gpa, &frames));
    const two = try test_recording(gpa, width, height, &.{}, 2);
    const first_time = std.mem.indexOfScalar(u8, two, '\n').? + 1;
    const second_time = two.len - width * height - 8;
    @memcpy(two[second_time..][0..8], two[first_time..][0..8]);
    var reader_two: std.Io.Reader = .fixed(two);
    var frames_two = try recording.Frames.open(&reader_two);
    try std.testing.expectError(error.FramesOutOfOrder, screen_changes(gpa, &frames_two));
}

test "only what changed is drawn again" {
    const before = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const after = [_]u8{ 0, 0, 0, 0, 5, 6, 0, 0, 0 };
    const rect = changed(&before, &after, 3);
    try std.testing.expectEqual(gif.Rect{ .x = 1, .y = 1, .width = 2, .height = 1 }, rect);
    const none = changed(&before, &before, 3);
    try std.testing.expectEqual(gif.Rect{ .x = 0, .y = 0, .width = 1, .height = 1 }, none);
}
