//! An open PDF: its objects found through its cross-reference table (xref.zig), read
//! when first asked for and kept in the open book's memory, and its pages in order (ISO
//! 32000-1, 7.7.3). The file is the caller's, mapped. What one page needs, its streams
//! unpacked, is read into the memory its caller hands each call, never kept here.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const filters = @import("filters.zig");
const xref = @import("xref.zig");
const test_files = @import("test_files.zig");
const crypt = @import("crypt.zig");
const matrix = @import("matrix.zig");
const Matrix = matrix.Matrix;
const Box = matrix.Box;
const Lexer = lexer.Lexer;
const Object = object.Object;
const Dict = object.Dict;
const Ref = object.Ref;

pub const Error = xref.Error || crypt.Error;
/// Opening a document can also fail for a password that opens neither of its locks.
pub const OpenError = Error || crypt.OpenError;

/// A part of a page that can't be read is passed over, the rest still read; memory
/// running out goes up to whoever gave it.
pub fn pass_over(err: Error) error{OutOfMemory}!void {
    return switch (err) {
        error.Malformed, error.Unsupported, error.TooLarge => {},
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// How deep a page tree is walked: real ones are a few levels.
const tree_depth_max = 64;
/// References to references followed this far, then taken as nothing.
const ref_chain_max = 8;
/// The most an object stream may hold once unpacked.
const object_stream_max = 64 << 20;
/// How far into a file `%PDF-` may be, and how far from its end `startxref` (annex H).
const sniff_bytes = 1024;
/// The fewest bytes an object stream's number and offset pair takes.
const object_stream_pair_min = "0 0 ".len;
/// The numbers an object can have.
const number_bounds: lexer.Bounds = .{ .min = 0, .max = xref.objects_max - 1 };
/// One it can't, taken for a number out of bounds in an object stream's header.
const number_none = xref.objects_max;

/// US Letter, the box a page without any is given.
const letter: Box = .{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 };

/// How a page is turned to be shown, clockwise (`/Rotate`, 7.7.3.3).
pub const Rotation = enum(u16) {
    none = 0,
    quarter = 90,
    half = 180,
    three_quarters = 270,

    /// `/Rotate`'s degrees as a rotation: a multiple of 90, any other read down to one.
    fn of_degrees(degrees: i64) Rotation {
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

    /// The matrix taking a box in the page's units, from its lower left corner, y up, to
    /// where the page shows it turned, from its top left, y down.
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

    /// What `shown` turns: a box's size, the scale to a unit and the move after.
    pub const Shown = struct { scale: f32, width: f32, height: f32, x: f32 = 0, y: f32 = 0 };
};

pub const Page = struct {
    dict: Dict,
    media: Box,
    /// What's shown: the media box when the page gives none.
    crop: Box,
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
    /// The open book's memory, which holds what lasts while the document is open: its
    /// table, the objects read, object streams unpacked.
    alloc: std.mem.Allocator,
    data: []const u8,
    table: xref.Table,
    /// Each object read, being read or failed, by its place in the table.
    objects: std.AutoHashMapUnmanaged(u32, Slot) = .empty,
    /// Each object stream one of whose objects was read, by its number.
    unpacked: std.AutoHashMapUnmanaged(u32, Unpack) = .empty,
    /// The objects being read inside one another's reading, held to `nesting_max`.
    nesting: u32 = 0,
    /// The readings `nesting_max` has refused, counted: what failed while one was refused
    /// failed for how deep it was read, not for what it holds, so isn't kept as failed.
    nesting_refused: u64 = 0,
    /// Each stream whose filters couldn't undo it, by its object's number: not decoded
    /// again while the document's open, within what it was allowed.
    undecodable: std.AutoHashMapUnmanaged(u32, Undecodable) = .empty,
    /// The bytes every stream's filters and decryption made, those that failed too: the
    /// work decoding took, which counts toward a book's open's bound (format.zig).
    bytes_decoded: u64 = 0,
    pages: []const Page = &.{},
    /// What each Flate stream read as it's undone (`begin_reading`) is inflated through,
    /// one after another.
    window: *filters.Window,
    /// Whether the window is lent to a stream read as it's undone, until it ends.
    window_lent: bool = false,
    /// An encrypted document's handler.
    crypt: ?crypt.Handler = null,
    /// Its `/Encrypt` dictionary's object, whose own strings are kept as they are.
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

    /// `open` with its pages left unlisted: its objects alone.
    pub fn open_objects(
        alloc: std.mem.Allocator,
        data: []const u8,
        password: []const u8,
    ) OpenError!Document {
        if (data.len > lexer.file_size_max) return error.Malformed;
        if (!sniff(data)) return error.Malformed;
        const window = try alloc.create(filters.Window);
        const table = try xref.read(alloc, data);
        assert(table.trailer.get("Root") != null);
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

    /// The handler for the `/Encrypt` entry `encrypt` made, what it reads read through
    /// references: one that can't be read refuses the file, as no password would open it.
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
        assert(doc.crypt == null);
        const entries = try doc.entries_resolved(encrypt);
        for (entries) |*entry| {
            const crypt_filters = std.mem.eql(u8, entry.key, "CF") and entry.value == .dict;
            if (!crypt_filters) continue;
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

    /// `dict`'s entries for unlocking, each value read through references, made in the
    /// document's memory: `resolved`'s failure for one that can't be read.
    fn entries_resolved(doc: *Document, dict: Dict) Error![]object.Entry {
        assert(doc.crypt == null);
        assert(doc.nesting == 0);
        const entries = try doc.alloc.alloc(object.Entry, dict.entries.len);
        for (entries, dict.entries) |*entry, given| {
            entry.* = .{ .key = given.key, .value = try doc.resolved(given.value) };
        }
        assert(entries.len == dict.entries.len);
        return entries;
    }

    /// The first string of the trailer's `/ID` (14.4) for unlocking, read through
    /// references: the empty string for a file without one.
    fn first_id(doc: *Document) Error![]const u8 {
        assert(doc.crypt == null);
        assert(doc.nesting == 0);
        const given = doc.table.trailer.get("ID") orelse return "";
        const ids = try doc.resolved(given);
        if (ids != .array) return "";
        if (ids.array.len == 0) return "";
        const first = try doc.resolved(ids.array[0]);
        return if (first == .string) first.string else "";
    }

    /// `given` itself, or what it refers to: null for a reference to nothing (7.3.10), or
    /// to an object that can't be read.
    pub fn deref(doc: *Document, given: Object) error{OutOfMemory}!Object {
        return doc.resolved(given) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Malformed, error.Unsupported, error.TooLarge => .null,
        };
    }

    /// Object `ref`'s value, as `deref` reads a reference.
    pub fn value(doc: *Document, ref: Ref) error{OutOfMemory}!Object {
        return doc.deref(.{ .ref = ref });
    }

    /// The dictionary `given` is or refers to; null for anything else.
    pub fn dict_of(doc: *Document, given: ?Object) error{OutOfMemory}!?Dict {
        const found = try doc.deref(given orelse return null);
        return if (found == .dict) found.dict else null;
    }

    /// `given` itself, or what it refers to: null for a reference to nothing, or for one
    /// past `ref_chain_max`. An object that can't be read fails with why.
    fn resolved(doc: *Document, given: Object) Error!Object {
        assert(doc.nesting <= nesting_max);
        var current = given;
        for (0..ref_chain_max) |_| {
            if (current != .ref) return current;
            current = try doc.value_kept(current.ref);
        }
        assert(current == .ref);
        return .null;
    }

    /// The last reference of the chain `given` begins, the same for every way to one object;
    /// `given` itself when it's no reference.
    fn last_reference(doc: *Document, given: Object) error{OutOfMemory}!Object {
        assert(doc.nesting <= nesting_max);
        var last = given;
        for (0..ref_chain_max) |_| {
            if (last != .ref) break;
            const next = doc.value_kept(last.ref) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Malformed, error.Unsupported, error.TooLarge => break,
            };
            if (next != .ref) break;
            last = next;
        }
        assert(last == .ref or given != .ref);
        return last;
    }

    /// Where object `ref` is in the table: null for one not in use, or for a generation
    /// older than the one in use, which was deleted (7.3.10). A newer one is the one in use.
    fn locate(doc: *const Document, ref: Ref) ?u32 {
        const index = doc.table.find(ref.num) orelse return null;
        if (doc.table.entries[index].gen() > ref.gen) return null;
        assert(index < doc.table.entries.len);
        return index;
    }

    /// Object `ref`'s value, read once, or what it failed with, kept when it's the object's
    /// own. `Malformed` for one whose reading comes back to it or nests past `nesting_max`.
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
            const of_its_own = doc.nesting_refused == refused_before;
            switch (err) {
                error.Malformed, error.Unsupported, error.TooLarge => |failure| if (of_its_own) {
                    doc.objects.getPtr(index).?.* = .{ .failed = failure };
                    return failure;
                },
                error.OutOfMemory => {},
            }
            const read_again_when_asked = doc.objects.remove(index);
            assert(read_again_when_asked);
            return err;
        };
        const slot = doc.objects.getPtr(index).?;
        assert(slot.* == .reading);
        slot.* = .{ .read = read };
        return read;
    }

    /// The object at place `index` in the table, `ref` as asked for.
    fn read_object(doc: *Document, index: u32, ref: Ref) Error!Object {
        assert(index < doc.table.entries.len);
        assert(doc.nesting > 0);
        return switch (doc.table.entries[index]) {
            .at => |at| try doc.read_at(at.offset, .{ .num = ref.num, .gen = at.gen }),
            .in_stream => |place| try doc.in_stream(place.stream, ref.num, place.index),
        };
    }

    /// Object `ref`, at `offset`, as the table gives it, whatever its head says (xref.zig
    /// `repaired`), its strings undone when the document is encrypted.
    fn read_at(doc: *Document, offset: u32, ref: Ref) Error!Object {
        assert(doc.nesting > 0);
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

    /// Whether it's a document `open` made: one with pages, or a table of objects.
    pub fn is_open(doc: *const Document) bool {
        return doc.pages.len > 0 or doc.table.entries.len > 0;
    }

    /// Object `ref`'s stream, as the file holds it, its dictionary read into `alloc`: null
    /// for an object that isn't one or can't be read (7.3.10).
    pub fn stream(
        doc: *Document,
        alloc: std.mem.Allocator,
        ref: Ref,
    ) error{OutOfMemory}!?xref.Stream {
        assert(doc.data.len <= lexer.file_size_max);
        const index = doc.locate(ref) orelse return null;
        const at = switch (doc.table.entries[index]) {
            .at => |at| at,
            .in_stream => return null,
        };
        const found = xref.indirect_at(alloc, doc.data, at.offset) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed, error.Unsupported, error.TooLarge => return null,
        };
        assert(found.stream == null or found.value == .dict);
        var found_stream = found.stream orelse return null;
        found_stream.num = ref.num;
        found_stream.gen = at.gen;
        return found_stream;
    }

    /// The stream's data with its filters undone into `alloc`, up to `size_max` bytes; a
    /// picture codec's are left as they are. One in `undecodable` fails again at once.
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
            error.OutOfMemory => error.OutOfMemory,
            error.Malformed, error.Unsupported, error.TooLarge => |failure| {
                const read_too_deep = doc.nesting_refused > refused_before;
                if (read_too_deep) return failure;
                const whatever_it_is_allowed = std.math.maxInt(u32);
                const failed_within = switch (failure) {
                    error.TooLarge => size_max,
                    error.Malformed, error.Unsupported => whatever_it_is_allowed,
                };
                try doc.undecodable.put(doc.alloc, given.num, .{
                    .failure = failure,
                    .size_max = failed_within,
                });
                return failure;
            },
        };
    }

    /// Stream object `ref`'s data undone into `alloc`, `size_max` bytes at most, or the
    /// file's own when no filter packs it: null when it can't be, or is a picture codec's.
    pub fn stream_bytes(
        doc: *Document,
        alloc: std.mem.Allocator,
        ref: Ref,
        size_max: u32,
    ) error{OutOfMemory}!?StreamBytes {
        assert(size_max > 0);
        const given = try doc.stream(alloc, ref) orelse return null;
        assert(given.num == ref.num);
        const unfiltered_data = doc.decoded(alloc, given, size_max) catch |err| {
            try pass_over(err);
            return null;
        };
        if (unfiltered_data.undecoded != null) return null;
        assert(unfiltered_data.bytes.len <= @max(size_max, given.data.len));
        return .{
            .bytes = unfiltered_data.bytes,
            .dict = given.dict,
            .read = unfiltered_data.packed_data.total(),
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
        const bytes = try doc.decrypted(alloc, given, chain);
        assert(chain.count <= chain_max);
        return doc.unfiltered_by(alloc, chain, bytes, size_max);
    }

    /// The stream's data as its filters take it: decrypted into `alloc` when the
    /// document and the stream are encrypted, else the file's own.
    fn decrypted(
        doc: *Document,
        alloc: std.mem.Allocator,
        given: xref.Stream,
        chain: Chain,
    ) Error![]const u8 {
        assert(chain.count <= chain_max);
        const handler = if (doc.crypt) |*handler| handler else return given.data;
        if (!encrypted_stream(given.dict, handler.encrypt_metadata)) return given.data;
        const method = try handler.stream_method(chain.crypt_filter);
        const bytes = try handler.decrypt(alloc, given.data, given.num, given.gen, method);
        doc.bytes_decoded += bytes.len;
        return bytes;
    }

    /// The stream's data, no picture codec's (`codec_of`), to be read into `reading` as its
    /// last filter undoes it (filters.zig `Streamed`), those before it undone into `alloc`.
    pub fn begin_reading(
        doc: *Document,
        alloc: std.mem.Allocator,
        given: xref.Stream,
        size_max: u32,
        reading: *Reading,
    ) Error!void {
        assert(size_max > 0);
        assert(!doc.window_lent);
        const chain = try doc.filter_chain(given.dict, .stream);
        for (chain.filters[0..chain.count]) |filter| assert(filter.codec() == null);
        const bytes = try doc.decrypted(alloc, given, chain);
        if (chain.count == 0 or !filters.Streamed.streams(chain.filters[chain.count - 1])) {
            reading.* = .of_decoded(try doc.unfiltered_by(alloc, chain, bytes, size_max));
            return;
        }
        var before = chain;
        before.count -= 1;
        const undone_before = try doc.unfiltered_by(alloc, before, bytes, size_max);
        const last_input = undone_before.bytes;
        const last = chain.filters[chain.count - 1];
        const params = chain.params[chain.count - 1];
        reading.* = .{
            .source = .{ .streamed = undefined },
            .packed_data = undone_before.packed_data.read_by(last, last_input.len),
            .lent = .{ .doc = doc, .alloc = alloc },
        };
        const streamed = &reading.source.streamed;
        try streamed.begin(alloc, last_input, last, params, doc.window, &doc.bytes_decoded);
        doc.window_lent = true;
        assert(reading.lent != null);
    }

    /// The picture codec a stream's filters leave its data in (`Decoded.undecoded`), as
    /// its dictionary `dict` names them: null for none, or for filters that can't be read.
    pub fn codec_of(doc: *Document, dict: Dict) error{OutOfMemory}!?filters.Codec {
        const chain = doc.filter_chain(dict, .stream) catch |err| {
            try pass_over(err);
            return null;
        };
        assert(chain.count <= chain_max);
        for (chain.filters[0..chain.count]) |filter| {
            if (filter.codec()) |codec| return codec;
        }
        return null;
    }

    /// An inline picture's bytes `data`, with the filters its dictionary `dict` names
    /// (8.9.7) undone into `alloc`, up to `size_max` bytes.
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
        var packed_data: Packed = .none;
        for (chain.filters[0..chain.count], 0..) |filter, i| {
            if (filter.codec()) |codec| {
                return .{
                    .bytes = bytes,
                    .undecoded = codec,
                    .codec_params = chain.given[i],
                    .packed_data = packed_data,
                };
            }
            packed_data = packed_data.read_by(filter, bytes.len);
            const params = chain.params[i];
            const made = &doc.bytes_decoded;
            bytes = try filters.decode(alloc, bytes, filter, params, size_max, made);
        }
        assert(bytes.len <= @max(size_max, data.len));
        return .{
            .bytes = bytes,
            .undecoded = null,
            .codec_params = null,
            .packed_data = packed_data,
        };
    }

    /// The `/Filter` dictionary `dict` gives, one name or an array, each with its
    /// `/DecodeParms`, a `/Crypt` one apart from the chain (`Chain.crypt_filter`).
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
            chain.given[chain.count] = one;
            chain.count += 1;
        }
        assert(chain.count <= names.len);
        assert(chain.count <= chain_max);
        return chain;
    }

    /// Object `object_num`, which the table places at `index` in object stream `num`
    /// (7.5.7), found by the stream's own header (`Unpacked.position_of`).
    fn in_stream(doc: *Document, num: u32, object_num: u32, index: u32) Error!Object {
        const unpacked = try doc.unpack(num);
        assert(unpacked.first <= unpacked.bytes.len);
        const position = unpacked.position_of(object_num, index);
        if (position >= unpacked.offsets.len) return .null;
        const at = @as(u64, unpacked.first) + unpacked.offsets[position];
        if (at >= unpacked.bytes.len) return error.Malformed;
        var tokens = Lexer.init(unpacked.bytes, @intCast(at));
        const read = try object.parse(doc.alloc, &tokens);
        assert(tokens.at <= unpacked.bytes.len);
        return read;
    }

    /// Object stream `num` unpacked, once, or what it failed with, kept when it's the
    /// stream's own (`nesting_refused`).
    fn unpack(doc: *Document, num: u32) Error!Unpacked {
        assert(num < xref.objects_max);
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
        const index = doc.table.find(num) orelse return error.Malformed;
        const ref: Ref = .{ .num = num, .gen = doc.table.entries[index].gen() };
        assert(doc.locate(ref) == index);
        const kept = doc.alloc;
        const found = try doc.stream(kept, ref) orelse return error.Malformed;
        const bytes = (try doc.decoded(kept, found, object_stream_max)).bytes;
        assert(bytes.len <= object_stream_max);
        const count_given = found.dict.get("N") orelse return error.Malformed;
        const first = found.dict.get("First") orelse return error.Malformed;
        const count_max = bytes.len / object_stream_pair_min;
        const count = count_given.int_in(u32, .{ .min = 0, .max = @intCast(count_max) }) orelse
            return error.Malformed;
        const within: lexer.Bounds = .{ .min = 0, .max = @intCast(bytes.len) };
        const first_at = first.int_in(u32, within) orelse return error.Malformed;
        const offsets = try doc.alloc.alloc(u32, count);
        const numbers = try doc.alloc.alloc(u32, count);
        var tokens = Lexer.init(bytes, 0);
        for (offsets, numbers) |*offset, *number| {
            const number_given = try tokens.next() orelse return error.Malformed;
            number.* = number_given.int_in(u32, number_bounds) orelse number_none;
            const offset_given = try tokens.next() orelse return error.Malformed;
            offset.* = offset_given.int_in(u32, within) orelse return error.Malformed;
        }
        const by_number = try doc.alloc.alloc(u32, count);
        for (by_number, 0..) |*position, i| position.* = @intCast(i);
        std.sort.block(u32, by_number, numbers, struct {
            fn less(given: []const u32, left: u32, right: u32) bool {
                return given[left] < given[right];
            }
        }.less);
        assert(offsets.len == count);
        assert(by_number.len == count);
        return .{
            .bytes = bytes,
            .first = first_at,
            .offsets = offsets,
            .numbers = numbers,
            .by_number = by_number,
        };
    }

    /// The pages in order, the page tree (7.7.3) walked depth first, each page given what
    /// it inherits and listed once. A damaged part of the tree is passed over.
    fn list_pages(doc: *Document) Error![]const Page {
        const root_ref = doc.table.trailer.get("Root");
        const catalog = try doc.dict_of(root_ref) orelse return error.Malformed;
        const root = [1]Object{catalog.get("Pages") orelse return error.Malformed};
        const above_the_tree: Node = .{ .kids = &root, .inherited = .{} };
        var entered: Entered = try .init(doc);
        var pages: std.ArrayList(Page) = .empty;
        var stack: [tree_depth_max]Node = undefined;
        stack[0] = above_the_tree;
        var depth: u32 = 1;
        while (depth > 0) {
            const top = &stack[depth - 1];
            assert(top.next <= top.kids.len);
            if (top.next == top.kids.len) {
                depth -= 1;
                continue;
            }
            const kid_object = top.kids[top.next];
            top.next += 1;
            const kid = try doc.dict_of(kid_object) orelse continue;
            const leaf = is_page(kid);
            if (!leaf and depth == tree_depth_max) continue;
            if (!try entered.enter(kid_object)) continue;
            const inherited = try doc.inherit(top.inherited, kid);
            if (leaf) {
                try pages.append(doc.alloc, try doc.page(kid, inherited));
            } else {
                stack[depth] = .{ .kids = try doc.kids(kid, &entered), .inherited = inherited };
                depth += 1;
            }
        }
        if (pages.items.len == 0) return error.Malformed;
        assert(stack[0].next == root.len);
        return pages.items;
    }

    /// A page tree node's `/Kids`: none for a node without, for one whose kids aren't an
    /// array, or for an array another node's kids were read from.
    fn kids(doc: *Document, node: Dict, entered: *Entered) error{OutOfMemory}![]const Object {
        assert(doc.pages.len == 0);
        assert(entered.set.bit_length == doc.table.entries.len);
        const given = node.get("Kids") orelse return &.{};
        const found = try doc.deref(given);
        if (found != .array) return &.{};
        if (!try entered.enter(given)) return &.{};
        return found.array;
    }

    /// `above` with what `node` gives itself put over it (7.7.3.4), its resources kind by
    /// kind (`resources_over`), where the spec has them whole.
    fn inherit(doc: *Document, above: Inherited, node: Dict) error{OutOfMemory}!Inherited {
        assert(doc.pages.len == 0);
        var out = above;
        if (try doc.dict_of(node.get("Resources"))) |own| {
            out.resources = try doc.resources_over(own, above.resources);
        }
        if (node.get("MediaBox")) |media| out.media = media;
        if (node.get("CropBox")) |crop| out.crop = crop;
        if (node.get("Rotate")) |rotate| out.rotate = rotate;
        assert(out.resources != null or above.resources == null);
        return out;
    }

    /// Resources `near` put over `far` kind by kind (7.8.3, table 33): all near gives,
    /// and each kind it doesn't that far does.
    fn resources_over(doc: *Document, near: Dict, far: ?Dict) error{OutOfMemory}!Dict {
        const above = far orelse return near;
        var missing: u32 = 0;
        for (resource_kinds) |kind| {
            if (near.get(kind) == null and above.get(kind) != null) missing += 1;
        }
        const nothing_to_add = missing == 0;
        if (nothing_to_add) return near;
        const entries = try doc.alloc.alloc(object.Entry, near.entries.len + missing);
        @memcpy(entries[0..near.entries.len], near.entries);
        var count: u32 = @intCast(near.entries.len);
        for (resource_kinds) |kind| {
            if (near.get(kind) != null) continue;
            const inherited = above.get(kind) orelse continue;
            entries[count] = .{ .key = kind, .value = inherited };
            count += 1;
        }
        assert(count == entries.len);
        assert(missing <= resource_kinds.len);
        return .{ .entries = entries };
    }

    fn page(doc: *Document, dict: Dict, inherited: Inherited) Error!Page {
        const media = (try doc.box(inherited.media)) orelse letter;
        const crop = (try doc.box(inherited.crop)) orelse media;
        const resources = inherited.resources orelse Dict{};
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

    /// The box `given` gives, its corners in order; null for none, or for one past what 32
    /// bits hold or less than a unit across or down.
    fn box(doc: *Document, given: ?Object) Error!?Box {
        assert(doc.nesting == 0);
        assert(doc.pages.len == 0);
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
        for ([_]f32{ x1 - x0, y1 - y0 }) |side| {
            if (side < 1 or !std.math.isFinite(side)) return null;
        }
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

/// Whose keys a dictionary naming filters has: a stream's, whose `/F` is a file its data is
/// kept in (7.3.8.2), or an inline picture's, which may abbreviate them so (8.9.7).
const Keys = enum { stream, inline_image };

/// Objects read inside one another's reading this deep at most: an object stream whose
/// filter is in another, and so on.
const nesting_max = 16;

/// A stream's data, its general filters undone.
pub const Decoded = struct {
    bytes: []const u8,
    /// The picture codec still to undo; null for none.
    undecoded: ?filters.Codec,
    /// The `/DecodeParms` its decoder reads (CCITT's, 7.4.6).
    codec_params: ?Object,
    packed_data: Packed,
};

/// The bytes a stream's general filters read, by filter, each its own input: what undoing
/// them cost (render/picture.zig `packed_work`).
pub const Packed = struct {
    bytes: std.EnumArray(filters.Filter, u64),

    pub const none: Packed = .{ .bytes = .initFill(0) };

    /// The bytes counted, and `input` more read by general filter `by`.
    fn read_by(packed_data: Packed, by: filters.Filter, input: u64) Packed {
        assert(by.codec() == null);
        var counted = packed_data;
        counted.bytes.set(by, packed_data.bytes.get(by) + input);
        assert(counted.bytes.get(by) >= input);
        return counted;
    }

    /// The bytes every general filter read together: the work of undoing them all.
    pub fn total(packed_data: Packed) u64 {
        var sum: u64 = 0;
        for (packed_data.bytes.values) |bytes| sum += bytes;
        assert(sum >= packed_data.bytes.get(.flate));
        return sum;
    }
};

/// A stream's data read a piece at a time as its filters undo it
/// (`Document.begin_reading`), or bytes already undone read the same way (`of_bytes`).
pub const Reading = struct {
    source: union(enum) { streamed: filters.Streamed, whole: []const u8 },
    /// The bytes its filters read, as `Decoded.packed_data`.
    packed_data: Packed,
    /// How much of whole bytes is read.
    at: u64 = 0,
    /// The document whose window a streamed source holds, and where its room was made.
    lent: ?struct { doc: *Document, alloc: std.mem.Allocator } = null,

    /// Data already undone (`Document.unfiltered`), read as it is.
    pub fn of_decoded(decoded: Decoded) Reading {
        assert(decoded.undecoded == null);
        return .{ .source = .{ .whole = decoded.bytes }, .packed_data = decoded.packed_data };
    }

    /// The next bytes into `out`: all of it, or fewer at the data's end. Refused for
    /// data its filter finds damaged past what it gave.
    pub fn read(reading: *Reading, out: []u8) Error!u32 {
        switch (reading.source) {
            .streamed => |*streamed| return streamed.read(out),
            .whole => |bytes| {
                assert(reading.at <= bytes.len);
                const count: u32 = @intCast(@min(out.len, bytes.len - reading.at));
                @memcpy(out[0..count], bytes[@intCast(reading.at)..][0..count]);
                reading.at += count;
                return count;
            },
        }
    }

    /// Done with: a streamed source's room given back, and the window it held.
    pub fn end(reading: *Reading) void {
        const lent = reading.lent orelse return;
        assert(lent.doc.window_lent);
        assert(reading.source == .streamed);
        reading.source.streamed.deinit(lent.alloc);
        lent.doc.window_lent = false;
        reading.lent = null;
    }
};

/// A stream's data unpacked (`Document.stream_bytes`), and its dictionary.
pub const StreamBytes = struct {
    bytes: []const u8,
    dict: Dict,
    /// The bytes its general filters read to unpack it (`Packed.total`).
    read: u64,
};

/// The most filters one stream is run through.
const chain_max = 8;

const Chain = struct {
    filters: [chain_max]filters.Filter = undefined,
    params: [chain_max]filters.Params = undefined,
    /// Each filter's `/DecodeParms` as given: a picture codec's, for its decoder.
    given: [chain_max]?Object = undefined,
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

/// How a stream's filters couldn't undo it (`Document.undecodable`).
const Undecodable = struct {
    failure: Failure,
    /// The most bytes it's known to fail within.
    size_max: u32,
};

/// An object stream's unpacked bytes and what its header says of them (7.5.7).
const Unpacked = struct {
    bytes: []const u8,
    /// `/First`: the offset of its first object.
    first: u32,
    /// Each object's offset after `first`, by its index.
    offsets: []const u32,
    /// Each object's number, by its index: `number_none` for none.
    numbers: []const u32,
    /// Its indexes, in the order of their numbers, the first of a number first.
    by_number: []const u32,

    /// Where object `num` is, the table placing it at `index`: where the header numbers it,
    /// the table's place or else the first; the table's when the header doesn't.
    fn position_of(unpacked: *const Unpacked, num: u32, index: u32) u32 {
        assert(unpacked.numbers.len == unpacked.offsets.len);
        assert(unpacked.by_number.len == unpacked.offsets.len);
        if (index < unpacked.numbers.len and unpacked.numbers[index] == num) return index;
        const numbers = unpacked.numbers;
        const Wanted = struct { numbers: []const u32, num: u32 };
        const wanted: Wanted = .{ .numbers = numbers, .num = num };
        const found = std.sort.lowerBound(u32, unpacked.by_number, wanted, struct {
            fn order(sought: Wanted, position: u32) std.math.Order {
                return std.math.order(sought.num, sought.numbers[position]);
            }
        }.order);
        if (found == unpacked.by_number.len) return index;
        const position = unpacked.by_number[found];
        return if (numbers[position] == num) position else index;
    }
};

/// Whether a stream is encrypted: all are but cross-reference streams and, when the
/// handler says so, the document's metadata (7.6.2).
fn encrypted_stream(dict: Dict, encrypt_metadata: bool) bool {
    const kind = (dict.get("Type") orelse return true).as_name() orelse return true;
    if (std.mem.eql(u8, kind, "XRef")) return false;
    if (std.mem.eql(u8, kind, "Metadata")) return encrypt_metadata;
    return true;
}

/// Every string in `value`, nested ones too, undone with object `number` `generation`'s
/// key: walked depth first in place, a frame for each array or dictionary it's inside.
fn decrypt_strings(
    alloc: std.mem.Allocator,
    handler: *const crypt.Handler,
    value: *Object,
    number: u32,
    generation: u16,
) Error!void {
    assert(number < xref.objects_max);
    var stack: [object.depth_max]Container = undefined;
    var depth: u32 = 0;
    var next_value: ?*Object = value;
    while (next_value) |current| {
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
            .array, .dict => {
                if (depth == stack.len) return error.Malformed;
                stack[depth] = .{ .value = current };
                depth += 1;
            },
            .null, .boolean, .integer, .real, .name, .ref => {},
        }
        assert(depth <= stack.len);
        next_value = while (depth > 0) {
            if (stack[depth - 1].next()) |item| break item;
            depth -= 1;
        } else null;
    }
}

/// An array or a dictionary being walked by `decrypt_strings`, and how far.
const Container = struct {
    value: *Object,
    /// Of its values (a dictionary's entries' values), the index of the next one.
    index: u32 = 0,

    /// Its next value, null when every one has been gone to.
    fn next(container: *Container) ?*Object {
        assert(container.value.* == .array or container.value.* == .dict);
        const at = container.index;
        const item: *Object = switch (container.value.*) {
            .array => |array| if (at < array.len) &@constCast(array)[at] else return null,
            .dict => |dict| if (at < dict.entries.len)
                &@constCast(dict.entries)[at].value
            else
                return null,
            .null, .boolean, .integer, .real, .name, .ref, .string => unreachable,
        };
        container.index += 1;
        assert(container.index > at);
        return item;
    }
};

/// What a page takes from its ancestors when it doesn't give its own (7.7.3.4).
const Inherited = struct {
    /// Read, and put over those of the nodes above kind by kind (`Document.inherit`).
    resources: ?Dict = null,
    media: ?Object = null,
    crop: ?Object = null,
    rotate: ?Object = null,
};

/// The objects a walk of the page tree has entered, by their places in the table.
const Entered = struct {
    doc: *Document,
    set: std.DynamicBitSetUnmanaged,

    fn init(doc: *Document) error{OutOfMemory}!Entered {
        const count = doc.table.entries.len;
        return .{ .doc = doc, .set = try .initEmpty(doc.alloc, count) };
    }

    /// Whether the object `reached` leads to is met for the first time, marking it: always
    /// for one given in place, as only a reference can be met again.
    fn enter(entered: *Entered, reached: Object) error{OutOfMemory}!bool {
        assert(entered.set.bit_length == entered.doc.table.entries.len);
        const last = try entered.doc.last_reference(reached);
        if (last != .ref) return true;
        const index = entered.doc.table.find(last.ref.num) orelse return true;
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

/// The kinds of resource a resource dictionary holds (7.8.3, table 33).
const resource_kinds = [_][]const u8{
    "ExtGState", "ColorSpace", "Pattern", "Shading",
    "XObject",   "Font",       "ProcSet", "Properties",
};

/// A leaf of the page tree: `/Type /Page`, or, with neither type given, no `/Kids`.
fn is_page(dict: Dict) bool {
    if (dict.get("Type")) |kind| {
        if (std.mem.eql(u8, kind.as_name() orelse "", "Page")) return true;
        if (std.mem.eql(u8, kind.as_name() orelse "", "Pages")) return false;
    }
    return dict.get("Kids") == null;
}

/// Whether `data` is a PDF: `%PDF-` within its first KB (7.5.2), or, its header lost,
/// `startxref` within its last (7.5.5).
pub fn sniff(data: []const u8) bool {
    const kept = @min(data.len, sniff_bytes);
    const head = data[0..kept];
    if (std.mem.indexOf(u8, head, "%PDF-") != null) return true;
    const tail = data[data.len - kept ..];
    assert(tail.len == head.len);
    return std.mem.indexOf(u8, tail, "startxref") != null;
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
    const pdf = try test_files.pdf(alloc, &three_pages);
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

test "a page's own resources are put over its ancestors' kind by kind, not whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bodies = three_pages;
    bodies[1] = "<< /Type /Pages /Kids [3 0 R 4 0 R] /Resources << /Font << /F1 9 0 R >> " ++
        "/XObject << /Im 9 0 R >> >> >>";
    bodies[2] = "<< /Type /Page /Resources << /XObject << >> /Own 1 >> >>";
    const doc = try Document.open(alloc, try test_files.pdf(alloc, &bodies), "");
    const own = doc.pages[0].resources;
    const its_parents = own.get("Font").?.dict;
    const its_own = own.get("XObject").?.dict;
    try std.testing.expect(its_parents.get("F1") != null);
    try std.testing.expect(its_own.get("Im") == null);
    try std.testing.expect(own.get("Own") != null);
    const giving_none = doc.pages[1].resources;
    const its_parents_own = giving_none.get("X");
    const its_grandparents = giving_none.get("Font");
    try std.testing.expect(its_parents_own != null);
    try std.testing.expect(its_grandparents != null);
}

test "a table whose numbers start one too high is repaired whole, its first object found" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &three_pages);
    const shifted = try std.mem.replaceOwned(u8, alloc, pdf, "xref\n0 7\n", "xref\n1 7\n");
    try std.testing.expect(!std.mem.eql(u8, pdf, shifted));
    var doc = try Document.open(alloc, shifted, "");
    try std.testing.expectEqual(3, doc.pages.len);
    try std.testing.expect((try doc.value(.{ .num = 1, .gen = 0 })).dict.get("Pages") != null);
}

test "a file whose header is lost opens by its table at its end, as other readers open it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &three_pages);
    const headless = try std.mem.replaceOwned(u8, alloc, pdf, "%PDF-1.4", "%       ");
    try std.testing.expect(sniff(headless));
    try std.testing.expectEqual(3, (try Document.open(alloc, headless, "")).pages.len);
    try std.testing.expect(!sniff("startx"));
    try std.testing.expect(!sniff(""));
}

test "a box past what 32 bits hold is taken as none given, so every box is finite" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bodies = three_pages;
    const past_an_f32 = "1000000000000000000000000000000000000000";
    const half_past_one = "300000000000000000000000000000000000000";
    bodies[2] = "<< /Type /Page /Parent 2 0 R " ++
        "/MediaBox [0 0 " ++ past_an_f32 ++ " " ++ past_an_f32 ++ "] >>";
    bodies[4] = "<< /Type /Page /Parent 4 0 R " ++
        "/CropBox [-" ++ half_past_one ++ " 0 " ++ half_past_one ++ " 1] >>";
    const doc = try Document.open(alloc, try test_files.pdf(alloc, &bodies), "");
    try std.testing.expectEqual(letter.width(), doc.pages[0].media.width());
    try std.testing.expectEqual(doc.pages[1].media.width(), doc.pages[1].crop.width());
    for (doc.pages) |page| {
        try std.testing.expect(std.math.isFinite(page.crop.width()));
        try std.testing.expect(std.math.isFinite(page.shown_size()[0]));
    }
}

/// The bodies of a document whose page tree is a chain of `nodes`, objects 2, 4 and so on,
/// each with one page, the object after it, and the next node.
fn test_page_chain(alloc: std.mem.Allocator, nodes: u32) ![][]const u8 {
    assert(nodes > 0);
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
    assert(bodies.items.len == 1 + 2 * nodes);
    return bodies.items;
}

/// How many pages a document of `bodies` lists.
fn test_pages_listed(alloc: std.mem.Allocator, bodies: []const []const u8) !u32 {
    const doc = try Document.open(alloc, try test_files.pdf(alloc, bodies), "");
    return @intCast(doc.pages.len);
}

test "a page tree of many nodes is read whole; one that loops back lists what it reaches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const nodes = 40;
    const bodies = try test_page_chain(alloc, nodes);
    try std.testing.expectEqual(nodes, try test_pages_listed(alloc, bodies));
    const first_page_and_node_again = "<< /Type /Pages /Kids [3 0 R 2 0 R] >>";
    bodies[bodies.len - 2] = first_page_and_node_again;
    try std.testing.expectEqual(nodes - 1, try test_pages_listed(alloc, bodies));
}

test "a page or node led to by several references, some to references, is listed once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bodies = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [5 0 R 6 0 R 3 0 R 7 0 R 4 0 R] >>",
        "<< /Type /Pages /Kids [4 0 R << /Type /Page >>] >>",
        "<< /Type /Page >>",
        "3 0 R",
        "5 0 R",
        "4 0 R",
    };
    try std.testing.expectEqual(2, try test_pages_listed(arena.allocator(), &bodies));
}

test "a page that can't be read is left out, the rest listed; a tree of a page alone is it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const nodes = 3;
    const bodies = try test_page_chain(alloc, nodes);
    bodies[2] = "<< /Type /Page ) >>";
    try std.testing.expectEqual(nodes - 1, try test_pages_listed(alloc, bodies));
    bodies[0] = "<< /Type /Catalog /Pages 5 0 R >>";
    try std.testing.expectEqual(1, try test_pages_listed(alloc, bodies));
}

test "a page nested past the deepest tree walked is left out, the rest listed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bodies = try test_page_chain(arena.allocator(), tree_depth_max + 10);
    const nodes_walked = tree_depth_max - 1;
    try std.testing.expectEqual(nodes_walked, try test_pages_listed(arena.allocator(), bodies));
}

test "a file whose table is wrong is found by scanning, a damaged one refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &three_pages);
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

/// A PDF whose object 5 is an object stream of `entries` and `packed_objects`, which its
/// table, stream object 7, says holds object 6, then the catalog, 1.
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
    const free = [3]u8{ 0, 0, 0 };
    const first_in_5 = [3]u8{ 2, 5, 0 };
    const second_in_5 = [3]u8{ 2, 5, 1 };
    const rows = [_][3]u8{
        free, second_in_5,          free,       free,
        free, .{ 1, stream_at, 0 }, first_in_5, .{ 1, table_at, 0 },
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
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_object_stream_pdf(alloc, "/N 2 /First 9 /Filter 6 0 R", test_packed);
    try std.testing.expectError(error.Malformed, Document.open(alloc, pdf, ""));
}

test "an object stream counting more objects than its bytes hold is refused" {
    const less_than_room_for_each = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(less_than_room_for_each);
    var fixed = std.heap.FixedBufferAllocator.init(less_than_room_for_each);
    const alloc = fixed.allocator();
    const pdf = try test_object_stream_pdf(alloc, "/N 8000000 /First 9", test_packed);
    try std.testing.expectError(error.Malformed, Document.open(alloc, pdf, ""));
}

test "an object numbered far past the rest takes no more room than any other" {
    const less_than_room_up_to_it = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(less_than_room_up_to_it);
    var fixed = std.heap.FixedBufferAllocator.init(less_than_room_up_to_it);
    const alloc = fixed.allocator();
    const pdf = try test_files.pdf(alloc, &three_pages);
    const far = try std.mem.replaceOwned(u8, alloc, pdf, "trailer", "8388000 1\n" ++
        "0000000009 00000 n \ntrailer");
    const doc = try Document.open(alloc, far, "");
    try std.testing.expectEqual(3, doc.pages.len);
    try std.testing.expectEqual(7, doc.table.entries.len);
}

test "a reference to a generation since deleted is to nothing, to a later one the one in use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const seven = three_pages ++ [_][]const u8{"<< /Seven true >>"};
    const plain = try test_files.pdf(alloc, &seven);
    const line_7 = std.mem.indexOf(u8, plain, "xref\n").? + "xref\n0 8\n".len + 7 * 20;
    const renewed = try std.mem.replaceOwned(u8, alloc, plain, "7 0 obj", "7 1 obj");
    @memcpy(renewed[line_7 + 11 ..][0..5], "00001");
    var doc = try Document.open(alloc, renewed, "");
    try std.testing.expect((try doc.value(.{ .num = 7, .gen = 0 })) == .null);
    try std.testing.expect((try doc.value(.{ .num = 7, .gen = 1 })) == .dict);
    try std.testing.expect((try doc.value(.{ .num = 7, .gen = 2 })) == .dict);
}

test "an object the table places where another is is found where it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &three_pages);
    const at_4 = std.mem.indexOf(u8, pdf, "4 0 obj").?;
    const line_3 = std.mem.indexOf(u8, pdf, "xref\n").? + "xref\n0 7\n".len + 3 * 20;
    const swapped = try alloc.dupe(u8, pdf);
    _ = try std.fmt.bufPrint(swapped[line_3..][0..10], "{d:0>10}", .{at_4});
    var repaired = try Document.open(alloc, swapped, "");
    try std.testing.expectEqual(3, repaired.pages.len);
    try std.testing.expect((try repaired.value(.{ .num = 3, .gen = 0 })).dict.get("Kids") == null);
}

test "a damaged file is scanned by its objects' heads alone" {
    const buffer = try std.testing.allocator.alloc(u8, 4 << 20);
    defer std.testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    const alloc = fixed.allocator();
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(alloc, "[");
    for (0..100_000) |_| try long.appendSlice(alloc, "1 ");
    try long.appendSlice(alloc, "]");
    var bodies = three_pages;
    const tree_without_object_6 = "<< /Type /Pages /Kids [5 0 R] >>";
    bodies[3] = tree_without_object_6;
    bodies[5] = long.items;
    const pdf = try test_files.pdf(alloc, &bodies);
    const lost = try std.mem.replaceOwned(u8, alloc, pdf, "startxref\n", "startxref\n9");
    const before = fixed.end_index;
    const doc = try Document.open(alloc, lost, "");
    try std.testing.expectEqual(2, doc.pages.len);
    const array_read = 100_000 * @sizeOf(Object);
    try std.testing.expect(fixed.end_index - before < array_read / 4);
}

test "an encrypted document's stream that names the Identity crypt filter is read as it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const file = @embedFile("testdata/aes_128_owner.pdf");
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

test "the scenarios' locked PDF opens with either password, and with no other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = @embedFile("../testdata/locked.pdf");
    for ([_][]const u8{ "", "wrong", "use", "users", "owne" }) |password| {
        try std.testing.expectError(error.NeedsPassword, Document.open(alloc, pdf, password));
    }
    try expect_readable(alloc, pdf, "user");
    try expect_readable(alloc, pdf, "owner");
}

test "an encrypted document's /ID given by reference is read through it, or refuses the file" {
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
    const closing = std.mem.lastIndexOf(u8, out.items, ">>").?;
    const prev = try std.fmt.allocPrint(alloc, "/Prev {s} ", .{previous});
    try out.insertSlice(alloc, closing, prev);
    assert(out.items.len > file.len);
    return out.items;
}

/// The test file's title and its page's text read back as they were written.
fn expect_readable(alloc: std.mem.Allocator, pdf: []const u8, password: []const u8) !void {
    assert(pdf.len > 0);
    var doc = try Document.open(alloc, pdf, password);
    try std.testing.expectEqual(1, doc.pages.len);
    const info = (try doc.dict_of(doc.table.trailer.get("Info"))).?;
    try std.testing.expectEqualStrings("Secret Title", (try doc.deref(info.get("Title").?)).string);
    const contents = doc.pages[0].dict.get("Contents").?;
    const stream = (try doc.stream(alloc, contents.ref)).?;
    const text = (try doc.decoded(alloc, stream, 1 << 20)).bytes;
    try std.testing.expect(std.mem.indexOf(u8, text, "(Hello noface) Tj") != null);
}

/// Whether opening `pdf` returns, opened or refused, never a crash.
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
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const most = "9223372036854775807";
    const length = try test_files.pdf(alloc, &.{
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

test "an object in an object stream numbered past any object is in none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const past = try test_files.object_stream_numbered_out(alloc);
    try expect_opens_or_refused(alloc, past);
    const last = try test_files.stream_table(alloc, &.{.{ 2, xref.objects_max - 1, 0 }});
    try expect_opens_or_refused(alloc, last);
}

test "an entry's offset past the file holds nothing, its object read as null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const info = try alloc.dupe(u8, try test_files.info_past_file(alloc));
    const head_4 = std.mem.indexOf(u8, info, "4 0 obj").?;
    const found_by_no_scan = "4 0 xbj";
    @memcpy(info[head_4..][0..found_by_no_scan.len], found_by_no_scan);
    var doc = try Document.open(alloc, info, "");
    try std.testing.expect((try doc.deref(doc.table.trailer.get("Info").?)) == .null);
}

test "objects read inside each other's reading are held to a depth, never the stack's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const deep = try test_files.object_streams_nested(alloc);
    try expect_opens_or_refused(alloc, deep);
    var doc = try Document.open_objects(alloc, deep, "");
    try std.testing.expect((try doc.value(.{ .num = 200000, .gen = 0 })) == .null);
    try std.testing.expectEqual(0, doc.nesting);
    var short = try Document.open(alloc, try test_files.object_stream_chain(alloc, 4), "");
    try std.testing.expect((try short.value(.{ .num = 200000, .gen = 0 })) == .array);
}

test "objects read too deep inside others' reading are read again from nearer the top" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const longer_than_is_read = nesting_max + 4;
    const chain = try test_files.object_stream_chain(alloc, longer_than_is_read);
    const start: Ref = .{ .num = 200000, .gen = 0 };
    const middle: Ref = .{ .num = start.num + nesting_max / 2, .gen = 0 };
    var doc = try Document.open_objects(alloc, chain, "");
    try std.testing.expect((try doc.value(start)) == .null);
    try std.testing.expect(doc.nesting_refused > 0);
    const kept_as_failed = doc.unpacked.count();
    try std.testing.expectEqual(0, kept_as_failed);
    try std.testing.expect((try doc.value(middle)) == .array);
    try std.testing.expect((try doc.value(start)) == .array);
    try std.testing.expectEqual(0, doc.nesting);
}

test "an object stream that can't be unpacked is kept as failed, not unpacked again" {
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

test "an object in an object stream is the one its header numbers so, wherever the table puts it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const header_other_way_round = "1 0 6 34 << /Type /Catalog /Pages 2 0 R >> /FlateDecode";
    const pdf = try test_object_stream_pdf(alloc, "/N 2 /First 9", header_other_way_round);
    var doc = try Document.open_objects(alloc, pdf, "");
    const catalog = try doc.dict_of(.{ .ref = .{ .num = 1, .gen = 0 } }) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(catalog.get("Pages") != null);
    const filter = try doc.value(.{ .num = 6, .gen = 0 });
    try std.testing.expectEqualStrings("FlateDecode", filter.as_name().?);
}

test "an object its object stream's header doesn't number is where the table puts it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const unnumbered = "9 0 8 34 << /Type /Catalog /Pages 2 0 R >> /FlateDecode";
    const pdf = try test_object_stream_pdf(alloc, "/N 2 /First 9", unnumbered);
    var doc = try Document.open_objects(alloc, pdf, "");
    try std.testing.expect((try doc.value(.{ .num = 6, .gen = 0 })) == .dict);
}

test "a table stream declaring more rows than its file has bytes is refused, not given room" {
    const less_than_room_for_each = try std.testing.allocator.alloc(u8, 16 << 20);
    defer std.testing.allocator.free(less_than_room_for_each);
    var fixed = std.heap.FixedBufferAllocator.init(less_than_room_for_each);
    const alloc = fixed.allocator();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file = try test_files.table_rows_unbounded(arena.allocator());
    const doc = try Document.open(alloc, file, "");
    try std.testing.expectEqual(1, doc.pages.len);
    try std.testing.expect(doc.table.entries.len < 16);
}

test "a stream's /F is a file it's kept in, no filter; an inline picture's is its filter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bodies = three_pages ++ [_][]const u8{
        "<< /F (data.bin) /DP << /Predictor 12 >> /Length 5 >>\nstream\nhello\nendstream",
    };
    var doc = try Document.open(alloc, try test_files.pdf(alloc, &bodies), "");
    const stream = (try doc.stream(alloc, .{ .num = 7, .gen = 0 })).?;
    try std.testing.expectEqualStrings("hello", (try doc.decoded(alloc, stream, 64)).bytes);
    var tokens = Lexer.init("<< /F /AHx >>", 0);
    const inline_dict = (try object.parse(alloc, &tokens)).dict;
    const unfiltered = try doc.unfiltered(alloc, inline_dict, "6869>", 64);
    try std.testing.expectEqualStrings("hi", unfiltered.bytes);
}

test "a stream's filters each count the bytes they read, the data as given and what's made" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const samples: [4096]u8 = @splat(7);
    const compressed = try test_files.flate(alloc, &samples);
    var hex: std.ArrayList(u8) = .empty;
    for (compressed) |byte| try hex.print(alloc, "{x:0>2}", .{byte});
    try hex.append(alloc, '>');
    const body = try std.fmt.allocPrint(
        alloc,
        "<< /Filter [/ASCIIHexDecode /FlateDecode] /Length {d} >>\nstream\n{s}\nendstream",
        .{ hex.items.len, hex.items },
    );
    const bodies = three_pages ++ [_][]const u8{body};
    var doc = try Document.open(alloc, try test_files.pdf(alloc, &bodies), "");
    const stream = (try doc.stream(alloc, .{ .num = 7, .gen = 0 })).?;
    var reading: Reading = undefined;
    try doc.begin_reading(alloc, stream, samples.len, &reading);
    defer reading.end();
    try std.testing.expectEqual(hex.items.len, reading.packed_data.bytes.get(.ascii_hex));
    try std.testing.expectEqual(compressed.len, reading.packed_data.bytes.get(.flate));
    const decoded = try doc.decoded(alloc, stream, samples.len);
    try std.testing.expectEqualSlices(u8, &samples, decoded.bytes);
    try std.testing.expectEqual(hex.items.len, decoded.packed_data.bytes.get(.ascii_hex));
    try std.testing.expectEqual(compressed.len, decoded.packed_data.bytes.get(.flate));
    const unpacked = (try doc.stream_bytes(alloc, .{ .num = 7, .gen = 0 }, samples.len)).?;
    try std.testing.expectEqual(hex.items.len + compressed.len, unpacked.read);
}

test "a page tree's shared kids are read once: a page listed once, a shared array passed" {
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
    const node_format = "<< /Type /Pages /Kids [{s}] >>";
    const root = try std.fmt.allocPrint(alloc, node_format, .{node_refs.items});
    try bodies.append(alloc, root);
    try bodies.append(alloc, try std.fmt.allocPrint(alloc, "[{s}]", .{page_refs.items}));
    for (0..nodes) |_| try bodies.append(alloc, "<< /Type /Pages /Kids 3 0 R >>");
    for (0..pages) |_| try bodies.append(alloc, "<< /Type /Page >>");
    const shared = try test_files.pdf(alloc, bodies.items);
    try std.testing.expectEqual(pages, (try Document.open(alloc, shared, "")).pages.len);
    const array_of_its_own = try std.fmt.allocPrint(alloc, node_format, .{page_refs.items});
    for (bodies.items[3..][0..nodes]) |*body| body.* = array_of_its_own;
    const doc = try Document.open(alloc, try test_files.pdf(alloc, bodies.items), "");
    try std.testing.expectEqual(pages, doc.pages.len);
}

test "an encrypted file's object holding many arrays or strings side by side is read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const file = @embedFile("testdata/rc4_40_owner.pdf");
    const side_by_side = 2 * object.depth_max;
    var widths: std.ArrayList(u8) = .empty;
    try widths.append(alloc, '[');
    for (0..side_by_side) |i| try widths.print(alloc, "{d} [500] ", .{i});
    try widths.append(alloc, ']');
    var doc = try Document.open(alloc, try test_update(alloc, file, 8, widths.items), "");
    const read = try doc.value(.{ .num = 8, .gen = 0 });
    try std.testing.expect(read == .array);
    try std.testing.expectEqual(2 * side_by_side, read.array.len);
}

test "an AES file's string that isn't whole blocks loses that string, not its object" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const file = @embedFile("testdata/aes_128_owner.pdf");
    const catalog = "<< /Type /Catalog /Pages 2 0 R /Lang (en-US-x-written-plain) >>";
    const updated = try test_update(alloc, file, 3, catalog);
    const doc = try Document.open(alloc, updated, "");
    try std.testing.expectEqual(1, doc.pages.len);
}

/// `file`, a test file of objects 1 to 7, the catalog 3, with an update after it
/// giving object `num` the body `body`.
fn test_update(alloc: std.mem.Allocator, file: []const u8, num: u32, body: []const u8) ![]u8 {
    const previous = std.mem.lastIndexOf(u8, file, "\nxref\n").? + 1;
    const trailer_at = std.mem.lastIndexOf(u8, file, "trailer").?;
    const open = std.mem.indexOfPos(u8, file, trailer_at, "<<").? + "<<".len;
    const close = std.mem.lastIndexOf(u8, file, ">>").?;
    const entries = try std.mem.replaceOwned(u8, alloc, file[open..close], "/Size 8", "");
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, file);
    const object_at = out.items.len;
    try out.print(alloc, "{d} 0 obj\n{s}\nendobj\n", .{ num, body });
    const update_at = out.items.len;
    try out.print(alloc, "xref\n{d} 1\n{d:0>10} 00000 n \ntrailer\n<< /Size 9 {s} /Prev {d} >>\n" ++
        "startxref\n{d}\n%%EOF\n", .{ num, object_at, entries, previous, update_at });
    return out.items;
}
