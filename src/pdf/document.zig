//! An open PDF: its objects found through its cross-reference table (xref.zig), read
//! when first asked for and kept, and its pages in order (7.7.3), each with what it
//! inherits from the page tree: resources, media and crop boxes, rotation. The file is
//! the caller's (mapped, as a book is); what's read from it lives in `alloc`, the open
//! book's region, until the book closes. What one page needs (its streams unpacked) is
//! read into the memory its caller hands each call, never kept here.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const filters = @import("filters.zig");
const xref = @import("xref.zig");
const crypt = @import("crypt.zig");
const matrix = @import("matrix.zig");
const Matrix = matrix.Matrix;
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
/// How far into a file `%PDF-` may be: its first kilobyte, as readers allow junk
/// before it (annex H).
const sniff_bytes = 1024;
/// The fewest bytes an object stream's number and offset pair takes: `0 0 `.
const object_stream_pair_min = 4;

/// A rectangle in the page's own units (1/72 inch): its lower left corner, then its
/// upper right. Finite, its corners in order with room between, as `Document` reads a
/// page's and the reader's crop cuts one (`checked`), so whoever reads it needn't sort
/// its corners or look for a NaN.
pub const Box = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    /// `box`, its invariants asserted: what any box made from numbers must pass.
    pub fn checked(box: Box) Box {
        assert(box.x0 < box.x1);
        assert(box.y0 < box.y1);
        assert(std.math.isFinite(box.x1 - box.x0));
        assert(std.math.isFinite(box.y1 - box.y0));
        return box;
    }

    pub fn width(box: Box) f32 {
        assert(box.x0 < box.x1);
        return box.x1 - box.x0;
    }

    pub fn height(box: Box) f32 {
        assert(box.y0 < box.y1);
        return box.y1 - box.y0;
    }
};

/// US Letter, the box a page without any is given, as other readers do.
const letter: Box = .{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 };

/// How a page is turned to be shown, clockwise (`/Rotate`, 7.7.3.3).
pub const Rotation = enum(u16) {
    none = 0,
    quarter = 90,
    half = 180,
    three_quarters = 270,

    /// `/Rotate`'s degrees as a rotation: a multiple of 90, any other read down to one.
    pub fn of_degrees(degrees: i64) Rotation {
        const quarters = @mod(@divTrunc(degrees, 90), 4);
        assert(quarters >= 0);
        assert(quarters < 4);
        return @fromBackingInt(@as(u16, @intCast(quarters * 90)));
    }

    /// Whether it turns the page onto its side, its width shown as its height.
    pub fn sideways(rotation: Rotation) bool {
        return switch (rotation) {
            .none, .half => false,
            .quarter, .three_quarters => true,
        };
    }

    /// The matrix taking a box `placement.width` by `placement.height` in the page's
    /// units, from its lower left corner, y up, to where the page shows it turned, from
    /// its top left, y down: `placement.scale` to a unit, moved by `placement.x` and
    /// `placement.y`. The one place a page's points are turned, for its drawing and its
    /// text's ink alike.
    pub fn shown(rotation: Rotation, placement: Shown) Matrix {
        assert(placement.width > 0);
        assert(placement.height > 0);
        const scale = placement.scale;
        return switch (rotation) {
            .none => .{
                .a = scale,
                .b = 0,
                .c = 0,
                .d = -scale,
                .e = placement.x,
                .f = placement.y + scale * placement.height,
            },
            .quarter => .{
                .a = 0,
                .b = scale,
                .c = scale,
                .d = 0,
                .e = placement.x,
                .f = placement.y,
            },
            .half => .{
                .a = -scale,
                .b = 0,
                .c = 0,
                .d = scale,
                .e = placement.x + scale * placement.width,
                .f = placement.y,
            },
            .three_quarters => .{
                .a = 0,
                .b = -scale,
                .c = -scale,
                .d = 0,
                .e = placement.x + scale * placement.height,
                .f = placement.y + scale * placement.width,
            },
        };
    }

    /// What `shown` turns: a box's size, the scale and the move after.
    pub const Shown = struct { scale: f32, width: f32, height: f32, x: f32 = 0, y: f32 = 0 };
};

pub const Page = struct {
    dict: Dict,
    media: Box,
    crop: Box, // What's shown: the media box when the page gives none
    rotate: Rotation,
    resources: Dict,

    /// Its width and height in its own units as it's shown, turned as `rotate` asks.
    pub fn shown_size(page: Page) [2]f32 {
        const width = page.crop.width();
        const height = page.crop.height();
        assert(width > 0);
        assert(height > 0);
        return if (page.rotate.sideways()) .{ height, width } else .{ width, height };
    }
};

pub const Document = struct {
    /// What lasts while the document is open: its table, the objects read, object
    /// streams unpacked. The open book's memory.
    alloc: std.mem.Allocator,
    data: []const u8,
    table: xref.Table,
    /// Each object read, by its place in the table: kept only for those read, so a table
    /// of millions of entries costs nothing until they are. Marked while it's being read,
    /// so an object its own reading needs (a stream whose `/Filter` is inside it) is
    /// refused; one that can't be read is kept as failed, not read again.
    objects: std.AutoHashMapUnmanaged(u32, Slot) = .empty,
    /// Each object stream's unpacked bytes, by its number, once one of its objects is
    /// read; or why it couldn't be, so a broken one isn't unpacked again for each.
    unpacked: std.AutoHashMapUnmanaged(u32, Unpack) = .empty,
    /// The objects being read inside one another's reading: an object stream's filter
    /// in another's, and so on, held to `nesting_max`.
    nesting: u32 = 0,
    /// The readings `nesting_max` has refused, counted: an object whose reading failed
    /// while one was refused failed for how deep it was read, not for what it holds, so
    /// its failure isn't kept, and it's read again when asked from nearer the top.
    nesting_refused: u64 = 0,
    /// Each stream whose filters couldn't undo it, by its object's number, and how:
    /// not decoded again while the document's open, unless allowed more than it was
    /// when it was too large, as within that it fails the same way. So pages sharing one
    /// damaged stream, or one unpacking past what a page may hold, decode it once, not
    /// once a page. One that failed for want of memory, or for how deep its filter was
    /// read, is tried again: neither is the stream's.
    undecodable: std.AutoHashMapUnmanaged(u32, Undecodable) = .empty,
    /// The bytes every stream's filters and decryption made, those that failed too:
    /// the work decoding took, which a book's open counts toward its bound (format.zig).
    bytes_decoded: u64 = 0,
    pages: []const Page = &.{},
    /// What every Flate stream is inflated through, the table's own first: made once in
    /// `alloc` and kept, as one made for each stream in `work` would be stranded there.
    window: *filters.Window,
    /// An encrypted document's handler, and its `/Encrypt` dictionary's object, whose
    /// own strings are kept as they are.
    crypt: ?crypt.Handler = null,
    encrypt_number: ?u32 = null,

    /// Opens the PDF in `data`: its table read, an encrypted one opened with `password`
    /// (`NeedsPassword` when that opens neither of its locks), and its pages listed.
    pub fn open(
        alloc: std.mem.Allocator,
        data: []const u8,
        password: []const u8,
    ) OpenError!Document {
        var doc = try open_objects(alloc, data, password);
        assert(doc.pages.len == 0);
        doc.pages = try doc.list_pages();
        assert(doc.pages.len > 0);
        return doc;
    }

    /// `open` but for its pages, which aren't listed: its objects alone, as what the
    /// document says of itself needs.
    pub fn open_objects(
        alloc: std.mem.Allocator,
        data: []const u8,
        password: []const u8,
    ) OpenError!Document {
        if (data.len > lexer.file_size_max) return error.Malformed;
        if (!sniff(data)) return error.Malformed;
        const window = try alloc.create(filters.Window);
        const table = try xref.read(alloc, data, window);
        assert(table.trailer.get("Root") != null); // As xref reads a table only with one
        var doc: Document = .{
            .alloc = alloc,
            .data = data,
            .table = table,
            .window = window,
        };
        if (table.trailer.get("Encrypt")) |encrypt| try doc.unlock(encrypt, password);
        assert(doc.nesting == 0);
        return doc;
    }

    /// The handler for the `/Encrypt` entry `encrypt`, read before any string is undone.
    /// What unlocking reads (the dictionary, its crypt filters, the file's `/ID`) is
    /// read through references, and one that can't be read refuses the file: taken as
    /// none, it would make a key no password opens, and ask for one forever.
    fn unlock(doc: *Document, encrypt: Object, password: []const u8) OpenError!void {
        assert(doc.crypt == null);
        if (encrypt == .ref) doc.encrypt_number = encrypt.ref.num;
        const given = try doc.resolved(encrypt);
        if (given != .dict) return error.Malformed;
        const dict = try doc.encrypt_resolved(given.dict);
        const id = try doc.first_id();
        doc.crypt = try crypt.Handler.of(dict, id, password);
        assert(doc.crypt != null);
    }

    /// The `/Encrypt` dictionary `encrypt` as unlocking reads it: its entries, its crypt
    /// filters (`/CF`) and theirs (7.6.5), each read through references.
    fn encrypt_resolved(doc: *Document, encrypt: Dict) Error!Dict {
        assert(doc.crypt == null); // Read before any string is undone
        const entries = try doc.entries_resolved(encrypt);
        for (entries) |*entry| {
            if (!std.mem.eql(u8, entry.key, "CF")) continue;
            if (entry.value != .dict) continue; // Not crypt filters: as crypt.zig reads it
            const named = try doc.entries_resolved(entry.value.dict);
            for (named) |*filter| {
                if (filter.value != .dict) continue;
                const own = try doc.entries_resolved(filter.value.dict);
                filter.value = .{ .dict = .{ .entries = own } };
            }
            entry.value = .{ .dict = .{ .entries = named } };
        }
        assert(entries.len == encrypt.entries.len);
        return .{ .entries = entries };
    }

    /// `dict`'s entries, each value read through references, made in the document's
    /// memory: `resolved`'s failure for one that can't be read.
    fn entries_resolved(doc: *Document, dict: Dict) Error![]object.Entry {
        assert(doc.crypt == null); // Unlocking's alone
        assert(doc.nesting == 0); // Read from the top, as unlocking reads
        const entries = try doc.alloc.alloc(object.Entry, dict.entries.len);
        for (entries, dict.entries) |*entry, given| {
            entry.* = .{ .key = given.key, .value = try doc.resolved(given.value) };
        }
        assert(entries.len == dict.entries.len);
        return entries;
    }

    /// The first string of the trailer's `/ID` (14.4), read through references: the
    /// empty string for a file without one, as a key is then made without it.
    fn first_id(doc: *Document) Error![]const u8 {
        assert(doc.crypt == null); // Unlocking's alone, before any string is undone
        assert(doc.nesting == 0);
        const given = doc.table.trailer.get("ID") orelse return "";
        const ids = try doc.resolved(given);
        if (ids != .array) return "";
        if (ids.array.len == 0) return "";
        const first = try doc.resolved(ids.array[0]);
        return if (first == .string) first.string else "";
    }

    /// `given` itself, or what it refers to: a reference to nothing is null, and so is one
    /// to an object that can't be read (7.3.10), as other readers take it, so a part of
    /// a page that names one is read as naming nothing, the rest of the page read. Only
    /// memory running out, which isn't the object's, goes up.
    pub fn deref(doc: *Document, given: Object) error{OutOfMemory}!Object {
        return doc.resolved(given) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Malformed, error.Unsupported, error.TooLarge => .null,
        };
    }

    /// Object `ref`'s value, read once, as `deref` reads a reference: null for one the
    /// table doesn't have in use (`locate`), or one that can't be read.
    pub fn value(doc: *Document, ref: Ref) error{OutOfMemory}!Object {
        return doc.deref(.{ .ref = ref });
    }

    /// The dictionary `given` is or refers to; null for anything else.
    pub fn dict_of(doc: *Document, given: ?Object) error{OutOfMemory}!?Dict {
        const found = try doc.deref(given orelse return null);
        return if (found == .dict) found.dict else null;
    }

    /// `given` itself, or what it refers to, as `deref` but for an object that can't be
    /// read, which fails with why: for the document's own reading of a stream's filters,
    /// where a filter that can't be read is a stream that can't be undone, not one with
    /// no filter.
    fn resolved(doc: *Document, given: Object) Error!Object {
        assert(doc.nesting <= nesting_max);
        var current = given;
        for (0..ref_chain_max) |_| {
            if (current != .ref) return current;
            current = try doc.value_kept(current.ref);
        }
        assert(current == .ref); // Still a reference after the longest chain followed
        return .null; // A chain of references this long refers to nothing worth reading
    }

    /// Where object `ref` is in the table: null for one not in use, or for a reference
    /// to a generation older than the one in use, which was deleted (7.3.10). A newer
    /// one than the table gives is to the one in use, as pdf.js reads it: a careless
    /// update writes an object back under the generation before.
    fn locate(doc: *const Document, ref: Ref) ?u32 {
        const index = doc.table.find(ref.num) orelse return null;
        if (doc.table.entries[index].gen() > ref.gen) return null;
        assert(index < doc.table.entries.len);
        return index;
    }

    /// Object `ref`'s value, read once: `.null` for one the table doesn't have in use
    /// (`locate`). `Malformed` for one whose reading comes back to it, as it can't be
    /// read first, or one read inside more objects' reading than `nesting_max`; what an
    /// object that can't be read fails with is kept, and it isn't read again, unless
    /// the failure was memory's or the nesting's, neither of them the object's.
    fn value_kept(doc: *Document, ref: Ref) Error!Object {
        assert(doc.nesting <= nesting_max);
        const index = doc.locate(ref) orelse return .null;
        if (doc.objects.get(index)) |slot| switch (slot) {
            .read => |read| return read,
            .reading => return error.Malformed,
            .failed => |err| return err,
        };
        if (doc.nesting == nesting_max) {
            doc.nesting_refused += 1;
            return error.Malformed;
        }
        try doc.objects.putNoClobber(doc.alloc, index, .reading);
        doc.nesting += 1;
        defer doc.nesting -= 1;
        const refused_before = doc.nesting_refused;
        const read = doc.read_object(index, ref) catch |err| {
            const own = doc.nesting_refused == refused_before;
            switch (err) {
                error.Malformed, error.Unsupported, error.TooLarge => |failure| if (own) {
                    doc.objects.getPtr(index).?.* = .{ .failed = failure };
                    return failure;
                },
                error.OutOfMemory => {},
            }
            // Read again when asked, as it may then fit, or be read from nearer the top
            const removed = doc.objects.remove(index);
            assert(removed);
            return err;
        };
        const slot = doc.objects.getPtr(index).?;
        assert(slot.* == .reading); // Nothing else read this object meanwhile
        slot.* = .{ .read = read };
        return read;
    }

    /// The object at place `index` in the table, `ref` as asked for.
    fn read_object(doc: *Document, index: u32, ref: Ref) Error!Object {
        assert(index < doc.table.entries.len);
        assert(doc.nesting > 0); // As `value` counts it
        return switch (doc.table.entries[index]) {
            .at => |at| try doc.read_at(at.offset, .{ .num = ref.num, .gen = at.gen }),
            .in_stream => |place| try doc.in_stream(place.stream, place.index),
        };
    }

    /// Object `ref`, at `offset`, as the table gives it, its strings undone when the
    /// document is encrypted (but the `/Encrypt` dictionary's own, which never are). Its
    /// head may name another object only where the file has no other (xref.zig
    /// `repaired`): read as the table's, the head taken as damaged. An offset past the
    /// file, which a table may give, holds nothing: `indirect_at` refuses it.
    fn read_at(doc: *Document, offset: u32, ref: Ref) Error!Object {
        assert(doc.nesting > 0); // Read for `value` alone
        const found = try xref.indirect_at(doc.alloc, doc.data, offset);
        var read = found.value;
        if (doc.crypt) |*handler| {
            if (doc.encrypt_number != ref.num) {
                try decrypt_strings(doc.alloc, handler, &read, ref.num, ref.gen);
            }
        }
        assert(found.value == .dict or found.stream == null);
        return read;
    }

    /// Object `ref`'s stream, when it is one, as the file holds it, read into `alloc`:
    /// a page's memory, as what a page reads isn't kept. Null for none (`locate`), or
    /// for one that can't be read, as `deref` reads it.
    pub fn stream(
        doc: *Document,
        alloc: std.mem.Allocator,
        ref: Ref,
    ) error{OutOfMemory}!?xref.Stream {
        assert(doc.data.len <= lexer.file_size_max);
        const index = doc.locate(ref) orelse return null;
        const at = switch (doc.table.entries[index]) {
            .at => |at| at,
            .in_stream => return null, // Streams are never in object streams
        };
        const found = xref.indirect_at(alloc, doc.data, at.offset) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed, error.Unsupported, error.TooLarge => return null, // 7.3.10
        };
        assert(found.stream == null or found.value == .dict);
        // Its key the table's number and generation, as read_at takes them
        var found_stream = found.stream orelse return null;
        found_stream.num = ref.num;
        found_stream.gen = at.gen;
        return found_stream;
    }

    /// The stream's data with its filters undone into `alloc`, up to `size_max` bytes;
    /// a picture codec's bytes are left for the picture decoders, as `undecoded` says.
    /// One that failed before fails again at once, as `undecodable` keeps it.
    pub fn decoded(
        doc: *Document,
        alloc: std.mem.Allocator,
        given: xref.Stream,
        size_max: u32,
    ) Error!Decoded {
        assert(size_max > 0);
        assert(doc.data.len <= lexer.file_size_max);
        if (doc.undecodable.get(given.num)) |failed| {
            if (size_max <= failed.size_max) return failed.failure;
        }
        const refused_before = doc.nesting_refused;
        return doc.decoded_once(alloc, given, size_max) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory, // Memory's, not the stream's
            error.Malformed, error.Unsupported, error.TooLarge => |failure| {
                // Failed for how deep its filter was read: read again from nearer the top
                if (doc.nesting_refused > refused_before) return failure;
                // Too large within `size_max`; any other way, whatever it's allowed
                const failed_within = if (failure == error.TooLarge)
                    size_max
                else
                    std.math.maxInt(u32);
                try doc.undecodable.put(doc.alloc, given.num, .{
                    .failure = failure,
                    .size_max = failed_within,
                });
                return failure;
            },
        };
    }

    /// `decoded`, the stream decoded: decrypted, then through its filters.
    fn decoded_once(
        doc: *Document,
        alloc: std.mem.Allocator,
        given: xref.Stream,
        size_max: u32,
    ) Error!Decoded {
        assert(size_max > 0);
        const chain = try doc.filter_chain(given.dict, .stream);
        var bytes: []const u8 = given.data;
        if (doc.crypt) |*handler| {
            if (encrypted_stream(given.dict, handler.encrypt_metadata)) {
                const method = try handler.stream_method(chain.crypt_filter);
                bytes = try handler.decrypt(alloc, bytes, given.num, given.gen, method);
                doc.bytes_decoded += bytes.len;
            }
        }
        assert(chain.count <= chain_max);
        return doc.unfiltered_by(alloc, chain, bytes, size_max);
    }

    /// An inline picture's bytes, in a content stream, with the filters its dictionary
    /// `dict` names undone into `alloc`, as `decoded` does after decrypting: by their
    /// full names or the abbreviations an inline picture's own keys may take (8.9.7).
    pub fn unfiltered(
        doc: *Document,
        alloc: std.mem.Allocator,
        dict: Dict,
        data: []const u8,
        size_max: u32,
    ) Error!Decoded {
        assert(size_max > 0);
        assert(data.len <= lexer.file_size_max);
        const chain = try doc.filter_chain(dict, .inline_image);
        return doc.unfiltered_by(alloc, chain, data, size_max);
    }

    /// `data` through each of `chain`'s filters in turn, up to a picture codec's, which
    /// is left undone.
    fn unfiltered_by(
        doc: *Document,
        alloc: std.mem.Allocator,
        chain: Chain,
        data: []const u8,
        size_max: u32,
    ) Error!Decoded {
        assert(size_max > 0);
        assert(chain.count <= chain_max);
        var bytes: []const u8 = data;
        for (chain.filters[0..chain.count], 0..) |filter, i| {
            if (filter.codec()) |codec| {
                return .{ .bytes = bytes, .undecoded = codec, .params = chain.params[i] };
            }
            const params = chain.params[i];
            const made = &doc.bytes_decoded;
            bytes = try filters.decode(alloc, bytes, filter, params, size_max, doc.window, made);
        }
        assert(bytes.len <= @max(size_max, data.len));
        return .{ .bytes = bytes, .undecoded = null, .params = .{} };
    }

    /// The `/Filter` a stream's dictionary `dict` gives, one name or an array, each with its
    /// `/DecodeParms`; and the crypt filter a `/Crypt` one names (`/Identity` when it
    /// names none), which the document's handler undoes, never a filter of the chain.
    /// An inline picture's own keys may be abbreviated (`/F`, `/DP`); a stream's `/F` is
    /// another thing, a file the stream's data is kept in (7.3.8.2).
    fn filter_chain(doc: *Document, dict: Dict, keys: Keys) Error!Chain {
        var chain: Chain = .{};
        const filter_given = switch (keys) {
            .stream => dict.get("Filter"),
            .inline_image => dict.get("Filter") orelse dict.get("F"),
        };
        const params_given = switch (keys) {
            .stream => dict.get("DecodeParms"),
            .inline_image => dict.get("DecodeParms") orelse dict.get("DP"),
        };
        const filter_object = try doc.resolved(filter_given orelse return chain);
        const params_object = try doc.resolved(params_given orelse .null);
        const names: []const Object = switch (filter_object) {
            .name => &.{filter_object},
            .array => |array| array,
            .null, .boolean, .integer, .real, .string, .dict, .ref => return error.Malformed,
        };
        if (names.len > chain_max) return error.Unsupported;
        for (names, 0..) |named, i| {
            const name = (try doc.resolved(named)).as_name() orelse return error.Malformed;
            const one: ?Object = switch (params_object) {
                .array => |array| if (i < array.len) try doc.resolved(array[i]) else null,
                .dict => params_object,
                .null, .boolean, .integer, .real, .name, .string, .ref => null,
            };
            if (std.mem.eql(u8, name, "Crypt")) {
                chain.crypt_filter = crypt_filter_of(one);
                continue;
            }
            const filter = filters.Filter.of_name(name) orelse return error.Unsupported;
            chain.filters[chain.count] = filter;
            chain.params[chain.count] = filters.Params.of(one);
            chain.count += 1;
        }
        assert(chain.count <= names.len);
        assert(chain.count <= chain_max);
        return chain;
    }

    /// Object `index` of object stream `num` (7.5.7), unpacking the stream once.
    fn in_stream(doc: *Document, num: u32, index: u32) Error!Object {
        const unpacked = try doc.unpack(num);
        assert(unpacked.first <= unpacked.bytes.len); // As unpack checks
        if (index >= unpacked.offsets.len) return .null;
        const at = @as(u64, unpacked.first) + unpacked.offsets[index];
        if (at >= unpacked.bytes.len) return error.Malformed;
        var tokens = Lexer.init(unpacked.bytes, @intCast(at));
        const read = try object.parse(doc.alloc, &tokens);
        assert(tokens.at <= unpacked.bytes.len);
        return read;
    }

    /// Object stream `num` unpacked, once: what it fails with kept as well, so a broken
    /// one isn't unpacked again for each of its objects. Unless the failure was memory's
    /// or the nesting's (`nesting_refused`), neither of them the stream's: then it's
    /// unpacked again when asked, as it may then fit, or be read from nearer the top.
    fn unpack(doc: *Document, num: u32) Error!Unpacked {
        assert(num < xref.objects_max); // As the table takes its entries (xref.zig)
        if (doc.unpacked.get(num)) |held| switch (held) {
            .unpacked => |found| return found,
            .failed => |err| return err,
        };
        const refused_before = doc.nesting_refused;
        const unpacked = doc.unpack_stream(num) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.Malformed, error.Unsupported, error.TooLarge => |failure| {
                if (doc.nesting_refused != refused_before) return failure;
                try doc.unpacked.put(doc.alloc, num, .{ .failed = failure });
                return failure;
            },
        };
        try doc.unpacked.put(doc.alloc, num, .{ .unpacked = unpacked });
        assert(unpacked.first <= unpacked.bytes.len);
        return unpacked;
    }

    /// Object stream `num` read and its objects' offsets found.
    fn unpack_stream(doc: *Document, num: u32) Error!Unpacked {
        // The object stream at its own generation, as the table gives it
        const index = doc.table.find(num) orelse return error.Malformed;
        const ref: Ref = .{ .num = num, .gen = doc.table.entries[index].gen() };
        assert(doc.locate(ref) == index);
        // Kept while the document is open, as its objects are read from it again
        const kept = doc.alloc;
        const found = try doc.stream(kept, ref) orelse return error.Malformed;
        const bytes = (try doc.decoded(kept, found, object_stream_max)).bytes;
        assert(bytes.len <= object_stream_max);
        const count_given = found.dict.get("N") orelse return error.Malformed;
        const first = found.dict.get("First") orelse return error.Malformed;
        // Each object's number and offset take two digits and two spaces at least, so a
        // count the bytes can't hold is refused before room is made for it
        const count_max = bytes.len / object_stream_pair_min;
        const count = count_given.int_in(u32, .{ .min = 0, .max = @intCast(count_max) }) orelse
            return error.Malformed;
        const within: lexer.Bounds = .{ .min = 0, .max = @intCast(bytes.len) };
        const first_at = first.int_in(u32, within) orelse return error.Malformed;
        const offsets = try doc.alloc.alloc(u32, count);
        var tokens = Lexer.init(bytes, 0);
        for (offsets) |*offset| {
            _ = try tokens.next() orelse return error.Malformed; // The object's number
            const offset_given = try tokens.next() orelse return error.Malformed;
            offset.* = offset_given.int_in(u32, within) orelse return error.Malformed;
        }
        assert(offsets.len == count);
        return .{ .bytes = bytes, .first = first_at, .offsets = offsets };
    }

    /// The pages in order: the page tree walked depth first with an explicit stack, each
    /// page given what it inherits. Each object the walk enters by reference is marked
    /// (`Entered`): a node or a node's array of kids met again (a tree whose kids lead
    /// back up it, or that share them) is refused, as no page list ends or is meant by
    /// it, and a page met again is listed once. So a few objects can't list a page for
    /// each way through them, and the turns are as many as the kids the file's arrays
    /// list, its own bytes.
    fn list_pages(doc: *Document) Error![]const Page {
        const root_ref = doc.table.trailer.get("Root");
        const catalog = try doc.dict_of(root_ref) orelse return error.Malformed;
        const root_object = catalog.get("Pages") orelse return error.Malformed;
        const root = try doc.dict_of(root_object) orelse return error.Malformed;
        var entered: Entered = try .init(doc);
        const root_new = entered.enter(root_object);
        assert(root_new); // Nothing else entered yet
        var pages: std.ArrayList(Page) = .empty;
        var stack: [tree_depth_max]Node = undefined;
        stack[0] = .{ .kids = try doc.kids(root, &entered), .inherited = inherit(.{}, root) };
        var depth: u32 = 1;
        // Each turn visits a kid or leaves a node: at most the kids the tree's arrays
        // hold and its nodes, each array and node entered once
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
                if (!entered.enter(kid_object)) continue; // Listed once
                try pages.append(doc.alloc, try doc.page(kid, inherited));
            } else {
                if (depth == tree_depth_max) return error.Malformed;
                if (!entered.enter(kid_object)) return error.Malformed;
                stack[depth] = .{ .kids = try doc.kids(kid, &entered), .inherited = inherited };
                depth += 1;
            }
        } else return error.Malformed;
        if (pages.items.len == 0) return error.Malformed; // A document with no page
        assert(depth == 0); // Each node's kids all visited, the root's last
        return pages.items;
    }

    /// A page tree node's `/Kids`: none for a node without, `Malformed` for one that
    /// isn't an array, or for an array another node's kids were read from.
    fn kids(doc: *Document, node: Dict, entered: *Entered) Error![]const Object {
        const given = node.get("Kids") orelse return &.{};
        const found = try doc.deref(given);
        if (found != .array) return error.Malformed;
        if (!entered.enter(given)) return error.Malformed;
        return found.array;
    }

    fn page(doc: *Document, dict: Dict, inherited: Inherited) Error!Page {
        const media = (try doc.box(inherited.media)) orelse letter;
        const crop = (try doc.box(inherited.crop)) orelse media;
        const resources = try doc.dict_of(inherited.resources) orelse Dict{};
        var rotate: Rotation = .none;
        if (inherited.rotate) |given| {
            const found = try doc.deref(given);
            if (found == .integer) rotate = .of_degrees(found.integer);
        }
        assert(media.width() >= 1);
        assert(crop.width() > 0);
        return .{
            .dict = dict,
            .media = media,
            .crop = crop,
            .rotate = rotate,
            .resources = resources,
        };
    }

    /// The box `given` gives, its corners in order; null for none, for one past what 32 bits
    /// hold (taken as none given), or for one less than a unit across or down (nothing
    /// to show).
    fn box(doc: *Document, given: ?Object) Error!?Box {
        assert(doc.nesting == 0); // Read as the pages are listed, nothing else being read
        assert(doc.pages.len == 0); // Listing them
        const found = try doc.deref(given orelse return null);
        if (found != .array or found.array.len != 4) return null;
        var numbers: [4]f32 = undefined;
        for (found.array, &numbers) |item, *out| {
            const number = (try doc.deref(item)).number() orelse return null;
            out.* = @floatCast(number);
            if (!std.math.isFinite(out.*)) return null;
        }
        const x0 = @min(numbers[0], numbers[2]);
        const y0 = @min(numbers[1], numbers[3]);
        const x1 = @max(numbers[0], numbers[2]);
        const y1 = @max(numbers[1], numbers[3]);
        // Its sides finite and a unit at least, NaN failing too
        if (!(x1 - x0 >= 1 and x1 - x0 <= std.math.floatMax(f32))) return null;
        if (!(y1 - y0 >= 1 and y1 - y0 <= std.math.floatMax(f32))) return null;
        return Box.checked(.{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 });
    }
};

/// Why an object or an object stream couldn't be read: the file's fault, kept.
const Failure = error{ Malformed, Unsupported, TooLarge };

/// An object as the document holds it once asked for: being read, read, or failed.
const Slot = union(enum) {
    reading,
    read: Object,
    failed: Failure,
};

/// An object stream as the document holds it once asked for.
const Unpack = union(enum) {
    unpacked: Unpacked,
    failed: Failure,
};

/// Whose keys a dictionary naming filters has: a stream's, or an inline picture's,
/// which may abbreviate them (8.9.7).
const Keys = enum { stream, inline_image };

/// Objects read inside one another's reading this deep at most: an object stream whose
/// filter is in another, whose filter is in another, and so on. No real file nests
/// more than a couple; past this, the reading fails, never the stack.
const nesting_max = 16;

/// A stream's data, its general filters undone; `undecoded` the picture codec still to
/// undo, with its parameters.
pub const Decoded = struct {
    bytes: []const u8,
    undecoded: ?filters.Codec,
    params: filters.Params,
};

/// The most filters one stream is run through.
const chain_max = 8;

const Chain = struct {
    filters: [chain_max]filters.Filter = undefined,
    params: [chain_max]filters.Params = undefined,
    count: u32 = 0,
    /// The crypt filter a `/Crypt` filter names: the stream's own encryption.
    crypt_filter: ?[]const u8 = null,
};

/// The crypt filter a `/Crypt` filter's parameters name, `/Identity` when they name
/// none (7.4.10).
fn crypt_filter_of(params: ?Object) []const u8 {
    const given = params orelse return "Identity";
    if (given != .dict) return "Identity";
    const name = given.dict.get("Name") orelse return "Identity";
    return name.as_name() orelse "Identity";
}

/// How a stream's filters couldn't undo it (`Document.undecodable`), and the most it
/// was allowed to unpack to: past which, when it was too large, it may yet be undone.
const Undecodable = struct {
    failure: error{ Malformed, Unsupported, TooLarge },
    size_max: u32,
};

/// An object stream's unpacked bytes and where its objects start in them.
const Unpacked = struct {
    bytes: []const u8,
    first: u32, // `/First`: the offset of its first object
    offsets: []const u32, // Each object's offset after `first`, by its index
};

/// Whether a stream is encrypted: all are but cross-reference streams and, when the
/// handler says so, the document's metadata (7.6.2).
fn encrypted_stream(dict: Dict, encrypt_metadata: bool) bool {
    const kind = (dict.get("Type") orelse return true).as_name() orelse return true;
    if (std.mem.eql(u8, kind, "XRef")) return false;
    if (std.mem.eql(u8, kind, "Metadata")) return encrypt_metadata;
    return true;
}

/// Every string in `value`, nested ones too, undone with object `number` `generation`'s key: walked
/// with a stack of the arrays and dictionaries still to go through.
fn decrypt_strings(
    alloc: std.mem.Allocator,
    handler: *const crypt.Handler,
    value: *Object,
    number: u32,
    generation: u16,
) Error!void {
    assert(number < xref.objects_max);
    var stack: [object.depth_max + 1]*Object = undefined;
    stack[0] = value;
    var depth: u32 = 1;
    // Each turn takes one value off; a value is put on once, so the turns are bounded
    // by the values an object can hold, which its bytes bound
    for (0..lexer.file_size_max) |_| {
        if (depth == 0) return;
        depth -= 1;
        const current = stack[depth];
        switch (current.*) {
            .string => |string| current.* = .{
                .string = try handler.decrypt(
                    alloc,
                    string,
                    number,
                    generation,
                    handler.strings,
                ),
            },
            .array => |array| for (@constCast(array)) |*item| {
                if (!contains_string(item.*)) continue;
                if (depth == stack.len) return error.Malformed;
                stack[depth] = item;
                depth += 1;
            },
            .dict => |dict| for (@constCast(dict.entries)) |*entry| {
                if (!contains_string(entry.value)) continue;
                if (depth == stack.len) return error.Malformed;
                stack[depth] = &entry.value;
                depth += 1;
            },
            .null, .boolean, .integer, .real, .name, .ref => {},
        }
        assert(depth <= stack.len);
    }
    return error.Malformed; // More values than bytes can't be
}

fn contains_string(value: Object) bool {
    return value == .string or value == .array or value == .dict;
}

/// What a page takes from its ancestors when it doesn't give its own (7.7.3.4).
const Inherited = struct {
    resources: ?Object = null,
    media: ?Object = null,
    crop: ?Object = null,
    rotate: ?Object = null,
};

/// The objects a walk of the page tree has entered, by their places in the table.
const Entered = struct {
    doc: *const Document,
    set: std.DynamicBitSetUnmanaged,

    fn init(doc: *const Document) error{OutOfMemory}!Entered {
        const count = doc.table.entries.len;
        return .{ .doc = doc, .set = try .initEmpty(doc.alloc, count) };
    }

    /// Whether `reached`, given as the tree gives it, is met for the first time, marking
    /// it. Only a reference can be met again: one given in place is read in one place.
    fn enter(entered: *Entered, reached: Object) bool {
        assert(entered.set.bit_length == entered.doc.table.entries.len);
        if (reached != .ref) return true;
        // A reference the table hasn't is to nothing, which no walk enters
        const index = entered.doc.table.find(reached.ref.num) orelse return true;
        assert(index < entered.set.bit_length);
        if (entered.set.isSet(index)) return false;
        entered.set.set(index);
        return true;
    }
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
    if (node.get("Resources")) |resources| out.resources = resources;
    if (node.get("MediaBox")) |media| out.media = media;
    if (node.get("CropBox")) |crop| out.crop = crop;
    if (node.get("Rotate")) |rotate| out.rotate = rotate;
    return out;
}

/// A leaf of the page tree: `/Type /Page`, or (in a careless file) no `/Kids` at all.
fn is_page(dict: Dict) bool {
    if (dict.get("Type")) |kind| {
        if (std.mem.eql(u8, kind.as_name() orelse "", "Page")) return true;
        if (std.mem.eql(u8, kind.as_name() orelse "", "Pages")) return false;
    }
    return dict.get("Kids") == null;
}

/// Whether `data` starts as a PDF does, `%PDF-` within its first KB (7.5.2).
pub fn sniff(data: []const u8) bool {
    const head = data[0..@min(data.len, sniff_bytes)];
    return std.mem.indexOf(u8, head, "%PDF-") != null;
}

/// `data` Flate-compressed, as a stream's `/FlateDecode` holds it, for the tests.
pub fn test_flate(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
    assert(data.len > 0);
    var compressed: std.Io.Writer.Allocating = try .initCapacity(alloc, 1 << 16);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compress: std.compress.flate.Compress =
        try .init(&compressed.writer, &window, .zlib, .fastest);
    try compress.writer.writeAll(data);
    try compress.writer.flush();
    try compress.finish();
    assert(compressed.written().len > 0); // Its header and checksum at least
    return compressed.written();
}

/// A small PDF with correct offsets, written for the tests: `bodies` are objects 1, 2,
/// ... in order, the catalog object 1.
pub fn test_pdf(alloc: std.mem.Allocator, bodies: []const []const u8) ![]u8 {
    assert(bodies.len > 0); // The catalog at least
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.4\n");
    const offsets = try alloc.alloc(usize, bodies.len); // usize: list lengths in a test
    for (bodies, offsets, 1..) |body, *offset, number| {
        offset.* = out.items.len;
        try out.print(alloc, "{d} 0 obj\n{s}\nendobj\n", .{ number, body });
    }
    const table_at = out.items.len;
    assert(table_at > offsets[offsets.len - 1]);
    try out.print(alloc, "xref\n0 {d}\n0000000000 65535 f \n", .{bodies.len + 1});
    for (offsets) |offset| try out.print(alloc, "{d:0>10} 00000 n \n", .{offset});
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
    try std.testing.expectEqual(Rotation.quarter, doc.pages[0].rotate);
    try std.testing.expectEqual(@as(f32, 290), doc.pages[1].crop.width());
    try std.testing.expect(doc.pages[1].resources.get("X") != null);
    try std.testing.expectEqual(Rotation.three_quarters, doc.pages[2].rotate);
    try std.testing.expectEqual(@as(f32, 200), doc.pages[2].crop.height());
    try std.testing.expect((try doc.value(.{ .num = 99, .gen = 0 })) == .null);
}

test "a box past what 32 bits hold is taken as none given, so every box is finite" {
    // Once read as an infinite box, or one infinitely wide, whose fit was a NaN
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bodies = three_pages;
    const huge = "1000000000000000000000000000000000000000"; // 10 to the 39th
    // 3 times 10 to the 38th: an f32, twice which isn't
    const wide = "300000000000000000000000000000000000000";
    bodies[2] = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 " ++ huge ++ " " ++ huge ++ "] >>";
    bodies[4] = "<< /Type /Page /Parent 4 0 R /CropBox [-" ++ wide ++ " 0 " ++ wide ++ " 1] >>";
    const doc = try Document.open(alloc, try test_pdf(alloc, &bodies), "");
    // Past an f32: taken as none given, it's US Letter
    try std.testing.expectEqual(letter.width(), doc.pages[0].media.width());
    for (doc.pages) |page| {
        try std.testing.expect(std.math.isFinite(page.crop.width()));
        try std.testing.expect(std.math.isFinite(page.shown_size()[0]));
    }
    // Its crop box as wide as two f32s: the media box shown
    try std.testing.expectEqual(doc.pages[1].media.width(), doc.pages[1].crop.width());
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

/// A PDF whose object 5 is an object stream, its dictionary's entries `entries` and its
/// bytes `packed_objects`, holding objects 6 and 1 (the catalog), in that order; its
/// table a stream, object 7.
fn test_object_stream_pdf(
    alloc: std.mem.Allocator,
    entries: []const u8,
    packed_objects: []const u8,
) ![]const u8 {
    assert(entries.len > 0);
    assert(packed_objects.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n");
    const stream_at: u8 = @intCast(out.items.len);
    try out.print(alloc, "5 0 obj\n<< /Type /ObjStm {s} /Length {d} >>" ++
        "\nstream\n{s}\nendstream\nendobj\n", .{ entries, packed_objects.len, packed_objects });
    const table_at: u8 = @intCast(out.items.len);
    // Rows of /W [1 1 1]: a kind, then an offset or an object stream, then an index
    const rows = [_][3]u8{
        .{ 0, 0, 0 }, .{ 2, 5, 1 },         .{ 0, 0, 0 }, .{ 0, 0, 0 },
        .{ 0, 0, 0 }, .{ 1, stream_at, 0 }, .{ 2, 5, 0 }, .{ 1, table_at, 0 },
    };
    try out.print(alloc, "7 0 obj\n<< /Type /XRef /Size 8 /W [1 1 1] /Root 1 0 R /Length {d} >>" ++
        "\nstream\n", .{rows.len * 3});
    for (rows) |row| try out.appendSlice(alloc, &row);
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    return out.items;
}

/// The objects test_object_stream_pdf's stream holds: `/FlateDecode` and the catalog.
const test_packed = "6 0 1 13 /FlateDecode << /Type /Catalog /Pages 2 0 R >>";

test "an object stream whose filter is inside it is refused, never read without end" {
    // Reading 6 unpacks 5, which reads its filter, 6. Once, it recursed until the stack
    // ran out
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_object_stream_pdf(alloc, "/N 2 /First 9 /Filter 6 0 R", test_packed);
    try std.testing.expectError(error.Malformed, Document.open(alloc, pdf, ""));
}

test "an object stream counting more objects than its bytes hold is refused" {
    // Once, room for each was made before any was read: 32 MB for this, here more than
    // the megabyte given
    const buffer = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const alloc = fixed.allocator();
    const pdf = try test_object_stream_pdf(alloc, "/N 8000000 /First 9", test_packed);
    try std.testing.expectError(error.Malformed, Document.open(alloc, pdf, ""));
}

test "an object numbered far past the rest takes no more room than any other" {
    // A table line for object 8388000: once, the table was made as long as the highest
    // number, half a gigabyte for this, here more than the megabyte given
    const buffer = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const alloc = fixed.allocator();
    const pdf = try test_pdf(alloc, &three_pages);
    const far = try std.mem.replaceOwned(u8, alloc, pdf, "trailer", "8388000 1\n" ++
        "0000000009 00000 n \ntrailer");
    const doc = try Document.open(alloc, far, "");
    try std.testing.expectEqual(3, doc.pages.len);
    try std.testing.expectEqual(7, doc.table.entries.len);
}

test "a reference to a generation since deleted is to nothing; another object is damage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Object 7, no page's, at generation 1: a reference to its generation 0 is to one
    // deleted, where once it was read as if the same
    const seven = three_pages ++ [_][]const u8{"<< /Seven true >>"};
    const plain = try test_pdf(alloc, &seven);
    const line_7 = std.mem.indexOf(u8, plain, "xref\n").? + "xref\n0 8\n".len + 7 * 20;
    const renewed = try std.mem.replaceOwned(u8, alloc, plain, "7 0 obj", "7 1 obj");
    @memcpy(renewed[line_7 + 11 ..][0..5], "00001");
    var doc = try Document.open(alloc, renewed, "");
    try std.testing.expect((try doc.value(.{ .num = 7, .gen = 0 })) == .null);
    try std.testing.expect((try doc.value(.{ .num = 7, .gen = 1 })) == .dict);
    // A newer one than the table's is the one in use, as a careless update writes it
    try std.testing.expect((try doc.value(.{ .num = 7, .gen = 2 })) == .dict);
    // The table pointing object 3, a page, at object 4: it's found where it is, where
    // once object 4 was read as object 3, and its pages listed twice
    const pdf = try test_pdf(alloc, &three_pages);
    const at_4 = std.mem.indexOf(u8, pdf, "4 0 obj").?;
    const line_3 = std.mem.indexOf(u8, pdf, "xref\n").? + "xref\n0 7\n".len + 3 * 20;
    const swapped = try alloc.dupe(u8, pdf);
    _ = try std.fmt.bufPrint(swapped[line_3..][0..10], "{d:0>10}", .{at_4});
    var repaired = try Document.open(alloc, swapped, "");
    try std.testing.expectEqual(3, repaired.pages.len);
    try std.testing.expect((try repaired.value(.{ .num = 3, .gen = 0 })).dict.get("Kids") == null);
}

test "a damaged file is scanned by its objects' heads alone" {
    // Its table lost, and an object no page needs holding a long array: once, the scan
    // read every object whole into the book's memory, megabytes for this one
    const buffer = try std.testing.allocator.alloc(u8, 4 << 20);
    defer std.testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const alloc = fixed.allocator();
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(alloc, "[");
    for (0..100_000) |_| try long.appendSlice(alloc, "1 ");
    try long.appendSlice(alloc, "]");
    var bodies = three_pages;
    bodies[5] = long.items; // Object 6, left out of the tree
    bodies[3] = "<< /Type /Pages /Kids [5 0 R] >>";
    const pdf = try test_pdf(alloc, &bodies);
    const lost = try std.mem.replaceOwned(u8, alloc, pdf, "startxref\n", "startxref\n9");
    const before = fixed.end_index;
    const doc = try Document.open(alloc, lost, "");
    try std.testing.expectEqual(2, doc.pages.len);
    // Inflating's window, the table and the pages' few objects: far less than the array
    try std.testing.expect(fixed.end_index - before < 256 << 10);
}

test "an encrypted document's stream that names the Identity crypt filter is read as it is" {
    // Once every stream but the table's and the metadata was decrypted, whatever its own
    // `/Crypt` filter said: this one's five bytes undone by AES came out as none
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const file = @embedFile("testdata/aes_128_owner.pdf");
    // An update adding object 8, a stream of its own crypt filter, after the file
    const table_at = std.mem.lastIndexOf(u8, file, "startxref\n").? + "startxref\n".len;
    const previous = std.mem.trimEnd(u8, file[table_at..], "\n%EOF");
    const trailer_at = std.mem.lastIndexOf(u8, file, "trailer").?;
    const trailer_end = std.mem.lastIndexOf(u8, file, ">>").? + ">>".len;
    const trailer = file[trailer_at..trailer_end];
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, file);
    const stream_at = out.items.len;
    try out.appendSlice(alloc, "8 0 obj\n<< /Length 5 /Filter /Crypt /DecodeParms " ++
        "<< /Type /CryptFilterDecodeParms /Name /Identity >> >>\nstream\nhello\n" ++
        "endstream\nendobj\n");
    const update_at = out.items.len;
    const with_prev = try std.mem.replaceOwned(u8, alloc, trailer, "/Size 8", "/Size 9 /Prev ");
    try out.print(alloc, "xref\n8 1\n{d:0>10} 00000 n \n", .{stream_at});
    const prev_at = std.mem.indexOf(u8, with_prev, "/Prev ").? + "/Prev ".len;
    try out.print(alloc, "{s}{s}{s}\nstartxref\n{d}\n%%EOF\n", .{
        with_prev[0..prev_at], previous, with_prev[prev_at..], update_at,
    });
    var doc = try Document.open(alloc, out.items, "");
    const stream = (try doc.stream(alloc, .{ .num = 8, .gen = 0 })).?;
    try std.testing.expectEqualStrings("hello", (try doc.decoded(alloc, stream, 64)).bytes);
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

test "an encrypted document's /ID given by reference is read through it, or refuses the file" {
    // Once /ID was read as none when its reference couldn't be read: the key made
    // without it, the file asked for a password that could never open it
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const file = @embedFile("testdata/rc4_40_user.pdf");
    const id_at = std.mem.indexOf(u8, file, "/ID [").?;
    const id_end = std.mem.indexOfPos(u8, file, id_at, "]").? + 1;
    const ids = file[id_at + "/ID ".len .. id_end];
    const readable = try test_id_object(alloc, file, ids);
    try expect_readable(alloc, readable, "user");
    const unreadable = try test_id_object(alloc, file, "<< /Unclosed");
    try std.testing.expectError(error.Malformed, Document.open(alloc, unreadable, "user"));
}

/// `file`, an update after it adding object 8 of `body`, its trailer's `/ID` that
/// object by reference.
fn test_id_object(alloc: std.mem.Allocator, file: []const u8, body: []const u8) ![]u8 {
    assert(body.len > 0);
    const table_at = std.mem.lastIndexOf(u8, file, "startxref\n").? + "startxref\n".len;
    const previous = std.mem.trimEnd(u8, file[table_at..], "\n%EOF");
    const trailer_at = std.mem.lastIndexOf(u8, file, "trailer").?;
    const trailer_end = std.mem.lastIndexOf(u8, file, ">>").? + ">>".len;
    const id_at = std.mem.indexOfPos(u8, file, trailer_at, "/ID [").?;
    const id_end = std.mem.indexOfPos(u8, file, id_at, "]").? + 1;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, file);
    const object_at = out.items.len;
    try out.print(alloc, "8 0 obj\n{s}\nendobj\n", .{body});
    const update_at = out.items.len;
    try out.print(alloc, "xref\n8 1\n{d:0>10} 00000 n \n", .{object_at});
    const before_id = file[trailer_at..id_at];
    try out.print(alloc, "{s}/ID 8 0 R{s}", .{ before_id, file[id_end..trailer_end] });
    const size_at = std.mem.lastIndexOf(u8, out.items, "/Size 8").?;
    out.items[size_at + "/Size ".len] = '9';
    try out.print(alloc, "\nstartxref\n{d}\n%%EOF\n", .{update_at});
    // The update's trailer names the table before it
    const closing = std.mem.lastIndexOf(u8, out.items, ">>").?;
    const prev = try std.fmt.allocPrint(alloc, "/Prev {s} ", .{previous});
    try out.insertSlice(alloc, closing, prev);
    assert(out.items.len > file.len);
    return out.items;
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
    const stream = (try doc.stream(alloc, contents.ref)).?;
    const text = (try doc.decoded(alloc, stream, 1 << 20)).bytes;
    try std.testing.expect(std.mem.indexOf(u8, text, "(Hello noface) Tj") != null);
}

/// Whether opening `pdf` returns, opened or refused, never a crash: what a file of any
/// bytes must do.
fn expect_opens_or_refused(alloc: std.mem.Allocator, pdf: []const u8) !void {
    assert(pdf.len > 0);
    assert(std.mem.startsWith(u8, pdf, "%PDF-"));
    if (Document.open(alloc, pdf, "")) |doc| {
        try std.testing.expect(doc.pages.len > 0);
    } else |err| switch (err) {
        error.Malformed, error.Unsupported, error.TooLarge => {},
        error.OutOfMemory, error.NeedsPassword => return err,
    }
}

test "a file's integers of any size are refused or read, never overflowed" {
    // A stream's /Length and a table's first number of most of an i64 were once added
    // to an offset and overflowed: both read as a book's library entry, at every start
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const most = "9223372036854775807";
    const length = try test_pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R /Length " ++ most ++ " >>\nstream\nxx\nendstream",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
    });
    try expect_opens_or_refused(alloc, length);
    const lines = [_][]const u8{ "xref\n" ++ most ++ " 4", "xref\n1 " ++ most, "xref\n-1 4" };
    for (lines) |line| {
        const table = try std.mem.replaceOwned(u8, alloc, length, "xref\n0 4", line);
        try expect_opens_or_refused(alloc, table);
    }
}

/// A PDF whose table is a stream of `/W [1 4 2]` rows: objects 1 (the catalog) and 2
/// (the page tree) at their offsets, then `extra`'s rows, then the table's own.
fn test_stream_table_pdf(alloc: std.mem.Allocator, extra: []const [3]u32) ![]const u8 {
    assert(extra.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n");
    const catalog_at: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const pages_at: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const table_at: u32 = @intCast(out.items.len);
    var rows: std.ArrayList([3]u32) = .empty;
    try rows.appendSlice(alloc, &.{ .{ 1, catalog_at, 0 }, .{ 1, pages_at, 0 } });
    try rows.appendSlice(alloc, extra);
    try rows.append(alloc, .{ 1, table_at, 0 });
    const count = rows.items.len;
    try out.print(alloc, "{d} 0 obj\n<< /Type /XRef /Size {d} /Index [1 {d}] /Root 1 0 R " ++
        "/W [1 4 2] /Length {d} >>\nstream\n", .{ count, count + 1, count, count * 7 });
    for (rows.items) |row| {
        try out.append(alloc, @intCast(row[0]));
        try out.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToBig(u32, row[1])));
        try out.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(row[2]))));
    }
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    assert(out.items.len > table_at);
    return out.items;
}

test "an object in an object stream numbered past any object is in none" {
    // Object 3 in object stream number 8388608, the most numbers there are: once taken
    // as one, and its reading tripped an assertion that it was below the most
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const past = try test_stream_table_pdf(alloc, &.{.{ 2, xref.objects_max, 0 }});
    try expect_opens_or_refused(alloc, past);
    const last = try test_stream_table_pdf(alloc, &.{.{ 2, xref.objects_max - 1, 0 }});
    try expect_opens_or_refused(alloc, last);
}

test "an entry's offset past the file holds nothing, its object read as null" {
    // The table giving /Info an offset past the file's end: once, reading it tripped an
    // assertion, from the library's reading of its title at every start
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bodies = three_pages ++ [_][]const u8{"<< /Title (t) >>"};
    const pdf = try test_pdf(alloc, &bodies);
    const info = try std.mem.replaceOwned(u8, alloc, pdf, "/Root 1 0 R", "/Root 1 0 R /Info 7 0 R");
    const line_7 = std.mem.indexOf(u8, info, "xref\n").? + "xref\n0 8\n".len + 7 * 20;
    @memcpy(info[line_7..][0..10], "4000000000");
    // Its head damaged too, so no scan finds it elsewhere
    const head_7 = std.mem.indexOf(u8, info, "7 0 obj").?;
    @memcpy(info[head_7..][0.."7 0 obj".len], "7 0 xbj");
    var doc = try Document.open(alloc, info, "");
    try std.testing.expect((try doc.deref(doc.table.trailer.get("Info").?)) == .null);
}

/// A PDF whose page's `/Rotate` is in object stream 100000 of `count`, each stream's
/// `/Filter` an object in the next: reading it reads each inside the last's reading.
fn test_object_stream_chain(alloc: std.mem.Allocator, count: u32) ![]const u8 {
    assert(count > 0);
    var out: std.ArrayList(u8) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n");
    const plain = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Rotate 200000 0 R >>",
    };
    for (plain, 1..) |body, i| {
        try offsets.append(alloc, @intCast(out.items.len));
        try out.print(alloc, "{d} 0 obj\n{s}\nendobj\n", .{ i, body });
    }
    for (0..count) |i| {
        try offsets.append(alloc, @intCast(out.items.len));
        const body = try std.fmt.allocPrint(alloc, "{d} 0 []", .{200000 + i});
        const filter = if (i + 1 < count)
            try std.fmt.allocPrint(alloc, "/Filter {d} 0 R ", .{200000 + i + 1})
        else
            "";
        try out.print(alloc, "{d} 0 obj\n<< /Type /ObjStm /N 1 /First {d} {s}/Length {d} >>" ++
            "\nstream\n{s}\nendstream\nendobj\n", .{
            100000 + i, body.len - "[]".len, filter, body.len, body,
        });
    }
    const table_at: u32 = @intCast(out.items.len);
    var rows: std.ArrayList([3]u32) = .empty;
    for (offsets.items) |offset| try rows.append(alloc, .{ 1, offset, 0 });
    for (0..count) |i| try rows.append(alloc, .{ 2, @intCast(100000 + i), 0 });
    try rows.append(alloc, .{ 1, table_at, 0 });
    try out.print(alloc, "900000 0 obj\n<< /Type /XRef /Size 900001 /Root 1 0 R /W [1 4 2] " ++
        "/Index [1 3 100000 {d} 200000 {d} 900000 1] /Length {d} >>\nstream\n", .{
        count, count, rows.items.len * 7,
    });
    for (rows.items) |row| {
        try out.append(alloc, @intCast(row[0]));
        try out.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToBig(u32, row[1])));
        try out.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(row[2]))));
    }
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    assert(out.items.len > table_at);
    return out.items;
}

test "objects read inside each other's reading are held to a depth, never the stack's" {
    // Ten thousand object streams, each one's filter in the next: once, each was read
    // inside the last's reading until the stack ran out, from the library at every start
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const deep = try test_object_stream_chain(alloc, 10_000);
    try expect_opens_or_refused(alloc, deep);
    var doc = try Document.open_objects(alloc, deep, "");
    try std.testing.expect((try doc.value(.{ .num = 200000, .gen = 0 })) == .null);
    try std.testing.expectEqual(0, doc.nesting);
    // A short chain is read, each stream's filter an empty array: no filter at all
    var short = try Document.open(alloc, try test_object_stream_chain(alloc, 4), "");
    try std.testing.expect((try short.value(.{ .num = 200000, .gen = 0 })) == .array);
}

test "objects read too deep inside others' reading are read again from nearer the top" {
    // A chain of object streams a few longer than the nesting's limit, each one's filter
    // in the next: the first read reaches the limit before the chain's end. Once, each
    // stream it went through was kept as failed, so one from the middle, whose own
    // chain is short enough, was never read again; now it's read when asked from there,
    // and the first read through it after
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const count = nesting_max + 4;
    const middle = 200000 + nesting_max / 2;
    var doc = try Document.open_objects(alloc, try test_object_stream_chain(alloc, count), "");
    try std.testing.expect((try doc.value(.{ .num = 200000, .gen = 0 })) == .null);
    try std.testing.expect(doc.nesting_refused > 0);
    try std.testing.expectEqual(0, doc.unpacked.count()); // None of them kept as failed
    try std.testing.expect((try doc.value(.{ .num = middle, .gen = 0 })) == .array);
    try std.testing.expect((try doc.value(.{ .num = 200000, .gen = 0 })) == .array);
    try std.testing.expectEqual(0, doc.nesting);
}

test "an object stream that can't be unpacked is kept as failed, not unpacked again" {
    // Once, a broken one was unpacked again for each of its objects, on every page
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_object_stream_pdf(alloc, "/N 2 /First 9 /Filter /Bogus", test_packed);
    var doc = try Document.open_objects(alloc, pdf, "");
    try std.testing.expect((try doc.value(.{ .num = 6, .gen = 0 })) == .null);
    try std.testing.expect(doc.unpacked.get(5).? == .failed);
    try std.testing.expect((try doc.value(.{ .num = 6, .gen = 0 })) == .null);
    try std.testing.expectEqual(1, doc.unpacked.count());
}

test "a table stream declaring more rows than its file has bytes is refused, not given room" {
    // Eight thousand bytes inflating to eight million one-byte rows: once, room for
    // each was made, 1.3 GB, from the library's reading of the file at every start.
    // Read now in 16 MB, the file scanned for its objects instead
    const buffer = try std.testing.allocator.alloc(u8, 16 << 20);
    defer std.testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const alloc = fixed.allocator();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try arena.allocator().alloc(u8, xref.objects_max - 1);
    @memset(rows, 1); // In use, at offset 0: the row's other fields are none wide
    var compressed: std.Io.Writer.Allocating = try .initCapacity(arena.allocator(), 4096);
    var window: filters.Window = undefined;
    var compressor: std.compress.flate.Compress =
        try .init(&compressed.writer, &window, .zlib, .default);
    try compressor.writer.writeAll(rows);
    try compressor.writer.flush();
    try compressor.finish();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "%PDF-1.5\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    try out.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] >>\nendobj\n");
    try out.appendSlice(alloc, "3 0 obj\n<< /Type /Page >>\nendobj\n");
    const table_at = out.items.len;
    try out.print(alloc, "9 0 obj\n<< /Type /XRef /Size {d} /Root 1 0 R /W [1 0 0] " ++
        "/Filter /FlateDecode /Length {d} >>\nstream\n", .{ rows.len, compressed.written().len });
    try out.appendSlice(alloc, compressed.written());
    try out.print(alloc, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{table_at});
    const doc = try Document.open(alloc, out.items, "");
    try std.testing.expectEqual(1, doc.pages.len);
    try std.testing.expect(doc.table.entries.len < 16);
}

test "a stream's /F is a file it's kept in, no filter; an inline picture's is its filter" {
    // Once /F and /DP were read as a filter on any stream, so one kept with its file's
    // name was refused as malformed
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bodies = three_pages ++ [_][]const u8{
        "<< /F (data.bin) /DP << /Predictor 12 >> /Length 5 >>\nstream\nhello\nendstream",
    };
    var doc = try Document.open(alloc, try test_pdf(alloc, &bodies), "");
    const stream = (try doc.stream(alloc, .{ .num = 7, .gen = 0 })).?;
    try std.testing.expectEqualStrings("hello", (try doc.decoded(alloc, stream, 64)).bytes);
    var tokens = Lexer.init("<< /F /AHx >>", 0);
    const inline_dict = (try object.parse(alloc, &tokens)).dict;
    const unfiltered = try doc.unfiltered(alloc, inline_dict, "6869>", 64);
    try std.testing.expectEqualStrings("hi", unfiltered.bytes);
}

test "a page tree's shared kids are read once: a page listed once, a shared array refused" {
    // Forty nodes sharing one array of forty pages: once listed 1600 pages, and a file
    // of a few objects more listed millions
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const nodes = 40;
    const pages = 40;
    var bodies: std.ArrayList([]const u8) = .empty;
    var node_refs: std.ArrayList(u8) = .empty;
    var page_refs: std.ArrayList(u8) = .empty;
    for (0..nodes) |i| try node_refs.print(alloc, "{d} 0 R ", .{4 + i});
    for (0..pages) |i| try page_refs.print(alloc, "{d} 0 R ", .{4 + nodes + i});
    try bodies.append(alloc, "<< /Type /Catalog /Pages 2 0 R >>");
    const root_format = "<< /Type /Pages /Kids [{s}] >>";
    const root = try std.fmt.allocPrint(alloc, root_format, .{node_refs.items});
    try bodies.append(alloc, root);
    try bodies.append(alloc, try std.fmt.allocPrint(alloc, "[{s}]", .{page_refs.items}));
    for (0..nodes) |_| try bodies.append(alloc, "<< /Type /Pages /Kids 3 0 R >>");
    for (0..pages) |_| try bodies.append(alloc, "<< /Type /Page >>");
    const shared = try test_pdf(alloc, bodies.items);
    try std.testing.expectError(error.Malformed, Document.open(alloc, shared, ""));
    // Each node its own array, of the same pages: each page listed once
    const own = try std.fmt.allocPrint(alloc, "<< /Type /Pages /Kids [{s}] >>", .{page_refs.items});
    for (bodies.items[3..][0..nodes]) |*body| body.* = own;
    const doc = try Document.open(alloc, try test_pdf(alloc, bodies.items), "");
    try std.testing.expectEqual(pages, doc.pages.len);
}
