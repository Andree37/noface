//! The lists open in a chapter's markup (HTML, 4.4.5 to 4.4.8), and the marker each of
//! their items gets: its number or bullet (text/list_marker.zig), as HTML counts them.
const std = @import("std");
const assert = std.debug.assert;
const xml = @import("../base/xml.zig");
const list_marker = @import("../text/list_marker.zig");
const styles = @import("styles.zig");

/// Lists one inside the other that are numbered; the items of one deeper have no marker.
const lists_max = 16;

/// Whether `name` is a list's element.
pub fn is_list(name: []const u8) bool {
    return std.mem.eql(u8, name, "ol") or std.mem.eql(u8, name, "ul");
}

pub const Lists = struct {
    open_lists: [lists_max]List = undefined,
    /// How many are open, those past `lists_max` counted alone.
    depth: u32 = 0,

    /// Goes into the list `tag` opens.
    pub fn open(l: *Lists, tag: *const xml.Tag) void {
        assert(is_list(tag.name));
        if (l.depth < lists_max) l.open_lists[l.depth] = .of(tag);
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
    pub fn item(l: *Lists, tag: *const xml.Tag, marks: styles.Marks) ?list_marker.Marker {
        assert(std.mem.eql(u8, tag.name, "li"));
        if (l.depth == 0 or l.depth > lists_max) return null;
        const list = &l.open_lists[l.depth - 1];
        const before = list.next;
        const marker = list.item(tag, marks);
        if (marker) |m| assert(m.number == before or number_in(tag, "value") != null);
        return marker;
    }
};

/// A list open: how its items are marked, and the number its next item has.
const List = struct {
    /// By its tag; null for one whose items have no marker.
    style: ?list_marker.Style,
    next: i32,
    /// From an item's number to the next's: down, for a reversed list.
    step: i32,

    /// The list `tag` opens (HTML, 4.4.5 to 4.4.6). A reversed one that gives no first number
    /// counts from how many items it holds, not known as it opens: they have no marker.
    fn of(tag: *const xml.Tag) List {
        const ordered = std.mem.eql(u8, tag.name, "ol");
        assert(ordered or std.mem.eql(u8, tag.name, "ul"));
        const start = number_in(tag, "start");
        const reversed = ordered and xml.attribute(tag.attributes, "reversed") != null;
        const uncounted = reversed and start == null;
        const list: List = .{
            .style = if (uncounted) null else marker_style(tag, ordered),
            .next = start orelse 1,
            .step = if (reversed) -1 else 1,
        };
        if (uncounted) assert(list.style == null);
        return list;
    }

    /// The marker of the item `tag` opens, its own number (`value`) where it gives one.
    fn item(l: *List, tag: *const xml.Tag, marks: styles.Marks) ?list_marker.Marker {
        assert(std.mem.eql(u8, tag.name, "li"));
        assert(l.step != 0);
        const number = number_in(tag, "value") orelse l.next;
        l.next = number +| l.step;
        const tagged = l.style orelse return null;
        const style = switch (marks) {
            .tagged => tagged,
            .none => return null,
            .style => |named| named,
        };
        return .{ .style = style, .number = number };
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

test "a reversed list counts down from its start, and without one has no markers" {
    var lists: Lists = .{};
    const item: xml.Tag = .{ .name = "li", .attributes = "", .self_closing = false };
    const from_three: xml.Tag = .{
        .name = "ol",
        .attributes = " reversed='' start='3'",
        .self_closing = false,
    };
    lists.open(&from_three);
    for ([_]i32{ 3, 2, 1 }) |number| {
        try std.testing.expectEqual(number, lists.item(&item, .tagged).?.number);
    }
    lists.close();
    const uncounted: xml.Tag = .{
        .name = "ol",
        .attributes = " reversed=''",
        .self_closing = false,
    };
    lists.open(&uncounted);
    try std.testing.expectEqual(null, lists.item(&item, .tagged));
}
