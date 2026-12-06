//! An open PDF: its objects found through its cross-reference table (xref.zig), read
//! when first asked for and kept, and its pages in order (7.7.3), each with what it
//! inherits from the page tree: resources, media and crop boxes, rotation. The file is
//! the caller's (mapped, as a book is); what's read from it lives in `alloc`, the open
//! book's region, until the book closes.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const filters = @import("filters.zig");
const xref = @import("xref.zig");
const crypt = @import("crypt.zig");
const Lexer = lexer.Lexer;
const Object = object.Object;
const Dict = object.Dict;
const Ref = object.Ref;

pub const Error = xref.Error || crypt.Error;
/// Opening a document can fail as reading it can, or for a password that opens neither
/// of its locks.
pub const OpenError = Error || crypt.OpenError;

/// A part of a page that can't be read is passed over, the rest still read, as other
/// readers do: unless memory ran out, which isn't the part's, and goes up to whoever gave
/// the memory.
pub fn pass_over(err: Error) error{OutOfMemory}!void {
    return switch (err) {
        error.Malformed, error.Unsupported, error.TooLarge => {},
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Page trees nested deeper than this are malformed: real ones are a few levels.
const tree_depth_max = 64;
/// References to references followed this far, then taken as nothing.
const ref_chain_max = 8;
/// The most an object stream may hold once unpacked.
const object_stream_max = 64 << 20;

/// A rectangle in the page's own units (1/72 inch): lower left, upper right.
pub const Box = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    pub fn width(b: Box) f32 {
        return @abs(b.x1 - b.x0);
    }

    pub fn height(b: Box) f32 {
        return @abs(b.y1 - b.y0);
    }
};

/// US Letter, the box a page without any is given, as other readers do.
const letter: Box = .{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 };

pub const Page = struct {
    dict: Dict,
    media: Box,
    crop: Box, // What's shown: the media box when the page gives none
    rotate: u16, // Clockwise, 0, 90, 180 or 270
    resources: Dict,

    /// Its width and height in its own units as it's shown, turned as `rotate` asks.
    pub fn shown_size(p: Page) [2]f32 {
        assert(p.rotate % 90 == 0);
        assert(p.rotate < 360);
        const turned = p.rotate == 90 or p.rotate == 270;
        const w = p.crop.width();
        const h = p.crop.height();
        return if (turned) .{ h, w } else .{ w, h };
    }
};

pub const Document = struct {
    /// What lasts while the document is open: its table, the objects read, object
    /// streams unpacked. The open book's memory.
    alloc: std.mem.Allocator,
    /// What reading or drawing one page takes: its content and fonts and pictures
    /// unpacked, emptied by the caller between pages. What `stream` and `decoded` give
    /// lives here, so a page read leaves nothing behind in `alloc`.
    work: std.mem.Allocator,
    data: []const u8,
    table: xref.Table,
    /// Each object by number: read once, and while it's being read marked so, so an
    /// object its own reading needs (a stream whose `/Filter` is inside it) is refused.
    cache: []Slot,
    /// Each object stream's unpacked bytes, by its number, once one of its objects is read.
    unpacked: std.AutoHashMapUnmanaged(u32, Unpacked) = .empty,
    pages: []const Page = &.{},
    /// What every Flate stream is inflated through, the table's own first: made once in
    /// `alloc` and kept, as one made for each stream in `work` would be stranded there.
    window: *filters.Window,
    /// An encrypted document's handler, and its `/Encrypt` dictionary's object, whose
    /// own strings are kept as they are.
    crypt: ?crypt.Handler = null,
    encrypt_num: ?u32 = null,

    /// Opens the PDF in `data`: its table read, an encrypted one opened with `password`
    /// (`NeedsPassword` when that opens neither of its locks), and its pages listed.
    pub fn open(
        alloc: std.mem.Allocator,
        data: []const u8,
        password: []const u8,
    ) OpenError!Document {
        if (data.len > lexer.file_size_max) return error.Malformed;
        if (!sniff(data)) return error.Malformed;
        const window = try alloc.create(filters.Window);
        const table = try xref.read(alloc, data, window);
        assert(table.trailer.get("Root") != null); // As xref reads a table only with one
        const cache = try alloc.alloc(Slot, table.entries.len);
        @memset(cache, .unread);
        var doc: Document = .{
            .alloc = alloc,
            .work = alloc,
            .data = data,
            .table = table,
            .cache = cache,
            .window = window,
        };
        if (table.trailer.get("Encrypt")) |e| try doc.unlock(e, password);
        doc.pages = try doc.list_pages();
        assert(doc.cache.len == table.entries.len);
        return doc;
    }

    /// The handler for the `/Encrypt` entry `e`, read before any string is undone.
    fn unlock(doc: *Document, e: Object, password: []const u8) OpenError!void {
        assert(doc.crypt == null);
        if (e == .ref) doc.encrypt_num = e.ref.num;
        const dict = try doc.dict_of(e) orelse return error.Malformed;
        const ids = try doc.deref(doc.table.trailer.get("ID") orelse .null);
        var id: []const u8 = "";
        if (ids == .array and ids.array.len > 0) {
            const first = try doc.deref(ids.array[0]);
            if (first == .string) id = first.string;
        }
        doc.crypt = try crypt.Handler.of(dict, id, password);
        assert(doc.crypt != null);
    }

    /// `o` itself, or what it refers to: a reference to nothing is null (7.3.10).
    pub fn deref(doc: *Document, o: Object) Error!Object {
        assert(doc.cache.len == doc.table.entries.len);
        var current = o;
        for (0..ref_chain_max) |_| {
            if (current != .ref) return current;
            current = try doc.value(current.ref);
        }
        assert(current == .ref); // Still a reference after the longest chain followed
        return .null; // A chain of references this long refers to nothing worth reading
    }

    /// The dictionary `o` is or refers to; null for anything else.
    pub fn dict_of(doc: *Document, o: ?Object) Error!?Dict {
        const v = try doc.deref(o orelse return null);
        return if (v == .dict) v.dict else null;
    }

    /// Object `ref`'s value, read once: `.null` for one the table doesn't have.
    /// `Malformed` for one whose reading comes back to it, as it can't be read first.
    pub fn value(doc: *Document, ref: Ref) Error!Object {
        assert(doc.cache.len == doc.table.entries.len);
        if (ref.num >= doc.cache.len) return .null;
        const slot = &doc.cache[ref.num];
        switch (slot.*) {
            .read => |v| return v,
            .reading => return error.Malformed,
            .unread => {},
        }
        slot.* = .reading;
        errdefer slot.* = .unread;
        const v: Object = switch (doc.table.entries[ref.num]) {
            .free => .null,
            .at => |at| try doc.read_at(at, ref.num),
            .in_stream => |s| try doc.in_stream(s.stream, s.index),
        };
        assert(slot.* == .reading); // Nothing else read this object meanwhile
        slot.* = .{ .read = v };
        return v;
    }

    /// The object at `at`, object `num`, its strings undone when the document is
    /// encrypted (but the `/Encrypt` dictionary's own, which never are).
    fn read_at(doc: *Document, at: u32, num: u32) Error!Object {
        assert(num < doc.cache.len);
        const found = try xref.indirect_at(doc.alloc, doc.data, at);
        var v = found.value;
        if (doc.crypt) |*h| {
            if (doc.encrypt_num != num) try decrypt_strings(doc.alloc, h, &v, found.num, found.gen);
        }
        assert(doc.cache[num] == .reading); // Read once, then kept
        return v;
    }

    /// Object `ref`'s stream, when it is one, as the file holds it, read into `work`.
    pub fn stream(doc: *Document, ref: Ref) Error!?xref.Stream {
        return doc.stream_in(doc.work, ref);
    }

    fn stream_in(doc: *Document, alloc: std.mem.Allocator, ref: Ref) Error!?xref.Stream {
        assert(doc.data.len <= lexer.file_size_max);
        if (ref.num >= doc.table.entries.len) return null;
        const at = switch (doc.table.entries[ref.num]) {
            .at => |at| at,
            .free, .in_stream => return null, // Streams are never in object streams
        };
        const found = try xref.indirect_at(alloc, doc.data, at);
        assert(found.stream == null or found.value == .dict);
        return found.stream;
    }

    /// The stream's data with its filters undone, up to `size_max` bytes; a picture
    /// codec's bytes are left for the picture decoders, as `undecoded` says.
    pub fn decoded(doc: *Document, s: xref.Stream, size_max: u32) Error!Decoded {
        return doc.decoded_in(doc.work, s, size_max);
    }

    fn decoded_in(
        doc: *Document,
        alloc: std.mem.Allocator,
        s: xref.Stream,
        size_max: u32,
    ) Error!Decoded {
        assert(size_max > 0);
        assert(doc.data.len <= lexer.file_size_max);
        var bytes: []const u8 = s.data;
        if (doc.crypt) |*h| {
            if (encrypted_stream(s.dict, h.encrypt_metadata)) {
                bytes = try h.decrypt(alloc, bytes, s.num, s.gen, false);
            }
        }
        return doc.unfiltered_in(alloc, s.dict, bytes, size_max);
    }

    /// `bytes` with the filters `dict` names undone, as `decoded` does after decrypting:
    /// for data already decrypted, an inline picture's in a content stream.
    pub fn unfiltered(doc: *Document, dict: Dict, data: []const u8, size_max: u32) Error!Decoded {
        return doc.unfiltered_in(doc.work, dict, data, size_max);
    }

    fn unfiltered_in(
        doc: *Document,
        alloc: std.mem.Allocator,
        dict: Dict,
        data: []const u8,
        size_max: u32,
    ) Error!Decoded {
        assert(size_max > 0);
        const chain = try doc.filter_chain(dict);
        var bytes: []const u8 = data;
        for (chain.filters[0..chain.count], 0..) |f, i| {
            if (f.is_picture()) {
                return .{ .bytes = bytes, .undecoded = f, .params = chain.params[i] };
            }
            bytes = try filters.decode(alloc, bytes, f, chain.params[i], size_max, doc.window);
        }
        assert(bytes.len <= @max(size_max, data.len));
        return .{ .bytes = bytes, .undecoded = null, .params = .{} };
    }

    /// The stream's `/Filter`, one name or an array, each with its `/DecodeParms`.
    fn filter_chain(doc: *Document, d: Dict) Error!Chain {
        var chain: Chain = .{};
        assert(chain.count == 0);
        const f = try doc.deref(d.get("Filter") orelse d.get("F") orelse return chain);
        const p = try doc.deref(d.get("DecodeParms") orelse d.get("DP") orelse .null);
        const names: []const Object = switch (f) {
            .name => &.{f},
            .array => |a| a,
            else => return error.Malformed,
        };
        if (names.len > chain_max) return error.Unsupported;
        for (names, 0..) |n, i| {
            const name = (try doc.deref(n)).as_name() orelse return error.Malformed;
            chain.filters[i] = filters.Filter.of_name(name) orelse return error.Unsupported;
            const one: ?Object = switch (p) {
                .array => |a| if (i < a.len) try doc.deref(a[i]) else null,
                .dict => p,
                else => null,
            };
            chain.params[i] = xref.params_of(one);
        }
        chain.count = @intCast(names.len);
        assert(chain.count <= chain_max);
        return chain;
    }

    /// Object `index` of object stream `num` (7.5.7), unpacking the stream once.
    fn in_stream(doc: *Document, num: u32, index: u32) Error!Object {
        const u = try doc.unpack(num);
        assert(u.first <= u.bytes.len); // As unpack checks
        if (index >= u.offsets.len) return .null;
        const at = @as(u64, u.first) + u.offsets[index];
        if (at >= u.bytes.len) return error.Malformed;
        var l = Lexer.init(u.bytes, @intCast(at));
        const v = try object.parse(doc.alloc, &l);
        assert(l.at <= u.bytes.len);
        return v;
    }

    fn unpack(doc: *Document, num: u32) Error!Unpacked {
        assert(num < xref.objects_max);
        if (doc.unpacked.get(num)) |u| return u;
        // Kept while the document is open, as its objects are read from it again
        const kept = doc.alloc;
        const s = try doc.stream_in(kept, .{ .num = num, .gen = 0 }) orelse return error.Malformed;
        const bytes = (try doc.decoded_in(kept, s, object_stream_max)).bytes;
        const n = s.dict.get("N") orelse return error.Malformed;
        const first = s.dict.get("First") orelse return error.Malformed;
        if (n != .integer or first != .integer) return error.Malformed;
        if (n.integer < 0 or n.integer > xref.objects_max) return error.Malformed;
        if (first.integer < 0 or first.integer > bytes.len) return error.Malformed;
        const offsets = try doc.alloc.alloc(u32, @intCast(n.integer));
        var l = Lexer.init(bytes, 0);
        for (offsets) |*o| {
            _ = try l.next() orelse return error.Malformed; // The object's number
            const off = try l.next() orelse return error.Malformed;
            if (off != .integer or off.integer < 0 or off.integer > bytes.len) {
                return error.Malformed;
            }
            o.* = @intCast(off.integer);
        }
        const first_at: u32 = @intCast(first.integer);
        const u: Unpacked = .{ .bytes = bytes, .first = first_at, .offsets = offsets };
        try doc.unpacked.put(doc.alloc, num, u);
        assert(u.offsets.len == n.integer);
        return u;
    }

    /// The pages in order: the page tree walked depth first with an explicit stack, each
    /// page given what it inherits. A node met again (a tree whose kids lead back up it,
    /// or share a node) is refused, as no page list ends or is meant by it.
    fn list_pages(doc: *Document) Error![]const Page {
        const root_ref = doc.table.trailer.get("Root");
        const catalog = try doc.dict_of(root_ref) orelse return error.Malformed;
        const root_object = catalog.get("Pages") orelse return error.Malformed;
        const root = try doc.dict_of(root_object) orelse return error.Malformed;
        var entered = try std.DynamicBitSetUnmanaged.initEmpty(doc.alloc, doc.cache.len);
        if (root_object == .ref) entered.set(root_object.ref.num); // As it read, in range
        var pages: std.ArrayList(Page) = .empty;
        var stack: [tree_depth_max]Node = undefined;
        stack[0] = .{ .kids = try doc.kids(root), .inherited = inherit(.{}, root) };
        var depth: u32 = 1;
        // Each turn visits a kid or leaves a node. Each node is entered once, so the turns
        // are at most the kids the tree's arrays hold and its nodes: fewer than a file's
        // bytes could ever give
        for (0..lexer.file_size_max) |_| {
            if (depth == 0) break;
            const top = &stack[depth - 1];
            assert(top.next <= top.kids.len);
            if (top.next == top.kids.len) {
                depth -= 1;
                continue;
            }
            const kid_object = top.kids[top.next];
            const kid = try doc.dict_of(kid_object) orelse return error.Malformed;
            top.next += 1;
            const inherited = inherit(top.inherited, kid);
            if (is_page(kid)) {
                try pages.append(doc.alloc, try doc.page(kid, inherited));
            } else {
                if (depth == tree_depth_max) return error.Malformed;
                if (kid_object == .ref) {
                    // A dictionary read through it: a number the table has
                    if (entered.isSet(kid_object.ref.num)) return error.Malformed;
                    entered.set(kid_object.ref.num);
                }
                stack[depth] = .{ .kids = try doc.kids(kid), .inherited = inherited };
                depth += 1;
            }
        } else return error.Malformed;
        if (pages.items.len == 0) return error.Malformed; // A document with no page
        assert(depth == 0); // Each node's kids all visited, the root's last
        return pages.items;
    }

    fn kids(doc: *Document, node: Dict) Error![]const Object {
        const k = try doc.deref(node.get("Kids") orelse return &.{});
        if (k != .array) return error.Malformed;
        assert(k.array.len <= std.math.maxInt(u32));
        return k.array;
    }

    fn page(doc: *Document, d: Dict, inherited: Inherited) Error!Page {
        const media = (try doc.box(inherited.media)) orelse letter;
        const crop = (try doc.box(inherited.crop)) orelse media;
        const resources = try doc.dict_of(inherited.resources) orelse Dict{};
        var rotate: u16 = 0;
        if (inherited.rotate) |r| {
            const v = try doc.deref(r);
            if (v == .integer) rotate = @intCast(@mod(@divTrunc(v.integer, 90), 4) * 90);
        }
        assert(rotate % 90 == 0);
        assert(rotate < 360);
        return .{
            .dict = d,
            .media = media,
            .crop = crop,
            .rotate = rotate,
            .resources = resources,
        };
    }

    fn box(doc: *Document, o: ?Object) Error!?Box {
        const v = try doc.deref(o orelse return null);
        if (v != .array or v.array.len != 4) return null;
        var n: [4]f32 = undefined;
        for (v.array, &n) |item, *out| {
            const x = (try doc.deref(item)).number() orelse return null;
            out.* = @floatCast(x);
        }
        const b: Box = .{
            .x0 = @min(n[0], n[2]),
            .y0 = @min(n[1], n[3]),
            .x1 = @max(n[0], n[2]),
            .y1 = @max(n[1], n[3]),
        };
        if (b.width() < 1 or b.height() < 1) return null; // Nothing to show: none given
        assert(b.x1 >= b.x0);
        assert(b.y1 >= b.y0);
        return b;
    }
};

/// An object as the document holds it: not read yet, being read, or read.
const Slot = union(enum) {
    unread,
    reading,
    read: Object,
};

/// A stream's data, its general filters undone; `undecoded` the picture codec still to
/// undo, with its parameters.
pub const Decoded = struct {
    bytes: []const u8,
    undecoded: ?filters.Filter,
    params: filters.Params,
};

/// The most filters one stream is run through.
const chain_max = 8;

const Chain = struct {
    filters: [chain_max]filters.Filter = undefined,
    params: [chain_max]filters.Params = undefined,
    count: u32 = 0,
};

/// An object stream's unpacked bytes and where its objects start in them.
const Unpacked = struct {
    bytes: []const u8,
    first: u32, // `/First`: the offset of its first object
    offsets: []const u32, // Each object's offset after `first`, by its index
};

/// Whether a stream is encrypted: all are but cross-reference streams and, when the
/// handler says so, the document's metadata (7.6.2).
fn encrypted_stream(d: Dict, encrypt_metadata: bool) bool {
    const t = (d.get("Type") orelse return true).as_name() orelse return true;
    if (std.mem.eql(u8, t, "XRef")) return false;
    if (std.mem.eql(u8, t, "Metadata")) return encrypt_metadata;
    return true;
}

/// Every string in `v`, nested ones too, undone with object `num` `gen`'s key: walked
/// with a stack of the arrays and dictionaries still to go through.
fn decrypt_strings(
    alloc: std.mem.Allocator,
    h: *const crypt.Handler,
    v: *Object,
    num: u32,
    gen: u16,
) Error!void {
    assert(num < xref.objects_max);
    var stack: [object.depth_max + 1]*Object = undefined;
    stack[0] = v;
    var depth: u32 = 1;
    // Each turn takes one value off; a value is put on once, so the turns are bounded
    // by the values an object can hold, which its bytes bound
    for (0..lexer.file_size_max) |_| {
        if (depth == 0) return;
        depth -= 1;
        const o = stack[depth];
        switch (o.*) {
            .string => |s| o.* = .{ .string = try h.decrypt(alloc, s, num, gen, true) },
            .array => |a| for (@constCast(a)) |*item| {
                if (!contains_string(item.*)) continue;
                if (depth == stack.len) return error.Malformed;
                stack[depth] = item;
                depth += 1;
            },
            .dict => |d| for (@constCast(d.entries)) |*e| {
                if (!contains_string(e.value)) continue;
                if (depth == stack.len) return error.Malformed;
                stack[depth] = &e.value;
                depth += 1;
            },
            .null, .boolean, .integer, .real, .name, .ref => {},
        }
        assert(depth <= stack.len);
    }
    return error.Malformed; // More values than bytes can't be
}

fn contains_string(o: Object) bool {
    return o == .string or o == .array or o == .dict;
}

/// What a page takes from its ancestors when it doesn't give its own (7.7.3.4).
const Inherited = struct {
    resources: ?Object = null,
    media: ?Object = null,
    crop: ?Object = null,
    rotate: ?Object = null,
};

/// A page tree node being walked: its kids, the next to visit, what it hands down.
const Node = struct {
    kids: []const Object,
    next: u32 = 0,
    inherited: Inherited,
};

/// `above` with what `node` gives itself put over it.
// Assertions: it copies over what the node gives, from the file; nothing of ours to check.
fn inherit(above: Inherited, node: Dict) Inherited {
    var out = above;
    if (node.get("Resources")) |r| out.resources = r;
    if (node.get("MediaBox")) |m| out.media = m;
    if (node.get("CropBox")) |c| out.crop = c;
    if (node.get("Rotate")) |r| out.rotate = r;
    return out;
}

/// A leaf of the page tree: `/Type /Page`, or (in a careless file) no `/Kids` at all.
fn is_page(d: Dict) bool {
    if (d.get("Type")) |t| {
        if (std.mem.eql(u8, t.as_name() orelse "", "Page")) return true;
        if (std.mem.eql(u8, t.as_name() orelse "", "Pages")) return false;
    }
    return d.get("Kids") == null;
}

/// Whether `data` starts as a PDF does, `%PDF-` within its first KB (7.5.2).
pub fn sniff(data: []const u8) bool {
    const head = data[0..@min(data.len, 1024)];
    return std.mem.indexOf(u8, head, "%PDF-") != null;
}

/// A small PDF with correct offsets, written for the tests: `bodies` are objects 1, 2,
/// ... in order, the catalog object 1.
pub fn test_pdf(alloc: std.mem.Allocator, bodies: []const []const u8) ![]u8 {
    assert(bodies.len > 0); // The catalog at least
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.4\n");
    const offsets = try alloc.alloc(usize, bodies.len); // usize: list lengths in a test
    for (bodies, offsets, 1..) |b, *o, n| {
        o.* = out.items.len;
        try out.print(alloc, "{d} 0 obj\n{s}\nendobj\n", .{ n, b });
    }
    const table_at = out.items.len;
    assert(table_at > offsets[offsets.len - 1]);
    try out.print(alloc, "xref\n0 {d}\n0000000000 65535 f \n", .{bodies.len + 1});
    for (offsets) |o| try out.print(alloc, "{d:0>10} 00000 n \n", .{o});
    try out.print(alloc, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{
        bodies.len + 1, table_at,
    });
    return out.items;
}

const three_pages = [_][]const u8{
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 3 /MediaBox [0 0 600 800] /Rotate 90 >>",
    "<< /Type /Page /Parent 2 0 R >>",
    "<< /Type /Pages /Parent 2 0 R /Kids [5 0 R 6 0 R] /Count 2 /Resources << /X 1 >> >>",
    "<< /Type /Page /Parent 4 0 R /CropBox [10 10 300 400] >>",
    "<< /Type /Page /Parent 4 0 R /Rotate -90 /MediaBox [0 0 100 200] >>",
};

test "pages come in order, each with what it inherits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_pdf(alloc, &three_pages);
    var doc = try Document.open(alloc, pdf, "");
    try std.testing.expectEqual(@as(usize, 3), doc.pages.len);
    try std.testing.expectEqual(@as(f32, 600), doc.pages[0].media.width());
    try std.testing.expectEqual(@as(u16, 90), doc.pages[0].rotate);
    try std.testing.expectEqual(@as(f32, 290), doc.pages[1].crop.width());
    try std.testing.expect(doc.pages[1].resources.get("X") != null);
    try std.testing.expectEqual(@as(u16, 270), doc.pages[2].rotate);
    try std.testing.expectEqual(@as(f32, 200), doc.pages[2].crop.height());
    try std.testing.expect((try doc.value(.{ .num = 99, .gen = 0 })) == .null);
}

test "a page tree of many nodes is read whole; one that loops back is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // A chain of nodes, each with one page and the next node: more turns than objects,
    // which once was the most the walk took, so a tree like this was refused
    const nodes = 40;
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.append(alloc, "<< /Type /Catalog /Pages 2 0 R >>");
    for (0..nodes) |i| {
        const node_num = 2 + 2 * i;
        const next = if (i + 1 < nodes)
            try std.fmt.allocPrint(alloc, " {d} 0 R", .{node_num + 2})
        else
            "";
        const node_format = "<< /Type /Pages /Kids [{d} 0 R{s}] >>";
        const node = try std.fmt.allocPrint(alloc, node_format, .{ node_num + 1, next });
        try bodies.append(alloc, node);
        try bodies.append(alloc, "<< /Type /Page >>");
    }
    const chain = try test_pdf(alloc, bodies.items);
    try std.testing.expectEqual(nodes, (try Document.open(alloc, chain, "")).pages.len);
    // The same tree, its last node's kids leading back to the first
    bodies.items[bodies.items.len - 2] = "<< /Type /Pages /Kids [3 0 R 2 0 R] >>";
    const looped = try test_pdf(alloc, bodies.items);
    try std.testing.expectError(error.Malformed, Document.open(alloc, looped, ""));
}

test "a file whose table is wrong is found by scanning, a damaged one refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_pdf(alloc, &three_pages);
    // `startxref` pointing past the table: the objects are found where they are
    const moved = try std.mem.replaceOwned(u8, alloc, pdf, "startxref\n", "startxref\n9");
    const doc = try Document.open(alloc, moved, "");
    try std.testing.expectEqual(@as(usize, 3), doc.pages.len);
    try std.testing.expectError(error.Malformed, Document.open(alloc, "not a pdf", ""));
    var prng = std.Random.DefaultPrng.init(0x706466);
    for (0..300) |_| {
        const copy = try alloc.dupe(u8, pdf);
        for (0..8) |_| copy[prng.random().uintLessThan(usize, copy.len)] = prng.random().int(u8);
        _ = Document.open(alloc, copy, "") catch continue;
    }
}

test "an object stream whose filter is inside it is refused, never read without end" {
    // Object 5 an object stream holding objects 6 and 1 (the catalog), its `/Filter`
    // object 6: reading 6 unpacks 5, which reads its filter, 6. Once, it recursed until
    // the stack ran out
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n");
    const packed_objects = "6 0 1 13 /FlateDecode << /Type /Catalog /Pages 2 0 R >>";
    const stream_at: u8 = @intCast(out.items.len);
    try out.print(alloc, "5 0 obj\n<< /Type /ObjStm /N 2 /First 9 /Filter 6 0 R /Length {d} >>" ++
        "\nstream\n{s}\nendstream\nendobj\n", .{ packed_objects.len, packed_objects });
    const table_at: u8 = @intCast(out.items.len);
    // Rows of /W [1 1 1]: a kind, then an offset or an object stream, then an index
    const rows = [_][3]u8{
        .{ 0, 0, 0 }, .{ 2, 5, 1 },         .{ 0, 0, 0 }, .{ 0, 0, 0 },
        .{ 0, 0, 0 }, .{ 1, stream_at, 0 }, .{ 2, 5, 0 }, .{ 1, table_at, 0 },
    };
    try out.print(alloc, "7 0 obj\n<< /Type /XRef /Size 8 /W [1 1 1] /Root 1 0 R /Length {d} >>" ++
        "\nstream\n", .{rows.len * 3});
    for (rows) |r| try out.appendSlice(alloc, &r);
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    try std.testing.expectError(error.Malformed, Document.open(alloc, out.items, ""));
}

test "an encrypted document opens with either password, or none when only the owner's is set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const files = .{
        @embedFile("testdata/rc4_40_owner.pdf"),  @embedFile("testdata/rc4_40_user.pdf"),
        @embedFile("testdata/rc4_128_owner.pdf"), @embedFile("testdata/rc4_128_user.pdf"),
        @embedFile("testdata/aes_128_owner.pdf"), @embedFile("testdata/aes_128_user.pdf"),
        @embedFile("testdata/aes_256_owner.pdf"), @embedFile("testdata/aes_256_user.pdf"),
        @embedFile("testdata/plain.pdf"),
    };
    inline for (files, 0..) |pdf, i| {
        const user_locked = i % 2 == 1 and i < 8;
        if (user_locked) {
            try std.testing.expectError(error.NeedsPassword, Document.open(alloc, pdf, ""));
            try std.testing.expectError(error.NeedsPassword, Document.open(alloc, pdf, "wrong"));
            try expect_readable(alloc, pdf, "user");
        } else try expect_readable(alloc, pdf, "");
        if (i < 8) try expect_readable(alloc, pdf, "owner");
    }
}

/// The test file's title and its page's text read back as they were written.
fn expect_readable(alloc: std.mem.Allocator, pdf: []const u8, password: []const u8) !void {
    assert(pdf.len > 0);
    assert(password.len <= 32); // The tests' passwords, short
    var doc = try Document.open(alloc, pdf, password);
    try std.testing.expectEqual(1, doc.pages.len);
    const info = (try doc.dict_of(doc.table.trailer.get("Info"))).?;
    try std.testing.expectEqualStrings("Secret Title", (try doc.deref(info.get("Title").?)).string);
    const contents = doc.pages[0].dict.get("Contents").?;
    const s = (try doc.stream(contents.ref)).?;
    const text = (try doc.decoded(s, 1 << 20)).bytes;
    try std.testing.expect(std.mem.indexOf(u8, text, "(Hello noface) Tj") != null);
}
