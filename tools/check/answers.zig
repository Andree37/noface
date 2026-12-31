//! Which functions only work out an answer, told from their code: the rest change something,
//! and are those the average of assertions counts (docs/TIGER_STYLE.md, "Assertions").
const std = @import("std");
const assert = std.debug.assert;

/// Whether the function `code` starts with, to its end, only works out an answer: it gives
/// one back, is given nothing to write to, and uses the result of every call it makes.
pub fn only_answers(code: []const u8) bool {
    const open: u32 = @intCast(std.mem.indexOfScalar(u8, code, '(') orelse return false);
    const close = closing(code, open) orelse return false;
    assert(close > open);
    const given = code[open + 1 .. close];
    if (std.mem.trim(u8, given, " \n").len == 0) return false;
    for ([_][]const u8{ "Allocator", "anytype", "fd: " }) |state| {
        if (std.mem.indexOf(u8, given, state) != null) return false;
    }
    for ([_][]const u8{ "*", "[]", "[:0]" }) |lead| if (may_write(given, lead)) return false;
    const rest = code[close + 1 ..];
    const body = std.mem.indexOfScalar(u8, rest, '{') orelse return false;
    if (std.mem.endsWith(u8, std.mem.trimEnd(u8, rest[0..body], " \n"), "void")) return false;
    return !drops_answer(rest[body + 1 ..]);
}

/// The place of the parenthesis that closes the one at `open`.
fn closing(code: []const u8, open: u32) ?u32 {
    assert(code[open] == '(');
    var depth: u32 = 0;
    return for (code[open..], open..) |c, at| {
        if (c == '(') depth += 1;
        if (c == ')') depth -= 1;
        if (depth == 0) break @intCast(at);
    } else null;
}

/// Whether a statement of `body` is a call alone, made for what it does: an assertion
/// does nothing.
fn drops_answer(body: []const u8) bool {
    var starts = true;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trim(u8, line, " ");
        if (code.len == 0) continue;
        if (starts and is_call(after_heads(code))) return true;
        starts = std.mem.indexOfScalar(u8, ";{}", code[code.len - 1]) != null;
    }
    return false;
}

/// `code` past what a statement on its line may start with: `if (…)`, `else`, `|x|`, `try`.
fn after_heads(code: []const u8) []const u8 {
    var rest = code;
    for (0..code.len) |_| {
        const before = rest.len;
        for ([_][]const u8{ "} ", "else ", "try ", "defer ", "errdefer ", "_ = " }) |head| {
            if (std.mem.startsWith(u8, rest, head)) rest = rest[head.len..];
        }
        for ([_][]const u8{ "if (", "for (", "while (" }) |head| {
            if (!std.mem.startsWith(u8, rest, head)) continue;
            const close = closing(rest, @intCast(head.len - 1)) orelse return "";
            rest = std.mem.trimStart(u8, rest[close + 1 ..], " ");
        }
        if (std.mem.startsWith(u8, rest, "|")) {
            const close = std.mem.indexOfScalarPos(u8, rest, 1, '|') orelse return "";
            rest = std.mem.trimStart(u8, rest[close + 1 ..], " ");
        }
        if (rest.len == before) break;
    }
    assert(rest.len <= code.len);
    return rest;
}

/// Whether a statement is a call: a name and its parenthesis first.
fn is_call(statement: []const u8) bool {
    const open: u32 = @intCast(std.mem.indexOfScalar(u8, statement, '(') orelse return false);
    const name = statement[0..open];
    if (name.len == 0) return false;
    for (name) |c| if (!is_name_byte(c)) return false;
    const checks = [_][]const u8{ "assert", "check.that", "check.thatf", "switch", "return" };
    for (checks) |one| if (std.mem.eql(u8, name, one)) return false;
    const close = closing(statement, open) orelse return true;
    const after = std.mem.trimStart(u8, statement[close + 1 ..], " ");
    return !std.mem.startsWith(u8, after, "=") and !std.mem.startsWith(u8, after, ".* =");
}

/// Whether what `lead` points at, in a function's parameters, may be written to.
fn may_write(given: []const u8, lead: []const u8) bool {
    var after = std.mem.splitSequence(u8, given, lead);
    _ = after.first();
    while (after.next()) |rest| if (!std.mem.startsWith(u8, rest, "const ")) return true;
    return false;
}

/// Whether `c` may stand in what a call names: a function, and the values it's reached by.
fn is_name_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_.?*", c) != null;
}

test "a function given nothing to write to, that gives something back, only answers" {
    const answers = [_][]const u8{
        "fn f(text: []const u8, at: u32) ?u32 {",
        "fn f(\n    a: *const Item,\n) error{Bad}!u8 {",
    };
    for (answers) |code| try std.testing.expect(only_answers(code));
    const changes = [_][]const u8{
        "fn f(a: u32) !void {",   "fn f(a: *Item) bool {",
        "fn f(out: []u8) u32 {",  "fn f() u32 {",
        "fn f(fd: i32) bool {",   "fn f(alloc: Allocator) !u32 {",
        "fn f(a: anytype) u32 {",
    };
    for (changes) |code| try std.testing.expect(!only_answers(code));
}

test "a call made for what it does tells a change, one whose result is used doesn't" {
    const changes = [_][]const u8{
        "page.fill(1);",                  "try file.write(1);",
        "_ = linux.sync();",              "defer page.end();",
        "if (a > 1) page.fill(\n    1);", "for (all) |*one| one.end();",
    };
    for (changes) |body| try std.testing.expect(drops_answer(body));
    const answers = [_][]const u8{
        "const b = c(1);\nreturn b;", "assert(a > 1);\nreturn a;", "return (a + 1) / 2;",
        "at(1).* = 2;",               "if (is_one(a)) return 2;",  "const b =\n    c(1);",
        "switch (a) {",
    };
    for (answers) |body| try std.testing.expect(!drops_answer(body));
}
