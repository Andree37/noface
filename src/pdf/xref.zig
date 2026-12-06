//! Where each of a PDF's objects sits (ISO 32000-1, 7.5.4 to 7.5.8): its cross-reference
//! sections, classic tables or streams, followed from the last back through each update's
//! `/Prev`, the newest entry for an object kept. A file whose sections can't be read is
//! scanned for its objects instead (`recover`), as damaged files are common and other
//! readers open them.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const filters = @import("filters.zig");
const Lexer = lexer.Lexer;
const Object = object.Object;
const Dict = object.Dict;

pub const Error = object.Error || filters.Error;

/// The most objects a document may number: past any real file, a bound on the table.
pub const objects_max = 1 << 23;
/// The most updates followed back through `/Prev`: a loop of them ends here.
const sections_max = 256;
/// `startxref` is near the end: within this many bytes of it.
const tail_bytes = 2048;
/// The most a cross-reference stream may hold once unpacked: 20 bytes an object at most.
const stream_size_max = objects_max * 20;

pub const Entry = union(enum) {
    free,
    at: u32, // The object's offset in the file
    in_stream: struct { stream: u32, index: u32 }, // In an object stream (7.5.7)
};

pub const Table = struct {
    entries: []const Entry,
    trailer: Dict, // The newest trailer's, with `/Root`, `/Info`, `/Encrypt`, `/ID`
};

/// The document's table, read from its sections, or found by scanning when they can't be;
/// a stream section inflated through `window`, the document's own.
pub fn read(alloc: std.mem.Allocator, data: []const u8, window: *filters.Window) Error!Table {
    assert(data.len <= lexer.file_size_max);
    if (read_sections(alloc, data, window)) |t| {
        if (t.trailer.get("Root") != null) return t;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Damaged sections: the file is scanned for its objects instead
        error.Malformed, error.Unsupported, error.TooLarge => {},
    }
    const t = try recover(alloc, data);
    assert(t.entries.len <= objects_max);
    return t;
}

/// The entries as sections give them, newest first: an object's first entry is the one
/// in force, so later (older) ones for it are passed over.
const Builder = struct {
    entries: std.ArrayList(?Entry) = .empty,

    fn put(b: *Builder, alloc: std.mem.Allocator, num: u32, entry: Entry) Error!void {
        assert(b.entries.items.len <= objects_max);
        if (num >= objects_max) return error.Malformed;
        if (num >= b.entries.items.len) {
            try b.entries.appendNTimes(alloc, null, num + 1 - b.entries.items.len);
        }
        assert(num < b.entries.items.len);
        if (b.entries.items[num] == null) b.entries.items[num] = entry;
    }

    /// The table, objects no section gave counted free.
    fn finish(b: *Builder, alloc: std.mem.Allocator) Error![]const Entry {
        assert(b.entries.items.len <= objects_max);
        const out = try alloc.alloc(Entry, b.entries.items.len);
        for (out, b.entries.items) |*o, e| o.* = e orelse .free;
        assert(out.len == b.entries.items.len);
        return out;
    }
};

/// The sections from `startxref` back through each `/Prev`.
fn read_sections(alloc: std.mem.Allocator, data: []const u8, window: *filters.Window) Error!Table {
    var at: u32 = try start(data);
    var b: Builder = .{};
    var trailer: ?Dict = null;
    var seen: [sections_max]u32 = undefined;
    for (0..sections_max) |n| {
        for (seen[0..n]) |s| {
            if (s == at) return error.Malformed; // A loop of updates
        }
        seen[n] = at;
        const section = try read_section(alloc, data, at, &b, window);
        if (n == 0) assert(trailer == null); // The newest section's is the trailer
        if (trailer == null) trailer = section;
        // A hybrid file's stream of newer entries, read before this table's older ones
        if (section.get("XRefStm")) |x| {
            if (offset(x)) |o| _ = try read_section(alloc, data, o, &b, window);
        }
        const prev = section.get("Prev") orelse break;
        at = offset(prev) orelse return error.Malformed;
    } else return error.Malformed;
    const t: Table = .{ .entries = try b.finish(alloc), .trailer = trailer.? };
    assert(t.entries.len <= objects_max);
    return t;
}

/// The offset `startxref` gives, near the file's end.
fn start(data: []const u8) Error!u32 {
    const tail_start = data.len -| tail_bytes;
    assert(tail_start <= data.len);
    const found = std.mem.lastIndexOf(u8, data[tail_start..], "startxref") orelse
        return error.Malformed;
    var l = Lexer.init(data, @intCast(tail_start + found + "startxref".len));
    const token = try l.next() orelse return error.Malformed;
    if (token != .integer) return error.Malformed;
    if (token.integer < 0 or token.integer >= data.len) return error.Malformed;
    assert(l.at <= data.len);
    return @intCast(token.integer);
}

fn offset(o: Object) ?u32 {
    if (o != .integer) return null;
    if (o.integer < 0 or o.integer > lexer.file_size_max) return null;
    assert(o.integer >= 0);
    return @intCast(o.integer);
}

/// One section at `at`, its entries put in `b`: its trailer dictionary, a stream's own.
fn read_section(
    alloc: std.mem.Allocator,
    data: []const u8,
    at: u32,
    b: *Builder,
    window: *filters.Window,
) Error!Dict {
    if (at >= data.len) return error.Malformed;
    var l = Lexer.init(data, at);
    const first = try l.next() orelse return error.Malformed;
    if (first == .keyword and std.mem.eql(u8, first.keyword, "xref")) {
        assert(l.at == at + "xref".len or l.at > at); // Past the keyword, spaces before it
        try read_table(alloc, &l, b);
        const trailer = try l.next() orelse return error.Malformed;
        if (trailer != .keyword) return error.Malformed;
        if (!std.mem.eql(u8, trailer.keyword, "trailer")) return error.Malformed;
        const dict = try object.parse(alloc, &l);
        if (dict != .dict) return error.Malformed;
        return dict.dict;
    }
    assert(l.at > at);
    return read_stream_section(alloc, data, at, b, window);
}

/// A classic table's subsections: a first number and a count, then a line each.
fn read_table(alloc: std.mem.Allocator, l: *Lexer, b: *Builder) Error!void {
    assert(l.at <= l.data.len);
    for (0..objects_max) |_| {
        const saved = l.*;
        const first = try l.next() orelse return error.Malformed;
        if (first != .integer) {
            l.* = saved; // `trailer`, read by the caller
            return;
        }
        const count = try l.next() orelse return error.Malformed;
        if (count != .integer) return error.Malformed;
        if (first.integer < 0 or count.integer < 0) return error.Malformed;
        if (first.integer + count.integer > objects_max) return error.Malformed;
        for (0..@intCast(count.integer)) |i| {
            const num: u32 = @intCast(first.integer + @as(i64, @intCast(i)));
            assert(num < objects_max); // As first + count was checked
            try b.put(alloc, num, try table_line(l));
        }
    }
    return error.Malformed; // More subsections than objects
}

/// One table line: an offset, a generation, `n` in use or `f` free.
fn table_line(l: *Lexer) Error!Entry {
    assert(l.at <= l.data.len);
    const at_token = try l.next() orelse return error.Malformed;
    const gen = try l.next() orelse return error.Malformed;
    const kind = try l.next() orelse return error.Malformed;
    if (at_token != .integer or gen != .integer or kind != .keyword) return error.Malformed;
    if (std.mem.eql(u8, kind.keyword, "f")) return .free;
    if (!std.mem.eql(u8, kind.keyword, "n")) return error.Malformed;
    const o = offset(.{ .integer = at_token.integer }) orelse return error.Malformed;
    assert(o <= lexer.file_size_max);
    return .{ .at = o };
}

/// A cross-reference stream (7.5.8): `n g obj << /Type /XRef /W [..] ... >> stream`,
/// its rows of `/W`-wide big-endian fields for the objects `/Index` names.
fn read_stream_section(
    alloc: std.mem.Allocator,
    data: []const u8,
    at: u32,
    b: *Builder,
    window: *filters.Window,
) Error!Dict {
    const found = try indirect_at(alloc, data, at);
    const s = found.stream orelse return error.Malformed;
    const type_name = s.dict.get("Type") orelse return error.Malformed;
    if (!std.mem.eql(u8, type_name.as_name() orelse "", "XRef")) return error.Malformed;
    const rows = try unpack(alloc, s, window);
    const w = try widths(s.dict);
    const row = w[0] + w[1] + w[2];
    if (row == 0) return error.Malformed;
    assert(row <= 24); // Three fields of 8 bytes at most
    var subsections = Subsections.of(s.dict) orelse return error.Malformed;
    var i: u32 = 0;
    for (0..objects_max) |_| {
        const num = subsections.next() orelse break;
        if ((i + 1) * row > rows.len) break; // Fewer rows than numbered: the rest unknown
        const fields = rows[i * row ..][0..row];
        try b.put(alloc, num, stream_row(fields, w));
        i += 1;
    }
    assert(i * row <= rows.len);
    return s.dict;
}

/// The stream's rows, its filters undone.
fn unpack(alloc: std.mem.Allocator, s: Stream, window: *filters.Window) Error![]const u8 {
    assert(s.data.len <= lexer.file_size_max);
    const filter = s.dict.get("Filter") orelse return s.data;
    const name = filter.as_name() orelse return error.Unsupported; // A chain: not in xrefs
    const f = filters.Filter.of_name(name) orelse return error.Unsupported;
    if (f.is_picture()) return error.Malformed;
    const params = params_of(s.dict.get("DecodeParms"));
    const out = try filters.decode(alloc, s.data, f, params, stream_size_max, window);
    assert(out.len <= stream_size_max);
    return out;
}

/// A filter's parameters from its `/DecodeParms` dictionary, defaults where it has none.
pub fn params_of(o: ?Object) filters.Params {
    var p: filters.Params = .{};
    const d = (o orelse return p);
    if (d != .dict) return p;
    assert(p.predictor == 1); // The defaults, until the dictionary sets them
    const fields = .{
        .{ "Predictor", "predictor" },      .{ "Colors", "colors" },
        .{ "BitsPerComponent", "bits" },    .{ "Columns", "columns" },
        .{ "EarlyChange", "early_change" },
    };
    inline for (fields) |f| {
        if (d.dict.get(f[0])) |v| {
            if (v == .integer and v.integer >= 0 and v.integer <= 1 << 20) {
                @field(p, f[1]) = @intCast(v.integer);
            }
        }
    }
    assert(p.predictor <= 1 << 20);
    return p;
}

/// `/W`'s three field widths, in bytes.
fn widths(d: Dict) Error![3]u32 {
    const w = (d.get("W") orelse return error.Malformed);
    if (w != .array or w.array.len != 3) return error.Malformed;
    assert(w.array.len == 3);
    var out: [3]u32 = undefined;
    for (w.array, &out) |v, *o| {
        if (v != .integer or v.integer < 0 or v.integer > 8) return error.Malformed;
        o.* = @intCast(v.integer);
    }
    assert(out[0] <= 8);
    return out;
}

/// A row's entry: its first field the kind (1 when the width is 0), then two numbers.
fn stream_row(fields: []const u8, w: [3]u32) Entry {
    assert(fields.len == w[0] + w[1] + w[2]);
    const kind = if (w[0] == 0) 1 else big_endian(fields[0..w[0]]);
    const second = big_endian(fields[w[0]..][0..w[1]]);
    const third = big_endian(fields[w[0] + w[1] ..][0..w[2]]);
    assert(kind <= std.math.maxInt(u64));
    return switch (kind) {
        1 => if (second <= lexer.file_size_max) .{ .at = @intCast(second) } else .free,
        2 => if (second <= objects_max and third <= objects_max)
            .{ .in_stream = .{ .stream = @intCast(second), .index = @intCast(third) } }
        else
            .free,
        else => .free, // 0 is free; other kinds are reserved, read as nothing
    };
}

fn big_endian(bytes: []const u8) u64 {
    assert(bytes.len <= 8);
    var v: u64 = 0;
    for (bytes) |b| v = (v << 8) | b;
    return v;
}

/// The objects `/Index` numbers, pairs of a first and a count; all of `/Size` without it.
const Subsections = struct {
    pairs: []const Object,
    pair: u32 = 0,
    left: u64 = 0,
    num: u64 = 0,

    fn of(d: Dict) ?Subsections {
        assert(d.entries.len > 0); // An xref stream's dictionary has /Type at least
        if (d.get("Index")) |index| {
            if (index != .array or index.array.len % 2 != 0) return null;
            assert(index.array.len % 2 == 0);
            return .{ .pairs = index.array };
        }
        const size = d.get("Size") orelse return null;
        if (size != .integer or size.integer < 0 or size.integer > objects_max) return null;
        return .{ .pairs = &.{}, .left = @intCast(size.integer) };
    }

    fn next(s: *Subsections) ?u32 {
        assert(s.pairs.len % 2 == 0);
        assert(s.pair * 2 <= s.pairs.len);
        for (0..s.pairs.len / 2 + 1) |_| {
            if (s.left > 0) {
                s.left -= 1;
                s.num += 1;
                if (s.num - 1 >= objects_max) return null;
                return @intCast(s.num - 1);
            }
            if (s.pair * 2 >= s.pairs.len) return null;
            const first = s.pairs[s.pair * 2];
            const count = s.pairs[s.pair * 2 + 1];
            s.pair += 1;
            if (first != .integer or count != .integer) return null;
            if (first.integer < 0 or count.integer < 0) return null;
            s.num = @intCast(first.integer);
            s.left = @intCast(count.integer);
        }
        return null;
    }
};

pub const Stream = struct {
    dict: Dict,
    data: []const u8, // As the file holds it: filtered, encrypted if the document is
    num: u32, // Its object's number and generation, which an encrypted file's key takes
    gen: u16,
};

/// What sits at an offset: `num gen obj`, then an object, then perhaps its stream.
pub const Indirect = struct {
    num: u32,
    gen: u16,
    value: Object,
    stream: ?Stream,
};

/// The indirect object at `at`. A stream's length is its `/Length` when that is a
/// number that ends at `endstream`; else (an indirect or wrong length) the bytes up to
/// the next `endstream`, as other readers take them.
pub fn indirect_at(alloc: std.mem.Allocator, data: []const u8, at: u32) Error!Indirect {
    if (at >= data.len) return error.Malformed;
    var l = Lexer.init(data, at);
    const num = try l.next() orelse return error.Malformed;
    const gen = try l.next() orelse return error.Malformed;
    const obj = try l.next() orelse return error.Malformed;
    if (num != .integer or gen != .integer or obj != .keyword) return error.Malformed;
    if (!std.mem.eql(u8, obj.keyword, "obj")) return error.Malformed;
    if (num.integer < 0 or num.integer >= objects_max) return error.Malformed;
    if (gen.integer < 0 or gen.integer > std.math.maxInt(u16)) return error.Malformed;
    const value = try object.parse(alloc, &l);
    assert(l.at > at);
    var found: Indirect = .{
        .num = @intCast(num.integer),
        .gen = @intCast(gen.integer),
        .value = value,
        .stream = null,
    };
    if (value == .dict) {
        found.stream = stream_after(data, &l, value.dict, found.num, found.gen);
    }
    assert(l.at <= data.len);
    return found;
}

/// The stream's bytes after its dictionary, when `stream` follows it.
fn stream_after(data: []const u8, l: *Lexer, dict: Dict, num: u32, gen: u16) ?Stream {
    assert(l.data.ptr == data.ptr);
    const saved = l.*;
    if (!keyword_next(l, "stream")) {
        l.* = saved;
        return null;
    }
    // The data starts after the end of line that follows `stream`
    var begin: u32 = l.at;
    if (begin < data.len and data[begin] == '\r') begin += 1;
    if (begin < data.len and data[begin] == '\n') begin += 1;
    const end = stream_end(data, begin, dict.get("Length")) orelse return null;
    assert(end >= begin);
    return .{ .dict = dict, .data = data[begin..end], .num = num, .gen = gen };
}

/// Where a stream starting at `begin` ends: by its direct `/Length` when `endstream`
/// follows there, else at the next `endstream`, its end of line dropped.
fn stream_end(data: []const u8, begin: u32, length: ?Object) ?u32 {
    assert(begin <= data.len);
    if (length) |len| {
        if (len == .integer and len.integer >= 0 and begin + len.integer <= data.len) {
            const end: u32 = @intCast(begin + len.integer);
            var l = Lexer.init(data, end);
            l.skip_space();
            if (std.mem.startsWith(u8, data[l.at..], "endstream")) return end;
        }
    }
    const found = std.mem.indexOfPos(u8, data, begin, "endstream") orelse return null;
    var end: u32 = @intCast(found);
    if (end > begin and data[end - 1] == '\n') end -= 1;
    if (end > begin and data[end - 1] == '\r') end -= 1;
    assert(end >= begin);
    return end;
}

/// The table found by scanning the whole file for `num gen obj`, the last of each
/// number kept as the newest, with the trailer the last `trailer` gives or, failing
/// that, the catalog found among the objects.
fn recover(alloc: std.mem.Allocator, data: []const u8) Error!Table {
    var b: Builder = .{};
    var root: ?Object = null;
    var trailer: ?Dict = null;
    var at: u32 = 0;
    for (0..data.len) |_| {
        const found = std.mem.indexOfPos(u8, data, at, " obj") orelse break;
        at = @intCast(found + 4);
        const begin = line_start(data, @intCast(found));
        const indirect = indirect_at(alloc, data, begin) catch continue;
        assert(indirect.num < objects_max);
        // Scanned in file order, so a later object replaces an earlier one
        if (indirect.num < b.entries.items.len) b.entries.items[indirect.num] = null;
        try b.put(alloc, indirect.num, .{ .at = begin });
        if (is_catalog(indirect.value)) {
            root = .{ .ref = .{ .num = indirect.num, .gen = indirect.gen } };
        }
    }
    if (std.mem.lastIndexOf(u8, data, "trailer")) |t| {
        var l = Lexer.init(data, @intCast(t + "trailer".len));
        if (object.parse(alloc, &l)) |d| {
            if (d == .dict and d.dict.get("Root") != null) trailer = d.dict;
        } else |_| {} // Ignored: a damaged trailer, the catalog found instead
    }
    assert(at <= data.len);
    const dict = trailer orelse try root_trailer(alloc, root orelse return error.Malformed);
    return .{ .entries = try b.finish(alloc), .trailer = dict };
}

/// Where `num gen` starts, before the ` obj` found at `obj_at`: back over two numbers.
fn line_start(data: []const u8, obj_at: u32) u32 {
    assert(obj_at < data.len);
    var i = obj_at;
    var numbers: u32 = 0;
    // Back over digits and the space between, two numbers' worth at most
    for (0..40) |_| {
        if (i == 0) break;
        const c = data[i - 1];
        if (std.ascii.isDigit(c)) {
            i -= 1;
        } else if (c == ' ' and numbers == 0) {
            numbers = 1;
            i -= 1;
        } else break;
    }
    assert(i <= obj_at);
    return i;
}

/// Whether the next token of `l` is the keyword `word`.
fn keyword_next(l: *Lexer, word: []const u8) bool {
    assert(word.len > 0);
    const token = (l.next() catch return false) orelse return false;
    if (token != .keyword) return false;
    return std.mem.eql(u8, token.keyword, word);
}

fn is_catalog(o: Object) bool {
    if (o != .dict) return false;
    const t = o.dict.get("Type") orelse return false;
    return std.mem.eql(u8, t.as_name() orelse "", "Catalog");
}

fn root_trailer(alloc: std.mem.Allocator, root: Object) Error!Dict {
    assert(root == .ref);
    const entries = try alloc.alloc(object.Entry, 1);
    entries[0] = .{ .key = "Root", .value = root };
    return .{ .entries = entries };
}
