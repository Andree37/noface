//! Sorts more than memory holds: elements of a key and a body, by their keys' bytes, in an
//! arena of fixed size. An arena full is written beside the index as a run file, and the
//! runs are merged; a sort that fits writes none. Equal keys keep the order they came in.
const std = @import("std");
const assert = std.debug.assert;
const file = @import("../sys/file.zig");
const calls = @import("../sys/calls.zig");
const heartbeat = @import("../sys/heartbeat.zig");
const test_paths = @import("../sys/test_paths.zig");
const files = @import("files.zig");

/// The most runs merged at once, each read through its share of the arena.
const fan_in_max: u32 = 64;
/// The largest run file written: a sort that needs a larger one fails.
const run_bytes_max: u64 = 1 << 30;
/// What a run file is written through, and ranked bodies are read through.
const stream_bytes: u32 = 64 << 10;
/// How every run file's name ends, and no other file's in the index's folder.
const run_suffix = ".run";
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.library);

/// What's ahead of an element's key and then its body, in the arena and in a run.
const Head = extern struct {
    key_bytes: u16,
    body_bytes: u16,
    /// How many were pushed before it.
    pushed: u32,
};

/// What an element of a `key_bytes` key and a `body_bytes` body takes, in the arena and in a
/// run: a `Sorter`'s largest.
pub fn element_bytes(key_bytes: u32, body_bytes: u32) u32 {
    assert(key_bytes <= std.math.maxInt(u16));
    assert(body_bytes <= std.math.maxInt(u16));
    return @sizeOf(Head) + key_bytes + body_bytes;
}

/// An element sorted: borrowed until the next is asked for.
pub const Element = struct {
    key: []const u8,
    body: []const u8,
    pushed: u32,

    fn before(a: *const Element, b: *const Element) bool {
        return switch (std.mem.order(u8, a.key, b.key)) {
            .lt => true,
            .gt => false,
            .eq => a.pushed < b.pushed,
        };
    }
};

pub const Error = error{ TooMany, PathTooLong, CantWrite, CantRead, RunTooLarge };

pub const Sorter = struct {
    /// The caller's, lent till `reset`: elements from its start, and from its end down where
    /// each starts.
    arena: []align(@alignOf(u32)) u8,
    /// The folder its run files go in, the caller's to keep, and how their names start.
    folder: []const u8,
    name: []const u8,
    /// The largest element pushed (`element_bytes`).
    element_bytes_max: u32,
    beats: *heartbeat.Beats,
    step: Step = .pushing,
    used: u32 = 0,
    held: u32 = 0,
    pushed: u32 = 0,
    /// Elements given of those held, when no run was written.
    given: u32 = 0,
    /// The run files there are, by number, from the first to before the end.
    runs_first: u32 = 0,
    runs_end: u32 = 0,
    merge: Merge = .{},
    /// The bodies in order, once ranked, when runs were written.
    ranked: ?files.Reader = null,

    const Step = enum { pushing, giving, ranked };

    /// An empty sorter. `arena` holds at least two of its largest elements.
    pub fn start(
        arena: []align(@alignOf(u32)) u8,
        folder: []const u8,
        name: []const u8,
        element_bytes_max: u32,
        beats: *heartbeat.Beats,
    ) Sorter {
        assert(folder.len > 0);
        assert(name.len > 0);
        assert(arena.len <= std.math.maxInt(u32));
        assert(arena.len % @sizeOf(u32) == 0);
        assert(arena.len >= 2 * (element_bytes_max + @sizeOf(u32)));
        return .{
            .arena = arena,
            .folder = folder,
            .name = name,
            .element_bytes_max = element_bytes_max,
            .beats = beats,
        };
    }

    /// Lets go of all it holds, its run files removed, to push from the first again.
    pub fn reset(s: *Sorter) void {
        assert(s.runs_first <= s.runs_end);
        s.merge.close();
        if (s.ranked) |*reader| reader.close();
        s.remove_runs(s.runs_end);
        s.* = .start(s.arena, s.folder, s.name, s.element_bytes_max, s.beats);
    }

    /// Adds an element, copied. On an error the sorter is to be reset.
    pub fn push(s: *Sorter, key: []const u8, body: []const u8) Error!void {
        assert(s.step == .pushing);
        const head: Head = .{
            .key_bytes = @intCast(key.len),
            .body_bytes = @intCast(body.len),
            .pushed = s.pushed,
        };
        const size = element_bytes(head.key_bytes, head.body_bytes);
        assert(size <= s.element_bytes_max);
        if (s.pushed == std.math.maxInt(u32)) return error.TooMany;
        const free = s.arena.len - s.used - s.held * @sizeOf(u32);
        if (size + @sizeOf(u32) > free) try s.spill();
        const out = s.arena[s.used..][0..size];
        @memcpy(out[0..@sizeOf(Head)], std.mem.asBytes(&head));
        @memcpy(out[@sizeOf(Head)..][0..key.len], key);
        @memcpy(out[@sizeOf(Head) + key.len ..], body);
        s.held += 1;
        s.starts()[0] = s.used;
        s.used += size;
        s.pushed += 1;
    }

    /// Where each element held starts, the last pushed first until they're sorted.
    fn starts(s: *const Sorter) []u32 {
        const bytes = s.held * @sizeOf(u32);
        assert(s.used + bytes <= s.arena.len);
        return @alignCast(std.mem.bytesAsSlice(u32, s.arena[s.arena.len - bytes ..]));
    }

    /// The element held that starts at `start_at`.
    fn held_at(s: *const Sorter, start_at: u32) Element {
        assert(start_at < s.used);
        const head = std.mem.bytesToValue(Head, s.arena[start_at..][0..@sizeOf(Head)]);
        const bytes = s.arena[start_at..][0..element_bytes(head.key_bytes, head.body_bytes)];
        return element_of(head, bytes);
    }

    fn starts_before(s: *const Sorter, a: u32, b: u32) bool {
        const first = s.held_at(a);
        const second = s.held_at(b);
        return first.before(&second);
    }

    fn sort_held(s: *Sorter) void {
        assert(s.held <= s.pushed);
        std.sort.pdq(u32, s.starts(), @as(*const Sorter, s), starts_before);
    }

    /// Writes the elements held, sorted, as the next run, and lets go of them.
    fn spill(s: *Sorter) Error!void {
        assert(s.held > 0);
        s.sort_held();
        var buffer: [stream_bytes]u8 = undefined;
        var out = try s.create_run(&buffer);
        for (s.starts()) |start_at| {
            const element = s.held_at(start_at);
            write_whole(&out, &element);
        }
        try end_run(&out);
        s.used = 0;
        s.held = 0;
        s.beats.when_due();
    }

    /// Ends the pushing: what's pushed is next given in order.
    pub fn finish(s: *Sorter) Error!void {
        assert(s.step == .pushing);
        s.step = .giving;
        const fits = s.runs_end == 0;
        if (fits) return s.sort_held();
        if (s.held > 0) try s.spill();
        const fan_in: u32 = @intCast(@min(fan_in_max, s.arena.len / s.element_bytes_max));
        assert(fan_in >= 2);
        while (s.runs_end - s.runs_first > fan_in) {
            const over = s.runs_end - s.runs_first - fan_in;
            const count = @min(fan_in, over + 1);
            try s.merge.open(s, count);
            try s.write_merged(count, write_whole);
        }
        try s.merge.open(s, s.runs_end - s.runs_first);
    }

    /// Writes all the runs merged now give into a new run, the last, each element as `write`
    /// has it, and removes them: the first `count`.
    fn write_merged(
        s: *Sorter,
        count: u32,
        comptime write: fn (*file.Writer, *const Element) void,
    ) Error!void {
        assert(s.merge.count == count);
        const merged_end = s.runs_first + count;
        var buffer: [stream_bytes]u8 = undefined;
        var out = try s.create_run(&buffer);
        errdefer if (out.fd != null) out.close_unfinished();
        for (0..s.pushed) |_| {
            const element = try s.merge.next(s) orelse break;
            write(&out, &element);
        }
        try end_run(&out);
        s.merge.close();
        s.remove_runs(merged_end);
    }

    fn write_whole(out: *file.Writer, element: *const Element) void {
        const head: Head = .{
            .key_bytes = @intCast(element.key.len),
            .body_bytes = @intCast(element.body.len),
            .pushed = element.pushed,
        };
        out.write(std.mem.asBytes(&head));
        out.write(element.key);
        out.write(element.body);
    }

    fn write_body(out: *file.Writer, element: *const Element) void {
        out.write(element.body);
    }

    /// The next element in order, borrowed until the next is asked for: null after the last.
    pub fn next(s: *Sorter) Error!?Element {
        assert(s.step == .giving);
        if (s.runs_end > 0) return s.merge.next(s);
        if (s.given == s.held) return null;
        s.given += 1;
        assert(s.given <= s.held);
        return s.held_at(s.starts()[s.given - 1]);
    }

    /// Readies `at`, in place of giving elements one by one: every body pushed is of one size.
    pub fn rank(s: *Sorter) Error!void {
        assert(s.step == .giving);
        assert(s.given == 0);
        s.step = .ranked;
        if (s.runs_end == 0) return;
        try s.write_merged(s.runs_end - s.runs_first, write_body);
        assert(s.runs_end == s.runs_first + 1);
        var path_buffer: [files.path_bytes_max]u8 = undefined;
        const path = try s.run_path(&path_buffer, s.runs_first);
        const through = s.arena[0..@min(s.arena.len, stream_bytes)];
        s.ranked = files.Reader.open(path, through) catch return error.CantRead;
    }

    /// The body of the element before which `place` others come, each a `T`.
    pub fn at(s: *Sorter, comptime T: type, place: u32) Error!T {
        assert(s.step == .ranked);
        assert(place < s.pushed);
        const body = if (s.ranked) |*reader|
            reader.read_at(@as(u64, place) * @sizeOf(T), @sizeOf(T)) catch return error.CantRead
        else
            s.held_at(s.starts()[place]).body;
        assert(body.len == @sizeOf(T));
        return std.mem.bytesToValue(T, body[0..@sizeOf(T)]);
    }

    fn run_path(s: *const Sorter, buffer: []u8, run: u32) error{PathTooLong}![:0]const u8 {
        assert(run <= s.runs_end);
        const parts = .{ s.folder, s.name, run };
        return std.fmt.bufPrintSentinel(buffer, "{s}/{s}-{d}" ++ run_suffix, parts, 0) catch
            error.PathTooLong;
    }

    /// The next run's file, empty, written through `buffer`.
    fn create_run(s: *Sorter, buffer: []u8) Error!file.Writer {
        if (s.runs_end == std.math.maxInt(u32)) return error.TooMany;
        var path_buffer: [files.path_bytes_max]u8 = undefined;
        const out = try file.Writer.create(try s.run_path(&path_buffer, s.runs_end), buffer);
        s.runs_end += 1;
        return out;
    }

    /// Ends a run's file, never put onto the drive, as none is read after a restart.
    fn end_run(out: *file.Writer) Error!void {
        assert(out.fd != null);
        const size = try out.close();
        if (size > run_bytes_max) return error.RunTooLarge;
    }

    /// Removes the runs before run `end`, none of them open.
    fn remove_runs(s: *Sorter, end: u32) void {
        assert(s.merge.count == 0);
        assert(end <= s.runs_end);
        for (s.runs_first..end) |run| {
            var path_buffer: [files.path_bytes_max]u8 = undefined;
            const path = s.run_path(&path_buffer, @intCast(run)) catch break;
            files.remove(path);
        }
        s.runs_first = end;
    }
};

/// Runs read side by side, each through its share of the sorter's arena.
const Merge = struct {
    runs: [fan_in_max]Run = undefined,
    count: u32 = 0,
    /// The run whose element was given last, still to be read on.
    given: ?u32 = null,

    /// A run being read: its next element, null at its end, and where the one after starts.
    const Run = struct { reader: files.Reader, next: ?Element = null, at: u64 = 0 };

    /// Opens the first `count` of `s`'s runs, which holds no element.
    fn open(m: *Merge, s: *Sorter, count: u32) Error!void {
        assert(m.count == 0);
        assert(s.used == 0);
        assert(count <= fan_in_max);
        const share = s.arena.len / count;
        assert(share >= s.element_bytes_max);
        for (0..count) |i| {
            var path_buffer: [files.path_bytes_max]u8 = undefined;
            const path = try s.run_path(&path_buffer, @intCast(s.runs_first + i));
            const through = s.arena[i * share ..][0..share];
            const reader = files.Reader.open(path, through) catch return error.CantRead;
            m.runs[i] = .{ .reader = reader };
            m.count += 1;
            try read_on(&m.runs[i], s);
        }
        assert(m.count == count);
    }

    fn close(m: *Merge) void {
        assert(m.count <= fan_in_max);
        for (m.runs[0..m.count]) |*run| run.reader.close();
        m.count = 0;
        m.given = null;
    }

    /// The first of the runs' next elements: null when all are at their ends.
    fn next(m: *Merge, s: *Sorter) Error!?Element {
        assert(m.count > 0);
        if (m.given) |i| try read_on(&m.runs[i], s);
        m.given = null;
        var first: ?Element = null;
        for (m.runs[0..m.count], 0..) |*run, i| {
            const element = run.next orelse continue;
            if (first) |f| if (f.before(&element)) continue;
            first = element;
            m.given = @intCast(i);
        }
        assert((first == null) == (m.given == null));
        return first;
    }

    /// Reads `run`'s next element, one no run is written with an error.
    fn read_on(run: *Run, s: *Sorter) Error!void {
        assert(run.at <= run.reader.size);
        run.next = null;
        if (run.at == run.reader.size) return;
        const read_before = run.reader.start;
        const head_bytes = run.reader.read_at(run.at, @sizeOf(Head)) catch return error.CantRead;
        const head = std.mem.bytesToValue(Head, head_bytes[0..@sizeOf(Head)]);
        const size = element_bytes(head.key_bytes, head.body_bytes);
        if (size > s.element_bytes_max) return error.CantRead;
        const bytes = run.reader.read_at(run.at, size) catch return error.CantRead;
        run.next = element_of(head, bytes);
        run.at += size;
        if (run.reader.start != read_before) s.beats.when_due();
    }
};

/// The element whose head is `head` and whose bytes are `bytes`, its head's first.
fn element_of(head: Head, bytes: []const u8) Element {
    assert(bytes.len == element_bytes(head.key_bytes, head.body_bytes));
    const key_end = @sizeOf(Head) + @as(u32, head.key_bytes);
    return .{
        .key = bytes[@sizeOf(Head)..key_end],
        .body = bytes[key_end..],
        .pushed = head.pushed,
    };
}

/// Removes the run files in `folder` that a noface stopped while sorting left there.
pub fn remove_left_behind(folder: [:0]const u8) void {
    const Left = struct {
        folder: []const u8,

        fn entry(left: *@This(), name: []const u8, is_dir: bool) void {
            if (is_dir or !std.mem.endsWith(u8, name, run_suffix)) return;
            var path_buffer: [files.path_bytes_max]u8 = undefined;
            const format = "{s}/{s}";
            const parts = .{ left.folder, name };
            files.remove(std.fmt.bufPrintSentinel(&path_buffer, format, parts, 0) catch return);
        }
    };
    assert(folder.len > 0);
    var left: Left = .{ .folder = folder };
    const listing = calls.each_entry(folder, &left, Left.entry);
    if (listing != .whole) log.info("library: run files left behind not all found", .{});
}

/// A key of the tests', and how many of their elements have one.
const test_element_bytes = element_bytes(test_key_bytes, @sizeOf(u32));
const test_key_bytes = 12;

/// Pushes `count` elements into `s`, the `i`th's body `i`, their keys 0 to 12 bytes long and
/// many alike.
fn test_push(s: *Sorter, count: u32) !void {
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    for (0..count) |i| {
        var key: [test_key_bytes]u8 = undefined;
        for (&key) |*byte| byte.* = if (random.boolean()) 0xff else random.uintLessThan(u8, 3);
        const key_len = random.uintAtMost(u32, test_key_bytes);
        const body: u32 = @intCast(i);
        try s.push(key[0..key_len], std.mem.asBytes(&body));
    }
}

/// How many run files are in `folder`.
fn test_runs_in(folder: [:0]const u8) !u32 {
    const Count = struct {
        fn entry(count: *u32, name: []const u8, _: bool) void {
            if (std.mem.endsWith(u8, name, run_suffix)) count.* += 1;
        }
    };
    var count: u32 = 0;
    try std.testing.expectEqual(.whole, calls.each_entry(folder, &count, Count.entry));
    return count;
}

/// An arena that holds about `elements` of the tests' elements.
fn test_arena_bytes(elements: u32) u32 {
    return std.mem.alignForward(u32, elements * (test_element_bytes + @sizeOf(u32)), 4);
}

test "elements come out in one order through any arena, however many rounds of merging" {
    const count = 2000;
    const holds_all = count;
    const holds_ten = 10;
    const merges_twice_over = 3;
    var folder_buffer: [64]u8 = undefined;
    const folder = try test_paths.folder_path(&folder_buffer, "sorter");
    defer test_paths.remove_folder(folder);
    const alloc = std.testing.allocator;
    var expected: [count]u32 = undefined;
    var beats: heartbeat.Beats = .start(null);
    for ([_]u32{ holds_all, holds_ten, merges_twice_over }) |holds| {
        const arena = try alloc.alignedAlloc(u8, .of(u32), test_arena_bytes(holds));
        defer alloc.free(arena);
        var s: Sorter = .start(arena, folder, "test", test_element_bytes, &beats);
        for (0..2) |_| {
            defer s.reset();
            try test_push(&s, count);
            const spilled = s.runs_end > 0;
            try std.testing.expectEqual(holds != holds_all, spilled);
            try s.finish();
            var key_before: [test_key_bytes]u8 = undefined;
            var before: Element = .{ .key = "", .body = "", .pushed = 0 };
            for (0..count) |i| {
                const element = (try s.next()).?;
                if (i > 0) try std.testing.expect(before.before(&element));
                before = .{ .key = key_before[0..element.key.len], .body = "", .pushed = 0 };
                @memcpy(key_before[0..element.key.len], element.key);
                before.pushed = element.pushed;
                const body = std.mem.bytesToValue(u32, element.body[0..4]);
                if (holds == holds_all) expected[i] = body;
                try std.testing.expectEqual(expected[i], body);
            }
            try std.testing.expectEqual(null, try s.next());
        }
        try std.testing.expectEqual(0, try test_runs_in(folder));
        try test_push(&s, count);
        try s.finish();
        try s.rank();
        for ([_]u32{ count - 1, 0, 700, 701, 5 }) |place| {
            try std.testing.expectEqual(expected[place], try s.at(u32, place));
        }
        s.reset();
        try std.testing.expectEqual(0, try test_runs_in(folder));
    }
}

test "a sort that fits its arena writes nothing, and one of nothing gives nothing" {
    var arena: [test_arena_bytes(8)]u8 align(4) = undefined;
    var beats: heartbeat.Beats = .start(null);
    const nowhere = "/nonexistent-noface-folder";
    var s: Sorter = .start(&arena, nowhere, "test", test_element_bytes, &beats);
    try s.finish();
    try std.testing.expectEqual(null, try s.next());
    s.reset();
    try s.push("b", "1");
    try s.push("a", "2");
    try s.finish();
    try std.testing.expectEqualStrings("a", (try s.next()).?.key);
    s.reset();
}

test "a run that can't be written is an error, and leaves no run file behind" {
    var folder_buffer: [64]u8 = undefined;
    const folder = try test_paths.folder_path(&folder_buffer, "sorter-full");
    defer test_paths.remove_folder(folder);
    var path_buffer: [96]u8 = undefined;
    const in_the_way = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/test-5.run", .{folder}, 0);
    try std.testing.expectEqual(0, calls.mkdir(in_the_way, 0o755));
    var arena: [test_arena_bytes(10)]u8 align(4) = undefined;
    var beats: heartbeat.Beats = .start(null);
    var s: Sorter = .start(&arena, folder, "test", test_element_bytes, &beats);
    try std.testing.expectError(error.CantWrite, test_push(&s, 2000));
    s.reset();
    const only_the_one_in_the_way = try test_runs_in(folder) == 1;
    try std.testing.expect(only_the_one_in_the_way);
}

test "a run cut short or damaged is an error, never read past" {
    var folder_buffer: [64]u8 = undefined;
    const folder = try test_paths.folder_path(&folder_buffer, "sorter-torn");
    defer test_paths.remove_folder(folder);
    var path_buffer: [96]u8 = undefined;
    const first = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/test-0.run", .{folder}, 0);
    var arena: [test_arena_bytes(100)]u8 align(4) = undefined;
    var beats: heartbeat.Beats = .start(null);
    var s: Sorter = .start(&arena, folder, "test", test_element_bytes, &beats);
    const all_ones: [40]u8 = @splat(0xff);
    const damaged: [3][]const u8 = .{ "abc", &all_ones, "\x04\x00\x04\x00\x00\x00\x00\x00" };
    for (damaged) |bytes| {
        defer s.reset();
        try test_push(&s, 200);
        try std.testing.expect(file.write_small(first, bytes));
        try std.testing.expectError(error.CantRead, s.finish());
    }
}

test "run files a noface stopped while sorting left behind are removed, and no other file" {
    var folder_buffer: [64]u8 = undefined;
    const folder = try test_paths.folder_path(&folder_buffer, "sorter-left");
    defer test_paths.remove_folder(folder);
    var buffer: [96]u8 = undefined;
    for ([_][]const u8{ "titles-0.run", "titles-71.run", "records" }) |name| {
        const path = try std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ folder, name }, 0);
        try std.testing.expect(file.write_small(path, "left"));
    }
    remove_left_behind(folder);
    try std.testing.expectEqual(0, try test_runs_in(folder));
    const not_a_run = try std.fmt.bufPrintSentinel(&buffer, "{s}/records", .{folder}, 0);
    try std.testing.expect(file.exists(not_a_run));
}
