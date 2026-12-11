//! A PostScript calculator function (ISO 32000-1, 7.10.5): its program read, compiled
//! into steps, its `if` and `ifelse` made jumps forward, and run on an operand stack
//! for each input; function.zig reads the functions of every other type.
const std = @import("std");
const assert = std.debug.assert;
const document = @import("document.zig");
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const values_max = @import("function.zig").values_max;
const Document = document.Document;

/// The most bytes a calculator's program takes, and the most steps it compiles to.
const program_bytes_max = 1 << 16;
const program_steps_max = 1 << 12;
/// The most a calculator's operand stack holds (annex C, table C.1).
const stack_max = 100;
/// A calculator's `if` and `ifelse` blocks inside one another this deep at most.
const blocks_depth_max = 16;
/// The degrees in a turn, which a calculator's angles are given in (7.10.5.2).
const degrees_turn = 360;

comptime {
    assert(program_steps_max * 2 <= program_bytes_max); // A step is two bytes at least
}

/// A value on a calculator's stack (7.10.5): an integer, a real or a boolean.
const Value = struct {
    number: f64,
    kind: enum { integer, real, boolean },

    fn real(number: f64) Value {
        return .{ .number = number, .kind = .real };
    }

    fn boolean(truth: bool) Value {
        return .{ .number = if (truth) 1 else 0, .kind = .boolean };
    }

    /// An integer when it's whole and fits in 32 bits, as PostScript's do, else a real.
    fn integer(number: f64) Value {
        const fits = number >= std.math.minInt(i32) and number <= std.math.maxInt(i32);
        return .{ .number = number, .kind = if (fits) .integer else .real };
    }
};

/// The calculator's operators (7.10.5.2, table 42) by what each takes: `true` and
/// `false` are compiled into values pushed, `if` and `ifelse` into jumps.
const Operator = union(enum) {
    unary: Unary,
    binary: Binary,
    shuffle: Shuffle,

    /// The operator a word names: null for none.
    fn of(word: []const u8) ?Operator {
        if (std.meta.stringToEnum(Unary, word)) |unary| return .{ .unary = unary };
        if (std.meta.stringToEnum(Binary, word)) |binary| return .{ .binary = binary };
        if (std.meta.stringToEnum(Shuffle, word)) |shuffle| return .{ .shuffle = shuffle };
        return null;
    }
};

/// Operators taking one value.
const Unary = enum {
    abs,
    neg,
    ceiling,
    floor,
    round,
    truncate,
    cvi,
    cvr,
    sqrt,
    ln,
    log,
    sin,
    cos,
    not,
};

/// Operators taking two values.
const Binary = enum {
    add,
    sub,
    mul,
    div,
    idiv,
    mod,
    atan,
    exp,
    @"and",
    @"or",
    xor,
    bitshift,
    eq,
    ne,
    ge,
    gt,
    le,
    lt,
};

/// Operators that move values on the stack.
const Shuffle = enum { copy, dup, exch, index, pop, roll };

/// A step of a compiled program: a value pushed, an operator, or a jump forward.
const Step = union(enum) {
    push: Value,
    operator: Operator,
    /// Pops a boolean, and on false goes on from the step it names, a later one.
    unless: u32,
    /// Goes on from the step it names, a later one.
    jump: u32,
    /// Where a block began or ended, as no jump is: nothing.
    nothing,
};

/// A PostScript calculator function (7.10.5): its program compiled.
pub const Calculator = struct {
    steps: []const Step,

    /// The program run on `x`, its outputs the values it leaves on the stack's top;
    /// each the least (0, then clipped to the range) when the program fails.
    pub fn run(calculator: *const Calculator, x: []const f64, out: []f64) void {
        assert(x.len <= values_max);
        assert(out.len >= 1);
        var stack: Stack = .{};
        for (x) |value| {
            const pushed = stack.push(.real(value));
            assert(pushed); // The stack holds more than any function's inputs
        }
        @memset(out, 0);
        if (!execute(calculator.steps, &stack)) return;
        if (stack.count < out.len) return;
        const left = stack.values[stack.count - out.len .. stack.count];
        for (out, left) |*value, kept| value.* = kept.number;
    }
};

/// The operand stack a program runs on.
const Stack = struct {
    values: [stack_max]Value = undefined,
    count: u32 = 0,

    /// False when it's full, or for a number that isn't one (a root of a negative, a
    /// division by a fraction too small): the program fails, so every value held is one.
    fn push(stack: *Stack, value: Value) bool {
        assert(stack.count <= stack_max);
        if (stack.count == stack_max) return false;
        if (!std.math.isFinite(value.number)) return false;
        stack.values[stack.count] = value;
        stack.count += 1;
        assert(stack.count <= stack_max);
        return true;
    }

    /// Null when it's empty.
    fn pop(stack: *Stack) ?Value {
        assert(stack.count <= stack_max);
        if (stack.count == 0) return null;
        stack.count -= 1;
        return stack.values[stack.count];
    }

    /// The top value as a count of the values below it: null for none, or for one that
    /// isn't an integer from 0 to as many as are left.
    fn pop_count(stack: *Stack) ?u32 {
        assert(stack.count <= stack_max);
        const value = stack.pop() orelse return null;
        if (value.kind != .integer) return null;
        const left: f64 = @floatFromInt(stack.count);
        if (!(value.number >= 0 and value.number <= left)) return null;
        const count: u32 = @intFromFloat(value.number);
        assert(count <= stack.count);
        return count;
    }
};

/// Runs `steps` on `stack`: false when the program fails (a value of the wrong kind,
/// too few or too many on the stack, a division by none). Every jump goes forward, so
/// each step is run once at most.
fn execute(steps: []const Step, stack: *Stack) bool {
    assert(steps.len <= program_steps_max);
    var at: u32 = 0;
    for (0..steps.len + 1) |_| {
        if (at >= steps.len) return true;
        const step = steps[at];
        at += 1;
        switch (step) {
            .push => |value| if (!stack.push(value)) return false,
            .operator => |operator| if (!operate(stack, operator)) return false,
            .unless => |to| {
                assert(to >= at); // Forward, as compiled
                const condition = stack.pop() orelse return false;
                if (condition.kind != .boolean) return false;
                if (condition.number == 0) at = to;
            },
            .jump => |to| {
                assert(to >= at);
                at = to;
            },
            .nothing => {},
        }
    } else unreachable; // A step a turn, each later than the last
}

/// One operator run on `stack`: false when it fails.
fn operate(stack: *Stack, operator: Operator) bool {
    assert(stack.count <= stack_max);
    const done = switch (operator) {
        .unary => |unary| unary: {
            const a = stack.pop() orelse return false;
            const made = one(unary, a) orelse return false;
            break :unary stack.push(made);
        },
        .binary => |binary| binary: {
            const b = stack.pop() orelse return false;
            const a = stack.pop() orelse return false;
            const made = two(binary, a, b) orelse return false;
            break :binary stack.push(made);
        },
        .shuffle => |shuffle| shuffled(stack, shuffle),
    };
    assert(stack.count <= stack_max);
    return done;
}

/// An operator of one value, on `a`: null when `a` is of the wrong kind.
fn one(operator: Unary, a: Value) ?Value {
    assert(std.math.isFinite(a.number)); // As the stack holds them
    if (operator == .not) return not(a);
    if (a.kind == .boolean) return null;
    const x = a.number;
    const whole = a.kind == .integer;
    const radians = x * std.math.pi / (degrees_turn / 2);
    const made: Value = switch (operator) {
        .abs => if (whole) .integer(@abs(x)) else .real(@abs(x)),
        .neg => if (whole) .integer(-x) else .real(-x),
        .ceiling => if (whole) a else .real(@ceil(x)),
        .floor => if (whole) a else .real(@floor(x)),
        .round => if (whole) a else .real(@floor(x + 0.5)),
        .truncate => if (whole) a else .real(@trunc(x)),
        .cvi => cvi: {
            const truncated: Value = .integer(@trunc(x));
            if (truncated.kind != .integer) return null; // Past an integer's reach
            break :cvi truncated;
        },
        .cvr => .real(x),
        .sqrt => .real(@sqrt(x)),
        .ln => .real(@log(x)),
        .log => .real(@log10(x)),
        .sin => .real(@sin(radians)),
        .cos => .real(@cos(radians)),
        .not => unreachable, // Read above, as it takes booleans too
    };
    assert(made.kind != .boolean);
    return made;
}

/// `not`: a boolean's opposite, or an integer's bits turned over; null for a real.
fn not(a: Value) ?Value {
    assert(std.math.isFinite(a.number));
    const made: Value = switch (a.kind) {
        .boolean => .boolean(a.number == 0),
        .integer => .integer(@floatFromInt(~@as(i32, @intFromFloat(a.number)))),
        .real => return null,
    };
    assert(made.kind == a.kind);
    return made;
}

/// An operator of two values, on `a` and `b`, `b` the top: null when either is of the
/// wrong kind, or it divides by none.
fn two(operator: Binary, a: Value, b: Value) ?Value {
    assert(std.math.isFinite(a.number));
    assert(std.math.isFinite(b.number));
    switch (operator) {
        .@"and", .@"or", .xor, .bitshift => return bitwise(operator, a, b),
        .eq, .ne => {
            if ((a.kind == .boolean) != (b.kind == .boolean)) return null;
            return .boolean((a.number == b.number) == (operator == .eq));
        },
        .add, .sub, .mul, .div, .idiv, .mod, .atan, .exp, .ge, .gt, .le, .lt => {},
    }
    if (a.kind == .boolean or b.kind == .boolean) return null;
    const x = a.number;
    const y = b.number;
    const whole = a.kind == .integer and b.kind == .integer;
    return switch (operator) {
        .add => if (whole) .integer(x + y) else .real(x + y),
        .sub => if (whole) .integer(x - y) else .real(x - y),
        .mul => if (whole) .integer(x * y) else .real(x * y),
        .div => if (y == 0) null else .real(x / y),
        // Integers, or reals of whole values (`floor`'s), as other readers take them
        .idiv => if (!whole_values(x, y) or y == 0) null else .integer(@trunc(x / y)),
        .mod => if (!whole_values(x, y) or y == 0) null else .integer(@rem(x, y)),
        .atan => atan(x, y),
        .exp => .real(std.math.pow(f64, x, y)),
        .ge => .boolean(x >= y),
        .gt => .boolean(x > y),
        .le => .boolean(x <= y),
        .lt => .boolean(x < y),
        .@"and", .@"or", .xor, .bitshift, .eq, .ne => unreachable, // Read above
    };
}

/// Whether both numbers are whole, as `idiv` and `mod` take them.
fn whole_values(x: f64, y: f64) bool {
    return @trunc(x) == x and @trunc(y) == y;
}

/// `atan`: the angle of `numerator` over `denominator`, in degrees from 0 to a turn;
/// null when both are none.
fn atan(numerator: f64, denominator: f64) ?Value {
    if (numerator == 0 and denominator == 0) return null;
    const degrees = std.math.atan2(numerator, denominator) * (degrees_turn / 2) / std.math.pi;
    const turned = if (degrees < 0) degrees + degrees_turn else degrees;
    assert(!(turned < 0));
    return .real(turned);
}

/// `and`, `or` and `xor` of two booleans or two integers, bit by bit, and `bitshift`
/// of an integer: null for any other kinds.
fn bitwise(operator: Binary, a: Value, b: Value) ?Value {
    assert(std.math.isFinite(a.number));
    if (a.kind != b.kind or a.kind == .real) return null;
    const x: i32 = @intFromFloat(a.number);
    const y: i32 = @intFromFloat(b.number);
    const made: i32 = switch (operator) {
        .@"and" => x & y,
        .@"or" => x | y,
        .xor => x ^ y,
        .bitshift => shift: {
            if (a.kind != .integer) return null;
            const by: u5 = @intCast(@min(@abs(y), @bitSizeOf(i32) - 1));
            break :shift if (y >= 0) x << by else x >> by;
        },
        .add, .sub, .mul, .div, .idiv, .mod, .atan, .exp => unreachable, // Not bitwise
        .eq, .ne, .ge, .gt, .le, .lt => unreachable,
    };
    if (a.kind == .boolean) return .boolean(made != 0);
    const value: Value = .integer(@floatFromInt(made));
    assert(value.kind == .integer);
    return value;
}

/// The stack operators: false when the stack holds too few values, or would hold too
/// many.
fn shuffled(stack: *Stack, operator: Shuffle) bool {
    assert(stack.count <= stack_max);
    switch (operator) {
        .dup => {
            const top = stack.pop() orelse return false;
            return stack.push(top) and stack.push(top);
        },
        .exch => {
            const b = stack.pop() orelse return false;
            const a = stack.pop() orelse return false;
            return stack.push(b) and stack.push(a);
        },
        .pop => return stack.pop() != null,
        .copy => {
            const count = stack.pop_count() orelse return false;
            if (stack.count + count > stack_max) return false;
            const from = stack.count - count;
            for (0..count) |i| stack.values[stack.count + i] = stack.values[from + i];
            stack.count += count;
            return true;
        },
        .index => {
            const below = stack.pop_count() orelse return false;
            if (below >= stack.count) return false;
            return stack.push(stack.values[stack.count - 1 - below]);
        },
        .roll => {
            const by = stack.pop() orelse return false;
            if (by.kind != .integer) return false;
            const count = stack.pop_count() orelse return false;
            if (count == 0) return true;
            const turns: u32 = @intFromFloat(@mod(by.number, @as(f64, @floatFromInt(count))));
            assert(turns < count);
            std.mem.rotate(Value, stack.values[stack.count - count .. stack.count], count - turns);
            return true;
        },
    }
}

/// A calculator's stream, object `ref`, read and compiled: null for one that can't be.
// Assertions: it reads the file's own stream, which may hold anything.
pub fn read(
    doc: *Document,
    work: std.mem.Allocator,
    ref: object.Ref,
) error{OutOfMemory}!?Calculator {
    const unpacked = try doc.stream_bytes(work, ref, program_bytes_max) orelse return null;
    if (unpacked.bytes.len > program_bytes_max) return null; // Unfiltered, the file's own
    const steps = try compile(work, unpacked.bytes) orelse return null;
    return .{ .steps = steps };
}

/// A block of a program between its braces: the steps marking where it begins and ends.
const Block = struct { start: u32, end: u32 };

/// The blocks a program being compiled holds open, and those closed at each depth not
/// yet taken by `if` or `ifelse`: one for `if`, two for `ifelse`, at most.
const Blocks = struct {
    opened: [blocks_depth_max + 1]u32 = undefined,
    waiting: [blocks_depth_max + 1][2]Block = undefined,
    waiting_count: [blocks_depth_max + 1]u32 = @splat(0),
    /// Blocks open inside the program's own braces.
    depth: u32 = 0,
};

/// A program's text compiled into steps (7.10.5.1): its blocks' `if` and `ifelse` made
/// jumps forward. Null for one that isn't a program: unbalanced braces, a block no
/// `if` or `ifelse` takes, a word that names no operator, too many steps, or blocks too
/// deep.
fn compile(work: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const Step {
    assert(text.len <= program_bytes_max);
    var tokens: Tokens = .{ .text = text };
    const first = tokens.next() orelse return null;
    if (first != .open) return null;
    // Each step is made from a token of a byte at least
    const steps = try work.alloc(Step, @min(text.len, program_steps_max));
    var count: u32 = 0;
    var blocks: Blocks = .{};
    for (0..text.len) |_| {
        const token = tokens.next() orelse return null; // Never closed
        const depth = blocks.depth;
        if (token == .close and depth == 0) {
            if (blocks.waiting_count[0] != 0) return null;
            assert(count <= steps.len);
            return steps[0..count];
        }
        if (count == steps.len) return null;
        const step: Step = switch (token) {
            .open => open: {
                if (depth == blocks_depth_max or blocks.waiting_count[depth] == 2) return null;
                blocks.opened[depth] = count;
                blocks.depth += 1;
                blocks.waiting_count[depth + 1] = 0;
                break :open .nothing;
            },
            .close => close: {
                if (blocks.waiting_count[depth] != 0) return null;
                blocks.depth -= 1;
                const waiting = &blocks.waiting_count[depth - 1];
                const block: Block = .{ .start = blocks.opened[depth - 1], .end = count };
                blocks.waiting[depth - 1][waiting.*] = block;
                waiting.* += 1;
                break :close .nothing;
            },
            .word => |word| word: {
                if (eq(word, "if") or eq(word, "ifelse")) {
                    if (!conditional(steps, &blocks, eq(word, "if"))) return null;
                    continue;
                }
                if (blocks.waiting_count[depth] != 0) return null;
                break :word step_of(word) orelse return null;
            },
        };
        steps[count] = step;
        count += 1;
    }
    return null; // More tokens than bytes: none
}

/// `if` (`single`) or `ifelse`, taking the blocks waiting at the current depth, made
/// jumps: false when there aren't as many as it takes.
fn conditional(steps: []Step, blocks: *Blocks, single: bool) bool {
    assert(blocks.depth <= blocks_depth_max);
    const depth = blocks.depth;
    const waiting = &blocks.waiting_count[depth];
    const taken = blocks.waiting[depth];
    const wanted: u32 = if (single) 1 else 2;
    if (waiting.* != wanted) return false;
    waiting.* = 0;
    if (single) {
        steps[taken[0].start] = .{ .unless = taken[0].end + 1 };
        return true;
    }
    assert(taken[0].end + 1 == taken[1].start); // Nothing between them, as compiled
    steps[taken[0].start] = .{ .unless = taken[1].start };
    steps[taken[0].end] = .{ .jump = taken[1].end };
    return true;
}

/// The step a word makes: a number pushed, a boolean pushed, or an operator; null for
/// a word that's none of them.
fn step_of(word: []const u8) ?Step {
    assert(word.len > 0);
    assert(word[0] != '{'); // A brace is a token of its own
    if (eq(word, "true")) return .{ .push = .boolean(true) };
    if (eq(word, "false")) return .{ .push = .boolean(false) };
    if (Operator.of(word)) |operator| return .{ .operator = operator };
    // A number as PDF writes one (7.3.3), as the file's own numbers are read
    const number = lexer.number(word) orelse return null;
    return switch (number) {
        .integer => |value| .{ .push = .integer(@floatFromInt(value)) },
        .real => |value| .{ .push = .real(value) },
        .name, .literal, .hex, .array_open, .array_close, .dict_open, .dict_close, .keyword => {
            unreachable; // A word read as a number is one
        },
    };
}

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

/// A program's tokens (7.10.5.1): its braces and its words, white space and comments
/// between them skipped.
const Tokens = struct {
    text: []const u8,
    at: u32 = 0,

    const Token = union(enum) { open, close, word: []const u8 };

    /// The next token, null at the end.
    fn next(tokens: *Tokens) ?Token {
        assert(tokens.at <= tokens.text.len);
        const text = tokens.text;
        // Past space and comments, each turn a byte further at least
        while (tokens.at < text.len) {
            const byte = text[tokens.at];
            if (byte == '%') {
                const end = std.mem.indexOfAnyPos(u8, text, tokens.at, "\r\n") orelse text.len;
                tokens.at = @intCast(end);
            } else if (lexer.is_space(byte)) {
                tokens.at += 1;
            } else break;
        }
        if (tokens.at == text.len) return null;
        const start = tokens.at;
        tokens.at += 1;
        if (text[start] == '{') return .open;
        if (text[start] == '}') return .close;
        // A word ends at white space or a delimiter (7.2.2), a brace among them
        while (tokens.at < text.len and lexer.is_regular(text[tokens.at])) tokens.at += 1;
        assert(tokens.at > start);
        return .{ .word = text[start..tokens.at] };
    }
};

test "a calculator's program runs its blocks by their conditions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const work = arena.allocator();
    // 7.10.5.2's example of a dot function, and an `ifelse` inside an `if`
    const program = "{ 360 mul sin 2 div exch 360 mul sin 2 div add }";
    const steps = (try compile(work, program)).?;
    var out: [1]f64 = undefined;
    const calculator: Calculator = .{ .steps = steps };
    calculator.run(&.{ 0.25, 0.25 }, &out);
    try std.testing.expectApproxEqAbs(@as(f64, 1), out[0], 1e-9);
    const branching = "{ dup 0.5 gt { dup 0.75 gt { pop 3 } { pop 2 } ifelse } { pop 1 } ifelse }";
    const chosen: Calculator = .{ .steps = (try compile(work, branching)).? };
    for ([_][2]f64{ .{ 0.1, 1 }, .{ 0.6, 2 }, .{ 0.9, 3 } }) |case| {
        chosen.run(&.{case[0]}, &out);
        try std.testing.expectEqual(case[1], out[0]);
    }
    const stack_moves = "{ 1 2 3 3 1 roll 2 index exch pop add add }";
    const moved: Calculator = .{ .steps = (try compile(work, stack_moves)).? };
    moved.run(&.{}, &out);
    try std.testing.expectEqual(@as(f64, 7), out[0]); // 3 1 2, then 3 1 3
    // Not programs: a block no `if` takes, braces left open, an unknown word
    for ([_][]const u8{ "{ 1 { 2 } }", "{ 1 { 2 } if", "{ 1 frobnicate }", "1 2 add" }) |bad| {
        try std.testing.expect(try compile(work, bad) == null);
    }
    // A program that fails as it runs gives the least
    const failing: Calculator = .{ .steps = (try compile(work, "{ 1 0 idiv }")).? };
    failing.run(&.{}, &out);
    try std.testing.expectEqual(@as(f64, 0), out[0]);
}
