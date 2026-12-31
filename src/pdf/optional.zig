//! Optional content (ISO 32000-1, 8.11): which groups of a page's content are shown, as
//! the document's default configuration sets them for a viewer, and whether content marked
//! as a group's, or as a membership dictionary's, is shown by them. What isn't shown is
//! neither drawn nor read as the page's text (walk.zig).
const std = @import("std");
const assert = std.debug.assert;
const object = @import("object.zig");
const document = @import("document.zig");
const test_files = @import("test_files.zig");
const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;

/// How deep visibility expressions nest in each other at most (8.11.2.2, table 99): a
/// deeper one is taken as not given.
const expression_depth_max = 16;
/// The most operands and terms' ends a visibility expression is read through: a longer
/// one, or one whose arrays refer to each other over and over, is taken as not given.
const expression_steps_max = 4096;

/// What a membership dictionary's `/P` asks of its groups (8.11.2.2, table 99).
const Policy = enum { all_on, any_on, any_off, all_off };

/// A visibility expression's operator (8.11.2.2, table 99): `/And`, `/Or`, `/Not`.
const Operator = enum { conjunction, disjunction, negation };

/// A visibility expression being read.
const Term = struct {
    operator: Operator,
    operands: []const Object,
    /// The next operand to read.
    next: u32 = 0,
    /// What those read so far make.
    value: bool,

    /// The term `array` gives, `[/And …]`, `[/Or …]` or `[/Not …]`; null for another.
    fn of(array: []const Object) ?Term {
        if (array.len == 0) return null;
        const name = array[0].as_name() orelse return null;
        const operator = operator_named(name) orelse return null;
        const of_no_operands = operator == .conjunction;
        const term: Term = .{
            .operator = operator,
            .operands = array[1..],
            .value = of_no_operands,
        };
        assert(term.operands.len + 1 == array.len);
        assert(term.next == 0);
        return term;
    }

    /// The term with the value of the operand last read taken in.
    fn take(term: *Term, operand: bool) void {
        assert(term.next <= term.operands.len);
        assert(term.next > 0);
        term.value = switch (term.operator) {
            .conjunction => term.value and operand,
            .disjunction => term.value or operand,
            .negation => operand,
        };
    }

    /// What the term makes, its operands all read.
    fn result(term: *const Term) bool {
        assert(term.next == term.operands.len);
        return if (term.operator == .negation) !term.value else term.value;
    }
};

/// The groups' states the document's default configuration (8.11.4.3, its `/D`) sets,
/// as a viewer shows them: each group by its object's number.
pub const Groups = struct {
    /// Whether a group the configuration doesn't name is shown: not when its
    /// `/BaseState` is `/OFF`.
    shown_by_default: bool = true,
    /// The groups set by name: its `/OFF` groups when they're shown by default, its
    /// `/ON` ones when not, and those its usage for viewing sets (`/AS`, 8.11.4.4).
    states: std.AutoHashMapUnmanaged(u32, bool) = .empty,

    /// How many objects the document's table has.
    objects: u64 = 0,

    /// What holds between calls: no more groups set than the document has objects.
    pub fn invariants(groups: *const Groups) void {
        assert(groups.states.count() <= groups.objects);
    }

    /// The document's default configuration, read into `work`.
    pub fn read(doc: *Document, work: std.mem.Allocator) document.Error!Groups {
        var groups: Groups = .{ .objects = doc.table.entries.len };
        const catalog = try doc.dict_of(doc.table.trailer.get("Root")) orelse return groups;
        const properties = try doc.dict_of(catalog.get("OCProperties")) orelse return groups;
        const config = try doc.dict_of(properties.get("D")) orelse return groups;
        groups.shown_by_default = try state_named(doc, config.get("BaseState")) orelse true;
        const listed = if (groups.shown_by_default) "OFF" else "ON";
        const named = try doc.deref(config.get(listed) orelse .null);
        const state = !groups.shown_by_default;
        if (named == .array) {
            for (named.array) |group| {
                const num = group_number(doc, group) orelse continue;
                try groups.states.put(work, num, state);
            }
            assert(groups.states.count() <= named.array.len);
        }
        try groups.read_usage(doc, work, config);
        groups.invariants();
        return groups;
    }

    /// The number of the group `given` refers to; null for one not given by reference, or
    /// of a number the document's table hasn't, which is no object (7.3.10).
    fn group_number(doc: *const Document, given: Object) ?u32 {
        assert(doc.table.nums.len == doc.table.entries.len);
        if (given != .ref) return null;
        const index = doc.table.find(given.ref.num) orelse return null;
        assert(index < doc.table.entries.len);
        return given.ref.num;
    }

    /// The states the configuration's usage for viewing sets (`/AS`, 8.11.4.4): each
    /// group its `/View` usage names, by its `/ViewState`.
    fn read_usage(
        groups: *Groups,
        doc: *Document,
        work: std.mem.Allocator,
        config: Dict,
    ) document.Error!void {
        groups.invariants();
        const applications = try doc.deref(config.get("AS") orelse .null);
        if (applications != .array) return;
        for (applications.array) |given| {
            const application = try doc.dict_of(given) orelse continue;
            if (!try names(doc, application.get("Event"), "View")) continue;
            if (!try lists(doc, application.get("Category"), "View")) continue;
            const listed = try doc.deref(application.get("OCGs") orelse .null);
            if (listed != .array) continue;
            for (listed.array) |group| {
                const num = group_number(doc, group) orelse continue;
                const state = try view_state(doc, group) orelse continue;
                try groups.states.put(work, num, state);
            }
        }
        groups.invariants();
    }

    /// Whether content marked with `entry` is shown: a group as its state is, a
    /// membership dictionary as its groups make it (8.11.2), and what names no group is.
    pub fn shown(groups: *const Groups, doc: *Document, entry: Object) document.Error!bool {
        groups.invariants();
        const dict = try doc.dict_of(entry) orelse return true;
        const kind = try doc.deref(dict.get("Type") orelse .null);
        const membership = std.mem.eql(u8, kind.as_name() orelse "", "OCMD");
        if (!membership) return groups.group_shown(entry);
        assert(dict.entries.len > 0);
        if (dict.get("VE")) |expression| {
            if (try groups.expression_shown(doc, expression)) |answer| return answer;
        }
        return groups.members_shown(doc, dict);
    }

    /// Whether group `entry`, as it's named (by reference), is shown.
    fn group_shown(groups: *const Groups, entry: Object) bool {
        if (entry != .ref) return groups.shown_by_default;
        return groups.states.get(entry.ref.num) orelse groups.shown_by_default;
    }

    /// Whether membership dictionary `dict` is shown by its groups (`/OCGs`) as its
    /// policy (`/P`) asks; shown when it names none, which then has no effect.
    fn members_shown(groups: *const Groups, doc: *Document, dict: Dict) document.Error!bool {
        groups.invariants();
        const given = dict.get("OCGs") orelse return true;
        const value = try doc.deref(given);
        const one_group = [_]Object{given};
        const members: []const Object = if (value == .array) value.array else &one_group;
        var on: u32 = 0;
        var off: u32 = 0;
        for (members) |member| {
            const is_group = try doc.dict_of(member) != null;
            if (!is_group) continue;
            if (groups.group_shown(member)) on += 1 else off += 1;
        }
        if (on + off == 0) return true;
        assert(on + off <= members.len);
        const policy = try policy_of(doc, dict.get("P"));
        return switch (policy) {
            .all_on => off == 0,
            .any_on => on > 0,
            .any_off => off > 0,
            .all_off => on == 0,
        };
    }

    /// What visibility expression `given` makes (8.11.2.2), read with an explicit stack
    /// of fixed depth; null for one that isn't one, too deep or too long.
    fn expression_shown(
        groups: *const Groups,
        doc: *Document,
        given: Object,
    ) document.Error!?bool {
        groups.invariants();
        const root = try doc.deref(given);
        if (root != .array) return null;
        var stack: [expression_depth_max]Term = undefined;
        stack[0] = Term.of(root.array) orelse return null;
        var depth: u32 = 1;
        for (0..expression_steps_max) |_| {
            assert(depth <= expression_depth_max);
            const top = &stack[depth - 1];
            if (top.next == top.operands.len) {
                const value = top.result();
                depth -= 1;
                if (depth == 0) return value;
                stack[depth - 1].take(value);
                continue;
            }
            const operand = top.operands[top.next];
            top.next += 1;
            const value = try doc.deref(operand);
            if (value == .array) {
                if (depth == expression_depth_max) return null;
                stack[depth] = Term.of(value.array) orelse return null;
                depth += 1;
            } else if (value == .dict) {
                top.take(groups.group_shown(operand));
            }
        }
        assert(depth > 0);
        return null;
    }
};

/// The operator a visibility expression's first item names (8.11.2.2, table 99).
fn operator_named(name: []const u8) ?Operator {
    if (std.mem.eql(u8, name, "And")) return .conjunction;
    if (std.mem.eql(u8, name, "Or")) return .disjunction;
    if (std.mem.eql(u8, name, "Not")) return .negation;
    return null;
}

/// A membership dictionary's policy `given` (`/P`): `/AnyOn` when it gives none.
fn policy_of(doc: *Document, given: ?Object) document.Error!Policy {
    const name = (try doc.deref(given orelse .null)).as_name() orelse return .any_on;
    if (std.mem.eql(u8, name, "AllOn")) return .all_on;
    if (std.mem.eql(u8, name, "AnyOff")) return .any_off;
    if (std.mem.eql(u8, name, "AllOff")) return .all_off;
    return .any_on;
}

/// Group `group`'s state for viewing (`/Usage /View /ViewState`, 8.11.4.4, table 103);
/// null when it gives none.
fn view_state(doc: *Document, group: Object) document.Error!?bool {
    const dict = try doc.dict_of(group) orelse return null;
    const usage = try doc.dict_of(dict.get("Usage")) orelse return null;
    const view = try doc.dict_of(usage.get("View")) orelse return null;
    return state_named(doc, view.get("ViewState"));
}

/// The state `given` names, `/ON` or `/OFF`; null for another.
fn state_named(doc: *Document, given: ?Object) document.Error!?bool {
    if (try names(doc, given, "ON")) return true;
    if (try names(doc, given, "OFF")) return false;
    return null;
}

/// Whether `given` is the name `wanted`.
fn names(doc: *Document, given: ?Object, wanted: []const u8) document.Error!bool {
    assert(wanted.len > 0);
    const name = (try doc.deref(given orelse .null)).as_name() orelse return false;
    return std.mem.eql(u8, name, wanted);
}

/// Whether `given` is an array naming `wanted`.
fn lists(doc: *Document, given: ?Object, wanted: []const u8) document.Error!bool {
    assert(wanted.len > 0);
    const list = try doc.deref(given orelse .null);
    if (list != .array) return false;
    for (list.array) |item| if (try names(doc, item, wanted)) return true;
    return false;
}

test "groups are shown as the default configuration sets them, and memberships by theirs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R /OCProperties << /OCGs [4 0 R 5 0 R 6 0 R] " ++
            "/D << /OFF [4 0 R] /AS [<< /Event /View /Category [/View] /OCGs [6 0 R] >>] " ++
            ">> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /OCG /Name (a) >>",
        "<< /Type /OCG /Name (b) >>",
        "<< /Type /OCG /Name (c) /Usage << /View << /ViewState /OFF >> >> >>",
        "<< /Type /OCMD /OCGs [4 0 R 5 0 R] >>",
        "<< /Type /OCMD /OCGs [4 0 R 5 0 R] /P /AllOn >>",
        "<< /Type /OCMD /OCGs 4 0 R /P /AllOff >>",
        "<< /Type /OCMD /OCGs [4 0 R] /VE [/Or [/Not 4 0 R] [/And 5 0 R 6 0 R]] >>",
        "<< /Type /OCMD /VE [/And 5 0 R [/Not 6 0 R]] >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const groups = try Groups.read(&doc, alloc);
    const group_off = 4;
    const group_on = 5;
    const group_off_by_usage = 6;
    const any_of_off_and_on = 7;
    const all_of_off_and_on = 8;
    const all_off = 9;
    const not_off_or_both = 10;
    const on_and_not_off_by_usage = 11;
    const want = [_]struct { num: u32, shown: bool }{
        .{ .num = group_off, .shown = false },
        .{ .num = group_on, .shown = true },
        .{ .num = group_off_by_usage, .shown = false },
        .{ .num = any_of_off_and_on, .shown = true },
        .{ .num = all_of_off_and_on, .shown = false },
        .{ .num = all_off, .shown = true },
        .{ .num = not_off_or_both, .shown = true },
        .{ .num = on_and_not_off_by_usage, .shown = true },
    };
    for (want) |wanted| {
        const entry: Object = .{ .ref = .{ .num = wanted.num, .gen = 0 } };
        try std.testing.expectEqual(wanted.shown, try groups.shown(&doc, entry));
    }
    const no_group: Object = .null;
    try std.testing.expect(try groups.shown(&doc, no_group));
}

test "groups the table hasn't, named by more references than it has objects, set none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var off: std.ArrayList(u8) = .empty;
    try off.appendSlice(alloc, "<< /Type /Catalog /Pages 2 0 R /OCProperties << /D << /OFF [4 0 R");
    for (100..200) |num| try off.print(alloc, " {d} 0 R", .{num});
    try off.appendSlice(alloc, "] >> >> >>");
    const pdf = try test_files.pdf(alloc, &.{
        off.items,
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /OCG /Name (a) >>",
    });
    var doc = try Document.open(alloc, pdf, "");
    const groups = try Groups.read(&doc, alloc);
    try std.testing.expectEqual(@as(u32, 1), groups.states.count());
    const group: Object = .{ .ref = .{ .num = 4, .gen = 0 } };
    try std.testing.expect(!try groups.shown(&doc, group));
}

test "a visibility expression that is its own operand is not read for ever: its policy decides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const pdf = try test_files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R /OCProperties << /D << /OFF [4 0 R] >> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /OCG /Name (a) >>",
        "<< /Type /OCMD /OCGs [4 0 R] /VE 6 0 R >>",
        "[/And 6 0 R]",
    });
    var doc = try Document.open(alloc, pdf, "");
    const groups = try Groups.read(&doc, alloc);
    const membership: Object = .{ .ref = .{ .num = 5, .gen = 0 } };
    const any_group_on = false;
    try std.testing.expectEqual(any_group_on, try groups.shown(&doc, membership));
}
