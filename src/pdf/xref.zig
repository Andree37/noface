//! Where each of a PDF's objects sits (ISO 32000-1, 7.5.4 to 7.5.8): its cross-reference
//! sections, classic tables or streams, followed from the last back through each update's
//! `/Prev`, the newest entry for an object kept. A file whose sections can't be read is
//! scanned for its objects (`recover`).
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const filters = @import("filters.zig");
const big_endian = @import("../base/arithmetic.zig").big_endian;
const Lexer = lexer.Lexer;
const Object = object.Object;
const Dict = object.Dict;

pub const Error = object.Error || filters.Error;

/// The most objects a document may number.
pub const objects_max = 1 << 23;
/// An object's number: below the most.
const number_bounds: lexer.Bounds = .{ .min = 0, .max = objects_max - 1 };
/// The most updates followed back through `/Prev`: a loop of them ends here.
const sections_max = 256;
/// `startxref` is near the end: within this many bytes of it.
const tail_bytes = 2048;
/// The most a cross-reference stream may hold once unpacked: as many bytes an object as
/// a classic table's line takes (7.5.4).
const stream_size_max = objects_max * 20;

/// Where an object in use is: at an offset in the file, with its generation, or in an
/// object stream (7.5.7), whose objects are all of generation 0.
pub const Entry = union(enum) {
    at: struct { offset: u32, gen: u16 },
    in_stream: struct { stream: u32, index: u32 },

    /// The generation a reference to it must give.
    pub fn gen(entry: Entry) u16 {
        return switch (entry) {
            .at => |at| at.gen,
            .in_stream => 0,
        };
    }
};

/// The objects in use, by number: only those the file gives, however high their numbers.
pub const Table = struct {
    /// Ascending, each once.
    nums: []const u32,
    /// Each number's.
    entries: []const Entry,
    /// The newest trailer's: `/Root`, `/Info`, `/Encrypt` and `/ID` (7.5.5).
    trailer: Dict,

    /// Where object `num` is in `nums` and `entries`; null for one not in use.
    pub fn find(table: *const Table, num: u32) ?u32 {
        assert(table.nums.len == table.entries.len);
        const index = std.sort.binarySearch(u32, table.nums, num, order_num) orelse return null;
        assert(table.nums[index] == num);
        return @intCast(index);
    }
};

fn order_num(num: u32, item: u32) std.math.Order {
    return std.math.order(num, item);
}

/// The document's table, read from its sections, `repaired` where they're wrong, or
/// found by scanning when they can't be read.
pub fn read(alloc: std.mem.Allocator, data: []const u8) Error!Table {
    assert(data.len <= lexer.file_size_max);
    if (read_sections(alloc, data)) |table| {
        if (table.trailer.get("Root") != null) return repaired(alloc, data, table);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed, error.Unsupported, error.TooLarge => {},
    }
    const table = try recover(alloc, data);
    assert(table.entries.len <= objects_max);
    return table;
}

/// The entries as they're given, a free one (null) too, as it hides what it replaced.
const Builder = struct {
    /// Which of an object's entries is in force: the first given, as sections are read
    /// newest first, or the last, as a scan meets them in the file's order.
    keep: enum { first, last },
    /// The most entries taken: one for each `given_bytes_min` of the file's bytes.
    given_max: u32,
    given: std.ArrayList(Given) = .empty,

    const Given = struct {
        num: u32,
        entry: ?Entry,

        fn before(_: void, left: Given, right: Given) bool {
            return left.num < right.num;
        }
    };

    fn of(keep: @FieldType(Builder, "keep"), data: []const u8) Builder {
        assert(data.len <= lexer.file_size_max);
        const given_max: u32 = @intCast(@min(objects_max, data.len / given_bytes_min));
        return .{ .keep = keep, .given_max = given_max };
    }

    /// Object `num`'s entry, given; `Malformed` for a number no object can have, an
    /// object stream no object can be, or past the most a file of its bytes holds.
    fn put(builder: *Builder, alloc: std.mem.Allocator, num: u32, entry: ?Entry) Error!void {
        assert(builder.given.items.len <= builder.given_max);
        if (num >= objects_max) return error.Malformed;
        if (entry) |in_use| switch (in_use) {
            .at => {},
            .in_stream => |in_stream| if (in_stream.stream >= objects_max) return error.Malformed,
        };
        if (builder.given.items.len == builder.given_max) return error.Malformed;
        try builder.given.append(alloc, .{ .num = num, .entry = entry });
        assert(builder.given.items.len <= builder.given_max);
    }

    /// The table of the objects in use, with `trailer`.
    fn finish(builder: *Builder, alloc: std.mem.Allocator, trailer: Dict) Error!Table {
        assert(builder.given.items.len <= objects_max);
        const given = builder.given.items;
        std.sort.block(Given, given, {}, Given.before);
        var nums: std.ArrayList(u32) = .empty;
        var entries: std.ArrayList(Entry) = .empty;
        var i: u32 = 0;
        while (i < given.len) {
            var end = i + 1;
            while (end < given.len and given[end].num == given[i].num) end += 1;
            const in_force = switch (builder.keep) {
                .first => given[i],
                .last => given[end - 1],
            };
            if (in_force.entry) |entry| {
                try nums.append(alloc, in_force.num);
                try entries.append(alloc, entry);
            }
            i = end;
        }
        assert(nums.items.len == entries.items.len);
        return .{ .nums = nums.items, .entries = entries.items, .trailer = trailer };
    }
};

/// The fewest bytes of a file its table may have for each entry, a table giving more
/// being damaged: a classic one takes 20 (7.5.4), the densest real file's streams 23.
const given_bytes_min = 4;

/// The sections from `startxref` back through each `/Prev`.
fn read_sections(alloc: std.mem.Allocator, data: []const u8) Error!Table {
    var at: u32 = try start(data);
    var builder: Builder = .of(.first, data);
    var trailer: ?Dict = null;
    var seen: [sections_max]u32 = undefined;
    for (0..sections_max) |index| {
        const loops_back = std.mem.indexOfScalar(u32, seen[0..index], at) != null;
        if (loops_back) return error.Malformed;
        seen[index] = at;
        const section = try read_section(alloc, data, at, &builder);
        const newest = index == 0;
        assert(newest == (trailer == null));
        if (newest) trailer = section;
        // ISO 32000-1, 7.5.8.4
        if (section.get("XRefStm")) |xref_stream| {
            if (offset(xref_stream)) |stream_at| {
                _ = try read_section(alloc, data, stream_at, &builder);
            }
        }
        const prev = section.get("Prev") orelse break;
        at = offset(prev) orelse return error.Malformed;
    } else return error.Malformed;
    const table = try builder.finish(alloc, trailer.?);
    assert(table.entries.len <= objects_max);
    return table;
}

/// The offset `startxref` gives, near the file's end.
fn start(data: []const u8) Error!u32 {
    const tail_start = data.len -| tail_bytes;
    assert(tail_start <= data.len);
    const found = std.mem.lastIndexOf(u8, data[tail_start..], "startxref") orelse
        return error.Malformed;
    var tokens = Lexer.init(data, @intCast(tail_start + found + "startxref".len));
    const token = try tokens.next() orelse return error.Malformed;
    assert(tokens.at <= data.len);
    return token.int_in(u32, offset_bounds) orelse error.Malformed;
}

/// An offset in a file: a byte of it, as far as one can be.
const offset_bounds: lexer.Bounds = .{ .min = 0, .max = lexer.file_size_max };

fn offset(value: Object) ?u32 {
    return value.int_in(u32, offset_bounds);
}

/// One section at `at`, its entries put in `builder`: its trailer dictionary, a stream's own.
fn read_section(
    alloc: std.mem.Allocator,
    data: []const u8,
    at: u32,
    builder: *Builder,
) Error!Dict {
    if (at >= data.len) return error.Malformed;
    var tokens = Lexer.init(data, at);
    const first = try tokens.next() orelse return error.Malformed;
    if (first == .keyword and std.mem.eql(u8, first.keyword, "xref")) {
        assert(tokens.at >= at + "xref".len);
        try read_table(alloc, &tokens, builder);
        const trailer = try tokens.next() orelse return error.Malformed;
        if (trailer != .keyword) return error.Malformed;
        if (!std.mem.eql(u8, trailer.keyword, "trailer")) return error.Malformed;
        const dict = try object.parse(alloc, &tokens);
        if (dict != .dict) return error.Malformed;
        return dict.dict;
    }
    assert(tokens.at > at);
    return read_stream_section(alloc, data, at, builder);
}

/// A classic table's subsections, up to `trailer`: a first number and a count, then a
/// line each.
fn read_table(alloc: std.mem.Allocator, tokens: *Lexer, builder: *Builder) Error!void {
    assert(tokens.at <= tokens.data.len);
    const subsections_max = objects_max;
    for (0..subsections_max) |_| {
        const saved = tokens.*;
        const first = try tokens.next() orelse return error.Malformed;
        if (first != .integer) {
            tokens.* = saved;
            return;
        }
        const count_token = try tokens.next() orelse return error.Malformed;
        const number = first.int_in(u32, number_bounds) orelse return error.Malformed;
        const numbers_left = objects_max - number;
        const count = count_token.int_in(u32, .{ .min = 0, .max = numbers_left }) orelse
            return error.Malformed;
        for (0..count) |i| {
            const num: u32 = number + @as(u32, @intCast(i));
            assert(num < objects_max);
            try builder.put(alloc, num, try table_line(tokens));
        }
    }
    return error.Malformed;
}

/// One table line: an offset, a generation, `n` in use or `f` free (null).
fn table_line(tokens: *Lexer) Error!?Entry {
    assert(tokens.at <= tokens.data.len);
    const start_at = tokens.at;
    const at_token = try tokens.next() orelse return error.Malformed;
    const gen = try tokens.next() orelse return error.Malformed;
    const kind = try tokens.next() orelse return error.Malformed;
    assert(tokens.at > start_at);
    const byte_offset = at_token.int_in(u32, offset_bounds) orelse return error.Malformed;
    const generation = gen.int_in(u16, object.generation_bounds) orelse return error.Malformed;
    if (kind != .keyword) return error.Malformed;
    if (std.mem.eql(u8, kind.keyword, "f")) return null;
    if (!std.mem.eql(u8, kind.keyword, "n")) return error.Malformed;
    return .{ .at = .{ .offset = byte_offset, .gen = generation } };
}

/// A cross-reference stream (7.5.8): `n g obj << /Type /XRef /W [..] ... >> stream`,
/// its rows of `/W`-wide big-endian fields for the objects `/Index` names.
fn read_stream_section(
    alloc: std.mem.Allocator,
    data: []const u8,
    at: u32,
    builder: *Builder,
) Error!Dict {
    const found = try indirect_at(alloc, data, at);
    const stream = found.stream orelse return error.Malformed;
    const type_name = stream.dict.get("Type") orelse return error.Malformed;
    if (!std.mem.eql(u8, type_name.as_name() orelse "", "XRef")) return error.Malformed;
    const rows = try unpack(alloc, stream);
    const field_widths = try widths(stream.dict);
    const row = field_widths[0] + field_widths[1] + field_widths[2];
    if (row == 0) return error.Malformed;
    assert(row <= field_bytes_max * field_widths.len);
    var subsections = Subsections.of(stream.dict) orelse return error.Malformed;
    var index: u32 = 0;
    for (0..objects_max) |_| {
        const num = subsections.next() orelse break;
        const row_given = (index + 1) * row <= rows.len;
        if (!row_given) break;
        const fields = rows[index * row ..][0..row];
        try builder.put(alloc, num, stream_row(fields, field_widths));
        index += 1;
    }
    assert(index * row <= rows.len);
    return stream.dict;
}

/// The stream's rows, its filters undone.
fn unpack(alloc: std.mem.Allocator, stream: Stream) Error![]const u8 {
    assert(stream.data.len <= lexer.file_size_max);
    const filter = stream.dict.get("Filter") orelse return stream.data;
    const name = filter.as_name() orelse return error.Unsupported;
    const kind = filters.Filter.of_name(name) orelse return error.Unsupported;
    if (kind.codec() != null) return error.Malformed;
    const params = filters.Params.of(stream.dict.get("DecodeParms"));
    var made_as_the_document_opens: u64 = 0;
    const out = try filters.decode(
        alloc,
        stream.data,
        kind,
        params,
        stream_size_max,
        &made_as_the_document_opens,
    );
    assert(out.len <= stream_size_max);
    return out;
}

/// The widest field of a stream's rows, in bytes: a 64-bit number.
const field_bytes_max = @sizeOf(u64);

/// `/W`'s three field widths, in bytes.
fn widths(dict: Dict) Error![3]u32 {
    const given = (dict.get("W") orelse return error.Malformed);
    if (given != .array or given.array.len != 3) return error.Malformed;
    var out: [3]u32 = undefined;
    for (given.array, &out) |width, *slot| {
        slot.* = width.int_in(u32, .{ .min = 0, .max = field_bytes_max }) orelse
            return error.Malformed;
    }
    assert(out[0] <= field_bytes_max);
    assert(out[1] + out[2] <= 2 * field_bytes_max);
    return out;
}

/// A row's entry (7.5.8.3, table 18): null for a free object's, for a kind not defined,
/// or for one whose numbers no object can have.
fn stream_row(fields: []const u8, field_widths: [3]u32) ?Entry {
    assert(fields.len == field_widths[0] + field_widths[1] + field_widths[2]);
    assert(field_widths[0] <= field_bytes_max);
    assert(field_widths[1] <= field_bytes_max);
    assert(field_widths[2] <= field_bytes_max);
    const kind = if (field_widths[0] == 0) 1 else big_endian(u64, fields[0..field_widths[0]]);
    const second = big_endian(u64, fields[field_widths[0]..][0..field_widths[1]]);
    const third_at = field_widths[0] + field_widths[1];
    const third = big_endian(u64, fields[third_at..][0..field_widths[2]]);
    return switch (kind) {
        1 => if (second <= lexer.file_size_max and third <= std.math.maxInt(u16))
            .{ .at = .{ .offset = @intCast(second), .gen = @intCast(third) } }
        else
            null,
        2 => if (second <= std.math.maxInt(u32) and third <= std.math.maxInt(u32))
            .{ .in_stream = .{ .stream = @intCast(second), .index = @intCast(third) } }
        else
            null,
        else => null,
    };
}

/// The objects `/Index` numbers, pairs of a first and a count; all of `/Size` without it.
const Subsections = struct {
    pairs: []const Object,
    pair: u32 = 0,
    left: u64 = 0,
    num: u64 = 0,

    fn of(dict: Dict) ?Subsections {
        assert(dict.get("Type") != null);
        if (dict.get("Index")) |index| {
            if (index != .array or index.array.len % 2 != 0) return null;
            return .{ .pairs = index.array };
        }
        const size = dict.get("Size") orelse return null;
        const count = size.int_in(u32, .{ .min = 0, .max = objects_max }) orelse return null;
        return .{ .pairs = &.{}, .left = count };
    }

    fn next(subsections: *Subsections) ?u32 {
        assert(subsections.pairs.len % 2 == 0);
        assert(subsections.pair * 2 <= subsections.pairs.len);
        for (0..subsections.pairs.len / 2 + 1) |_| {
            if (subsections.left > 0) {
                subsections.left -= 1;
                subsections.num += 1;
                if (subsections.num - 1 >= objects_max) return null;
                return @intCast(subsections.num - 1);
            }
            if (subsections.pair * 2 >= subsections.pairs.len) return null;
            const first = subsections.pairs[subsections.pair * 2];
            const count = subsections.pairs[subsections.pair * 2 + 1];
            subsections.pair += 1;
            subsections.num = first.int_in(u32, number_bounds) orelse return null;
            subsections.left = count.int_in(u32, .{ .min = 0, .max = objects_max }) orelse
                return null;
        }
        return null;
    }
};

pub const Stream = struct {
    dict: Dict,
    /// As the file holds it: filtered, encrypted if the document is.
    data: []const u8,
    /// Its object's number and generation, which an encrypted file's key takes (7.6.2).
    num: u32,
    gen: u16,
};

/// What sits at an offset: `num gen obj`, then an object, then perhaps its stream.
const Indirect = struct {
    num: u32,
    gen: u16,
    value: Object,
    stream: ?Stream,
};

/// The indirect object at `at`, and its stream when it has one.
pub fn indirect_at(alloc: std.mem.Allocator, data: []const u8, at: u32) Error!Indirect {
    if (at >= data.len) return error.Malformed;
    var tokens = Lexer.init(data, at);
    const ref = head(&tokens) orelse return error.Malformed;
    const value = try object.parse(alloc, &tokens);
    assert(tokens.at > at);
    var found: Indirect = .{
        .num = ref.num,
        .gen = ref.gen,
        .value = value,
        .stream = null,
    };
    if (value == .dict) {
        found.stream = stream_after(data, &tokens, value.dict, found.num, found.gen);
    }
    assert(tokens.at <= data.len);
    return found;
}

/// The stream's bytes after its dictionary, when `stream` follows it.
fn stream_after(data: []const u8, tokens: *Lexer, dict: Dict, num: u32, gen: u16) ?Stream {
    assert(tokens.data.ptr == data.ptr);
    const saved = tokens.*;
    if (!keyword_next(tokens, "stream")) {
        tokens.* = saved;
        return null;
    }
    // ISO 32000-1, 7.3.8.1
    var begin: u32 = tokens.at;
    if (begin < data.len and data[begin] == '\r') begin += 1;
    if (begin < data.len and data[begin] == '\n') begin += 1;
    const end = stream_end(data, begin, dict.get("Length")) orelse return null;
    assert(end >= begin);
    return .{ .dict = dict, .data = data[begin..end], .num = num, .gen = gen };
}

/// Where a stream starting at `begin` ends: by its `/Length` when it's direct and
/// `endstream` follows there, or at the next `endstream`, its end of line dropped.
fn stream_end(data: []const u8, begin: u32, length: ?Object) ?u32 {
    assert(begin <= data.len);
    const left: u32 = @intCast(data.len - begin);
    if (length) |given| {
        if (given.int_in(u32, .{ .min = 0, .max = left })) |count| {
            const end = begin + count;
            var tokens = Lexer.init(data, end);
            tokens.skip_space();
            if (std.mem.startsWith(u8, data[tokens.at..], "endstream")) return end;
        }
    }
    const found = std.mem.indexOfPos(u8, data, begin, "endstream") orelse return null;
    var end: u32 = @intCast(found);
    if (end > begin and data[end - 1] == '\n') end -= 1;
    if (end > begin and data[end - 1] == '\r') end -= 1;
    assert(end >= begin);
    return end;
}

/// The table found by scanning the whole file (`scan`), with the newest trailer it gives
/// or, failing that, the catalog found among the objects.
fn recover(alloc: std.mem.Allocator, data: []const u8) Error!Table {
    assert(data.len <= lexer.file_size_max);
    var marks: Marks = .{};
    const found = try scan(alloc, data, &marks);
    const dict = try newest_trailer(alloc, data, marks.xref_stream) orelse
        try root_trailer(alloc, marks.root orelse return error.Malformed);
    assert(dict.get("Root") != null);
    return .{ .nums = found.nums, .entries = found.entries, .trailer = dict };
}

/// The later in the file of the last `trailer`'s dictionary (7.5.5) and that of the last
/// cross-reference stream (7.5.8.2), at `xref_stream`, that holds `/Root`: null for none.
fn newest_trailer(alloc: std.mem.Allocator, data: []const u8, xref_stream: ?u32) Error!?Dict {
    if (xref_stream) |at| assert(at < data.len);
    const keyword: ?Trailer = if (std.mem.lastIndexOf(u8, data, "trailer")) |at|
        .{ .at = @intCast(at + "trailer".len), .in = .keyword }
    else
        null;
    const stream: ?Trailer = if (xref_stream) |at| .{ .at = at, .in = .stream } else null;
    var newest_first: [2]?Trailer = .{ keyword, stream };
    const stream_later = stream != null and (keyword == null or stream.?.at > keyword.?.at);
    if (stream_later) std.mem.swap(?Trailer, &newest_first[0], &newest_first[1]);
    if (newest_first[1]) |older| assert(newest_first[0].?.at >= older.at);
    return for (newest_first) |candidate| {
        const given = candidate orelse continue;
        if (try trailer_at(alloc, data, given)) |dict| break dict;
    } else null;
}

/// Where a scanned file's trailer may be: after `trailer`, or a cross-reference
/// stream's object.
const Trailer = struct { at: u32, in: enum { keyword, stream } };

/// The dictionary `trailer` places, when it reads as one holding `/Root`: null when it
/// doesn't, or is damaged.
fn trailer_at(alloc: std.mem.Allocator, data: []const u8, trailer: Trailer) Error!?Dict {
    assert(trailer.at <= data.len);
    const given: Error!Object = switch (trailer.in) {
        .keyword => parsed: {
            var tokens = Lexer.init(data, trailer.at);
            break :parsed object.parse(alloc, &tokens);
        },
        .stream => if (indirect_at(alloc, data, trailer.at)) |indirect|
            indirect.value
        else |err|
            err,
    };
    const parsed = given catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed, error.Unsupported, error.TooLarge => return null,
    };
    if (parsed != .dict or parsed.dict.get("Root") == null) return null;
    return parsed.dict;
}

/// What a scan marks as it finds each object's head: the last catalog, and where the
/// last cross-reference stream's object starts.
const Marks = struct {
    root: ?Object = null,
    xref_stream: ?u32 = null,
};

/// Every `num gen obj` head in the file, the last of each number kept as the newest, as
/// a table with no trailer; `marks` set to the last catalog and cross-reference stream.
fn scan(alloc: std.mem.Allocator, data: []const u8, marks: *Marks) Error!Table {
    assert(data.len <= lexer.file_size_max);
    var builder: Builder = .of(.last, data);
    var next = std.mem.indexOf(u8, data, " obj");
    for (0..data.len) |_| {
        const found = next orelse break;
        const after: u32 = @intCast(found + " obj".len);
        next = std.mem.indexOfPos(u8, data, after, " obj");
        const begin = line_start(data, @intCast(found));
        var tokens = Lexer.init(data, begin);
        const ref = head(&tokens) orelse continue;
        try builder.put(alloc, ref.num, .{ .at = .{ .offset = begin, .gen = ref.gen } });
        assert(tokens.at == after);
        const read_by_no_other_head = data[0 .. next orelse data.len];
        var object_tokens = Lexer.init(read_by_no_other_head, tokens.at);
        const kind = dict_type(&object_tokens) orelse continue;
        if (name_is(kind, "Catalog")) marks.root = .{ .ref = ref };
        if (name_is(kind, "XRef")) marks.xref_stream = begin;
    }
    assert(next == null);
    return builder.finish(alloc, .{});
}

/// `table` with each entry whose offset doesn't hold its object's head put where a scan
/// of the file finds that object, if anywhere, and each object it lacks added.
fn repaired(alloc: std.mem.Allocator, data: []const u8, table: Table) Error!Table {
    assert(table.nums.len == table.entries.len);
    const wrong = for (table.nums, table.entries) |num, entry| {
        if (!holds(data, num, entry)) break true;
    } else false;
    if (!wrong) return table;
    var marks: Marks = .{};
    const scanned = try scan(alloc, data, &marks);
    const entries = try alloc.dupe(Entry, table.entries);
    for (table.nums, entries) |num, *entry| {
        if (holds(data, num, entry.*)) continue;
        if (scanned.find(num)) |index| entry.* = scanned.entries[index];
    }
    assert(entries.len == table.nums.len);
    const fixed: Table = .{ .nums = table.nums, .entries = entries, .trailer = table.trailer };
    return with_lacking(alloc, &fixed, &scanned);
}

/// `table`'s entries, and those of `scanned` for the objects `table` lacks: both in
/// order of their numbers, as `find` searches them.
fn with_lacking(
    alloc: std.mem.Allocator,
    table: *const Table,
    scanned: *const Table,
) error{OutOfMemory}!Table {
    const most = table.nums.len + scanned.nums.len;
    const nums = try alloc.alloc(u32, most);
    const entries = try alloc.alloc(Entry, most);
    var from_table: u32 = 0;
    var from_scan: u32 = 0;
    var count: u32 = 0;
    while (from_table < table.nums.len or from_scan < scanned.nums.len) {
        const table_left = from_table < table.nums.len;
        const scan_left = from_scan < scanned.nums.len;
        const table_next = if (table_left) table.nums[from_table] else objects_max;
        const scan_next = if (scan_left) scanned.nums[from_scan] else objects_max;
        const in_both = table_next == scan_next;
        if (in_both) from_scan += 1;
        if (table_next <= scan_next) {
            nums[count] = table_next;
            entries[count] = table.entries[from_table];
            from_table += 1;
        } else {
            nums[count] = scan_next;
            entries[count] = scanned.entries[from_scan];
            from_scan += 1;
        }
        count += 1;
    }
    assert(from_table == table.nums.len);
    assert(from_scan == scanned.nums.len);
    return .{ .nums = nums[0..count], .entries = entries[0..count], .trailer = table.trailer };
}

/// Whether `entry` of object `num` is at an offset holding that object's head, its
/// generation the entry's, or in an object stream, which has an entry of its own.
fn holds(data: []const u8, num: u32, entry: Entry) bool {
    assert(data.len <= lexer.file_size_max);
    assert(num < objects_max);
    const at = switch (entry) {
        .at => |at| at,
        .in_stream => return true,
    };
    if (at.offset >= data.len) return false;
    var tokens = Lexer.init(data, at.offset);
    const found = head(&tokens) orelse return false;
    return found.num == num and found.gen == at.gen;
}

/// `num gen obj` read from `tokens`: the object's number and generation; null when it isn't.
fn head(tokens: *Lexer) ?object.Ref {
    assert(tokens.at <= tokens.data.len);
    const start_at = tokens.at;
    const num = (tokens.next() catch return null) orelse return null;
    const gen = (tokens.next() catch return null) orelse return null;
    if (!keyword_next(tokens, "obj")) return null;
    assert(tokens.at > start_at);
    return .{
        .num = num.int_in(u32, number_bounds) orelse return null,
        .gen = gen.int_in(u16, object.generation_bounds) orelse return null,
    };
}

/// The `/Type` the object after its head in `tokens` gives, as the file spells it, read
/// by its tokens alone: null for one that isn't a dictionary giving one.
fn dict_type(tokens: *Lexer) ?[]const u8 {
    assert(tokens.at <= tokens.data.len);
    const open = (tokens.next() catch return null) orelse return null;
    if (open != .dict_open) return null;
    assert(tokens.at > 0);
    var depth: u32 = 1;
    var after_type = false;
    while (depth > 0) {
        const token = (tokens.next() catch return null) orelse return null;
        switch (token) {
            .dict_open, .array_open => depth += 1,
            .dict_close, .array_close => depth -= 1,
            .name => |name| {
                if (after_type) return name;
                after_type = depth == 1 and name_is(name, "Type");
                continue;
            },
            .integer, .real, .literal, .hex, .keyword => {},
        }
        after_type = false;
    }
    return null;
}

/// Whether the name `raw`, as the file spells it, is `want` once its `#xx` escapes are
/// undone: at its longest, every byte of it is one.
fn name_is(raw: []const u8, comptime want: []const u8) bool {
    comptime assert(want.len > 0);
    var buffer: [want.len * object.name_escape_bytes]u8 = undefined;
    if (raw.len > buffer.len) return false;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const unescaped = object.name(fixed.allocator(), raw) catch return false;
    return std.mem.eql(u8, unescaped, want);
}

/// The most bytes before ` obj` its number and generation are looked for in, room for
/// leading zeros.
const head_bytes_max = 40;

comptime {
    assert(head_bytes_max > "8388607 65535".len);
}

/// Where `num gen` starts, before the ` obj` found at `obj_at`: back over two numbers and
/// the space between.
fn line_start(data: []const u8, obj_at: u32) u32 {
    assert(obj_at < data.len);
    var at = obj_at;
    var space_between_passed = false;
    while (at > obj_at -| head_bytes_max) : (at -= 1) {
        const byte = data[at - 1];
        const space_between = byte == ' ' and !space_between_passed;
        if (space_between) space_between_passed = true;
        if (!std.ascii.isDigit(byte) and !space_between) break;
    }
    assert(obj_at - at <= head_bytes_max);
    return at;
}

/// Whether the next token of `tokens` is the keyword `word`.
fn keyword_next(tokens: *Lexer, word: []const u8) bool {
    assert(word.len > 0);
    const token = (tokens.next() catch return false) orelse return false;
    if (token != .keyword) return false;
    return std.mem.eql(u8, token.keyword, word);
}

/// A trailer of the catalog `root` alone.
fn root_trailer(alloc: std.mem.Allocator, root: Object) Error!Dict {
    assert(root == .ref);
    const entries = try alloc.alloc(object.Entry, 1);
    entries[0] = .{ .key = "Root", .value = root };
    return .{ .entries = entries };
}

/// A file of a catalog, object 1, its table lost, and `rest` after it.
fn test_lost_table(comptime rest: []const u8) []const u8 {
    return "%PDF-1.7\n1 0 obj\n<< /Type /Catalog /Mark 1 >>\nendobj\n" ++ rest;
}

/// The number of the object the trailer of `data`'s table gives as its `/Root`.
fn test_root(alloc: std.mem.Allocator, data: []const u8) !u32 {
    return (try read(alloc, data)).trailer.get("Root").?.ref.num;
}

test "a file with no trailer has its last catalog for its root, however its type is spelt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqual(1, try test_root(alloc, test_lost_table("")));
    const later = "2 0 obj\n<< /Kids [<< /Type /Page >>] /Type /C#61talog >>\nendobj\n";
    try std.testing.expectEqual(2, try test_root(alloc, test_lost_table(later)));
    const all_escapes = "2 0 obj\n<< /#54#79#70#65 /#43#61#74#61#6c#6F#67 >>\nendobj\n";
    try std.testing.expectEqual(2, try test_root(alloc, test_lost_table(all_escapes)));
    const of_no_catalog = "%PDF-1.7\n1 0 obj\n<< /Type /Page >>\nendobj\n";
    try std.testing.expectError(error.Malformed, read(alloc, of_no_catalog));
}

test "a scanned file's trailer is the last that holds a /Root, a table's or a stream's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const table_trailer = "trailer\n<< /Root 7 0 R >>\n";
    const stream_trailer = "8 0 obj\n<< /Type /XRef /Root 9 0 R >>\nendobj\n";
    const rootless = "trailer\n<< /Size 3 >>\n";
    const stream_last = test_lost_table(table_trailer ++ stream_trailer);
    try std.testing.expectEqual(9, try test_root(alloc, stream_last));
    const table_last = test_lost_table(stream_trailer ++ table_trailer);
    try std.testing.expectEqual(7, try test_root(alloc, table_last));
    const rootless_last = test_lost_table(stream_trailer ++ rootless);
    try std.testing.expectEqual(9, try test_root(alloc, rootless_last));
}

test "sections whose /Prev loops back are scanned for their objects, not followed for ever" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const looping = comptime looping: {
        const before = test_lost_table("");
        break :looping before ++ std.fmt.comptimePrint("xref\n0 0\ntrailer\n" ++
            "<< /Root 1 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF", .{ before.len, before.len });
    };
    try std.testing.expectError(error.Malformed, read_sections(arena.allocator(), looping));
    const table = try read(arena.allocator(), looping);
    try std.testing.expectEqualSlices(u32, &.{1}, table.nums);
}

test "a stream's /Length that is wrong or indirect gives way to its endstream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lengths = [_][]const u8{ "/Length 5", "/Length 2", "/Length 99999", "/Length 4 0 R", "" };
    inline for (lengths) |length| {
        const data = "1 0 obj\n<< " ++ length ++ " >>\nstream\r\nabcde\r\nendstream";
        const found = try indirect_at(arena.allocator(), data, 0);
        try std.testing.expectEqualStrings("abcde", found.stream.?.data);
    }
    const never_ended = "1 0 obj\n<< /Length 5 >>\nstream\nabcde";
    const found = try indirect_at(arena.allocator(), never_ended, 0);
    try std.testing.expect(found.stream == null);
}
