//! The lists open in a chapter's markup (HTML, 4.4.5 to 4.4.8), and the marker each of
//! their items gets: its number or bullet (text/list_marker.zig), as HTML counts them.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const list_marker = @import("../text/list_marker.zig");
const book = @import("../model/book.zig");
const shelves = @import("shelves.zig");
const styles = @import("styles.zig");

/// Lists one inside the other that are numbered; the items of one deeper have no marker.
const lists_max = 16;

/// Whether `name` is a list's element.
pub fn is_list(name: []const u8) bool {
    return std.mem.eql(u8, name, "ol") or std.mem.eql(u8, name, "ul");
}

/// An item's marker, and the reversed list whose count, once known, is added to its number.
pub const Numbered = struct { marker: list_marker.Marker, over: ?u32 };

/// How many items each of a chapter's reversed lists without a first number holds (HTML,
/// 4.4.5), and the paragraphs whose markers count down from it.
pub const Counts = struct {
    /// By list, in the order they opened.
    items: std.ArrayList(u32) = .empty,
    waiting: std.ArrayList(Waiting) = .empty,

    const Waiting = struct { paragraph: u32, list: u32 };

    /// Another list to count, none of its items read yet; its place among them.
    fn add(c: *Counts, alloc: std.mem.Allocator) error{OutOfMemory}!u32 {
        const list: u32 = @intCast(c.items.items.len);
        try c.items.append(alloc, 0);
        assert(c.items.items.len == list + 1);
        return list;
    }

    /// The marker of `paragraph`, just made, waits for the count of `list`.
    pub fn wait(
        c: *Counts,
        alloc: std.mem.Allocator,
        paragraph: u32,
        list: u32,
    ) error{OutOfMemory}!void {
        assert(list < c.items.items.len);
        assert(c.items.items[list] > 0);
        try c.waiting.append(alloc, .{ .paragraph = paragraph, .list = list });
    }

    /// The chapter has ended, and every count is known: the markers waiting in `made` get
    /// their numbers.
    pub fn settle(c: *Counts, made: *shelves.Shelves) void {
        assert(c.waiting.items.len <= made.count);
        for (c.waiting.items) |waiting| {
            const marker = &made.at(waiting.paragraph).marker.?;
            marker.number +|= std.math.lossyCast(i32, c.items.items[waiting.list]);
        }
        c.waiting.clearRetainingCapacity();
        c.items.clearRetainingCapacity();
        assert(c.waiting.items.len == 0);
    }
};

pub const Lists = struct {
    open_lists: [lists_max]List = undefined,
    /// How many are open, those past `lists_max` counted alone.
    depth: u32 = 0,

    /// Goes into the list `tag` opens, among `counts` when its items must be counted.
    pub fn open(
        l: *Lists,
        alloc: std.mem.Allocator,
        counts: *Counts,
        tag: *const xml.Tag,
    ) error{OutOfMemory}!void {
        assert(is_list(tag.name));
        if (l.depth < lists_max) l.open_lists[l.depth] = try .of(alloc, counts, tag);
        l.depth += 1;
        assert(l.depth > 0);
    }

    /// Comes out of the innermost; a stray closing tag, with none open, does nothing.
    pub fn close(l: *Lists) void {
        const before = l.depth;
        if (l.depth > 0) l.depth -= 1;
        assert(l.depth <= before);
    }

    /// The marker of the item `tag` opens in the innermost list, which counts it, its
    /// style saying `marks`; null for one with none, or outside any.
    pub fn item(
        l: *Lists,
        counts: *Counts,
        tag: *const xml.Tag,
        marks: styles.Marks,
    ) ?Numbered {
        assert(std.mem.eql(u8, tag.name, "li"));
        if (l.depth == 0 or l.depth > lists_max) return null;
        const list = &l.open_lists[l.depth - 1];
        const before = list.next;
        const numbered = list.item(counts, tag, marks) orelse return null;
        assert(numbered.marker.number == before or number_in(tag, "value") != null);
        return numbered;
    }
};

/// A list open: how its items are marked, and the number its next item has.
const List = struct {
    /// By its tag.
    style: list_marker.Style,
    next: i32,
    /// Its place in `Counts`, when its items are counted.
    counted: ?u32,
    /// The count `next` is over, till an item gives its own number.
    over: ?u32,
    /// From an item's number to the next's: down, for a reversed list.
    step: i32,

    /// The list `tag` opens (HTML, 4.4.5 to 4.4.6).
    fn of(
        alloc: std.mem.Allocator,
        counts: *Counts,
        tag: *const xml.Tag,
    ) error{OutOfMemory}!List {
        const ordered = std.mem.eql(u8, tag.name, "ol");
        assert(ordered or std.mem.eql(u8, tag.name, "ul"));
        const start = number_in(tag, "start");
        const reversed = ordered and xml.attribute(tag.attributes, "reversed") != null;
        const counted = if (reversed and start == null) try counts.add(alloc) else null;
        if (counted) |list| assert(counts.items.items[list] == 0);
        const first: i32 = if (counted == null) 1 else 0;
        return .{
            .style = marker_style(tag, ordered),
            .next = start orelse first,
            .counted = counted,
            .over = counted,
            .step = if (reversed) -1 else 1,
        };
    }

    /// The marker of the item `tag` opens, its own number (`value`) where it gives one.
    fn item(l: *List, counts: *Counts, tag: *const xml.Tag, marks: styles.Marks) ?Numbered {
        assert(std.mem.eql(u8, tag.name, "li"));
        assert(l.step != 0);
        if (l.counted) |list| counts.items.items[list] += 1;
        const own = number_in(tag, "value");
        if (own != null) l.over = null;
        const number = own orelse l.next;
        l.next = number +| l.step;
        const style = switch (marks) {
            .tagged => l.style,
            .none => return null,
            .style => |named| named,
        };
        return .{ .marker = .{ .style = style, .number = number }, .over = l.over };
    }
};

/// The whole number `tag`'s attribute `name` gives, or null for none, or for no number.
fn number_in(tag: *const xml.Tag, name: []const u8) ?i32 {
    const written = xml.attribute(tag.attributes, name) orelse return null;
    assert(written.len <= tag.attributes.len);
    return std.fmt.parseInt(i32, std.mem.trim(u8, written, xml.whitespace), 10) catch null;
}

/// How a list's items are marked by its tag: as its `type` says, else numbers for an
/// ordered list and bullets for any other.
fn marker_style(tag: *const xml.Tag, ordered: bool) list_marker.Style {
    assert(tag.name.len > 0);
    const plain: list_marker.Style = if (ordered) .decimal else .bullet;
    const kind = xml.attribute(tag.attributes, "type") orelse return plain;
    return marker_types.get(kind) orelse plain;
}

/// `ol`'s `type` (HTML, 4.4.5), its case told apart.
const marker_types = std.StaticStringMap(list_marker.Style).initComptime(.{
    .{ "1", .decimal },     .{ "a", .lower_alpha }, .{ "A", .upper_alpha },
    .{ "i", .lower_roman }, .{ "I", .upper_roman },
});

fn test_paragraph(made: *shelves.Shelves, alloc: std.mem.Allocator, numbered: Numbered) !u32 {
    const paragraph: book.Paragraph = .{ .text = "", .marker = numbered.marker };
    return made.append(alloc, paragraph);
}

test "a reversed list counts down from its start, or else from how many items it holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const item: xml.Tag = .{ .name = "li", .attributes = "", .self_closing = false };
    const chapters = 2;
    var counts: Counts = .{};
    var made: shelves.Shelves = .{};
    for (0..chapters) |_| {
        for ([_][]const u8{ " reversed start='3'", " reversed", " reversed=''" }) |attributes| {
            var lists: Lists = .{};
            const first = made.count;
            const list: xml.Tag =
                .{ .name = "ol", .attributes = attributes, .self_closing = false };
            try lists.open(alloc, &counts, &list);
            for (0..3) |_| {
                const numbered = lists.item(&counts, &item, .tagged).?;
                const index = try test_paragraph(&made, alloc, numbered);
                if (numbered.over) |over| try counts.wait(alloc, index, over);
            }
            counts.settle(&made);
            for ([_]i32{ 3, 2, 1 }, first..) |number, at| {
                try std.testing.expectEqual(number, made.at(@intCast(at)).marker.?.number);
            }
        }
    }
}
