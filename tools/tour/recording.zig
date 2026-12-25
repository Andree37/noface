//! What the tour is made from: a recording of the Kindle's screen (tools/fbrec.zig) and
//! the marks tools/e2e.zig wrote as it played the tour, on the same clock.
//! A recording is "FBREC <width> <height>\n", then frames: each an 8-byte little-endian
//! time in microseconds and its gray bytes, a frame written only when it differs from
//! the one before, and the last one taken at the end. A frame cut short at the end (the
//! recorder stopped as it wrote) is no frame.
//! A mark is a line "<time> <caption>": the part of the recording from its time to the
//! next mark's is shown under its caption. A caption "-" leaves its part out, and one
//! starting "x<n> " shows its part n times faster, so long typing or fetching takes less
//! of the tour, which its band says.
const std = @import("std");
const assert = std.debug.assert;

/// The widest and tallest frame read: wider and taller than any Kindle's screen.
const side_max = 4096;
/// The most marks read: far more parts than a tour of a minute has.
pub const marks_max = 256;
/// The most a part is sped up, and the longest caption read.
pub const speed_max = 64;
const caption_bytes_max = 240;
/// The marks file at its largest: a line each, at most this long.
pub const marks_bytes_max = marks_max * (caption_bytes_max + 32);

pub const Frames = struct {
    reader: *std.Io.Reader,
    width: u32,
    height: u32,

    /// Reads the recording's header from `reader`, which the frames follow.
    pub fn open(reader: *std.Io.Reader) !Frames {
        // A header cut off before its line's end (a recorder stopped at once) is none
        const whole = reader.takeDelimiterInclusive('\n') catch return error.NotRecording;
        const line = whole[0 .. whole.len - 1];
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const tag = words.next() orelse return error.NotRecording;
        if (!std.mem.eql(u8, tag, "FBREC")) return error.NotRecording;
        const width = try side(words.next());
        const height = try side(words.next());
        if (words.next() != null) return error.NotRecording;
        const frames: Frames = .{ .reader = reader, .width = width, .height = height };
        assert(frames.width > 0);
        assert(frames.height > 0);
        return frames;
    }

    fn side(word: ?[]const u8) !u32 {
        const n = std.fmt.parseInt(u32, word orelse return error.NotRecording, 10) catch
            return error.NotRecording;
        if (n == 0 or n > side_max) return error.NotRecording;
        return n;
    }

    /// The next frame's time, its pixels read into `pixels`; null at the recording's
    /// end, a frame cut short there among it.
    pub fn next(frames: *Frames, pixels: []u8) !?u64 {
        assert(pixels.len == frames.width * frames.height);
        assert(pixels.len > 0);
        const time_us = frames.reader.takeInt(u64, .little) catch |err| switch (err) {
            error.EndOfStream => return null,
            error.ReadFailed => return err,
        };
        frames.reader.readSliceAll(pixels) catch |err| switch (err) {
            error.EndOfStream => return null,
            error.ReadFailed => return err,
        };
        return time_us;
    }
};

pub const Mark = struct {
    at_us: u64,
    caption: []const u8,
    speed: u32 = 1,
    left_out: bool = false,
};

/// The marks in `text`, a line each, in the order of their times. Their captions are
/// `text`'s own.
pub fn read_marks(text: []const u8, marks: *[marks_max]Mark) ![]Mark {
    if (text.len > marks_bytes_max) return error.TooManyMarks;
    var count: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (count == marks_max) return error.TooManyMarks;
        const mark = try read_mark(line);
        if (count > 0 and mark.at_us < marks[count - 1].at_us) return error.MarksOutOfOrder;
        marks[count] = mark;
        count += 1;
    }
    if (count == 0) return error.NoMarks;
    assert(count <= marks_max);
    assert(marks[0].at_us <= marks[count - 1].at_us); // In order, as each was read
    return marks[0..count];
}

/// One mark's line: "<time> <caption>", the caption "-" or with "x<n> " before it.
fn read_mark(line: []const u8) !Mark {
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return error.BadMark;
    const at_us = std.fmt.parseInt(u64, line[0..space], 10) catch return error.BadMark;
    const caption = std.mem.trim(u8, line[space + 1 ..], " \t\r");
    if (caption.len == 0 or caption.len > caption_bytes_max) return error.BadMark;
    if (std.mem.eql(u8, caption, "-")) {
        return .{ .at_us = at_us, .caption = caption, .left_out = true };
    }
    // "x4 Typing", where a caption that only starts with an x ("xylophones") has none
    const gap = std.mem.indexOfScalar(u8, caption, ' ') orelse caption.len;
    const number = if (caption[0] == 'x') caption[1..gap] else "";
    const said = std.fmt.parseInt(u32, number, 10) catch null; // None said: no number
    if (said) |speed| {
        if (speed < 2 or speed > speed_max) return error.BadMark;
        const rest = std.mem.trim(u8, caption[gap..], " ");
        if (rest.len == 0) return error.BadMark;
        return .{ .at_us = at_us, .caption = rest, .speed = speed };
    }
    const mark: Mark = .{ .at_us = at_us, .caption = caption };
    assert(mark.speed == 1);
    assert(!mark.left_out);
    return mark;
}

test "marks are read with their speeds, a part left out, and bad ones refused" {
    var marks: [marks_max]Mark = undefined;
    const read = try read_marks("10 Your books\n20 x4 Typing\n30 -\n40 xylophones\n", &marks);
    try std.testing.expectEqual(@as(usize, 4), read.len);
    try std.testing.expectEqualStrings("Your books", read[0].caption);
    try std.testing.expectEqual(@as(u32, 4), read[1].speed);
    try std.testing.expectEqualStrings("Typing", read[1].caption);
    try std.testing.expect(read[2].left_out);
    try std.testing.expectEqualStrings("xylophones", read[3].caption);
    try std.testing.expectError(error.MarksOutOfOrder, read_marks("20 a\n10 b\n", &marks));
    try std.testing.expectError(error.BadMark, read_marks("10 x1 Too slow\n", &marks));
    try std.testing.expectError(error.BadMark, read_marks("ten a\n", &marks));
    try std.testing.expectError(error.NoMarks, read_marks("\n", &marks));
}

test "a recording's frames are read in turn, and one cut short is the end" {
    const bytes = "FBREC 2 1\n" ++ [_]u8{ 5, 0, 0, 0, 0, 0, 0, 0, 1, 2 } ++
        [_]u8{ 9, 0, 0, 0, 0, 0, 0, 0, 3 };
    var reader: std.Io.Reader = .fixed(bytes);
    var frames = try Frames.open(&reader);
    var pixels: [2]u8 = undefined;
    try std.testing.expectEqual(@as(?u64, 5), try frames.next(&pixels));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, &pixels);
    try std.testing.expectEqual(@as(?u64, null), try frames.next(&pixels));
    var not_one: std.Io.Reader = .fixed("P5\n2 1\n255\n");
    try std.testing.expectError(error.NotRecording, Frames.open(&not_one));
    var cut_off: std.Io.Reader = .fixed("FBREC 2 1");
    try std.testing.expectError(error.NotRecording, Frames.open(&cut_off));
}
