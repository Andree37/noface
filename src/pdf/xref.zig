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
/// An object's number: below the most.
const number_bounds: lexer.Bounds = .{ .min = 0, .max = objects_max - 1 };
/// The most updates followed back through `/Prev`: a loop of them ends here.
const sections_max = 256;
/// `startxref` is near the end: within this many bytes of it.
const tail_bytes = 2048;
/// The most a cross-reference stream may hold once unpacked: 20 bytes an object at most.
const stream_size_max = objects_max * 20;

/// Where an object in use is: at an offset in the file, with its generation, or in an
/// object stream (7.5.7), whose objects are all of generation 0.
pub const Entry = union(enum) {
    at: struct { offset: u32, gen: u16 },
    in_stream: struct { stream: u32, index: u32 },

    /// The generation a reference to it must give.
    pub fn gen(e: Entry) u16 {
        return switch (e) {
            .at => |at| at.gen,
            .in_stream => 0,
        };
    }
};

/// The objects in use, by number: only those the file gives, however high their numbers,
/// so a table is as large as the file's entries, never as its highest number.
pub const Table = struct {
    nums: []const u32, // Ascending, each once
    entries: []const Entry, // Each number's
    trailer: Dict, // The newest trailer's, with `/Root`, `/Info`, `/Encrypt`, `/ID`

    /// Where object `num` is in `nums` and `entries`; null for one not in use.
    pub fn find(t: *const Table, num: u32) ?u32 {
        assert(t.nums.len == t.entries.len);
        const i = std.sort.binarySearch(u32, t.nums, num, order_num) orelse return null;
        assert(t.nums[i] == num);
        return @intCast(i);
    }
};

fn order_num(num: u32, item: u32) std.math.Order {
    return std.math.order(num, item);
}

/// The document's table, read from its sections, or found by scanning when they can't be;
/// a stream section inflated through `window`, the document's own. An entry whose offset
/// holds another object is found where the file has it, as other readers rebuild a
/// table that's wrong.
pub fn read(alloc: std.mem.Allocator, data: []const u8, window: *filters.Window) Error!Table {
    assert(data.len <= lexer.file_size_max);
    if (read_sections(alloc, data, window)) |t| {
        if (t.trailer.get("Root") != null) return repaired(alloc, data, t);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Damaged sections: the file is scanned for its objects instead
        error.Malformed, error.Unsupported, error.TooLarge => {},
    }
    const t = try recover(alloc, data);
    assert(t.entries.len <= objects_max);
    return t;
}

/// The entries as they're given, each object's in force kept as `keep` says: the first
/// given, as sections are read newest first, or the last, as a scan meets them in the
/// file's order. A free entry (null) is kept as one too, hiding what it replaced.
const Builder = struct {
    keep: enum { first, last },
    /// The most entries taken: one for each `given_bytes_min` of the file's bytes. So a
    /// small stream declaring millions of rows is refused, not given memory for each.
    given_max: u32,
    given: std.ArrayList(Given) = .empty,

    const Given = struct { num: u32, entry: ?Entry };

    fn of(keep: @FieldType(Builder, "keep"), data: []const u8) Builder {
        assert(data.len <= lexer.file_size_max);
        const given_max: u32 = @intCast(@min(objects_max, data.len / given_bytes_min));
        return .{ .keep = keep, .given_max = given_max };
    }

    /// Object `num`'s entry, given; `Malformed` for a number no object can have, an
    /// object stream no object can be, or past the most a file of its bytes holds.
    fn put(b: *Builder, alloc: std.mem.Allocator, num: u32, entry: ?Entry) Error!void {
        assert(b.given.items.len <= b.given_max);
        if (num >= objects_max) return error.Malformed;
        if (entry) |e| switch (e) {
            .at => {},
            .in_stream => |s| if (s.stream >= objects_max) return error.Malformed,
        };
        if (b.given.items.len == b.given_max) return error.Malformed;
        try b.given.append(alloc, .{ .num = num, .entry = entry });
        assert(b.given.items.len <= b.given_max);
    }

    /// The table of the objects in use, with `trailer`.
    fn finish(b: *Builder, alloc: std.mem.Allocator, trailer: Dict) Error!Table {
        assert(b.given.items.len <= objects_max);
        const given = b.given.items;
        // Each number's entries together, in the order they were given
        std.sort.block(Given, given, {}, struct {
            fn less(_: void, x: Given, y: Given) bool {
                return x.num < y.num;
            }
        }.less);
        var nums: std.ArrayList(u32) = .empty;
        var entries: std.ArrayList(Entry) = .empty;
        var i: u32 = 0;
        while (i < given.len) {
            var end = i + 1;
            while (end < given.len and given[end].num == given[i].num) end += 1;
            const in_force = switch (b.keep) {
                .first => given[i],
                .last => given[end - 1],
            };
            if (in_force.entry) |e| {
                try nums.append(alloc, in_force.num);
                try entries.append(alloc, e);
            }
            i = end;
        }
        assert(nums.items.len == entries.items.len);
        return .{ .nums = nums.items, .entries = entries.items, .trailer = trailer };
    }
};

/// The fewest bytes of a file an entry its sections give takes: a classic table's line
/// takes 20, and a stream's row its object's share of the file, which in the pdf.js
/// corpus's densest file is 23 bytes. A table giving more is damaged, and the file is
/// scanned for its objects instead.
const given_bytes_min = 4;

/// The sections from `startxref` back through each `/Prev`.
fn read_sections(alloc: std.mem.Allocator, data: []const u8, window: *filters.Window) Error!Table {
    var at: u32 = try start(data);
    var b: Builder = .of(.first, data);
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
    const t = try b.finish(alloc, trailer.?);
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
    assert(l.at <= data.len);
    return token.int_in(u32, offset_bounds) orelse error.Malformed;
}

/// An offset in a file: a byte of it, as far as one can be.
const offset_bounds: lexer.Bounds = .{ .min = 0, .max = lexer.file_size_max };

fn offset(o: Object) ?u32 {
    return o.int_in(u32, offset_bounds);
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
        const count_token = try l.next() orelse return error.Malformed;
        const number = first.int_in(u32, number_bounds) orelse return error.Malformed;
        // The count held to the numbers left after the first, so the last is one too
        const count_bounds: lexer.Bounds = .{ .min = 0, .max = objects_max - number };
        const count = count_token.int_in(u32, count_bounds) orelse return error.Malformed;
        for (0..count) |i| {
            const num: u32 = number + @as(u32, @intCast(i));
            assert(num < objects_max); // As the count was held to those left
            try b.put(alloc, num, try table_line(l));
        }
    }
    return error.Malformed; // More subsections than objects
}

/// One table line: an offset, a generation, `n` in use or `f` free (null).
fn table_line(l: *Lexer) Error!?Entry {
    assert(l.at <= l.data.len);
    const start_at = l.at;
    const at_token = try l.next() orelse return error.Malformed;
    const gen = try l.next() orelse return error.Malformed;
    const kind = try l.next() orelse return error.Malformed;
    assert(l.at > start_at); // Past three tokens
    const o = at_token.int_in(u32, offset_bounds) orelse return error.Malformed;
    const g = gen.int_in(u16, object.generation_bounds) orelse return error.Malformed;
    if (kind != .keyword) return error.Malformed;
    if (std.mem.eql(u8, kind.keyword, "f")) return null;
    if (!std.mem.eql(u8, kind.keyword, "n")) return error.Malformed;
    return .{ .at = .{ .offset = o, .gen = g } };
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
    assert(row <= field_bytes_max * w.len);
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
    if (f.codec() != null) return error.Malformed;
    const params = filters.Params.of(s.dict.get("DecodeParms"));
    const out = try filters.decode(alloc, s.data, f, params, stream_size_max, window);
    assert(out.len <= stream_size_max);
    return out;
}

/// The widest field of a stream's rows, in bytes: a 64-bit number.
const field_bytes_max = @sizeOf(u64);

/// `/W`'s three field widths, in bytes.
fn widths(d: Dict) Error![3]u32 {
    const w = (d.get("W") orelse return error.Malformed);
    if (w != .array or w.array.len != 3) return error.Malformed;
    var out: [3]u32 = undefined;
    for (w.array, &out) |v, *o| {
        o.* = v.int_in(u32, .{ .min = 0, .max = field_bytes_max }) orelse return error.Malformed;
    }
    assert(out[0] <= field_bytes_max);
    assert(out[1] + out[2] <= 2 * field_bytes_max);
    return out;
}

/// A row's entry: its first field the kind (1 when the width is 0), then two numbers:
/// an offset and a generation, or an object stream and an index. Null for a free one,
/// or for one whose numbers no object can have.
fn stream_row(fields: []const u8, w: [3]u32) ?Entry {
    assert(fields.len == w[0] + w[1] + w[2]);
    const kind = if (w[0] == 0) 1 else big_endian(fields[0..w[0]]);
    const second = big_endian(fields[w[0]..][0..w[1]]);
    const third = big_endian(fields[w[0] + w[1] ..][0..w[2]]);
    assert(w[0] <= field_bytes_max);
    return switch (kind) {
        1 => if (second <= lexer.file_size_max and third <= std.math.maxInt(u16))
            .{ .at = .{ .offset = @intCast(second), .gen = @intCast(third) } }
        else
            null,
        // Its object stream's number checked as the table takes it (`Builder.put`)
        2 => if (second <= std.math.maxInt(u32) and third <= std.math.maxInt(u32))
            .{ .in_stream = .{ .stream = @intCast(second), .index = @intCast(third) } }
        else
            null,
        else => null, // 0 is free; other kinds are reserved, read as nothing
    };
}

fn big_endian(bytes: []const u8) u64 {
    assert(bytes.len <= field_bytes_max);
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

    // Assertions: it reads the file's own dictionary, whatever its entries hold.
    fn of(d: Dict) ?Subsections {
        assert(d.entries.len > 0); // An xref stream's dictionary has /Type at least
        if (d.get("Index")) |index| {
            if (index != .array or index.array.len % 2 != 0) return null;
            return .{ .pairs = index.array };
        }
        const size = d.get("Size") orelse return null;
        const count = size.int_in(u32, .{ .min = 0, .max = objects_max }) orelse return null;
        return .{ .pairs = &.{}, .left = count };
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
            s.num = first.int_in(u32, number_bounds) orelse return null;
            s.left = count.int_in(u32, .{ .min = 0, .max = objects_max }) orelse return null;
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
    const ref = head(&l) orelse return error.Malformed;
    const value = try object.parse(alloc, &l);
    assert(l.at > at);
    var found: Indirect = .{
        .num = ref.num,
        .gen = ref.gen,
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
    // Its length held to the bytes after its start, which a sum with it can't pass
    const left: u32 = @intCast(data.len - begin);
    if (length) |len| {
        if (len.int_in(u32, .{ .min = 0, .max = left })) |count| {
            const end = begin + count;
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
/// that, the catalog found among the objects. Only each object's head is read, so a
/// damaged file's objects cost nothing to find.
fn recover(alloc: std.mem.Allocator, data: []const u8) Error!Table {
    assert(data.len <= lexer.file_size_max);
    var root: ?Object = null;
    const found = try scan(alloc, data, &root);
    var trailer: ?Dict = null;
    if (std.mem.lastIndexOf(u8, data, "trailer")) |t| {
        var l = Lexer.init(data, @intCast(t + "trailer".len));
        if (object.parse(alloc, &l)) |d| {
            if (d == .dict and d.dict.get("Root") != null) trailer = d.dict;
        } else |err| switch (err) {
            error.Malformed => {}, // A damaged trailer: the catalog found instead
            error.OutOfMemory => return error.OutOfMemory,
        }
    }
    const dict = trailer orelse try root_trailer(alloc, root orelse return error.Malformed);
    assert(dict.get("Root") != null);
    return .{ .nums = found.nums, .entries = found.entries, .trailer = dict };
}

/// Every `num gen obj` head in the file, the last of each number kept as the newest, as
/// a table with no trailer; `root` set to the last catalog's. Each head's object is
/// looked into no further than the next ` obj` found, so no byte is read for two heads
/// and the scan is as long as the file, however its objects are left open.
fn scan(alloc: std.mem.Allocator, data: []const u8, root: *?Object) Error!Table {
    assert(data.len <= lexer.file_size_max);
    var b: Builder = .of(.last, data); // Scanned in file order: a later one is newer
    var next = std.mem.indexOf(u8, data, " obj");
    for (0..data.len) |_| {
        const found = next orelse break;
        const after: u32 = @intCast(found + " obj".len);
        next = std.mem.indexOfPos(u8, data, after, " obj");
        const begin = line_start(data, @intCast(found));
        var l = Lexer.init(data, begin);
        const ref = head(&l) orelse continue;
        try b.put(alloc, ref.num, .{ .at = .{ .offset = begin, .gen = ref.gen } });
        assert(l.at == after); // Just past its `obj`
        const object_end = next orelse data.len;
        var object_tokens = Lexer.init(data[0..object_end], l.at);
        if (starts_catalog(&object_tokens)) root.* = .{ .ref = ref };
    }
    assert(next == null);
    return b.finish(alloc, .{});
}

/// Table `t` with each entry whose offset doesn't hold its object's head put where a
/// scan of the file finds that object. One the scan finds nowhere is left as the table
/// gives it: the object's own head damaged, what's there is the best guess of it.
fn repaired(alloc: std.mem.Allocator, data: []const u8, t: Table) Error!Table {
    assert(t.nums.len == t.entries.len);
    const wrong = for (t.nums, t.entries) |num, e| {
        if (!holds(data, num, e)) break true;
    } else false;
    if (!wrong) return t; // As nearly every file's
    var root: ?Object = null;
    const scanned = try scan(alloc, data, &root);
    const entries = try alloc.dupe(Entry, t.entries);
    for (t.nums, entries) |num, *e| {
        if (holds(data, num, e.*)) continue;
        if (scanned.find(num)) |i| e.* = scanned.entries[i];
    }
    assert(entries.len == t.nums.len);
    return .{ .nums = t.nums, .entries = entries, .trailer = t.trailer };
}

/// Whether entry `e` of object `num` is in an object stream, or at an offset holding
/// that object's head, its generation the entry's.
fn holds(data: []const u8, num: u32, e: Entry) bool {
    assert(data.len <= lexer.file_size_max);
    assert(num < objects_max);
    const at = switch (e) {
        .at => |at| at,
        .in_stream => return true, // Its stream's own entry is checked as one
    };
    if (at.offset >= data.len) return false;
    var l = Lexer.init(data, at.offset);
    const found = head(&l) orelse return false;
    return found.num == num and found.gen == at.gen;
}

/// `num gen obj` read from `l`: the object's number and generation; null when it isn't.
fn head(l: *Lexer) ?object.Ref {
    assert(l.at <= l.data.len);
    const start_at = l.at;
    const num = (l.next() catch return null) orelse return null;
    const gen = (l.next() catch return null) orelse return null;
    if (!keyword_next(l, "obj")) return null;
    assert(l.at > start_at);
    return .{
        .num = num.int_in(u32, number_bounds) orelse return null,
        .gen = gen.int_in(u16, object.generation_bounds) orelse return null,
    };
}

/// Whether the object after its head in `l` is a dictionary saying `/Type /Catalog`,
/// read by its tokens alone: no more of the object than its own entries is read.
fn starts_catalog(l: *Lexer) bool {
    assert(l.at <= l.data.len);
    const open = (l.next() catch return false) orelse return false;
    if (open != .dict_open) return false;
    var depth: u32 = 1;
    var after_type = false; // The token before was the dictionary's own `/Type`
    // Each turn reads a token, and a file has no more tokens than bytes
    for (0..l.data.len) |_| {
        const token = (l.next() catch return false) orelse return false;
        switch (token) {
            .dict_open, .array_open => depth += 1,
            .dict_close, .array_close => {
                assert(depth > 0); // Each turn left at 0 returns below
                depth -= 1;
            },
            .name => |n| {
                if (after_type) return name_is(n, "Catalog");
                after_type = depth == 1 and name_is(n, "Type");
                continue;
            },
            .integer, .real, .literal, .hex, .keyword => {},
        }
        if (depth == 0) return false;
        after_type = false;
    }
    return false;
}

/// Whether the name `raw`, as the file spells it, is `want` once its `#xx` escapes are
/// undone.
fn name_is(raw: []const u8, want: []const u8) bool {
    assert(want.len > 0);
    var buffer: [16]u8 = undefined; // Room for the names asked about, escaped
    assert(want.len <= buffer.len);
    if (raw.len > buffer.len) return false;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const n = object.name(fixed.allocator(), raw) catch return false;
    return std.mem.eql(u8, n, want);
}

/// The most bytes before ` obj` its number and generation take: past the longest two
/// numbers there are, with the space between, room for leading zeros.
const head_bytes_max = 40;

/// Where `num gen` starts, before the ` obj` found at `obj_at`: back over two numbers.
fn line_start(data: []const u8, obj_at: u32) u32 {
    assert(obj_at < data.len);
    var i = obj_at;
    var numbers: u32 = 0;
    // Back over digits and the space between, two numbers' worth at most
    for (0..head_bytes_max) |_| {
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

fn root_trailer(alloc: std.mem.Allocator, root: Object) Error!Dict {
    assert(root == .ref);
    const entries = try alloc.alloc(object.Entry, 1);
    entries[0] = .{ .key = "Root", .value = root };
    return .{ .entries = entries };
}
