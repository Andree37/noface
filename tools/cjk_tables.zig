//! Makes the tables noface reads Chinese, Japanese and Korean PDF text by, in
//! src/pdf/cjk/: each CMap the standard predefines (src/pdf/cjk.zig `predefined`), from
//! Adobe's cmap-resources, stored as what it changes of its base's
//! (src/pdf/cmap.zig `table_bytes`); and each collection's CIDs' characters, from
//! Adobe's mapping-resources-pdf (`Adobe-Japan1-UCS2`), the first character of each as
//! a little-endian u32 by CID, 0 for one of none. Read by noface's own readers of a
//! PDF's CMaps (cmap.zig `read`, text_font.zig `read_cmap`), so the tables say what
//! the files would if a PDF embedded them.
//!
//! Usage: cjk_tables <cmap-resources> <mapping-resources-pdf> <out dir>
//! Built for this computer by `zig build host-tools`, into zig-out/bin.
const std = @import("std");
const core = @import("core");
const assert = std.debug.assert;
const cmap = core.pdf_cmap;
const cjk = core.pdf_cjk;
const text_font = core.pdf_text_font;
const CidRange = cmap.CidRange;

/// The largest file read: Adobe's largest CMap is a third of a megabyte.
const file_bytes_max = 4 << 20;
/// The supplements a collection's folder may be numbered with (`Adobe-Japan1-7`).
const supplements_max = 32;
/// The most codes a CMap and its base map between them: past any of Adobe's.
const codes_max = 1 << 20;

const Paths = struct { cmaps: []const u8, mapping: []const u8, out: []const u8 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 4) {
        std.debug.print("usage: cjk_tables <cmap-resources> <mapping-resources-pdf> <out>\n", .{});
        std.process.exit(2);
    }
    assert(args.len == 4);
    const io = init.io;
    const paths: Paths = .{ .cmaps = args[1], .mapping = args[2], .out = args[3] };
    for (cjk.predefined) |named| {
        const effective = try read_effective(gpa, io, paths.cmaps, named);
        const base: ?cmap.Cmap = if (named.base) |base_name|
            try read_effective(gpa, io, paths.cmaps, cjk.predefined[cjk.index_of(base_name).?])
        else
            null;
        const ranges = try changes(gpa, &effective, if (base) |*given| given else null);
        const spaces = try unique_spaces(gpa, effective.spaces[0..effective.spaces_count]);
        // A CMap stored whole maps codes; one stored as changes may change none
        if (named.base == null) assert(ranges.len > 0);
        const bytes = try cmap.table_bytes(gpa, spaces, effective.writing, ranges);
        try write(gpa, io, paths.out, named.name, bytes);
    }
    inline for (comptime std.enums.values(cjk.Ordering)) |ordering| {
        const name = comptime ordering.ucs2_name();
        const path = try std.fs.path.join(gpa, &.{ paths.mapping, "pdf2unicode", name });
        const text = try read_file(gpa, io, path);
        try write(gpa, io, paths.out, name, try chars_table(gpa, text));
    }
}

/// CMap `named` as a PDF reader reads it: its own file read after the files it says it
/// uses (`usecmap`), which it changes, its codespaces and ranges with theirs.
fn read_effective(
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    named: cjk.Predefined,
) !cmap.Cmap {
    var text: []const u8 = "";
    var name = named.name;
    for (0..cjk.depth_max + 1) |_| {
        const own = try read_file(gpa, io, try cmap_path(gpa, io, root, named.ordering, name));
        // Of the collection it's listed with
        const ordering = try std.fmt.allocPrint(gpa, "/Ordering ({s})", .{named.ordering.name()});
        if (std.mem.indexOf(u8, own, ordering) == null) return error.OtherCollection;
        text = try std.mem.concat(gpa, u8, &.{ own, "\n", text });
        name = used(own) orelse break;
    } else return error.UsesTooDeep;
    const read = try cmap.read(gpa, text);
    if (read.cids != .ranges) return error.NoRanges;
    assert(read.spaces_count > 0); // A CMap read with ranges names its codespaces
    if (std.mem.endsWith(u8, named.name, "-V")) assert(read.writing == .vertical);
    return read;
}

/// The CMap `text` says it uses (`/Name usecmap`); null for none.
fn used(text: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, text, " usecmap") orelse return null;
    const slash = std.mem.lastIndexOfScalar(u8, text[0..at], '/') orelse return null;
    assert(slash < at);
    return text[slash + 1 .. at];
}

/// Where CMap `name` of `ordering` is: in its collection's folder, numbered with
/// the supplement it's at (`Adobe-Japan1-7/CMap/`).
fn cmap_path(
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    ordering: cjk.Ordering,
    name: []const u8,
) ![]const u8 {
    assert(name.len > 0);
    assert(root.len > 0);
    for (0..supplements_max) |supplement| {
        const named = .{ ordering.name(), supplement };
        const folder = try std.fmt.allocPrint(gpa, "Adobe-{s}-{d}", named);
        const path = try std.fs.path.join(gpa, &.{ root, folder, "CMap", name });
        std.Io.Dir.cwd().access(io, path, .{}) catch continue;
        return path;
    }
    return error.NoSuchCMap;
}

/// The ranges `child` is stored as: all of its own, or where `base` is given, those of
/// its codes it maps otherwise than `base` does, 0 for a code it maps none, merged
/// where they run on.
fn changes(
    gpa: std.mem.Allocator,
    child: *const cmap.Cmap,
    base: ?*const cmap.Cmap,
) ![]const CidRange {
    assert(child.cids == .ranges);
    const own = child.cids.ranges;
    const given = base orelse return own;
    assert(given.cids == .ranges);
    var single: std.ArrayList(CidRange) = .empty;
    var looked: u32 = 0;
    for ([_][]const CidRange{ own, given.cids.ranges }) |ranges| {
        for (ranges) |range| {
            for (range.first..@as(u64, range.last) + 1) |code_wide| {
                looked += 1;
                if (looked > codes_max) return error.TooManyCodes;
                const code: u32 = @intCast(code_wide);
                const selected = cmap.found(own, code) orelse 0;
                if (selected == (cmap.found(given.cids.ranges, code) orelse 0)) continue;
                try single.append(gpa, .{ .first = code, .last = code, .cid = selected });
            }
        }
    }
    std.mem.sort(CidRange, single.items, {}, first_less);
    var merged: std.ArrayList(CidRange) = .empty;
    for (single.items) |one| {
        if (merged.items.len > 0) {
            const last = &merged.items[merged.items.len - 1];
            if (last.last == one.first) continue; // Found from both: once
            const runs_on = last.cid != 0 and last.cid + (last.last - last.first) + 1 == one.cid;
            if (last.last + 1 == one.first and runs_on) {
                last.last = one.first;
                continue;
            }
        }
        try merged.append(gpa, one);
    }
    for (merged.items[1..], merged.items[0 .. merged.items.len - 1]) |after, before| {
        assert(before.last < after.first);
    }
    return merged.items;
}

fn first_less(_: void, left: CidRange, right: CidRange) bool {
    return left.first < right.first;
}

/// `spaces` each kept once: a CMap read after the one it uses names theirs again.
fn unique_spaces(gpa: std.mem.Allocator, spaces: []const cmap.Space) ![]const cmap.Space {
    assert(spaces.len > 0);
    var kept: std.ArrayList(cmap.Space) = .empty;
    for (spaces) |space| {
        const seen = for (kept.items) |other| {
            if (std.meta.eql(other, space)) break true;
        } else false;
        if (!seen) try kept.append(gpa, space);
    }
    assert(kept.items.len > 0);
    return kept.items;
}

/// A collection's map of CIDs to Unicode (a `ToUnicode` CMap) as a table: the first
/// character of each CID, little-endian, up to the last it maps. A CID Adobe maps to
/// U+FFFD, the replacement character (`.notdef`, and those Unicode has no character
/// for), stands for none.
fn chars_table(gpa: std.mem.Allocator, text: []const u8) ![]const u8 {
    var map: text_font.Map = .empty;
    try text_font.read_cmap(gpa, text, &map, &cmap.Cmap.identity);
    if (map.count() == 0) return error.NoCharacters;
    var last: u32 = 0;
    var keys = map.keyIterator();
    for (0..map.count()) |_| last = @max(last, keys.next().?.*);
    const table = try gpa.alloc(u8, (@as(u64, last) + 1) * @sizeOf(u32));
    @memset(table, 0);
    var entries = map.iterator();
    for (0..map.count()) |_| {
        const entry = entries.next().?;
        const chars = entry.value_ptr.slice();
        if (chars.len == 0 or chars[0] == replacement) continue;
        std.mem.writeInt(u32, table[entry.key_ptr.* * @sizeOf(u32) ..][0..4], chars[0], .little);
    }
    assert(table.len % @sizeOf(u32) == 0);
    assert(entries.next() == null);
    return table;
}

/// Unicode's replacement character, for one it hasn't.
const replacement = 0xfffd;

fn read_file(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(file_bytes_max));
}

/// `bytes` written as `<out>/<name>.table`.
fn write(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: []const u8,
    name: []const u8,
    bytes: []const u8,
) !void {
    assert(name.len > 0);
    const file_name = try std.fmt.allocPrint(gpa, "{s}.table", .{name});
    const path = try std.fs.path.join(gpa, &.{ out, file_name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

test "a CMap is stored as the codes it maps otherwise than its base, merged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const base = try cmap.read(gpa, "begincodespacerange <0000> <ffff> endcodespacerange " ++
        "1 begincidrange <0010> <0020> 100 endcidrange");
    const child = try cmap.read(gpa, "begincodespacerange <0000> <ffff> endcodespacerange " ++
        "2 begincidrange <0010> <0013> 100 <0014> <0016> 900 endcidrange " ++
        "1 begincidchar <0030> 5 endcidchar");
    const stored = try changes(gpa, &child, &base);
    const want = [_]CidRange{
        .{ .first = 0x14, .last = 0x16, .cid = 900 },
        .{ .first = 0x17, .last = 0x17, .cid = 0 },
        .{ .first = 0x18, .last = 0x18, .cid = 0 },
        .{ .first = 0x19, .last = 0x19, .cid = 0 },
        .{ .first = 0x1a, .last = 0x1a, .cid = 0 },
        .{ .first = 0x1b, .last = 0x1b, .cid = 0 },
        .{ .first = 0x1c, .last = 0x1c, .cid = 0 },
        .{ .first = 0x1d, .last = 0x1d, .cid = 0 },
        .{ .first = 0x1e, .last = 0x1e, .cid = 0 },
        .{ .first = 0x1f, .last = 0x1f, .cid = 0 },
        .{ .first = 0x20, .last = 0x20, .cid = 0 },
        .{ .first = 0x30, .last = 0x30, .cid = 5 },
    };
    try std.testing.expectEqualSlices(CidRange, &want, stored);
    try std.testing.expectEqualStrings("UniJIS-UCS2-H", used("/UniJIS-UCS2-H usecmap").?);
}
