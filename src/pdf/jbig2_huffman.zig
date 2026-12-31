//! JBIG2's Huffman tables (ITU-T T.88 | ISO/IEC 14492, Annex B): lines of a prefix length
//! and a range each, their prefix codes assigned from the lengths alone (B.3), and a value
//! read by its prefix then its range's bits (B.4). The standard ones (B.5), a code table
//! segment's (7.4.13) and a text region's symbol IDs' (7.4.3.1.7) are made alike.
const std = @import("std");
const assert = std.debug.assert;
const bits_mod = @import("bits.zig");
const bitmap = @import("jbig2_bitmap.zig");
const Bits = bits_mod.Bits;
const Memory = bitmap.Memory;
const Error = bitmap.Error;

/// The longest prefix a table's line may have.
pub const prefix_most = 32;
/// The bits of the lower and upper range lines' ranges (B.2 steps 7 and 9).
const open_range_bits = 32;

/// What a table line stands for (B.2): a range of its own, the lower or upper range
/// line, or the out-of-band value.
const Kind = enum { normal, lower, upper, oob };

/// A table line (B.2).
pub const Line = struct {
    /// 0 for a line never coded.
    prefix_length: u8,
    range_length: u8,
    range_low: i64,
    kind: Kind,
};

/// A line of `kind`, an open range's bits those of the lower and upper range lines (B.2
/// steps 7 and 9), and `range_length` a normal one's.
fn line_of(kind: Kind, prefix_length: u8, range_length: u8, range_low: i64) Line {
    assert(prefix_length <= prefix_most);
    assert(range_length <= open_range_bits);
    const range: u8 = switch (kind) {
        .normal => range_length,
        .lower, .upper => open_range_bits,
        .oob => 0,
    };
    return .{
        .prefix_length = prefix_length,
        .range_length = range,
        .range_low = range_low,
        .kind = kind,
    };
}

/// A table: its lines, and their prefix codes as B.3 assigns them, kept as the first
/// code of each length, the count of each, and the lines in code order.
pub const Table = struct {
    lines: []const Line,
    /// The coded lines by prefix length, then by their order in the table (B.3).
    order: []const u32,
    first_code: [prefix_most + 1]u64,
    count: [prefix_most + 1]u32,
    /// Where each length's lines begin in `order`.
    start: [prefix_most + 1]u32,

    /// The table of `lines`, its codes assigned as B.3 does, each length's after the last
    /// length's, doubled; `order` has room for each coded line.
    fn made(lines: []const Line, order: []u32) Table {
        var table: Table = .{
            .lines = lines,
            .order = order,
            .first_code = @splat(0),
            .count = @splat(0),
            .start = @splat(0),
        };
        for (lines) |line| {
            assert(line.prefix_length <= prefix_most);
            if (line.prefix_length > 0) table.count[line.prefix_length] += 1;
        }
        var placed: u32 = 0;
        for (1..prefix_most + 1) |length| {
            const before = table.first_code[length - 1] +| table.count[length - 1];
            table.first_code[length] = before *| 2;
            table.start[length] = placed;
            placed += table.count[length];
        }
        assert(placed == order.len);
        var filled = table.start;
        for (lines, 0..) |line, index| {
            if (line.prefix_length == 0) continue;
            order[filled[line.prefix_length]] = @intCast(index);
            filled[line.prefix_length] += 1;
        }
        assert(filled[prefix_most] == placed);
        return table;
    }

    /// A value read by its prefix code and its range's bits (B.4): null for the
    /// out-of-band value.
    pub fn decode(table: *const Table, bits: *Bits) Error!?i32 {
        assert(table.order.len <= table.lines.len);
        var code: u64 = 0;
        for (1..prefix_most + 1) |length| {
            code = code << 1 | bits.read_bit();
            const first = table.first_code[length];
            if (code >= first and code - first < table.count[length]) {
                const at = table.start[length] + @as(u32, @intCast(code - first));
                assert(at < table.order.len);
                return table.value_of(&table.lines[table.order[at]], bits);
            }
        }
        return error.Damaged;
    }

    /// The value of `line`, its range's bits read (B.4 steps 2 to 5).
    fn value_of(table: *const Table, line: *const Line, bits: *Bits) Error!?i32 {
        assert(line.prefix_length > 0);
        assert(line.range_length <= open_range_bits);
        assert(table.lines.len > 0);
        const offset: i64 = bits.read(@intCast(line.range_length));
        if (bits.past_end()) return error.Damaged;
        const value = switch (line.kind) {
            .oob => return null,
            .lower => line.range_low - offset,
            .normal, .upper => line.range_low + offset,
        };
        return std.math.cast(i32, value) orelse error.Damaged;
    }
};

/// A table as B.5 writes a standard one: its lowest value, and its lines' prefix and
/// range lengths.
const Spec = struct {
    low: i32,
    lines: []const [2]u8,
    /// The prefix lengths of its lower and upper range lines and its out-of-band one, 0
    /// for one it hasn't.
    lower: u8,
    upper: u8,
    oob: u8 = 0,
};

/// The lines a spec gives (B.2 steps 4 to 10): each normal line's range from where the
/// last ended, then the lower and upper range lines, and the out-of-band one.
fn lines_of(comptime spec: Spec) [spec.lines.len + 2 + @intFromBool(spec.oob > 0)]Line {
    var lines: [spec.lines.len + 2 + @intFromBool(spec.oob > 0)]Line = undefined;
    var low: i64 = spec.low;
    for (spec.lines, 0..) |line, index| {
        lines[index] = .{
            .prefix_length = line[0],
            .range_length = line[1],
            .range_low = low,
            .kind = .normal,
        };
        low += @as(i64, 1) << line[1];
    }
    const count = spec.lines.len;
    comptime assert(count > 0);
    comptime assert(low > spec.low);
    lines[count] = line_of(.lower, spec.lower, 0, @as(i64, spec.low) - 1);
    lines[count + 1] = line_of(.upper, spec.upper, 0, low);
    if (spec.oob > 0) lines[count + 2] = line_of(.oob, spec.oob, 0, 0);
    return lines;
}

/// The standard tables B.1 to B.15 (B.5), as their lines are given there.
const standard_specs = [_]Spec{
    // T.88, B.1
    .{ .low = 0, .lines = &.{ .{ 1, 4 }, .{ 2, 8 }, .{ 3, 16 } }, .lower = 0, .upper = 3 },
    // T.88, B.2
    .{
        .low = 0,
        .lines = &.{ .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 }, .{ 4, 3 }, .{ 5, 6 } },
        .lower = 0,
        .upper = 6,
        .oob = 6,
    },
    // T.88, B.3
    .{
        .low = -256,
        .lines = &.{ .{ 8, 8 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 }, .{ 4, 3 }, .{ 5, 6 } },
        .lower = 8,
        .upper = 7,
        .oob = 6,
    },
    // T.88, B.4
    .{
        .low = 1,
        .lines = &.{ .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 }, .{ 4, 3 }, .{ 5, 6 } },
        .lower = 0,
        .upper = 5,
    },
    // T.88, B.5
    .{
        .low = -255,
        .lines = &.{ .{ 7, 8 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 }, .{ 4, 3 }, .{ 5, 6 } },
        .lower = 7,
        .upper = 6,
    },
    // T.88, B.6
    .{
        .low = -2048,
        .lines = &.{
            .{ 5, 10 }, .{ 4, 9 }, .{ 4, 8 }, .{ 4, 7 }, .{ 5, 6 }, .{ 5, 5 },
            .{ 4, 5 },  .{ 2, 7 }, .{ 3, 7 }, .{ 3, 8 }, .{ 4, 9 }, .{ 4, 10 },
        },
        .lower = 6,
        .upper = 6,
    },
    // T.88, B.7
    .{
        .low = -1024,
        .lines = &.{
            .{ 4, 9 }, .{ 3, 8 }, .{ 4, 7 }, .{ 5, 6 }, .{ 5, 5 }, .{ 4, 5 },  .{ 4, 5 },
            .{ 5, 5 }, .{ 5, 6 }, .{ 4, 7 }, .{ 3, 8 }, .{ 3, 9 }, .{ 3, 10 },
        },
        .lower = 5,
        .upper = 5,
    },
    // T.88, B.8
    .{
        .low = -15,
        .lines = &.{
            .{ 8, 3 }, .{ 9, 1 }, .{ 8, 1 }, .{ 9, 0 }, .{ 7, 0 }, .{ 4, 0 },
            .{ 2, 1 }, .{ 5, 0 }, .{ 6, 0 }, .{ 3, 4 }, .{ 6, 1 }, .{ 4, 4 },
            .{ 4, 5 }, .{ 5, 6 }, .{ 5, 7 }, .{ 6, 7 }, .{ 7, 8 }, .{ 6, 10 },
        },
        .lower = 9,
        .upper = 9,
        .oob = 2,
    },
    // T.88, B.9
    .{
        .low = -31,
        .lines = &.{
            .{ 8, 4 }, .{ 9, 2 }, .{ 8, 2 }, .{ 9, 1 }, .{ 7, 1 },  .{ 4, 1 }, .{ 3, 1 },
            .{ 3, 1 }, .{ 5, 1 }, .{ 6, 1 }, .{ 3, 5 }, .{ 6, 2 },  .{ 4, 5 }, .{ 4, 6 },
            .{ 5, 7 }, .{ 5, 8 }, .{ 6, 8 }, .{ 7, 9 }, .{ 6, 11 },
        },
        .lower = 9,
        .upper = 9,
        .oob = 2,
    },
    // T.88, B.10
    .{
        .low = -21,
        .lines = &.{
            .{ 7, 4 }, .{ 8, 0 }, .{ 7, 0 }, .{ 5, 0 }, .{ 2, 2 },  .{ 5, 0 },
            .{ 6, 0 }, .{ 7, 0 }, .{ 8, 0 }, .{ 2, 6 }, .{ 5, 5 },  .{ 6, 5 },
            .{ 6, 6 }, .{ 6, 7 }, .{ 6, 8 }, .{ 6, 9 }, .{ 6, 10 }, .{ 7, 11 },
        },
        .lower = 8,
        .upper = 8,
        .oob = 2,
    },
    // T.88, B.11
    .{
        .low = 1,
        .lines = &.{
            .{ 1, 0 }, .{ 2, 1 }, .{ 4, 0 }, .{ 4, 1 }, .{ 5, 1 }, .{ 5, 2 },
            .{ 6, 2 }, .{ 7, 2 }, .{ 7, 3 }, .{ 7, 4 }, .{ 7, 5 }, .{ 7, 6 },
        },
        .lower = 0,
        .upper = 7,
    },
    // T.88, B.12
    .{
        .low = 1,
        .lines = &.{
            .{ 1, 0 }, .{ 2, 0 }, .{ 3, 1 }, .{ 5, 0 }, .{ 5, 1 }, .{ 6, 1 },
            .{ 7, 0 }, .{ 7, 1 }, .{ 7, 2 }, .{ 7, 3 }, .{ 7, 4 }, .{ 8, 5 },
        },
        .lower = 0,
        .upper = 8,
    },
    // T.88, B.13
    .{
        .low = 1,
        .lines = &.{
            .{ 1, 0 }, .{ 3, 0 }, .{ 4, 0 }, .{ 5, 0 }, .{ 4, 1 }, .{ 3, 3 },
            .{ 6, 1 }, .{ 6, 2 }, .{ 6, 3 }, .{ 6, 4 }, .{ 6, 5 }, .{ 7, 6 },
        },
        .lower = 0,
        .upper = 7,
    },
    // T.88, B.14
    .{
        .low = -2,
        .lines = &.{ .{ 3, 0 }, .{ 3, 0 }, .{ 1, 0 }, .{ 3, 0 }, .{ 3, 0 } },
        .lower = 0,
        .upper = 0,
    },
    // T.88, B.15
    .{
        .low = -24,
        .lines = &.{
            .{ 7, 4 }, .{ 6, 2 }, .{ 5, 1 }, .{ 4, 0 }, .{ 3, 0 }, .{ 1, 0 },
            .{ 3, 0 }, .{ 4, 0 }, .{ 5, 1 }, .{ 6, 2 }, .{ 7, 4 },
        },
        .lower = 7,
        .upper = 7,
    },
};

/// The coded lines of a spec's lines: those with a prefix.
fn coded_count(comptime lines: []const Line) u32 {
    var count: u32 = 0;
    for (lines) |line| count += @intFromBool(line.prefix_length > 0);
    comptime assert(count <= lines.len);
    comptime assert(count > 0);
    return count;
}

/// Standard table B.`number` (B.5), made once, at compile time.
pub fn standard(comptime number: u5) *const Table {
    comptime assert(number >= 1);
    comptime assert(number <= standard_specs.len);
    const made = comptime made: {
        @setEvalBranchQuota(1 << 14);
        const lines = lines_of(standard_specs[number - 1]);
        var order: [coded_count(&lines)]u32 = undefined;
        const table = Table.made(&lines, &order);
        const kept_order = order;
        const kept_lines = lines;
        var kept = table;
        kept.lines = &kept_lines;
        kept.order = &kept_order;
        break :made kept;
    };
    comptime assert(made.order.len == coded_count(made.lines));
    return &made;
}

/// The bytes of a code table segment's flags, lowest and highest values (B.2.1 to B.2.3).
const head_bytes = 1 + 4 + 4;

/// A code table segment's table (7.4.13, B.2), read from its data into `memory`:
/// `Damaged` for one cut short, or for a line whose range or prefix is past 32 bits.
pub fn read_table(memory: *Memory, data: []const u8) Error!Table {
    if (data.len < head_bytes) return error.Damaged;
    const flags = data[0];
    const has_oob = flags & 1 == 1;
    const prefix_bits: u6 = @intCast((flags >> 1 & 7) + 1);
    const range_bits: u6 = @intCast((flags >> 4 & 7) + 1);
    const low = std.mem.readInt(i32, data[1..5], .big);
    const high = std.mem.readInt(i32, data[5..9], .big);
    const sizes: LineSizes = .{
        .prefix = prefix_bits,
        .range = range_bits,
        .low = low,
        .high = high,
    };
    var counting: Bits = .{ .data = data[head_bytes..] };
    const normal = try normal_lines(&counting, sizes, null);
    const count = normal + 2 + @intFromBool(has_oob);
    const lines = try memory.alloc(Line, count);
    var reading: Bits = .{ .data = data[head_bytes..] };
    const read_again = try normal_lines(&reading, sizes, lines[0..normal]);
    assert(read_again == normal);
    const lower = try prefix_read(&reading, prefix_bits);
    lines[normal] = line_of(.lower, lower, 0, @as(i64, low) - 1);
    const upper = try prefix_read(&reading, prefix_bits);
    lines[normal + 1] = line_of(.upper, upper, 0, high);
    if (has_oob) lines[normal + 2] = line_of(.oob, try prefix_read(&reading, prefix_bits), 0, 0);
    const table = try made_in(memory, lines);
    assert(table.lines.len == count);
    return table;
}

/// How a code table segment's lines are written (B.2.1 to B.2.3).
const LineSizes = struct { prefix: u6, range: u6, low: i32, high: i32 };

/// A code table segment's normal lines (B.2 step 5), read until their ranges reach its
/// highest value, each into `into` when given: their count.
fn normal_lines(bits: *Bits, sizes: LineSizes, into: ?[]Line) Error!u32 {
    assert(sizes.prefix >= 1);
    var low: i64 = sizes.low;
    var count: u32 = 0;
    const lines_max = bits.total() / (sizes.prefix + sizes.range);
    for (0..@intCast(lines_max + 1)) |_| {
        const prefix_length = try prefix_read(bits, sizes.prefix);
        const range_length = bits.read(sizes.range);
        if (bits.past_end()) return error.Damaged;
        if (range_length > open_range_bits) return error.Damaged;
        const line = line_of(.normal, prefix_length, @intCast(range_length), low);
        if (into) |lines| lines[count] = line;
        count += 1;
        low += @as(i64, 1) << @intCast(range_length);
        if (low >= sizes.high) return count;
    } else unreachable;
}

/// A line's prefix length, `prefix_bits` bits (B.2 step 5a): `Damaged` past 32.
fn prefix_read(bits: *Bits, prefix_bits: u6) Error!u8 {
    assert(prefix_bits >= 1);
    assert(prefix_bits <= bits_mod.read_bits_most);
    const length = bits.read(prefix_bits);
    if (bits.past_end()) return error.Damaged;
    if (length > prefix_most) return error.Damaged;
    return @intCast(length);
}

/// The table of `lines`, its order in `memory`.
fn made_in(memory: *Memory, lines: []const Line) Error!Table {
    var coded: u32 = 0;
    for (lines) |line| coded += @intFromBool(line.prefix_length > 0);
    assert(coded <= lines.len);
    const order = try memory.alloc(u32, coded);
    const table: Table = .made(lines, order);
    assert(table.order.len == coded);
    return table;
}

/// The run codes a symbol ID table's code lengths are coded with (7.4.3.1.7, table 29):
/// a length each, and past those, the last one copied and two runs of 0s.
const run_codes = 35;
const run_code_bits = 4;
const copy_code = 32;
const short_zeros_code = 33;
const long_zeros_code = 34;

/// A text region's symbol ID table (7.4.3.1.7), read into `memory`, and `bits` past it to
/// its next byte: `count` lines, a symbol each, its value its index.
pub fn read_symbol_codes(memory: *Memory, bits: *Bits, count: u32) Error!Table {
    var run_lines: [run_codes]Line = undefined;
    for (&run_lines, 0..) |*line, index| {
        line.* = line_of(.normal, @intCast(bits.read(run_code_bits)), 0, @intCast(index));
    }
    var run_order: [run_codes]u32 = undefined;
    var coded: u32 = 0;
    for (run_lines) |line| coded += @intFromBool(line.prefix_length > 0);
    const runs: Table = .made(&run_lines, run_order[0..coded]);
    const lines = try memory.alloc(Line, count);
    var filled: u32 = 0;
    while (filled < count) {
        const code: u32 = @intCast(try runs.decode(bits) orelse return error.Damaged);
        const run = try run_of(bits, code, lines[0..filled]);
        if (run.repeat > count - filled) return error.Damaged;
        for (lines[filled..][0..run.repeat], filled..) |*line, index| {
            line.* = line_of(.normal, run.length, 0, @intCast(index));
        }
        assert(run.repeat > 0);
        filled += run.repeat;
    }
    bits.align_byte();
    const table = try made_in(memory, lines);
    assert(table.lines.len == count);
    assert(runs.order.len == coded);
    return table;
}

/// A run of code lengths: `repeat` of `length`.
const Run = struct { length: u8, repeat: u32 };

/// What run code `code` stands for, its extra bits read (table 29), after the lengths
/// `before`.
fn run_of(bits: *Bits, code: u32, before: []const Line) Error!Run {
    assert(code < run_codes);
    const run: Run = switch (code) {
        copy_code => .{
            .length = if (before.len > 0)
                before[before.len - 1].prefix_length
            else
                return error.Damaged,
            .repeat = 3 + bits.read(2),
        },
        short_zeros_code => .{ .length = 0, .repeat = 3 + bits.read(3) },
        long_zeros_code => .{ .length = 0, .repeat = 11 + bits.read(7) },
        else => .{ .length = @intCast(code), .repeat = 1 },
    };
    if (bits.past_end()) return error.Damaged;
    assert(run.repeat >= 1);
    return run;
}

/// A table's line codes as B.5 writes them: each coded line's prefix in order.
fn test_codes(table: *const Table, out: [][]const u8, text: [][prefix_most]u8) void {
    for (table.lines, 0..) |line, index| {
        if (line.prefix_length == 0) {
            out[index] = "";
            continue;
        }
        for (1..prefix_most + 1) |length| {
            for (table.order[table.start[length]..][0..table.count[length]], 0..) |at, offset| {
                if (at != index) continue;
                const code = table.first_code[length] + offset;
                for (0..length) |bit| {
                    const one = code >> @intCast(length - 1 - bit) & 1 == 1;
                    text[index][bit] = if (one) '1' else '0';
                }
                out[index] = text[index][0..length];
            }
        }
    }
}

/// The codes of standard table B.`number`, in `room`.
fn test_standard_codes(comptime number: u5, room: *[24][prefix_most]u8) [24][]const u8 {
    var codes: [24][]const u8 = @splat("");
    test_codes(standard(number), &codes, room);
    return codes;
}

test "the standard tables' codes are those B.5 writes, the lower, upper and out-of-band last" {
    var room: [24][prefix_most]u8 = undefined;
    const b3 = test_standard_codes(3, &room);
    const b3_written = [_][]const u8{
        "11111110", "0", "10", "110", "1110", "11110", "11111111", "1111110", "111110",
    };
    for (b3_written, b3[0..b3_written.len]) |written, code| {
        try std.testing.expectEqualStrings(written, code);
    }
    const b8 = test_standard_codes(8, &room);
    const b8_out_of_band = standard(8).lines.len - 1;
    try std.testing.expectEqual(.oob, standard(8).lines[b8_out_of_band].kind);
    try std.testing.expectEqualStrings("11111100", b8[0]);
    try std.testing.expectEqualStrings("111111100", b8[1]);
    try std.testing.expectEqualStrings("00", b8[6]);
    try std.testing.expectEqualStrings("01", b8[b8_out_of_band]);
    const b15 = test_standard_codes(15, &room);
    const b15_upper = standard(15).lines.len - 1;
    try std.testing.expectEqual(.upper, standard(15).lines[b15_upper].kind);
    try std.testing.expectEqualStrings("1100", b15[3]);
    try std.testing.expectEqualStrings("0", b15[5]);
    try std.testing.expectEqualStrings("1111101", b15[10]);
    try std.testing.expectEqualStrings("1111111", b15[b15_upper]);
}

test "a value is its line's low one and its range's bits, below it for the lower range line" {
    const seven = 0b0_0111;
    const sixteen_and_1 = 0b10_0000_0001;
    const past_65808 = 0b111;
    var data: [7]u8 = undefined;
    const coded: u56 = seven << 51 | sixteen_and_1 << 41 | past_65808 << 38 | 5 << 6;
    std.mem.writeInt(u56, &data, coded, .big);
    var bits: Bits = .{ .data = &data };
    try std.testing.expectEqual(@as(?i32, 7), try standard(1).decode(&bits));
    try std.testing.expectEqual(@as(?i32, 16 + 1), try standard(1).decode(&bits));
    try std.testing.expectEqual(@as(?i32, 65808 + 5), try standard(1).decode(&bits));
    const below_257 = 0b1111_1111;
    var lower: Bits = .{ .data = &.{ below_257, 0, 0, 0, 2 } };
    try std.testing.expectEqual(@as(?i32, -257 - 2), try standard(3).decode(&lower));
}

test "the out-of-band line reads as no value" {
    var bits: Bits = .{ .data = &.{ 0b1111_1100, 0 } };
    try std.testing.expectEqual(@as(?i32, null), try standard(2).decode(&bits));
}

test "a code cut short by the data's end is damaged, never a value of the 0s past it" {
    var bits: Bits = .{ .data = &.{0b1100_0000} };
    try std.testing.expectError(error.Damaged, standard(1).decode(&bits));
}

test "a table whose lengths say more codes than there are is made, and reads on" {
    var memory: Memory = .init(std.testing.allocator, 1 << 12);
    defer memory.deinit();
    const lines: [3]Line = @splat(line_of(.normal, 1, 0, 7));
    const table = try made_in(&memory, &lines);
    var bits: Bits = .{ .data = &.{0b0100_0000} };
    try std.testing.expectEqual(@as(?i32, 7), try table.decode(&bits));
    try std.testing.expectEqual(@as(?i32, 7), try table.decode(&bits));
}

test "bits no line's code begins are damaged" {
    var memory: Memory = .init(std.testing.allocator, 1 << 12);
    defer memory.deinit();
    const table = try made_in(&memory, &.{line_of(.normal, 1, 0, 7)});
    var bits: Bits = .{ .data = &(@as([8]u8, @splat(0xff))) };
    try std.testing.expectError(error.Damaged, table.decode(&bits));
}

test "symbol ID lengths that copy the one before the first are damaged" {
    var memory: Memory = .init(std.testing.allocator, 1 << 12);
    defer memory.deinit();
    var data: [run_codes * run_code_bits / 8 + 1]u8 = @splat(0);
    const copy_code_length_1 = 0x10;
    data[copy_code * run_code_bits / 8] = copy_code_length_1;
    var bits: Bits = .{ .data = &data };
    try std.testing.expectError(error.Damaged, read_symbol_codes(&memory, &bits, 4));
}

test "a code table segment's table: B.2's example, Table B.1" {
    var memory: Memory = .init(std.testing.allocator, 1 << 12);
    defer memory.deinit();
    const data = [_]u8{ 0x42, 0, 0, 0, 0, 0, 0x01, 0x01, 0x10, 0x49, 0x23, 0x81, 0x80 };
    const table = try read_table(&memory, &data);
    try std.testing.expectEqual(5, table.lines.len);
    const expected = standard(1);
    for (table.lines, expected.lines) |line, standard_line| {
        try std.testing.expectEqual(standard_line.prefix_length, line.prefix_length);
        try std.testing.expectEqual(standard_line.range_low, line.range_low);
    }
    try std.testing.expectError(error.Damaged, read_table(&memory, data[0..10]));
}

test "a symbol ID table: 7.4.3.1.7's example's 32 code lengths" {
    var memory: Memory = .init(std.testing.allocator, 1 << 12);
    defer memory.deinit();
    const data = [_]u8{
        0x50, 0x03, 0x35, 0x32, 0x53, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x35, 0x0F, 0x8B, 0x30, 0x9E, 0xB8, 0x5F, 0x1D, 0xD2, 0x83, 0x00,
    };
    var bits: Bits = .{ .data = &data };
    const table = try read_symbol_codes(&memory, &bits, 32);
    const lengths = [_]u8{
        0, 0, 0, 9, 6, 6, 6, 6, 3, 4, 4, 4, 4, 4, 4, 0,
        7, 9, 8, 7, 5, 5, 5, 5, 5, 5, 3, 6, 7, 4, 7, 7,
    };
    for (table.lines, lengths) |line, length| {
        try std.testing.expectEqual(length, line.prefix_length);
    }
    try std.testing.expectEqual(@as(u64, data.len * 8), bits.at);
}
