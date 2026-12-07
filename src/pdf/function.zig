//! PDF functions (ISO 32000-1, 7.10): what a shading's colours and a separation's or a
//! DeviceN's tints are worked out by. Each is read from the file once into a bounded
//! form: a function and the parts a stitching function joins, and theirs, in one flat
//! list read without recursion, at most `nodes_max` of them; a PostScript calculator's
//! program compiled into steps whose jumps all go forward, so running it takes at most
//! as many steps as it has. A function that can't be read is none (null), and what it
//! was for isn't drawn: never a crash, never a hang.
const std = @import("std");
const assert = std.debug.assert;
const document = @import("document.zig");
const test_files = @import("test_files.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const object = @import("object.zig");
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;

/// The most inputs and outputs a function has: a DeviceN's tints, as many as a PDF's
/// implementation limits give it (annex C, table C.1: 32 colourants).
pub const values_max = 32;
/// The most functions read for one use: a function, the parts its stitching joins, and
/// theirs. A reference back to one of them is read again, so a loop ends here too.
const nodes_max = 64;
/// Stitching inside stitching this deep at most.
const depth_max = 8;
/// A sampled function's most inputs: each value is interpolated from the 2^m samples
/// around it (7.10.2).
const sampled_inputs_max = 8;
/// The most bytes a sampled function's samples take.
const samples_bytes_max = 1 << 20;
/// The bits a sample may have (7.10.2, table 39).
const sample_bits = [_]u32{ 1, 2, 4, 8, 12, 16, 24, 32 };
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
    assert(sampled_inputs_max <= values_max);
    assert(nodes_max <= std.math.maxInt(u16));
    assert(program_steps_max * 2 <= program_bytes_max); // A step is two bytes at least
}

/// One function, or an array of them each giving some of the outputs in turn, as a
/// shading's `/Function` may be (8.7.4.5): read once, worked out for any input.
pub const Functions = struct {
    parts: []const Function,
    inputs: u32,
    outputs: u32,
    /// The pieces of work one evaluation takes at most, for a page's budget.
    work: u32,

    /// The function or array of functions `given` is, each taking `inputs` values,
    /// read into `work`: null for one that can't be read, or gives more than
    /// `values_max` outputs.
    pub fn read(
        doc: *Document,
        work: std.mem.Allocator,
        given: Object,
        inputs: u32,
    ) error{OutOfMemory}!?Functions {
        assert(inputs >= 1);
        assert(inputs <= values_max);
        const value = try doc.deref(given);
        const list: []const Object = if (value == .array) value.array else &.{given};
        if (list.len == 0 or list.len > values_max) return null;
        const parts = try work.alloc(Function, list.len);
        var outputs: u32 = 0;
        var cost: u32 = 0;
        for (list, parts) |item, *part| {
            part.* = try Function.read(doc, work, item) orelse return null;
            if (part.inputs() != inputs) return null;
            outputs += part.outputs();
            if (outputs > values_max) return null;
            cost += part.work;
        }
        const functions: Functions = .{
            .parts = parts,
            .inputs = inputs,
            .outputs = outputs,
            .work = cost,
        };
        assert(functions.outputs >= 1);
        assert(functions.work >= functions.outputs);
        return functions;
    }

    /// The outputs `in` gives, each function's in turn.
    pub fn eval(functions: *const Functions, in: []const f64, out: []f64) void {
        assert(in.len == functions.inputs);
        assert(out.len == functions.outputs);
        var at: u32 = 0;
        for (functions.parts) |*part| {
            const count = part.outputs();
            part.eval(in, out[at..][0..count]);
            at += count;
        }
        assert(at == out.len);
    }
};

/// A function as read: its node and those its stitching joins, the first the function
/// itself; each part's index after its stitching's.
const Function = struct {
    nodes: []const Node,
    work: u32,

    fn inputs(function: *const Function) u32 {
        return @intCast(function.nodes[0].domain.len);
    }

    fn outputs(function: *const Function) u32 {
        return function.nodes[0].outputs;
    }

    /// The function `given` is, its parts read in turn from a queue, none inside
    /// another's reading: null for one that can't be read.
    fn read(doc: *Document, work: std.mem.Allocator, given: Object) error{OutOfMemory}!?Function {
        var queue: Queue = .{};
        queue.objects[0] = given;
        queue.depths[0] = 0;
        queue.count = 1;
        var nodes: [nodes_max]Node = undefined;
        var index: u32 = 0;
        // Each turn reads a node the queue holds, which holds no more than `nodes_max`
        while (index < queue.count) : (index += 1) {
            nodes[index] = try read_node(doc, work, &queue, index) orelse return null;
        }
        assert(queue.count <= nodes_max);
        if (!joined(nodes[0..queue.count])) return null;
        const read_nodes = try work.dupe(Node, nodes[0..queue.count]);
        var cost: u32 = 0;
        for (read_nodes) |*node| cost += node.work();
        const function: Function = .{ .nodes = read_nodes, .work = cost };
        assert(function.outputs() >= 1);
        assert(function.outputs() <= values_max);
        return function;
    }

    /// The outputs `in` gives: through stitching to the part that works them out, then
    /// clipped by each range on the way, the part's first.
    fn eval(function: *const Function, in: []const f64, out: []f64) void {
        assert(in.len == function.inputs());
        assert(out.len == function.outputs());
        var x: [values_max]f64 = undefined;
        @memcpy(x[0..in.len], in);
        var path: [depth_max + 1]u32 = undefined;
        var depth: u32 = 0;
        var at: u32 = 0;
        // Each turn goes a stitching deeper, as deep as the nodes were read at most
        for (0..depth_max + 1) |_| {
            const node = &function.nodes[at];
            clip(x[0..node.domain.len], node.domain);
            path[depth] = at;
            depth += 1;
            switch (node.kind) {
                .stitching => |*stitching| {
                    const step = stitching.step(x[0], node.domain[0]);
                    x[0] = step.x;
                    at = step.part;
                },
                .sampled => |*sampled| {
                    sampled.eval(x[0..node.domain.len], node.domain, out);
                    break;
                },
                .exponential => |*exponential| {
                    exponential.eval(x[0], out);
                    break;
                },
                .calculator => |*calculator| {
                    calculator.run(x[0..node.domain.len], out);
                    break;
                },
            }
        } else unreachable; // As deep as `depth_max`, as read
        for (0..depth) |back| {
            const node = &function.nodes[path[depth - 1 - back]];
            if (node.range.len == out.len) clip(out, node.range);
        }
        // A number that isn't (a root of a negative, a log of none) is the least
        for (out) |*value| {
            if (!std.math.isFinite(value.*)) value.* = 0;
        }
    }
};

/// The functions still to read for one function: each object and how deep a stitching
/// it is inside.
const Queue = struct {
    objects: [nodes_max]Object = undefined,
    depths: [nodes_max]u32 = undefined,
    count: u32 = 0,

    /// `given`, a part of the stitching at `depth`, to be read: its index, null when
    /// the queue holds as many as it may or it's too deep.
    fn add(queue: *Queue, given: Object, depth: u32) ?u16 {
        assert(queue.count <= nodes_max);
        if (queue.count == nodes_max or depth > depth_max) return null;
        const index: u16 = @intCast(queue.count);
        queue.objects[index] = given;
        queue.depths[index] = depth;
        queue.count += 1;
        assert(queue.count <= nodes_max);
        return index;
    }
};

/// A function's dictionary as read (7.10.1): its domain, its range (none when it gives
/// none), its outputs and what works them out.
const Node = struct {
    domain: []const [2]f64,
    range: []const [2]f64,
    outputs: u32,
    kind: Kind,

    /// The pieces of work it takes to work out at most.
    fn work(node: *const Node) u32 {
        const pieces: u32 = switch (node.kind) {
            .sampled => |sampled| (@as(u32, 1) << @intCast(sampled.size.len)) * node.outputs,
            .exponential, .stitching => node.outputs,
            .calculator => |calculator| @intCast(calculator.steps.len + node.outputs),
        };
        assert(pieces >= 1);
        return pieces;
    }
};

const Kind = union(enum) {
    sampled: Sampled,
    exponential: Exponential,
    stitching: Stitching,
    calculator: Calculator,
};

/// Node `index` of `queue` read: null for one that can't be. A stitching's parts are
/// added to the queue, read after it.
// Assertions: it reads the file's own dictionary, which may hold anything.
fn read_node(
    doc: *Document,
    work: std.mem.Allocator,
    queue: *Queue,
    index: u32,
) error{OutOfMemory}!?Node {
    const given = queue.objects[index];
    const dict = try doc.dict_of(given) orelse return null;
    const domain = try pairs(doc, work, dict.get("Domain")) orelse return null;
    if (domain.len == 0) return null;
    const range = try pairs(doc, work, dict.get("Range")) orelse &.{};
    const kind_number = (try doc.deref(dict.get("FunctionType") orelse .null)).number();
    const number = kind_number orelse return null;
    if (number == 0) {
        if (given != .ref) return null; // A stream is given by reference alone
        const sampled = try read_sampled(doc, work, dict, given.ref, domain, range) orelse
            return null;
        return .{ .domain = domain, .range = range, .outputs = @intCast(range.len), .kind = .{
            .sampled = sampled,
        } };
    }
    if (number == 2) {
        if (domain.len != 1) return null;
        const exponential = try read_exponential(doc, work, dict) orelse return null;
        const outputs: u32 = @intCast(exponential.c0.len);
        return .{ .domain = domain, .range = range, .outputs = outputs, .kind = .{
            .exponential = exponential,
        } };
    }
    if (number == 3) {
        if (domain.len != 1) return null;
        const depth = queue.depths[index] + 1;
        const stitching = try read_stitching(doc, work, dict, queue, depth) orelse return null;
        // Its outputs its parts', known once they're read (`joined`)
        return .{ .domain = domain, .range = range, .outputs = 0, .kind = .{
            .stitching = stitching,
        } };
    }
    if (number == 4) {
        if (given != .ref or range.len == 0) return null;
        const calculator = try read_calculator(doc, work, given.ref) orelse return null;
        return .{ .domain = domain, .range = range, .outputs = @intCast(range.len), .kind = .{
            .calculator = calculator,
        } };
    }
    return null;
}

/// Each stitching's outputs its parts', which must all give as many and take one input:
/// false when they don't. Parts come after their stitching, so read from the last.
fn joined(nodes: []Node) bool {
    assert(nodes.len >= 1);
    assert(nodes.len <= nodes_max);
    var index = nodes.len;
    while (index > 0) {
        index -= 1;
        const node = &nodes[index];
        const stitching = switch (node.kind) {
            .stitching => |stitching| stitching,
            .sampled, .exponential, .calculator => continue,
        };
        const outputs = nodes[stitching.parts[0]].outputs;
        for (stitching.parts) |part| {
            assert(part > index); // Read after it
            if (nodes[part].outputs != outputs) return false;
            if (nodes[part].domain.len != 1) return false;
        }
        node.outputs = outputs;
    }
    for (nodes) |node| {
        if (node.outputs == 0 or node.outputs > values_max) return false;
        if (node.range.len != 0 and node.range.len != node.outputs) return false;
    }
    return true;
}

/// An array of numbers as pairs, each its least then its most: null for one that
/// isn't, `values_max` pairs at most; empty for none given.
// Assertions: it reads the file's own array, which may hold anything.
fn pairs(
    doc: *Document,
    work: std.mem.Allocator,
    given: ?Object,
) error{OutOfMemory}!?[]const [2]f64 {
    const value = try doc.deref(given orelse return &.{});
    if (value != .array) return null;
    const array = value.array;
    if (array.len % 2 != 0 or array.len > 2 * values_max) return null;
    const made = try work.alloc([2]f64, array.len / 2);
    for (made, 0..) |*pair, index| {
        const low = (try doc.deref(array[2 * index])).number() orelse return null;
        const high = (try doc.deref(array[2 * index + 1])).number() orelse return null;
        if (!std.math.isFinite(low) or !std.math.isFinite(high)) return null;
        pair.* = .{ low, high };
    }
    return made;
}

/// An array of numbers, `values_max` at most: null for one that isn't.
// Assertions: it reads the file's own array, which may hold anything.
fn numbers(
    doc: *Document,
    work: std.mem.Allocator,
    given: Object,
) error{OutOfMemory}!?[]const f64 {
    const value = try doc.deref(given);
    if (value != .array or value.array.len > values_max) return null;
    const made = try work.alloc(f64, value.array.len);
    for (value.array, made) |item, *out| {
        out.* = (try doc.deref(item)).number() orelse return null;
        if (!std.math.isFinite(out.*)) return null;
    }
    return made;
}

/// Each value held within its pair's least and most.
fn clip(values: []f64, bounds: []const [2]f64) void {
    assert(values.len == bounds.len);
    assert(values.len <= values_max);
    for (values, bounds) |*value, pair| {
        const low = @min(pair[0], pair[1]);
        const high = @max(pair[0], pair[1]);
        value.* = std.math.clamp(value.*, low, high);
    }
}

/// `x` from the range `from` mapped linearly onto `to` (7.10.2's Interpolate): `to`'s
/// first when `from` is a point.
fn interpolate(x: f64, from: [2]f64, to: [2]f64) f64 {
    const span = from[1] - from[0];
    if (span == 0) return to[0];
    const mapped = to[0] + (x - from[0]) * (to[1] - to[0]) / span;
    assert(!std.math.isNan(mapped) or std.math.isNan(x));
    return mapped;
}

/// A sampled function (7.10.2): a table of samples over its inputs' grid, each value
/// interpolated linearly between the samples around it. Cubic interpolation (`/Order 3`)
/// is read as linear, which it allows (7.10.2, table 39).
const Sampled = struct {
    size: []const u32,
    bits: u32,
    encode: []const [2]f64,
    decode: []const [2]f64,
    samples: []const u8,

    fn eval(sampled: *const Sampled, x: []const f64, domain: []const [2]f64, out: []f64) void {
        assert(x.len == sampled.size.len);
        assert(out.len == sampled.decode.len);
        var below: [sampled_inputs_max]u32 = undefined;
        var share: [sampled_inputs_max]f64 = undefined;
        var strides: [sampled_inputs_max]u32 = undefined;
        var stride: u32 = 1;
        for (x, sampled.size, sampled.encode, domain, 0..) |value, size, encode, from, i| {
            const most: f64 = @floatFromInt(size - 1);
            const e = std.math.clamp(interpolate(value, from, encode), 0, most);
            const whole = @floor(e);
            below[i] = @intFromFloat(whole);
            // At the last sample there's none past it to step to
            share[i] = if (below[i] + 1 < size) e - whole else 0;
            strides[i] = stride;
            stride *= size;
        }
        const top: f64 = @floatFromInt((@as(u64, 1) << @intCast(sampled.bits)) - 1);
        const m: u5 = @intCast(x.len);
        for (out, sampled.decode, 0..) |*value, decode, output| {
            var sum: f64 = 0;
            for (0..@as(u32, 1) << m) |corner| {
                var weight: f64 = 1;
                var index: u32 = 0;
                for (0..x.len) |i| {
                    const step = (corner >> @intCast(i)) & 1;
                    weight *= if (step == 1) share[i] else 1 - share[i];
                    index += (below[i] + @as(u32, @intCast(step))) * strides[i];
                }
                if (weight == 0) continue;
                const at = @as(u64, index) * out.len + output;
                sum += weight * @as(f64, @floatFromInt(sampled.sample(at)));
            }
            value.* = interpolate(sum, .{ 0, top }, decode);
        }
    }

    /// Sample `index`, counted across every output of every grid point, as stored:
    /// `bits` each, packed high bit first.
    fn sample(sampled: *const Sampled, index: u64) u32 {
        const bit = index * sampled.bits;
        assert((bit + sampled.bits + 7) / 8 <= sampled.samples.len);
        var value: u64 = 0;
        var read: u32 = 0;
        // A sample of 32 bits reaches into five bytes at most
        while (read < sampled.bits) {
            const at = bit + read;
            const byte = sampled.samples[@intCast(at / 8)];
            const offset: u3 = @intCast(at % 8);
            const take: u32 = @min(8 - @as(u32, offset), sampled.bits - read);
            const shifted = byte >> @intCast(8 - @as(u32, offset) - take);
            const mask = (@as(u32, 1) << @intCast(take)) - 1;
            value = (value << @intCast(take)) | (shifted & mask);
            read += take;
        }
        assert(value < @as(u64, 1) << @intCast(sampled.bits));
        return @intCast(value);
    }
};

/// A sampled function's stream, object `ref`, read: null for one that can't be.
fn read_sampled(
    doc: *Document,
    work: std.mem.Allocator,
    dict: Dict,
    ref: object.Ref,
    domain: []const [2]f64,
    range: []const [2]f64,
) error{OutOfMemory}!?Sampled {
    if (domain.len > sampled_inputs_max or range.len == 0) return null;
    const sizes = try numbers(doc, work, dict.get("Size") orelse return null) orelse return null;
    if (sizes.len != domain.len) return null;
    const bits_number = (try doc.deref(dict.get("BitsPerSample") orelse .null)).number();
    const bits = bits_of(bits_number orelse return null) orelse return null;
    const size = try work.alloc(u32, sizes.len);
    var count: u64 = range.len;
    for (sizes, size) |given, *out| {
        if (!(given >= 1 and given <= samples_bytes_max * 8)) return null;
        out.* = @intFromFloat(given);
        count *= out.*;
        if (count * bits > samples_bytes_max * 8) return null;
    }
    const encode = try pairs(doc, work, dict.get("Encode")) orelse return null;
    const decode = try pairs(doc, work, dict.get("Decode")) orelse return null;
    const encode_made = try work.alloc([2]f64, size.len);
    for (encode_made, size, 0..) |*pair, s, i| {
        pair.* = if (encode.len == size.len) encode[i] else .{ 0, @floatFromInt(s - 1) };
    }
    const stream = try doc.stream(work, ref) orelse return null;
    const unpacked = doc.decoded(work, stream, samples_bytes_max) catch |err| {
        try document.pass_over(err);
        return null;
    };
    if (unpacked.undecoded != null) return null;
    if (unpacked.bytes.len < div_ceil(u64, count * bits, 8)) {
        return null; // Short: fewer samples than its grid
    }
    const sampled: Sampled = .{
        .size = size,
        .bits = bits,
        .encode = encode_made,
        .decode = if (decode.len == range.len) decode else range,
        .samples = unpacked.bytes,
    };
    assert(sampled.decode.len == range.len);
    assert(sampled.encode.len == sampled.size.len);
    return sampled;
}

/// `/BitsPerSample` as one of those allowed: null for another.
fn bits_of(given: f64) ?u32 {
    for (sample_bits) |bits| {
        if (given == @as(f64, @floatFromInt(bits))) return bits;
    }
    return null;
}

/// An exponential interpolation function (7.10.3): `C0 + x^N (C1 - C0)`.
const Exponential = struct {
    c0: []const f64,
    c1: []const f64,
    n: f64,

    fn eval(exponential: *const Exponential, x: f64, out: []f64) void {
        assert(out.len == exponential.c0.len);
        assert(out.len == exponential.c1.len);
        const power = std.math.pow(f64, x, exponential.n);
        for (out, exponential.c0, exponential.c1) |*value, c0, c1| {
            value.* = c0 + power * (c1 - c0);
        }
    }
};

/// An exponential function's dictionary read: null for one that can't be.
// Assertions: it reads the file's own dictionary, which may hold anything.
fn read_exponential(
    doc: *Document,
    work: std.mem.Allocator,
    dict: Dict,
) error{OutOfMemory}!?Exponential {
    // An array of none read where none is given: 7.10.3's defaults, [0] and [1]
    const none: Object = .{ .array = &.{} };
    const c0_read = try numbers(doc, work, dict.get("C0") orelse none) orelse return null;
    const c1_read = try numbers(doc, work, dict.get("C1") orelse none) orelse return null;
    const c0: []const f64 = if (c0_read.len == 0) &.{0} else c0_read;
    const c1: []const f64 = if (c1_read.len == 0) &.{1} else c1_read;
    if (c0.len != c1.len) return null;
    const n = (try doc.deref(dict.get("N") orelse .null)).number() orelse return null;
    if (!std.math.isFinite(n)) return null;
    return .{ .c0 = c0, .c1 = c1, .n = n };
}

/// A stitching function (7.10.4): its domain cut at its bounds, each piece mapped
/// through its encoding onto one of its parts.
const Stitching = struct {
    parts: []const u16,
    bounds: []const f64,
    encode: []const [2]f64,

    const Piece = struct { part: u16, x: f64 };

    /// The part `x`, within `domain`, is worked out by, and `x` encoded for it.
    fn step(stitching: *const Stitching, x: f64, domain: [2]f64) Piece {
        assert(stitching.bounds.len + 1 == stitching.parts.len);
        assert(stitching.encode.len == stitching.parts.len);
        var piece: u32 = 0;
        while (piece < stitching.bounds.len and x >= stitching.bounds[piece]) piece += 1;
        const low = if (piece == 0) domain[0] else stitching.bounds[piece - 1];
        const high = if (piece == stitching.bounds.len) domain[1] else stitching.bounds[piece];
        return .{
            .part = stitching.parts[piece],
            .x = interpolate(x, .{ low, high }, stitching.encode[piece]),
        };
    }
};

/// A stitching function's dictionary read, its parts added to `queue` at `depth`:
/// null for one that can't be.
// Assertions: it reads the file's own dictionary, which may hold anything.
fn read_stitching(
    doc: *Document,
    work: std.mem.Allocator,
    dict: Dict,
    queue: *Queue,
    depth: u32,
) error{OutOfMemory}!?Stitching {
    const functions = try doc.deref(dict.get("Functions") orelse return null);
    if (functions != .array or functions.array.len == 0) return null;
    if (functions.array.len > nodes_max) return null;
    const bounds = try numbers(doc, work, dict.get("Bounds") orelse return null) orelse
        return null;
    const encode = try pairs(doc, work, dict.get("Encode")) orelse return null;
    if (bounds.len + 1 != functions.array.len) return null;
    if (encode.len != functions.array.len) return null;
    for (bounds[0..bounds.len -| 1], bounds[@min(bounds.len, 1)..]) |low, high| {
        if (!(low <= high)) return null; // In order, as the pieces are
    }
    const parts = try work.alloc(u16, functions.array.len);
    for (functions.array, parts) |item, *part| {
        part.* = queue.add(item, depth) orelse return null;
    }
    return .{ .parts = parts, .bounds = bounds, .encode = encode };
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
const Calculator = struct {
    steps: []const Step,

    /// The program run on `x`, its outputs the values it leaves on the stack's top;
    /// each the least (0, then clipped to the range) when the program fails.
    fn run(calculator: *const Calculator, x: []const f64, out: []f64) void {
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
        .idiv => if (!whole or y == 0) null else .integer(@trunc(x / y)),
        .mod => if (!whole or y == 0) null else .integer(@rem(x, y)),
        .atan => atan(x, y),
        .exp => .real(std.math.pow(f64, x, y)),
        .ge => .boolean(x >= y),
        .gt => .boolean(x > y),
        .le => .boolean(x <= y),
        .lt => .boolean(x < y),
        .@"and", .@"or", .xor, .bitshift, .eq, .ne => unreachable, // Read above
    };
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
fn read_calculator(
    doc: *Document,
    work: std.mem.Allocator,
    ref: object.Ref,
) error{OutOfMemory}!?Calculator {
    const stream = try doc.stream(work, ref) orelse return null;
    const unpacked = doc.decoded(work, stream, program_bytes_max) catch |err| {
        try document.pass_over(err);
        return null;
    };
    if (unpacked.undecoded != null) return null;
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
    const lead = word[0];
    const numeric = std.ascii.isDigit(lead) or lead == '-' or lead == '+' or lead == '.';
    if (!numeric) return null;
    if (std.fmt.parseInt(i32, word, 10)) |integer| {
        return .{ .push = .integer(@floatFromInt(integer)) };
    } else |_| {} // Ignored: not an integer, read as a real
    const real = std.fmt.parseFloat(f64, word) catch return null;
    if (!std.math.isFinite(real)) return null;
    return .{ .push = .real(real) };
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

    /// PDF's white space (7.2.2, table 1).
    const white_space = " \t\r\n\x00\x0c";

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
            } else if (std.mem.indexOfScalar(u8, white_space, byte) != null) {
                tokens.at += 1;
            } else break;
        }
        if (tokens.at == text.len) return null;
        const start = tokens.at;
        tokens.at += 1;
        if (text[start] == '{') return .open;
        if (text[start] == '}') return .close;
        while (tokens.at < text.len and !ends_word(text[tokens.at])) tokens.at += 1;
        assert(tokens.at > start);
        return .{ .word = text[start..tokens.at] };
    }

    fn ends_word(byte: u8) bool {
        return std.mem.indexOfScalar(u8, white_space ++ "{}%", byte) != null;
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

test "functions of each type are read from the file and worked out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const sampled = try test_files.stream(alloc, "/FunctionType 0 /Domain [0 1] " ++
        "/Range [0 1] /Size [3] /BitsPerSample 8", "\x00\xff\x00");
    const calculator = try test_files.stream(alloc, "/FunctionType 4 /Domain [0 1] " ++
        "/Range [0 1]", "{ 1 exch sub }");
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog >>",
        sampled,
        "<< /FunctionType 2 /Domain [0 1] /C0 [0 1] /C1 [1 0] /N 2 >>",
        "<< /FunctionType 3 /Domain [0 2] /Functions [3 0 R 5 0 R] /Bounds [1] " ++
            "/Encode [0 1 0 1] >>",
        calculator,
        "<< /FunctionType 3 /Domain [0 1] /Functions [6 0 R] /Bounds [] /Encode [0 1] >>",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    var out: [2]f64 = undefined;
    // Sampled: up, then down again, a quarter of the way up at an eighth
    const peak = (try Functions.read(&doc, alloc, .{ .ref = .{ .num = 2, .gen = 0 } }, 1)).?;
    peak.eval(&.{0.125}, out[0..1]);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), out[0], 1e-9);
    peak.eval(&.{0.5}, out[0..1]);
    try std.testing.expectApproxEqAbs(@as(f64, 1), out[0], 1e-9);
    const exponential = (try Functions.read(&doc, alloc, .{ .ref = .{ .num = 3, .gen = 0 } }, 1)).?;
    exponential.eval(&.{0.5}, &out);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), out[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), out[1], 1e-9);
    // Stitching: its first piece the exponential's, its second the calculator's, which
    // gives one output where the first gives two: refused
    const mixed = try Functions.read(&doc, alloc, .{ .ref = .{ .num = 4, .gen = 0 } }, 1);
    try std.testing.expect(mixed == null);
    // A stitching of itself is read no deeper than it may be: refused, never a hang
    const looped = try Functions.read(&doc, alloc, .{ .ref = .{ .num = 6, .gen = 0 } }, 1);
    try std.testing.expect(looped == null);
    const array = [_]Object{
        .{ .ref = .{ .num = 5, .gen = 0 } },
        .{ .ref = .{ .num = 2, .gen = 0 } },
    };
    const both = (try Functions.read(&doc, alloc, .{ .array = &array }, 1)).?;
    both.eval(&.{0.25}, &out);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), out[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), out[1], 1e-9);
}
