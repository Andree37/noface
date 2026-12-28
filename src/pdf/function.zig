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
const calculator_mod = @import("function_calculator.zig");
const test_files = @import("test_files.zig");
const filters = @import("filters.zig");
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
comptime {
    assert(sampled_inputs_max <= values_max);
    assert(nodes_max <= std.math.maxInt(u16));
}

/// One function, or an array of them each giving some of the outputs in turn, as a
/// shading's `/Function` may be (8.7.4.5): read once, worked out for any input.
pub const Functions = struct {
    parts: []const Function,
    inputs: u32,
    outputs: u32,
    /// The work one evaluation takes at most, for a page's budget (gfx/work_budget.zig).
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
    /// The work a calculator's operator takes, an output worked out, or a sample read
    /// into one.
    const step_work = 82;

    domain: []const [2]f64,
    range: []const [2]f64,
    outputs: u32,
    kind: Kind,

    /// The work it takes to work out at most.
    fn work(node: *const Node) u32 {
        const steps: u32 = switch (node.kind) {
            .sampled => |sampled| (@as(u32, 1) << @intCast(sampled.size.len)) * node.outputs,
            .exponential, .stitching => node.outputs,
            .calculator => |calculator| @intCast(calculator.steps.len + node.outputs),
        };
        assert(steps >= 1);
        return steps * step_work;
    }
};

const Kind = union(enum) {
    sampled: Sampled,
    exponential: Exponential,
    stitching: Stitching,
    calculator: calculator_mod.Calculator,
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
        const stitching = try read_stitching(doc, work, dict, domain[0], queue, depth) orelse
            return null;
        // Its outputs its parts', known once they're read (`joined`)
        return .{ .domain = domain, .range = range, .outputs = 0, .kind = .{
            .stitching = stitching,
        } };
    }
    if (number == 4) {
        if (given != .ref or range.len == 0) return null;
        const calculator = try calculator_mod.read(doc, work, given.ref) orelse return null;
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
pub fn pairs(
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
        // A span past the largest number, each end within it: a share of it, 0 times
        // infinity, would be no number at all
        if (!std.math.isFinite(high - low)) return null;
        pair.* = .{ low, high };
    }
    return made;
}

/// An array of numbers, `values_max` at most: null for one that isn't.
// Assertions: it reads the file's own array, which may hold anything.
pub fn numbers(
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
                // Counted across every output of every grid point, as stored
                const at = (@as(u64, index) * out.len + output) * sampled.bits;
                const stored = filters.sample(sampled.samples, at, sampled.bits);
                sum += weight * @as(f64, @floatFromInt(stored));
            }
            value.* = interpolate(sum, .{ 0, top }, decode);
        }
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
    const unpacked = try doc.stream_bytes(work, ref, samples_bytes_max) orelse return null;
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

/// A stitching function's dictionary read, over `domain`, its parts added to `queue` at
/// `depth`: null for one that can't be.
// Assertions: it reads the file's own dictionary, which may hold anything.
fn read_stitching(
    doc: *Document,
    work: std.mem.Allocator,
    dict: Dict,
    domain: [2]f64,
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
    // Each piece's span a number, the domain's to its first bound, between its bounds
    // and its last to the domain's end, as each piece's `x` is a share of it: bounds may
    // lie past the domain (7.10.4, table 41), never so far that a span is infinite
    var low = domain[0];
    for (bounds) |bound| {
        if (!std.math.isFinite(bound - low)) return null;
        low = bound;
    }
    if (!std.math.isFinite(domain[1] - low)) return null;
    const parts = try work.alloc(u16, functions.array.len);
    for (functions.array, parts) |item, *part| {
        part.* = queue.add(item, depth) orelse return null;
    }
    return .{ .parts = parts, .bounds = bounds, .encode = encode };
}

test "a function whose domain, or a stitching's piece, spans past the largest number is refused" {
    // Each end a number, near the largest: once, a share of the span, 0 times infinity,
    // was no number, and drawing failed an assertion
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const near_most: [308]u8 = @splat('9');
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog >>",
        "<< /FunctionType 2 /Domain [-" ++ near_most ++ " " ++ near_most ++
            "] /C0 [0] /C1 [1] /N 1 >>",
        "<< /FunctionType 3 /Domain [" ++ near_most ++ " " ++ near_most ++ "] " ++
            "/Functions [4 0 R] /Bounds [] /Encode [0 1] >>",
        "<< /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >>",
        "<< /FunctionType 3 /Domain [" ++ near_most ++ " " ++ near_most ++ "] " ++
            "/Functions [4 0 R 4 0 R] /Bounds [-" ++ near_most ++ "] /Encode [0 1 0 1] >>",
        "<< /FunctionType 3 /Domain [0 1] /Functions [4 0 R 4 0 R] /Bounds [0.5] " ++
            "/Encode [0 1 0 1] >>",
    });
    var doc = try Document.open_objects(alloc, pdf, "");
    const wide = try Functions.read(&doc, alloc, .{ .ref = .{ .num = 2, .gen = 0 } }, 1);
    try std.testing.expect(wide == null);
    // A domain of one point, near the largest, spans nothing: read
    const point = try Functions.read(&doc, alloc, .{ .ref = .{ .num = 3, .gen = 0 } }, 1);
    try std.testing.expect(point != null);
    const far = try Functions.read(&doc, alloc, .{ .ref = .{ .num = 5, .gen = 0 } }, 1);
    try std.testing.expect(far == null);
    const near = try Functions.read(&doc, alloc, .{ .ref = .{ .num = 6, .gen = 0 } }, 1);
    try std.testing.expect(near != null);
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
