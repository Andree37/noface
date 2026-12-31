//! Checks the rules of docs/TIGER_STYLE.md that a program can check, over every Zig file in
//! src/, tools/ and build.zig, and every script that isn't Zig. The markers it still takes in
//! the files not held to comments.zig's rules are in that page's table.
//! Usage: style <repo root>. Lists every break, by file and line, and fails if there's one.
const std = @import("std");
const assert = std.debug.assert;
const listed = @import("family_reach.zig").lists;
const answers = @import("answers.zig");
const comments = @import("comments.zig");

pub const Rule = enum {
    /// A line over 100 columns: two files side by side must fit on a screen.
    line_length,
    /// A function over 70 lines, signature to closing brace: it must fit on a screen.
    function_length,
    /// A function not in snake_case. One returning a type keeps TitleCase, one copying a C
    /// macro its capitals, and one the standard library looks up by name (`std_hooks`) that.
    function_name,
    /// Fewer than two assertions per function on average, over a file: each function below
    /// two is listed, as the places to add them.
    assertion_density,
    /// A function that calls itself: every execution must be bounded.
    recursion,
    /// `assert(a and b)`: split it, so a failure says which part broke.
    compound_assertion,
    /// An assertion of what the line of code above just made true, so it can never fail:
    /// `x = v;` then `assert(x == v);`, or `if (c) return …;` then `assert(!c);`.
    assertion_restated,
    /// `x == true` or `x == false`: on a bool it says nothing `x` doesn't, and on a `?bool` it
    /// quietly decides what no answer means, which `x orelse false` says.
    bool_compared,
    /// An `if` or `else` whose body is on the next line without braces.
    if_without_braces,
    /// `catch {}`, `catch unreachable`, or a system call's result thrown away
    /// (`_ = linux.close(fd)`): every error is handled.
    error_ignored,
    /// A comment without a space after `//`, or whose first sentence doesn't start with a
    /// capital letter.
    comment_style,
    /// `while (true)` or `for (0..)`: every loop has a bound.
    loop_unbounded,
    /// `usize`: sizes are explicit (u32, u64).
    usize_used,
    /// A script that isn't Zig: tooling is Zig, so it runs the same everywhere.
    script_not_zig,
    /// A marker with nothing below it, or on its line, for it to excuse.
    marker_unused,
    /// An `@import` anywhere but at the file's top, where a reader sees what it depends on.
    /// `_ = @import(…)`, which only lists a file's tests, is let be.
    import_inline,
    /// A file's import that nothing in it uses.
    import_unused,
    /// A bare number for a size in the screens' code (`is_layout`, `bare_sizes`): sizes come
    /// from style.zig's scale, in points, so they're the same on every device.
    layout_number,
    /// The system's allocator in the app's code (`is_budgeted`): everything noface takes comes
    /// from a budget of a region reserved at startup, counted and limited.
    allocator_unbudgeted,
    /// In the files held to comments.zig's rules: a comment in or beside code that isn't a
    /// bare citation.
    comment_in_code,
    /// There, a description over its length.
    description_long,
    /// There, a description telling of a case apart.
    description_excuse,
};

pub const rule_count = @typeInfo(Rule).@"enum".field_names.len;

/// One break of a rule: which, and on which line (counting from 1).
pub const Break = struct { rule: Rule, line: u32 };

pub const line_columns_max = 100;
/// The longest a function is, signature to closing brace, and still left out of the assertion
/// average, its assertions with it: it does one thing, and asserting there repeats its line.
const short_function_lines_max = 7;
pub const function_lines_max = 70;
pub const assertions_per_function_min = 2;

comptime {
    assert(line_columns_max == 100);
    assert(function_lines_max == 70);
    assert(assertions_per_function_min >= 2);
}

/// One line of a Zig file.
const Line = struct {
    /// As written.
    text: []const u8,
    /// With its strings, characters and comment blanked out, so braces and keywords in them
    /// don't count.
    code: []const u8,
    /// The comment, from its `//`, or empty.
    comment: []const u8,
};

/// Blanks strings, character literals and the comment out of `text` into `buffer`.
fn split_line(text: []const u8, buffer: []u8) Line {
    assert(buffer.len >= text.len);
    const trimmed = std.mem.trimStart(u8, text, " ");
    const all_string = std.mem.startsWith(u8, trimmed, "\\\\");
    if (all_string) return .{ .text = text, .code = "", .comment = "" };
    var index: u32 = 0;
    var in_string = false;
    var in_char = false;
    var comment_start: ?u32 = null;
    while (index < text.len) : (index += 1) {
        const c = text[index];
        buffer[index] = c;
        if (in_string or in_char) {
            buffer[index] = ' ';
            if (c == '\\' and index + 1 < text.len) {
                index += 1;
                buffer[index] = ' ';
            } else if (in_string and c == '"') {
                in_string = false;
            } else if (in_char and c == '\'') {
                in_char = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
        } else if (c == '\'') {
            in_char = true;
        } else if (c == '/' and index + 1 < text.len and text[index + 1] == '/') {
            comment_start = index;
            break;
        }
    }
    const end = comment_start orelse @as(u32, @intCast(text.len));
    const line: Line = .{
        .text = text,
        .code = buffer[0..end],
        .comment = if (comment_start) |start| text[start..] else "",
    };
    assert(line.code.len <= line.text.len);
    if (line.comment.len > 0) assert(std.mem.startsWith(u8, line.comment, "//"));
    return line;
}

fn columns(text: []const u8) u32 {
    const count = std.unicode.utf8CountCodepoints(text) catch text.len;
    assert(count <= text.len);
    return @intCast(count);
}

/// Whether a function name is snake_case, or all capitals: a C macro's name kept as C
/// has it (`IFEXITED`), so code written against the system's API reads the same.
fn is_snake_case(name: []const u8) bool {
    assert(name.len > 0);
    assert(std.mem.indexOfScalar(u8, name, '(') == null);
    var lower = false;
    var upper = false;
    for (name) |c| {
        if (std.ascii.isUpper(c)) upper = true;
        if (std.ascii.isLower(c)) lower = true;
    }
    return !(upper and lower);
}

/// Functions the standard library looks up in a program's root by their own names, or never
/// finds.
const std_hooks = [_][]const u8{"handleSegfault"};

/// The name of the function a line declares, if it declares one.
fn function_name(code: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, code, " ");
    const without_a_body = std.mem.indexOf(u8, code, "extern ") != null;
    if (without_a_body) return null;
    const prefixes = [_][]const u8{ "pub ", "export ", "inline ", "noinline " };
    var stripped = true;
    while (stripped) {
        stripped = false;
        for (prefixes) |prefix| {
            if (std.mem.startsWith(u8, rest, prefix)) {
                rest = rest[prefix.len..];
                stripped = true;
            }
        }
    }
    if (!std.mem.startsWith(u8, rest, "fn ")) return null;
    rest = rest["fn ".len..];
    const end = std.mem.indexOfScalar(u8, rest, '(') orelse return null;
    const name = std.mem.trim(u8, rest[0..end], " ");
    if (name.len == 0) return null;
    assert(std.mem.indexOfScalar(u8, name, '(') == null);
    assert(name.len + "fn (".len <= code.len);
    return name;
}

/// How much deeper `text` leaves the nesting of `open` and `close`: negative when it
/// closes more than it opens.
fn count_depth(text: []const u8, open: u8, close: u8) i32 {
    assert(open != close);
    var depth: i32 = 0;
    for (text) |c| {
        if (c == open) depth += 1;
        if (c == close) depth -= 1;
    }
    assert(@abs(depth) <= text.len);
    return depth;
}

fn count_token(code: []const u8, token: []const u8) u32 {
    assert(token.len > 0);
    var count: u32 = 0;
    var at: u32 = 0;
    while (std.mem.indexOfPos(u8, code, at, token)) |index| {
        at = @intCast(index + token.len);
        assert(at <= code.len);
        const before_ok = index == 0 or !is_word(code[index - 1]);
        const after_ok = at >= code.len or !is_word(code[at]) or !is_word(token[token.len - 1]);
        if (before_ok and after_ok) count += 1;
    }
    assert(count * token.len <= code.len);
    return count;
}

/// How many times `name` is named in `code` by itself: not after a dot, where it's
/// another thing's field of the same name (`style.cover` names no `cover`).
fn count_name(code: []const u8, name: []const u8) u32 {
    assert(name.len > 0);
    var count: u32 = 0;
    var at: u32 = 0;
    while (std.mem.indexOfPos(u8, code, at, name)) |index| {
        at = @intCast(index + name.len);
        const before_ok = index == 0 or (!is_word(code[index - 1]) and code[index - 1] != '.');
        const after_ok = at >= code.len or !is_word(code[at]);
        if (before_ok and after_ok) count += 1;
    }
    assert(count * name.len <= code.len);
    return count;
}

fn is_word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// How many assertions a line makes: by base/check.zig's calls too, at compile time, by a
/// struct's `invariants()`, and, where `expects_assert` (`is_scenarios`), by `expect(`.
fn count_assertions(code: []const u8, expects_assert: bool) u32 {
    const expects = if (expects_assert) count_token(code, "expect(") else 0;
    return count_token(code, "assert(") + count_token(code, "that(") +
        count_token(code, "thatf(") + count_token(code, "@compileError(") +
        count_token(code, "invariants()") + expects;
}

/// Whether `path` lays out the screen, its sizes taken from the scale.
fn is_layout(path: []const u8) bool {
    assert(path.len > 0);
    if (listed(&own_points, path)) return true;
    const screens = std.mem.startsWith(u8, path, "src/ui/") or
        std.mem.startsWith(u8, path, "src/screens/") or
        std.mem.startsWith(u8, path, "src/layout/") or
        std.mem.startsWith(u8, path, "src/gfx/") or is_src_root(path);
    if (!screens) return false;
    return !listed(&layout_exempt, path);
}

/// Files that lay out in points too, but may not import the scale: each turns points into
/// pixels with its own `pt(`, so a number given to that is on the scale, any other bare.
const own_points = [_][]const u8{"src/input/touch.zig"};

/// Whether `path` is a file of src/ itself, in no folder under it.
fn is_src_root(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, "src/")) return false;
    const rest = path["src/".len..];
    assert(rest.len > 0);
    return std.mem.indexOfScalar(u8, rest, '/') == null;
}

/// The scale itself, the icons, drawn in a grid of their own, and the file formats' readers,
/// whose numbers are the formats', no sizes on the screen.
const layout_exempt = [_][]const u8{
    "src/ui/style.zig",
    "src/ui/icons.zig",
    "src/ui/run_icons.zig",
    "src/gfx/jpeg.zig",
    "src/gfx/png.zig",
    "src/gfx/truetype.zig",
    "src/gfx/cff.zig",
    "src/gfx/type1.zig",
    "src/gfx/svg_header.zig",
    "src/gfx/svg_numbers.zig",
};

/// The words that name a size, as the last part of a declaration's name: `row_gap`,
/// `title_y`; `step_pages` counts pages.
const size_words = [_][]const u8{
    "width",  "height", "top",    "bottom",  "left",     "right",    "inset",  "gap",
    "drop",   "rise",   "reach",  "radius",  "band",     "pad",      "margin", "step",
    "thick",  "stroke", "offset", "below",   "above",    "clear",    "corner", "edge",
    "indent", "outset", "arm",    "spacing", "baseline", "distance", "half",   "px",
    "x",      "y",      "w",      "h",       "zone",     "slop",     "strip",
};

/// The drawing calls a size is given to.
const draw_calls = [_][]const u8{
    "fill_rect(", "pill(", "disc(", "round_rect(", "box_with(", "tint(",
};

/// How many bare sizes a line of the screens' code writes: in a declaration named like a
/// size, or given to a drawing call, not in an assertion nor as a number's base.
fn bare_sizes(code: []const u8, in_points: bool) u32 {
    assert(std.mem.indexOfScalar(u8, code, '\n') == null);
    if (std.mem.indexOf(u8, code, "assert(") != null) return 0;
    if (std.mem.indexOf(u8, code, "parseInt(") != null) return 0;
    var draws = false;
    for (draw_calls) |call| draws = draws or std.mem.indexOf(u8, code, call) != null;
    const declares = declares_size(code);
    if (!draws and !declares) return 0;
    const small: u32 = if (declares) @intFromBool(sets_small(code)) else small_arguments(code);
    return big_numbers(code, in_points) + small;
}

/// Whether a size's declaration sets it to a bare 1 or 2: `const edge = 2;`, a length
/// in the screen's pixels that's too small for `big_numbers` to see.
fn sets_small(code: []const u8) bool {
    const equals = std.mem.indexOf(u8, code, " = ") orelse return false;
    const value = std.mem.trim(u8, code[equals + " = ".len ..], " ");
    const end = std.mem.indexOfScalar(u8, value, ';') orelse return false;
    const literal = value[0..end];
    return std.mem.eql(u8, literal, "1") or std.mem.eql(u8, literal, "2");
}

/// Whether the innermost bracket left open in `before` opens a call's arguments
/// (`pill(`), not a group of a sum (`(count - 1)`).
fn in_call_arguments(before: []const u8) bool {
    var depth: u32 = 0;
    var at: u32 = @intCast(before.len);
    while (at > 0) {
        at -= 1;
        if (before[at] == ')') depth += 1;
        if (before[at] != '(') continue;
        if (depth > 0) {
            depth -= 1;
            continue;
        }
        return at > 0 and is_word(before[at - 1]);
    }
    return false;
}

/// How many 1s and 2s a drawing call is given as lengths: each an argument, or the last term
/// of one (`r - 2, style.white`), not a count within a sum (`(count - 1) * gap`).
fn small_arguments(code: []const u8) u32 {
    var count: u32 = 0;
    var i: u32 = 1;
    while (i + 1 < code.len) : (i += 1) {
        const c = code[i];
        if (c != '1' and c != '2') continue;
        if (is_word(code[i - 1]) or code[i - 1] == '.') continue;
        if (is_word(code[i + 1]) or code[i + 1] == '.') continue;
        const before = std.mem.trimEnd(u8, code[0..i], " ");
        const after = std.mem.trimStart(u8, code[i + 1 ..], " ");
        const first_or_last_on_its_line = before.len == 0 or after.len == 0;
        if (first_or_last_on_its_line) continue;
        const ends_argument = after[0] == ',' or after[0] == ')';
        const last = before[before.len - 1];
        const stands = last == ',' or last == '(' or last == '+' or last == '-';
        const in_call = in_call_arguments(before);
        if (ends_argument and stands and in_call and !divides_in_call(before)) count += 1;
    }
    return count;
}

/// Whether a line declares a constant or variable named like a size: `const row_gap =`.
fn declares_size(code: []const u8) bool {
    assert(std.mem.indexOfScalar(u8, code, '\n') == null);
    const trimmed = std.mem.trimStart(u8, code, " ");
    assert(trimmed.len <= code.len);
    const after_pub = if (std.mem.startsWith(u8, trimmed, "pub ")) trimmed[4..] else trimmed;
    var rest: []const u8 = after_pub;
    if (std.mem.startsWith(u8, rest, "const ")) {
        rest = rest["const ".len..];
    } else if (std.mem.startsWith(u8, rest, "var ")) {
        rest = rest["var ".len..];
    } else {
        return false;
    }
    var end: u32 = 0;
    while (end < rest.len and is_word(rest[end])) end += 1;
    assert(end <= rest.len);
    const name = rest[0..end];
    const last_start = if (std.mem.lastIndexOfScalar(u8, name, '_')) |at| at + 1 else 0;
    return is_size_word(name[last_start..]);
}

fn is_size_word(word: []const u8) bool {
    for (size_words) |size_word| {
        if (std.mem.eql(u8, word, size_word)) return true;
    }
    return false;
}

/// The decimal numbers of 3 or more on a line that size: `2 * 150` and `100 * n` do, where a
/// divisor (`/ 4`), a length (`[16]u8`) and a count (`3 * style.fingertip`) don't.
fn big_numbers(code: []const u8, in_points: bool) u32 {
    var count: u32 = 0;
    var i: u32 = 0;
    while (i < code.len) {
        const c = code[i];
        const after_word = i > 0 and (is_word(code[i - 1]) or code[i - 1] == '.');
        if (!std.ascii.isDigit(c) or after_word) {
            i += 1;
            continue;
        }
        var end = i;
        while (end < code.len and (is_word(code[end]) or code[end] == '.')) end += 1;
        assert(end > i);
        const literal = code[i..end];
        const tone_or_flag = std.mem.startsWith(u8, literal, "0x");
        const value = if (tone_or_flag) 0 else std.fmt.parseFloat(f64, literal) catch 0;
        const before = std.mem.trimEnd(u8, code[0..i], " ");
        const divided = before.len > 0 and before[before.len - 1] == '/';
        const divisor = divided or divides_in_call(before);
        const after = std.mem.trimStart(u8, code[end..], " ");
        assert(after.len <= code.len - end);
        const counts_size = after.len > 0 and after[0] == '*' and
            names_size_elsewhere(std.mem.trimStart(u8, after[1..], " "));
        const length = before.len > 0 and before[before.len - 1] == '[' and
            end < code.len and code[end] == ']';
        const points = in_points and gives_to_pt(before);
        if (value >= 3 and !divisor and !counts_size and !length and !points) count += 1;
        i = end;
    }
    return count;
}

/// Whether the code `before` a number leaves it the first argument of a call to `pt`
/// itself (`pt(48)`, `pt(-36)`), not of one whose name ends with it (`adapt(`).
fn gives_to_pt(before: []const u8) bool {
    const call = std.mem.trimEnd(u8, std.mem.trimEnd(u8, before, "-"), " ");
    if (!std.mem.endsWith(u8, call, "pt(")) return false;
    const name_start = call.len - "pt(".len;
    return name_start == 0 or !is_word(call[name_start - 1]);
}

/// Whether `code` starts with a size named in another file, `style.fingertip` say: a
/// name with a dot in it, which a number times it counts out.
fn names_size_elsewhere(code: []const u8) bool {
    var end: u32 = 0;
    while (end < code.len and (is_word(code[end]) or code[end] == '.')) end += 1;
    assert(end <= code.len);
    const name = code[0..end];
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) return false;
    return std.mem.indexOfScalar(u8, name, '.') != null;
}

/// Whether the code `before` a number leaves it the second argument of a `@div…`, the
/// innermost call still open: in `@divTrunc(x, 3)`, not in `f(@divTrunc(a, b), 3)`.
fn divides_in_call(before: []const u8) bool {
    if (before.len == 0 or before[before.len - 1] != ',') return false;
    var depth: u32 = 0;
    var commas: u32 = 0;
    var at: u32 = @intCast(before.len);
    while (at > 0) {
        at -= 1;
        assert(at < before.len);
        switch (before[at]) {
            ')', ']', '}' => depth += 1,
            '(', '[', '{' => {
                if (depth == 0) {
                    if (before[at] != '(' or commas != 1) return false;
                    const name_end = at;
                    var name_start = name_end;
                    while (name_start > 0 and is_word(before[name_start - 1])) name_start -= 1;
                    assert(name_start <= name_end);
                    if (name_start == 0 or before[name_start - 1] != '@') return false;
                    return std.mem.startsWith(u8, before[name_start..name_end], "div");
                }
                depth -= 1;
            },
            ',' => {
                if (depth == 0) commas += 1;
            },
            else => {},
        }
    }
    return false;
}

/// Whether a line imports within a block, or after other code at the top level. The line that
/// lists a file's tests, `_ = @import(…)`, is let be.
fn imports_inline(code: []const u8) bool {
    assert(std.mem.indexOfScalar(u8, code, '\n') == null);
    const at = std.mem.indexOf(u8, code, "@import(") orelse return false;
    assert(at < code.len);
    const start = std.mem.trimStart(u8, code, " ");
    if (std.mem.startsWith(u8, start, "_ = @import(")) return false;
    const inside_a_block = start.len != code.len;
    if (inside_a_block) return true;
    const declared = std.mem.startsWith(u8, code, "const ") or
        std.mem.startsWith(u8, code, "pub const ");
    return !declared;
}

/// Whether a top-level line declares an import: its value is an `@import(…)`, maybe followed
/// by a field (`@import("x.zig").T`), and nothing else. One wrapped onto more lines isn't read.
fn declares_import(code: []const u8) bool {
    assert(std.mem.indexOfScalar(u8, code, '\n') == null);
    const at = std.mem.indexOf(u8, code, "= @import(") orelse return false;
    const close = std.mem.indexOfScalarPos(u8, code, at, ')') orelse return false;
    assert(close > at);
    const rest = std.mem.trimEnd(u8, code[close + 1 ..], " ");
    for (rest, 0..) |c, index| {
        const last = index + 1 == rest.len;
        if (last) return c == ';';
        if (c != '.' and c != '_' and !std.ascii.isAlphanumeric(c)) return false;
    }
    return false;
}

/// Whether a top-level line begins what follows a file's imports: a function, a test, a
/// type or a comptime block.
fn starts_body(code: []const u8) bool {
    assert(std.mem.indexOfScalar(u8, code, '\n') == null);
    const openers = [_][]const u8{
        "fn ", "pub fn ", "export fn ", "inline fn ", "test ", "comptime {",
    };
    for (openers) |opener| {
        if (std.mem.startsWith(u8, code, opener)) return true;
    }
    const types = [_][]const u8{
        "= struct", "= extern struct", "= packed struct", "= union", "= enum", "= opaque",
    };
    for (types) |kind| {
        if (std.mem.indexOf(u8, code, kind) != null) return true;
    }
    return false;
}

/// Notes each file-level import (`const name = @import(…)…;`) whose name `code`, the file with
/// its strings blanked, so without the import's own path, never mentions again.
fn note_unused_imports(scan: *Scan, source: []const u8, code: []const u8) !void {
    assert(code.len == source.len);
    var line_number: u32 = 1;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |text| : (line_number += 1) {
        if (!std.mem.startsWith(u8, text, "const ")) continue;
        const equals = std.mem.indexOf(u8, text, " = @import(") orelse continue;
        const name = text["const ".len..equals];
        assert(name.len > 0);
        const offset = @intFromPtr(text.ptr) - @intFromPtr(source.ptr);
        const on_its_own_line = count_name(code[offset..][0..text.len], name);
        assert(on_its_own_line >= 1);
        if (count_name(code, name) == on_its_own_line) {
            try scan.note(.import_unused, line_number, 1);
        }
    }
    assert(line_number > 1);
}

/// Whether `path` is the app's code, whose memory comes from budgets: src/, without what runs
/// beside the app, for the tests, and the file that reserves the regions from the system.
fn is_budgeted(path: []const u8) bool {
    assert(path.len > 0);
    assert(!std.fs.path.isAbsolute(path));
    if (!std.mem.startsWith(u8, path, "src/")) return false;
    if (is_scenarios(path)) return false;
    if (std.mem.startsWith(u8, path, "src/testing/")) return false;
    return !std.mem.eql(u8, path, "src/base/memory.zig");
}

/// Notes a line of the app's code taking memory from the system without a marker saying why.
fn check_system_memory(scan: *Scan, line: *const Line, line_number: u32, said: Said) !void {
    assert(line_number > 0);
    if (said.system_memory_at) |at| assert(at < line_number);
    const system = system_allocators(line.code);
    const marked = is_marker(line.comment, "// System memory: ") or said.system_memory_at != null;
    if (marked) {
        const at = said.system_memory_at orelse line_number;
        if (system == 0 or !scan.budgeted) try scan.note(.marker_unused, at, 1);
    } else if (scan.budgeted) {
        try scan.note(.allocator_unbudgeted, line_number, system);
    }
}

/// The system's allocators named on a line of code.
fn system_allocators(code: []const u8) u32 {
    const names = [_][]const u8{
        "page_allocator",
        "smp_allocator",
        "c_allocator",
        "raw_c_allocator",
        "PageAllocator",
        "DebugAllocator",
        "GeneralPurposeAllocator",
    };
    var count: u32 = 0;
    for (names) |name| count += count_token(code, name);
    return count;
}

/// Whether `path` is the scenarios', which are functions, not test blocks, and state what must
/// hold with `expect(`, which goes on to the next where an assertion would stop at the first.
fn is_scenarios(path: []const u8) bool {
    assert(path.len > 0);
    return std.mem.eql(u8, path, "src/scenarios.zig") or
        std.mem.startsWith(u8, path, "src/scenarios/");
}

/// How many times a line calls the function `name` itself: by its name, or as a method through
/// its first parameter `receiver`, `Self` or `@This()`.
fn count_calls(
    code: []const u8,
    name: []const u8,
    receiver: []const u8,
    gpa: std.mem.Allocator,
) !u32 {
    assert(name.len > 0);
    const call = try std.fmt.allocPrint(gpa, "{s}(", .{name});
    defer gpa.free(call);
    var count: u32 = 0;
    var at: u32 = 0;
    while (std.mem.indexOfPos(u8, code, at, call)) |index| {
        at = @intCast(index + call.len);
        const before = if (index == 0) ' ' else code[index - 1];
        if (!is_word(before) and before != '.') {
            count += 1;
        } else if (before == '.' and calls_itself_through(code[0 .. index - 1], receiver)) {
            count += 1;
        }
    }
    assert(count * call.len <= code.len);
    return count;
}

/// Whether `before`, the code up to a `.name(` call's dot, ends with the function's own
/// receiver: its first parameter, `Self` or `@This()`.
fn calls_itself_through(before: []const u8, receiver: []const u8) bool {
    assert(std.mem.indexOfScalar(u8, receiver, '.') == null);
    const owners = [_][]const u8{ "Self", "@This()" };
    for (owners) |owner| {
        if (ends_with_word(before, owner)) return true;
    }
    return receiver.len > 0 and ends_with_word(before, receiver);
}

/// Whether `text` ends with `word` as a whole word.
fn ends_with_word(text: []const u8, word: []const u8) bool {
    assert(word.len > 0);
    assert(std.mem.indexOfScalar(u8, word, ' ') == null);
    if (!std.mem.endsWith(u8, text, word)) return false;
    const start = text.len - word.len;
    return start == 0 or !is_word(text[start - 1]);
}

/// The name of the first parameter in `params`, a signature's text after its `(`, or "" for
/// none there (none at all, one on the next line, or a `comptime` one).
fn first_parameter(params: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, params, " ");
    assert(trimmed.len <= params.len);
    const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return "";
    const name = std.mem.trim(u8, trimmed[0..colon], " ");
    for (name) |c| {
        if (!is_word(c)) return "";
    }
    assert(name.len < params.len);
    return name;
}

/// Notes a function whose name breaks `Rule.function_name`: `code` is the line its signature
/// ends on, which says what it returns.
fn check_function_name(scan: *Scan, name: []const u8, code: []const u8, line_number: u32) !void {
    assert(name.len > 0);
    assert(line_number > 0);
    const returns_type = std.mem.indexOf(u8, code, ") type") != null;
    if (!returns_type and !is_snake_case(name) and !listed(&std_hooks, name)) {
        try scan.note(.function_name, line_number, 1);
    }
}

/// Whether an assertion on this line joins conditions with `and` at its top level.
fn has_compound_assertion(code: []const u8, expects_assert: bool) bool {
    const openers = [_][]const u8{ "assert(", "that(", "thatf(", "expect(" };
    for (openers) |opener| {
        if (!expects_assert and std.mem.eql(u8, opener, "expect(")) continue;
        var at: u32 = 0;
        while (std.mem.indexOfPos(u8, code, at, opener)) |index| {
            at = @intCast(index + opener.len);
            assert(at <= code.len);
            if (index > 0 and is_word(code[index - 1])) continue;
            assert(code[at - 1] == '(');
            if (top_level_and(code[at..])) return true;
        }
    }
    return false;
}

/// Whether `code` asserts only what `before`, the line of code above it, made true: the value
/// it just set, or the opposite of the condition it just left on.
fn restates(before: []const u8, code: []const u8) bool {
    const line = std.mem.trim(u8, code, " ");
    if (!std.mem.startsWith(u8, line, "assert(") or !std.mem.endsWith(u8, line, ");")) {
        return false;
    }
    const claim = line["assert(".len .. line.len - ");".len];
    const above = std.mem.trim(u8, before, " ");
    if (std.mem.startsWith(u8, above, "if (")) {
        const condition = condition_of(above["if (".len..]) orelse return false;
        const rest = std.mem.trimStart(u8, above["if (".len + condition.len + 1 ..], " ");
        const leaves = std.mem.startsWith(u8, rest, "return") or
            std.mem.startsWith(u8, rest, "continue") or std.mem.startsWith(u8, rest, "break");
        return leaves and is_opposite(condition, claim);
    }
    if (!std.mem.endsWith(u8, above, ";")) return false;
    const at = std.mem.indexOf(u8, above, " = ") orelse return false;
    const name = above[0..at];
    const value = above[at + " = ".len .. above.len - 1];
    const declares = std.mem.indexOfScalar(u8, name, ' ') != null;
    if (declares) return false;
    return claim.len == name.len + " == ".len + value.len and
        std.mem.startsWith(u8, claim, name) and std.mem.endsWith(u8, claim, value) and
        std.mem.eql(u8, claim[name.len..][0..4], " == ");
}

/// An `if`'s condition, from just after its `(`, to before the `)` that closes it.
fn condition_of(after_open: []const u8) ?[]const u8 {
    assert(std.mem.indexOfScalar(u8, after_open, '\n') == null);
    var depth: u32 = 0;
    for (after_open, 0..) |c, index| {
        if (c == '(') depth += 1;
        if (c != ')') continue;
        if (depth == 0) return after_open[0..index];
        depth -= 1;
    }
    return null;
}

/// Whether `claim` says exactly that `condition` is false: `!c`, `!(c)`, or the one
/// comparison `a < b` as `a >= b`, and so on.
fn is_opposite(condition: []const u8, claim: []const u8) bool {
    if (claim.len == condition.len + 1 and claim[0] == '!') {
        if (std.mem.eql(u8, claim[1..], condition)) return true;
    }
    if (claim.len == condition.len + 3 and std.mem.startsWith(u8, claim, "!(")) {
        if (std.mem.eql(u8, claim[2 .. claim.len - 1], condition)) return true;
    }
    if (std.mem.indexOf(u8, condition, " and ") != null) return false;
    if (std.mem.indexOf(u8, condition, " or ") != null) return false;
    const opposites = [_][2][]const u8{
        .{ " < ", " >= " }, .{ " > ", " <= " },  .{ " <= ", " > " },
        .{ " >= ", " < " }, .{ " == ", " != " }, .{ " != ", " == " },
    };
    for (opposites) |pair| {
        const at = std.mem.indexOf(u8, condition, pair[0]) orelse continue;
        const left = condition[0..at];
        const right = condition[at + pair[0].len ..];
        if (claim.len != left.len + pair[1].len + right.len) continue;
        if (!std.mem.startsWith(u8, claim, left)) continue;
        if (!std.mem.endsWith(u8, claim, right)) continue;
        return std.mem.eql(u8, claim[left.len..][0..pair[1].len], pair[1]);
    }
    return false;
}

/// Whether the first argument of a call, from just after its `(`, has a top-level `and`.
fn top_level_and(arguments: []const u8) bool {
    assert(std.mem.indexOfScalar(u8, arguments, '\n') == null);
    var depth: i32 = 0;
    for (arguments, 0..) |c, index| {
        if (c == '(' or c == '[' or c == '{') depth += 1;
        if (c == ')' or c == ']' or c == '}') {
            if (depth == 0) return false;
            depth -= 1;
        }
        assert(depth >= 0);
        if (depth == 0 and c == ',') return false;
        if (depth == 0 and std.mem.startsWith(u8, arguments[index..], " and ")) return true;
    }
    return false;
}

/// Whether a line is an `if (…)`, `else` or `else if (…)` whose body follows on the next line
/// without braces. A lone `else` is a statement's `after_statement`, else a value's.
fn opens_unbraced(code: []const u8, after_statement: bool) bool {
    const line = std.mem.trim(u8, code, " ");
    if (line.len == 0) return false;
    if (std.mem.eql(u8, line, "else")) return after_statement;
    const starts_if = std.mem.startsWith(u8, line, "if (") or
        std.mem.startsWith(u8, line, "} else if (") or
        std.mem.startsWith(u8, line, "else if (");
    if (!starts_if) return false;
    if (line[line.len - 1] == ')') return count_depth(line, '(', ')') == 0;
    if (line[line.len - 1] == '|') {
        const capture = std.mem.lastIndexOf(u8, line[0 .. line.len - 1], "|") orelse return false;
        assert(capture >= "if (".len);
        const condition = line[0 .. capture - 1];
        return line[capture - 1] == ' ' and line[capture - 2] == ')' and
            count_depth(condition, '(', ')') == 0;
    }
    return false;
}

/// Whether a comment breaks the style: a space after `//`, and, where it starts a sentence, on
/// its own line and carrying on no comment above, a capital. After code it may be a phrase.
fn bad_comment(comment: []const u8, own_line: bool, previous_was_comment: bool) bool {
    if (comment.len == 0) return false;
    assert(std.mem.startsWith(u8, comment, "//"));
    const doc = comment.len > 2 and (comment[2] == '/' or comment[2] == '!');
    const marker: u32 = if (doc) 3 else 2;
    assert(marker <= comment.len);
    const body = comment[marker..];
    if (body.len == 0) return false;
    if (body[0] != ' ') return true;
    const starts_a_sentence = own_line and !previous_was_comment;
    if (!starts_a_sentence) return false;
    const first = std.mem.trimStart(u8, body, " ");
    if (first.len == 0) return false;
    return std.ascii.isLower(first[0]);
}

/// The markers on the comment lines just above a line of code, each by the line it's on.
const Said = struct {
    unbounded_at: ?u32 = null,
    ignored_at: ?u32 = null,
    assertions_at: ?u32 = null,
    usize_at: ?u32 = null,
    not_size_at: ?u32 = null,
    system_memory_at: ?u32 = null,
};

/// What `check_zig` carries from one line to the next.
const Scan = struct {
    breaks: std.ArrayList(Break) = .empty,
    gpa: std.mem.Allocator,
    depth: i32 = 0,
    /// Inside a test block, its depth.
    test_depth: ?i32 = null,
    /// Past the imports: a function, test, type or comptime block has begun at the top
    /// level, and an import from here on is no longer at the file's top.
    past_imports: bool = false,
    /// The functions being read, innermost last: a struct inside a function has its own.
    open: [open_max]Function = undefined,
    open_count: u32 = 0,
    /// A function whose signature runs over several lines, until the line with its `{`.
    pending: ?Function = null,
    previous_comment: bool = false,
    /// For the next line of code.
    said: Said = .{},
    /// The last line of code ended with `;`.
    after_statement: bool = false,
    /// The last line with code on it, outside tests.
    last_code: []const u8 = "",
    /// The last line of code ended with `catch`, wrapped.
    after_catch: bool = false,
    /// The file's functions held to the average.
    functions: u32 = 0,
    /// Their assertions, and those outside any function, at compile time.
    assertions: u32 = 0,
    /// Where each of them with fewer than two starts.
    light: std.ArrayList(u32) = .empty,
    /// What the file's path says of it: `is_scenarios`, `is_layout`, `is_budgeted`,
    /// `own_points`, `comments.is_clean` and `holds_signatures`.
    expects_assert: bool,
    lays_out: bool,
    budgeted: bool,
    in_points: bool,
    clean: bool,
    holds_signatures: bool,
    /// The file's code read so far, blank where it isn't code.
    code: []const u8,

    /// A function being read.
    const Function = struct {
        name: []const u8,
        /// Its first parameter's name: a method calling itself does so through it.
        receiver: []const u8 = "",
        start_line: u32,
        /// The depth outside it.
        depth: i32,
        /// Those made in it so far.
        assertions: u32 = 0,
        /// The line of the `// Assertions:` marker above it, if any.
        excused_at: ?u32,
        /// Where its first line starts in `code`.
        start: u32,
    };
    const open_max = 16;

    fn note(scan: *Scan, rule: Rule, line_number: u32, times: u32) !void {
        assert(line_number > 0);
        for (0..times) |_| {
            try scan.breaks.append(scan.gpa, .{ .rule = rule, .line = line_number });
        }
    }
};

/// Lists the rules broken in one Zig file, in order of line. The caller frees the list.
pub fn check_zig(path: []const u8, source: []const u8, gpa: std.mem.Allocator) ![]Break {
    const buffer = try gpa.alloc(u8, source.len);
    defer gpa.free(buffer);
    @memset(buffer, ' ');
    assert(path.len > 0);
    var scan: Scan = .{
        .gpa = gpa,
        .expects_assert = is_scenarios(path),
        .lays_out = is_layout(path),
        .budgeted = is_budgeted(path),
        .in_points = listed(&own_points, path),
        .code = buffer,
        .clean = comments.is_clean(path),
        .holds_signatures = holds_signatures(path),
    };
    errdefer scan.breaks.deinit(gpa);
    defer scan.light.deinit(gpa);
    var line_number: u32 = 1;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |text| : (line_number += 1) {
        const offset = @intFromPtr(text.ptr) - @intFromPtr(source.ptr);
        const line = split_line(text, buffer[offset..]);
        const said = try check_zig_text(&scan, &line, line_number);
        if (imports_inline(line.code)) try scan.note(.import_inline, line_number, 1);
        if (scan.depth == 0 and starts_body(line.code)) scan.past_imports = true;
        const top_import = scan.depth == 0 and declares_import(line.code);
        if (scan.past_imports and top_import) {
            try scan.note(.import_inline, line_number, 1);
        }
        const trimmed = std.mem.trimStart(u8, line.code, " ");
        const test_start = std.mem.startsWith(u8, trimmed, "test \"") or
            std.mem.startsWith(u8, trimmed, "test {");
        if (scan.test_depth == null and test_start) scan.test_depth = scan.depth;
        if (scan.test_depth == null) {
            if (said) |above| try check_zig_code(&scan, &line, line_number, above);
        }
        scan.depth += count_depth(line.code, '{', '}');
        try close_functions(&scan, line_number);
        if (scan.test_depth) |test_depth| {
            const closed = scan.depth <= test_depth;
            if (closed) scan.test_depth = null;
        }
    }
    assert(line_number > 1);
    try note_unused_imports(&scan, source, buffer);
    try marked_for_nothing(&scan, scan.said);
    if (scan.clean) try note_comments(&scan, source);
    if (scan.assertions < scan.functions * assertions_per_function_min) {
        assert(scan.light.items.len > 0);
        for (scan.light.items) |start_line| try scan.note(.assertion_density, start_line, 1);
    }
    std.mem.sort(Break, scan.breaks.items, {}, struct {
        fn before(_: void, a: Break, b: Break) bool {
            assert(a.line > 0);
            assert(b.line > 0);
            return a.line < b.line;
        }
    }.before);
    return scan.breaks.toOwnedSlice(gpa);
}

/// Notes what the file's comments break of comments.zig's rules.
fn note_comments(scan: *Scan, source: []const u8) !void {
    assert(scan.clean);
    const text = try scan.gpa.dupeSentinel(u8, source, 0);
    defer scan.gpa.free(text);
    const found = try comments.check(text, scan.gpa);
    defer scan.gpa.free(found);
    for (found) |one| {
        assert(one.line > 0);
        try scan.note(switch (one.kind) {
            .comment_in_code => .comment_in_code,
            .description_long => .description_long,
            .description_excuse => .description_excuse,
        }, one.line, 1);
    }
}

/// Ends every open function whose closing brace this line holds: its length noted, and its
/// assertions counted toward the file's where it's held to the average.
fn close_functions(scan: *Scan, line_number: u32) !void {
    assert(scan.open_count <= Scan.open_max);
    for (0..Scan.open_max) |_| {
        if (scan.open_count == 0) return;
        const open = scan.open[scan.open_count - 1];
        assert(open.depth >= 0);
        if (scan.depth > open.depth) return;
        assert(open.start_line <= line_number);
        const length = line_number - open.start_line + 1;
        if (length > function_lines_max) try scan.note(.function_length, open.start_line, 1);
        const light = open.assertions < assertions_per_function_min;
        const short = length <= short_function_lines_max;
        if (open.excused_at) |marker_line| {
            if (!light or short) try scan.note(.marker_unused, marker_line, 1);
        } else if (short or (scan.clean and answers.only_answers(scan.code[open.start..]))) {
            assert(length > 0);
        } else {
            scan.functions += 1;
            scan.assertions += open.assertions;
            if (light) try scan.light.append(scan.gpa, open.start_line);
        }
        scan.open_count -= 1;
    }
}

/// The files that hold the signatures Linux, C and Zig set, which say `usize`: system calls,
/// an allocator's interface, the panic handler's. In no other clean file is it said.
const system_signatures = [_][]const u8{
    "src/base/memory.zig",
    "src/gfx/workspace.zig",
    "src/main.zig",
    "src/scenarios.zig",
    "src/sys/calls.zig",
    "src/sys/calls_portable.zig",
    "src/sys/crash.zig",
    "src/sys/os.zig",
    "tools/fuzz.zig",
};

fn holds_signatures(path: []const u8) bool {
    for (system_signatures) |file| if (std.mem.eql(u8, path, file)) return true;
    return false;
}

/// The calls that reach the system, whose results say whether they worked.
const system_calls = [_][]const u8{
    "linux.", "calls.", "std.posix.", "std.os.linux.", "process.",
} ++ through_core_zig ++ c_librarys;
/// The same calls as the tools reach them.
const through_core_zig = [_][]const u8{ "core.calls.", "core.process." };
/// Those the portable calls make on a Mac.
const c_librarys = [_][]const u8{ "c.", "std.c." };

/// How many of a line's catches give up without a word: a marker may give a reason for them,
/// as for an error ignored.
fn gives_up_quietly(code: []const u8) u32 {
    const quiet = count_token(code, "catch return") + count_token(code, "catch break") +
        count_token(code, "catch continue");
    assert(quiet <= code.len);
    return quiet;
}

/// How many system calls' results a line throws away, as `_ = linux.close(fd)` does and
/// `_ = run(…) orelse return` doesn't.
fn system_results_dropped(code: []const u8) u32 {
    assert(std.mem.indexOfScalar(u8, code, '\n') == null);
    var dropped: u32 = 0;
    for (system_calls) |prefix| {
        var at: u32 = 0;
        while (std.mem.indexOfPos(u8, code, at, "_ = ")) |index| {
            at = @intCast(index + "_ = ".len);
            if (!std.mem.startsWith(u8, code[at..], prefix)) continue;
            const rest = code[at..];
            const handled = std.mem.indexOf(u8, rest, " orelse ") != null or
                std.mem.indexOf(u8, rest, " catch ") != null;
            if (!handled) dropped += 1;
        }
    }
    assert(dropped <= code.len);
    return dropped;
}

/// Whether a comment is a marker: it starts with `prefix`, and gives a reason after it.
fn is_marker(comment: []const u8, prefix: []const u8) bool {
    assert(std.mem.startsWith(u8, prefix, "// "));
    assert(prefix[prefix.len - 1] == ' ');
    if (!std.mem.startsWith(u8, comment, prefix)) return false;
    return std.mem.trim(u8, comment[prefix.len..], " ").len > 0;
}

/// Notes every marker that reached no line of code for it to excuse.
fn marked_for_nothing(scan: *Scan, said: Said) !void {
    assert(scan.open_count <= Scan.open_max);
    const lines = [_]?u32{
        said.unbounded_at,
        said.ignored_at,
        said.assertions_at,
        said.usize_at,
        said.not_size_at,
        said.system_memory_at,
    };
    comptime assert(lines.len == @typeInfo(Said).@"struct".field_names.len);
    for (lines) |marker_line| {
        if (marker_line) |at| try scan.note(.marker_unused, at, 1);
    }
}

/// Notes what a line breaks as text: its length and its comment. Returns the markers on the
/// comment lines just above a line of code, null for any other, above which they mark nothing.
fn check_zig_text(scan: *Scan, line: *const Line, line_number: u32) !?Said {
    assert(line.code.len <= line.text.len);
    assert(line_number > 0);
    const trimmed = std.mem.trimStart(u8, line.code, " ");
    if (columns(line.text) > line_columns_max) try scan.note(.line_length, line_number, 1);
    const own_line_comment = line.comment.len > 0 and trimmed.len == 0;
    const continued = scan.previous_comment and own_line_comment;
    const usize_marker = is_marker(line.comment, "// usize: ");
    const starts_with_the_types_name = usize_marker;
    if (bad_comment(line.comment, own_line_comment, continued) and !starts_with_the_types_name) {
        try scan.note(.comment_style, line_number, 1);
    }
    scan.previous_comment = own_line_comment;
    if (own_line_comment) {
        if (is_marker(line.comment, "// Unbounded: ")) scan.said.unbounded_at = line_number;
        if (is_marker(line.comment, "// Ignored: ")) scan.said.ignored_at = line_number;
        if (is_marker(line.comment, "// Assertions: ")) scan.said.assertions_at = line_number;
        if (usize_marker) scan.said.usize_at = line_number;
        if (is_marker(line.comment, "// Not a size: ")) scan.said.not_size_at = line_number;
        if (is_marker(line.comment, "// System memory: ")) {
            scan.said.system_memory_at = line_number;
        }
        return null;
    }
    const above = scan.said;
    scan.said = .{};
    if (trimmed.len > 0) return above;
    if (scan.test_depth == null) try marked_for_nothing(scan, above);
    return null;
}

/// Notes what a line of code outside the tests breaks, and adds its assertions to the
/// function they're in. `said` is the markers on the comment lines just above it.
fn check_zig_code(scan: *Scan, line: *const Line, line_number: u32, said: Said) !void {
    assert(scan.test_depth == null);
    assert(line_number > 0);
    const code = line.code;
    var excuse_used = false;
    if (function_name(code)) |name| {
        const opens = std.mem.indexOfScalar(u8, code, '{') != null;
        if (opens) try check_function_name(scan, name, code, line_number);
        const function: Scan.Function = .{
            .name = name,
            .receiver = first_parameter(code[std.mem.indexOfScalar(u8, code, '(').? + 1 ..]),
            .start_line = line_number,
            .depth = scan.depth,
            .excused_at = said.assertions_at,
            .start = @intCast(@intFromPtr(code.ptr) - @intFromPtr(scan.code.ptr)),
        };
        excuse_used = true;
        scan.pending = null;
        if (std.mem.indexOfScalar(u8, code, '{') != null) {
            open_function(scan, function);
        } else {
            scan.pending = function;
        }
    } else if (scan.pending) |pending| {
        if (pending.receiver.len == 0) scan.pending.?.receiver = first_parameter(code);
        if (std.mem.indexOfScalar(u8, code, '{') != null) {
            var function = scan.pending.?;
            function.depth = scan.depth;
            try check_function_name(scan, function.name, code, function.start_line);
            open_function(scan, function);
            scan.pending = null;
        } else {
            const has_no_body = std.mem.endsWith(u8, std.mem.trimEnd(u8, code, " "), ";");
            if (has_no_body) scan.pending = null;
        }
    } else if (scan.open_count > 0) {
        const open = scan.open[scan.open_count - 1];
        assert(open.start_line < line_number);
        const calls = try count_calls(code, open.name, open.receiver, scan.gpa);
        try scan.note(.recursion, line_number, calls);
    }
    if (!excuse_used) {
        if (said.assertions_at) |at| try scan.note(.marker_unused, at, 1);
    }
    const assertions = count_assertions(code, scan.expects_assert);
    if (scan.open_count > 0) {
        scan.open[scan.open_count - 1].assertions += assertions;
    } else {
        scan.assertions += assertions;
    }
    try check_zig_statement(scan, line, line_number, said);
}

/// Starts reading a function's body, `open_max` deep: far deeper than any code here nests
/// functions, one past it goes unchecked.
fn open_function(scan: *Scan, function: Scan.Function) void {
    assert(function.depth >= 0);
    assert(function.assertions == 0);
    if (scan.open_count == Scan.open_max) return;
    scan.open[scan.open_count] = function;
    scan.open_count += 1;
}

/// Whether a line, following one that ended in `catch`, ignores the error:
/// `{}` or `unreachable` as the first thing on it.
fn ignores_wrapped_catch(after_catch: bool, code: []const u8) bool {
    assert(std.mem.indexOfScalar(u8, code, '\n') == null);
    if (!after_catch) return false;
    const start = std.mem.trimStart(u8, code, " ");
    assert(start.len <= code.len);
    return std.mem.startsWith(u8, start, "{}") or std.mem.startsWith(u8, start, "unreachable");
}

/// Notes what a line of code breaks within a statement, where no marker excuses it: compound
/// assertions, unbraced ifs, ignored errors, unbounded loops, bare sizes and usize.
fn check_zig_statement(scan: *Scan, line: *const Line, line_number: u32, said: Said) !void {
    assert(line_number > 0);
    assert(scan.test_depth == null);
    const code = line.code;
    if (has_compound_assertion(code, scan.expects_assert)) {
        try scan.note(.compound_assertion, line_number, 1);
    }
    if (restates(scan.last_code, code)) try scan.note(.assertion_restated, line_number, 1);
    const compared = count_token(code, "== true") + count_token(code, "== false") +
        count_token(code, "!= true") + count_token(code, "!= false");
    try scan.note(.bool_compared, line_number, compared);
    if (std.mem.trim(u8, code, " ").len > 0) scan.last_code = code;
    if (opens_unbraced(code, scan.after_statement)) {
        try scan.note(.if_without_braces, line_number, 1);
    }
    const ending = std.mem.trimEnd(u8, code, " ");
    if (ending.len > 0) scan.after_statement = ending[ending.len - 1] == ';';
    const wrapped = ignores_wrapped_catch(scan.after_catch, code);
    if (ending.len > 0) scan.after_catch = std.mem.endsWith(u8, ending, " catch");
    const inline_count = count_token(code, "catch {}") +
        count_token(code, "catch unreachable") + count_token(code, "else |_| {}") +
        count_token(code, "_: anyerror") + system_results_dropped(code);
    const ignored = inline_count + @intFromBool(wrapped);
    const on_line = is_marker(line.comment, "// Ignored: ");
    if (!on_line and said.ignored_at == null) {
        try scan.note(.error_ignored, line_number, ignored);
    } else if (ignored + gives_up_quietly(code) == 0) {
        try scan.note(.marker_unused, if (on_line) line_number else said.ignored_at.?, 1);
    }
    const loops = count_token(code, "while (true)") + count_token(code, "for (0..)");
    if (said.unbounded_at) |at| {
        if (loops == 0) try scan.note(.marker_unused, at, 1);
    } else {
        try scan.note(.loop_unbounded, line_number, loops);
    }
    if (scan.lays_out) {
        const bare = bare_sizes(code, scan.in_points);
        const marked = is_marker(line.comment, "// Not a size: ") or said.not_size_at != null;
        if (marked) {
            if (bare == 0) try scan.note(.marker_unused, said.not_size_at orelse line_number, 1);
        } else {
            try scan.note(.layout_number, line_number, bare);
        }
    } else if (said.not_size_at) |at| {
        try scan.note(.marker_unused, at, 1);
    }
    try check_system_memory(scan, line, line_number, said);
    const sizes = count_token(code, "usize");
    const usize_here = is_marker(line.comment, "// usize: ");
    if (usize_here or said.usize_at != null) {
        if (sizes == 0) try scan.note(.marker_unused, said.usize_at orelse line_number, 1);
    } else if (!scan.clean or !scan.holds_signatures) {
        try scan.note(.usize_used, line_number, sizes);
    }
}

/// Every Zig file's breaks, and every script's, by path.
const Found = struct { path: []const u8, breaks: []const Break };

/// The one script that may stay shell (docs/TIGER_STYLE.md, "Dependencies and tooling"), as
/// long as it's a shim: its `#!` line, comments, and one line that runs the Zig.
const shim_path = "device/kindle/noface.sh";
const shim_code_lines_max = 1;

/// Whether a script is the Kindle's shim, small enough to stay one.
fn is_shim(path: []const u8, source: []const u8) bool {
    assert(path.len > 0);
    if (!std.mem.eql(u8, path, shim_path)) return false;
    var code_lines: u32 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const blank_or_comment = trimmed.len == 0 or trimmed[0] == '#';
        if (blank_or_comment) continue;
        code_lines += 1;
    }
    assert(code_lines <= source.len);
    return code_lines <= shim_code_lines_max;
}

/// What to do about a break of each rule, printed once for every rule broken.
fn advice(rule: Rule) []const u8 {
    return switch (rule) {
        .line_length => "lines are at most 100 columns",
        .function_length => "functions are at most 70 lines: split it",
        .function_name => "functions are snake_case",
        .assertion_density => "two assertions per function that changes something, on average: " ++
            "state, where listed, what callers must give and what they get back",
        .recursion => "no recursion: walk with an explicit, bounded stack",
        .compound_assertion => "split it: `assert(a); assert(b);`",
        .assertion_restated => "remove it, or assert something the line above doesn't say",
        .bool_compared => "use the bool itself, or `orelse` with why no answer means that",
        .if_without_braces => "a body on its own line takes braces",
        .error_ignored => "handle the error: return it, log it, or answer with what is then " ++
            "missing (a null, a count of none)",
        .comment_style => "comments start with a space, and a sentence with a capital",
        .loop_unbounded => "bound the loop, or give it the condition it ends on",
        .usize_used => "size it (u32, u64); an address is a pointer; a signature Linux, C or " ++
            "Zig sets belongs in the files that hold them (`system_signatures`)",
        .script_not_zig => "tooling is Zig",
        .comment_in_code => comments.advice.get(.comment_in_code),
        .description_long => comments.advice.get(.description_long),
        .description_excuse => comments.advice.get(.description_excuse),
        .marker_unused => "the marker excuses nothing: remove it",
        .import_inline => "move the import to the top of the file",
        .import_unused => "remove the import",
        .allocator_unbudgeted => "take it from a budget (base/memory.zig), " ++
            "or be given an allocator",
        .layout_number => "take it from style.zig's scale (style.space, style.text, " ++
            "style.fingertip…) or work it out from the parts it sits by; in a file of " ++
            "points of its own (src/input/touch.zig), give it to its pt( in points",
    };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 2) return error.Usage;
    const io = init.io;
    var root = try std.Io.Dir.cwd().openDir(io, args[1], .{ .iterate = true });
    defer root.close(io);
    const found = try find_breaks(io, root, gpa);
    assert(found.len > 0);
    for (comments.clean) |place| {
        for (found) |f| {
            if (std.mem.startsWith(u8, f.path, place)) break;
        } else {
            std.debug.print("{s}: no file there to hold to comments.zig's rules\n", .{place});
            return error.CleanPlaceMissing;
        }
    }

    var total: u32 = 0;
    var rules_broken: std.EnumSet(Rule) = .empty;
    for (found) |f| {
        for (f.breaks) |b| {
            std.debug.print("{s}:{d}: {s}\n", .{ f.path, b.line, @tagName(b.rule) });
            rules_broken.insert(b.rule);
            total += 1;
        }
    }
    assert(rules_broken.count() <= total);
    if (total > 0) {
        var rules = rules_broken.iterator();
        while (rules.next()) |rule| {
            std.debug.print("  {s}: {s}\n", .{ @tagName(rule), advice(rule) });
        }
        std.debug.print("{d} Tiger Style breaks (docs/TIGER_STYLE.md)\n", .{total});
        std.process.exit(1);
    }
    std.debug.print("style ok\n", .{});
}

/// Folders of the repository that hold nothing of its own: what builds and git keep, whose
/// files come and go as a build runs, and the tools' local copies, worktrees among them.
const not_ours = [_][]const u8{ ".git", "zig-out", ".zig-cache", "zig-pkg", ".claude" };
/// What scripts are written as, by their file's ending.
const script_endings = [_][]const u8{ ".sh", ".bash", ".py", ".js", ".rb", ".pl", ".lua" };

/// Every script anywhere in the repository but the Kindle's shim, never looking into a folder
/// that's `not_ours`, nor another checkout.
fn find_scripts(
    io: std.Io,
    root: std.Io.Dir,
    gpa: std.mem.Allocator,
    found: *std.ArrayList(Found),
) !void {
    const before = found.items.len;
    const zig_files_are_found_first = before > 0;
    assert(zig_files_are_found_first);
    var walker = try root.walkSelectively(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (listed(&not_ours, entry.basename)) continue;
            if (own_checkout(io, entry)) continue;
            try walker.enter(io, entry);
            continue;
        }
        if (entry.kind != .file) continue;
        if (!is_script(io, root, entry.path)) continue;
        const source = try root.readFileAlloc(io, entry.path, gpa, .limited(1 << 20));
        if (is_shim(entry.path, source)) continue;
        const path = try gpa.dupe(u8, entry.path);
        const breaks = try gpa.dupe(Break, &.{.{ .rule = .script_not_zig, .line = 1 }});
        try found.append(gpa, .{ .path = path, .breaks = breaks });
    }
    assert(found.items.len >= before);
}

/// Whether a folder is another checkout of a repository: it has a `.git` of its own.
fn own_checkout(io: std.Io, entry: std.Io.Dir.Walker.Entry) bool {
    assert(entry.kind == .directory);
    assert(entry.basename.len > 0);
    var sub = entry.dir.openDir(io, entry.basename, .{}) catch return false;
    defer sub.close(io);
    _ = sub.statFile(io, ".git", .{}) catch return false;
    return true;
}

/// Whether the file at `path` is a script: named as one, or starting `#!`, which runs it
/// whatever its name. One that can't be read can't be run either.
fn is_script(io: std.Io, root: std.Io.Dir, path: []const u8) bool {
    assert(path.len > 0);
    for (script_endings) |ending| {
        if (std.mem.endsWith(u8, path, ending)) return true;
    }
    var head: [2]u8 = undefined;
    const start = root.readFile(io, path, &head) catch return false;
    assert(start.len <= head.len);
    return std.mem.eql(u8, start, "#!");
}

/// Every Zig file's breaks, and every script's, sorted by path.
fn find_breaks(io: std.Io, root: std.Io.Dir, gpa: std.mem.Allocator) ![]const Found {
    var found: std.ArrayList(Found) = .empty;
    for ([_][]const u8{ "src", "tools", "device" }) |folder| {
        var dir = try root.openDir(io, folder, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ folder, entry.path });
            var breaks: []const Break = &.{};
            if (std.mem.endsWith(u8, path, ".zig")) {
                const source = try dir.readFileAlloc(io, entry.path, gpa, .limited(8 << 20));
                breaks = try check_zig(path, source, gpa);
            } else continue;
            try found.append(gpa, .{ .path = path, .breaks = breaks });
        }
    }
    try find_scripts(io, root, gpa, &found);
    const build_source = try root.readFileAlloc(io, "build.zig", gpa, .limited(1 << 20));
    const build_breaks = try check_zig("build.zig", build_source, gpa);
    try found.append(gpa, .{ .path = "build.zig", .breaks = build_breaks });
    std.mem.sort(Found, found.items, {}, struct {
        fn before(_: void, a: Found, b: Found) bool {
            assert(a.path.len > 0);
            assert(b.path.len > 0);
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.before);
    assert(found.items.len > 0);
    for (found.items[1..], found.items[0 .. found.items.len - 1]) |f, previous| {
        assert(std.mem.lessThan(u8, previous.path, f.path));
    }
    return found.items;
}

/// How many times `source` breaks `rule`.
fn count_in(source: []const u8, rule: Rule) !u32 {
    const breaks = try check_zig("src/not_clean/a.zig", source, std.testing.allocator);
    defer std.testing.allocator.free(breaks);
    var count: u32 = 0;
    for (breaks) |b| {
        if (b.rule == rule) count += 1;
    }
    return count;
}

test "long lines and camelCase functions count; type functions keep their case" {
    const long_string: [100]u8 = @splat('a');
    const source =
        \\fn goodName() void {}
        \\fn good_name() void {}
        \\fn IFEXITED() void {}
        \\fn Step(comptime T: type) type {
        \\    return T;
        \\}
        \\
    ++ "const x = \"" ++ long_string ++ "\";";
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .function_name));
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .line_length));
}

test "assertions are counted against functions; a short function is left out" {
    const two =
        \\fn f(a: u32) u32 {
        \\    assert(a > 0);
        \\    check.that(a < 9, "small");
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    return a;
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 0), try count_in(two, .assertion_density));
    const none =
        \\fn f() void {
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
        \\fn g() void {
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 2), try count_in(none, .assertion_density));
    const short = "fn f() void {}\nfn g(a: u32) void {\n    _ = a;\n}\n";
    try std.testing.expectEqual(@as(u32, 0), try count_in(short, .assertion_density));
}

test "assertions average per file, one function's making up for another's, however it's signed" {
    const even =
        \\fn f(a: u32) void {
        \\    assert(a > 0);
        \\    assert(a < 9);
        \\    assert(a != 3);
        \\    assert(a != 4);
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
        \\fn g(
        \\    a: u32,
        \\) void {
        \\    _ = a;
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 0), try count_in(even, .assertion_density));
    const one_too_few = comptime even[0..std.mem.indexOf(u8, even, "    assert(a != 4);").?] ++
        even[std.mem.indexOf(u8, even, "    assert(a != 4);").? + "    assert(a != 4);\n".len ..];
    const breaks = try check_zig("src/sys/a.zig", one_too_few, std.testing.allocator);
    defer std.testing.allocator.free(breaks);
    try std.testing.expect(breaks.len == 1);
    try std.testing.expectEqual(Break{ .rule = .assertion_density, .line = 12 }, breaks[0]);
}

test "an inner function's assertions are its own, never its outer one's" {
    const nested =
        \\fn outer() void {
        \\    const S = struct {
        \\        fn inner(n: u32) void {
        \\            assert(n > 0);
        \\            assert(n < 9);
        \\        }
        \\    };
        \\    _ = S;
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(nested, .assertion_density));
}

test "in a clean file what only answers isn't short of assertions, nothing marked is" {
    const lines: [6][19]u8 = @splat("    const b = a();\n".*);
    const body = " {\n" ++ comptime std.mem.sliceAsBytes(&lines) ++ "}\n";
    const cases = [_]struct { []const u8, u32 }{
        .{ "fn f(text: []const u8, at: u32) ?u32", 0 }, .{ "fn f(a: Item) bool", 0 },
        .{ "fn f(\n    a: u8,\n) error{Bad}!u8", 0 },   .{ "fn f(a: u32) u32", 0 },
        .{ "fn f(a: *const Item) u32", 0 },             .{ "fn f(a: u32) void", 1 },
        .{ "fn f(a: u32) !void", 1 },                   .{ "fn f(a: *Item) bool", 1 },
        .{ "fn f(out: []u8) ?u32", 1 },                 .{ "fn f(alloc: Allocator) !u32", 1 },
        .{ "fn f() !void", 1 },
    };
    for (cases) |case| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{ case[0], body });
        defer std.testing.allocator.free(source);
        const breaks = try check_zig("src/text/a.zig", source, std.testing.allocator);
        defer std.testing.allocator.free(breaks);
        try std.testing.expectEqual(case[1], @as(u32, @intCast(breaks.len)));
        try std.testing.expectEqual(@as(u32, 1), try count_in(source, .assertion_density));
    }
    const marked = "// Assertions: it can't.\nfn f(a: *Item) u32" ++ body;
    const breaks = try check_zig("src/text/a.zig", marked, std.testing.allocator);
    defer std.testing.allocator.free(breaks);
    try std.testing.expectEqual(@as(usize, 1), breaks.len);
    try std.testing.expectEqual(Rule.comment_in_code, breaks[0].rule);
}

test "a call to invariants() asserts; its definition isn't one" {
    const source =
        \\fn invariants(in: *const Input) void {
        \\    assert(in.a > 0);
        \\    assert(in.b > 0);
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
        \\fn handle(in: *Input) void {
        \\    in.invariants();
        \\    defer in.invariants();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
        \\fn idle(in: *Input) void {
        \\    _ = in;
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
    ;
    const only_idle = try count_in(source, .assertion_density);
    try std.testing.expectEqual(@as(u32, 1), only_idle);
}

test "in the scenarios, and only there, `expect(` is an assertion" {
    const source =
        \\fn run() !void {
        \\    try expect(a, "a");
        \\    try expect(b and c, "b and c");
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
    ;
    for ([_][]const u8{ "src/scenarios.zig", "src/scenarios/reading.zig" }) |path| {
        const in_scenarios = try check_zig(path, source, std.testing.allocator);
        defer std.testing.allocator.free(in_scenarios);
        try std.testing.expect(in_scenarios.len == 1);
        try std.testing.expectEqual(Rule.compound_assertion, in_scenarios[0].rule);
    }
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .assertion_density));
    try std.testing.expectEqual(@as(u32, 0), try count_in(source, .compound_assertion));
}

test "a function marked `// Assertions:` is excused; a marker excusing nothing counts" {
    const source =
        \\/// A wrapper.
        \\// Assertions: a wrapper over outside data.
        \\fn f() void {
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
        \\// Assertions: this one has its two.
        \\fn g(a: u32) void {
        \\    assert(a > 0);
        \\    assert(a < 9);
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
        \\// Assertions: this one is short, so left out anyway.
        \\fn s() void {}
        \\// Assertions:
        \\fn h() void {
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
        \\fn i(a: u32) void {
        \\    assert(a > 0);
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\    work();
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 2), try count_in(source, .assertion_density));
    try std.testing.expectEqual(@as(u32, 2), try count_in(source, .marker_unused));
}

test "usize counts unless `// usize:` on its line or just above says why" {
    const source =
        \\const a: usize = 1;
        \\const b: usize = 2; // usize: the kernel's ABI
        \\// usize: C's size_t
        \\const c: usize = 3;
        \\// usize: nothing here
        \\const d: u32 = 4;
        \\const e: u32 = 5; // usize: nor here
        \\// usize: a blank line ends what a marker covers
        \\
        \\const f: usize = 6;
        \\const g: u32 = 7; // usize_used isn't usize
    ;
    try std.testing.expectEqual(@as(u32, 2), try count_in(source, .usize_used));
    try std.testing.expectEqual(@as(u32, 3), try count_in(source, .marker_unused));
    try std.testing.expectEqual(@as(u32, 0), try count_in(source, .comment_style));
}

test "tests don't count as functions or toward any rule" {
    const source =
        \\test "x" {
        \\    const a = 1;
        \\    while (true) {}
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 0), try count_in(source, .assertion_density));
    try std.testing.expectEqual(@as(u32, 0), try count_in(source, .loop_unbounded));
}

test "compound assertions, unbraced ifs, ignored errors and recursion count" {
    const source =
        \\fn walk(n: u32) u32 {
        \\    assert(n > 0 and n < 9);
        \\    assert(n > 0);
        \\    if (n == 1)
        \\        return 1;
        \\    foo() catch {};
        \\    const x = foo() catch
        \\        unreachable;
        \\    return walk(n - 1);
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .compound_assertion));
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .if_without_braces));
    try std.testing.expectEqual(@as(u32, 2), try count_in(source, .error_ignored));
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .recursion));
}

test "an assertion of what the line above just made true counts" {
    const source =
        \\fn walk(w: *W, n: u32) u32 {
        \\    w.fd = -1;
        \\    assert(w.fd == -1);
        \\    if (n < 3) return 0;
        \\    assert(n >= 3);
        \\    if (n == 4) return 1;
        \\    // A comment between
        \\    assert(!(n == 4));
        \\    if (n > 9 or n == 7) return 2;
        \\    assert(n != 7);
        \\    w.fd = 2;
        \\    assert(w.fd > 0);
        \\    const m = n * 2;
        \\    assert(m == n * 2);
        \\    return n;
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 3), try count_in(source, .assertion_restated));
}

test "a bool compared with true or false counts" {
    const source =
        \\fn ask(on: ?bool, b: bool) bool {
        \\    assert(b or !b);
        \\    if (on == true) return b == false;
        \\    return on orelse false;
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 2), try count_in(source, .bool_compared));
}

test "comments start with a capital after a space; a continued sentence needn't" {
    const source =
        \\// A sentence that goes
        \\// on to the next line.
        \\//no space
        \\const b = 2;
        \\// lowercase start
        \\const a = 1; // a phrase after code is fine
    ;
    try std.testing.expectEqual(@as(u32, 2), try count_in(source, .comment_style));
}

test "long functions count" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "fn long() void {\n");
    for (0..70) |_| try source.appendSlice(std.testing.allocator, "    _ = 1;\n");
    try source.appendSlice(std.testing.allocator, "}\n");
    try std.testing.expectEqual(@as(u32, 1), try count_in(source.items, .function_length));
}

test "braces and keywords inside strings and comments don't count" {
    const source =
        \\fn f() void {
        \\    const s = "{ while (true) }";
        \\    // while (true) {
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 0), try count_in(source, .loop_unbounded));
}

test "a loop or an ignored error with its reason given doesn't count" {
    const source =
        \\fn f() void {
        \\    // Unbounded: the reader's loop runs until noface quits.
        \\    while (true) {}
        \\    while (true) {}
        \\    g() catch {}; // Ignored: a missing cover only means no picture.
        \\    g() catch {};
        \\    // Unbounded: but the loop below is bounded.
        \\    for (0..9) |_| {}
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .loop_unbounded));
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .error_ignored));
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .marker_unused));
}

test "an if expression's else, a phrase after code, and C declarations don't count" {
    const source =
        \\extern fn ft_open(data: [*]const u8) ?*anyopaque;
        \\fn pick(c: bool) u32 {
        \\    assert(@TypeOf(c) == bool);
        \\    assert(@sizeOf(u32) == 4);
        \\    const x = if (c)
        \\        1
        \\    else
        \\        2;
        \\    return x; // a phrase is fine here
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 0), try count_in(source, .if_without_braces));
    try std.testing.expectEqual(@as(u32, 0), try count_in(source, .comment_style));
    try std.testing.expectEqual(@as(u32, 0), try count_in(source, .assertion_density));
}

test "a function inside a struct inside a function is checked for calling itself" {
    const source =
        \\fn outer() void {
        \\    const S = struct {
        \\        fn inner(n: u32) u32 {
        \\            return inner(n - 1);
        \\        }
        \\    };
        \\    _ = S;
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .recursion));
}

test "only the Kindle's noface.sh may stay shell, and only as a one-line shim" {
    const shim = "#!/bin/sh\n# Why it's shell.\nexec /mnt/us/noface/noface-launch \"$0\"\n";
    try std.testing.expect(is_shim("device/kindle/noface.sh", shim));
    try std.testing.expect(!is_shim("device/start.sh", shim));
    const grown = shim ++ "sleep 2\n";
    try std.testing.expect(!is_shim("device/kindle/noface.sh", grown));
}

test "imports are at a file's top, and each is used" {
    const source =
        \\const std = @import("std");
        \\const unused = @import("unused.zig");
        \\fn f() void {
        \\    const inner = @import("inner.zig");
        \\    _ = inner;
        \\    _ = std;
        \\    const text = "@import(\\"in a string\\")";
        \\    _ = text;
        \\}
        \\test {
        \\    _ = @import("listed.zig");
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .import_inline));
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .import_unused));
}

test "an import below the file's first function or type is out of place" {
    const source =
        \\const std = @import("std");
        \\const T = @import("t.zig").T;
        \\const is_root = @import("root") == @This();
        \\pub const Kind = enum { a, b };
        \\const late = @import("late.zig");
        \\fn f() void {
        \\    _ = std;
        \\    _ = T;
        \\    _ = is_root;
        \\    _ = late;
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .import_inline));
}

test "an import named only by its own line, field and all, is unused" {
    const source =
        \\const failed = @import("os.zig").failed;
        \\const used = @import("used.zig").used;
        \\fn f() void {
        \\    _ = used;
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .import_unused));
}

test "an error dropped by an empty else capture is ignored unless it says why" {
    const source =
        \\fn f() void {
        \\    if (g()) |_| {} else |_| {}
        \\    if (g()) |_| {} else |_| {} // Ignored: nothing to undo
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .error_ignored));
}

test "a size in the screens' code comes from the scale, and a marked number may stay" {
    const source =
        \\const style = @import("style.zig");
        \\const row_gap = 24;
        \\const row_height = style.space.band;
        \\const half_width = style.screen_width / 4;
        \\const tries_max = 40;
        \\fn draw(page: Page) void {
        \\    page.fill_rect(0, 0, 4, 4, style.black);
        \\    page.fill_rect(0, 0, style.border, 2, style.black);
        \\    var label: [16]u8 = undefined;
        \\    // Not a size: the fourth row
        \\    row(page, 3);
        \\    assert(row_gap >= 3);
        \\    page.fill_rect(0, 0, @divTrunc(page.width, 3), 3 * style.fingertip, style.black);
        \\    page.fill_rect(@divTrunc(page.width, 2), 0, 12, 1, style.black);
        \\    page.fill_rect(0, 0, @divTrunc(f(page.width, 5), 2), 1, style.black);
        \\    page.fill_rect(0, 0, 2 * 150, 100 * n, style.black);
        \\    page.pill(x, x, y, r - 2, style.white);
        \\    page.fill_rect(0, 0, (count - 1) * gap, style.stroke, style.rule);
        \\    switch (n) {
        \\        1 => page.fill_rect(0, 0, w, h, style.black),
        \\        else => {},
        \\    }
        \\}
        \\const edge_px = 2;
        \\const parts_max = 2;
    ;
    const in_ui = try check_zig("src/ui/menu.zig", source, std.testing.allocator);
    defer std.testing.allocator.free(in_ui);
    var bare: u32 = 0;
    var unused: u32 = 0;
    for (in_ui) |b| {
        if (b.rule == .layout_number) bare += 1;
        if (b.rule == .marker_unused) unused += 1;
    }
    const big = [_][]const u8{ "24", "4", "4", "12", "5", "150", "100" };
    const small = [_][]const u8{ "2", "1", "1", "r - 2", "edge_px" };
    try std.testing.expectEqual(big.len + small.len, bare);
    const over_a_row_of_no_size = unused;
    try std.testing.expectEqual(@as(u32, 1), over_a_row_of_no_size);
    const in_style = try check_zig("src/ui/style.zig", source, std.testing.allocator);
    defer std.testing.allocator.free(in_style);
    for (in_style) |b| try std.testing.expect(b.rule != .layout_number);
}

test "the size rule covers the code that lays out the screen, and only that" {
    for ([_][]const u8{
        "src/ui/menu.zig",     "src/screens/reader.zig", "src/layout/text.zig",
        "src/gfx/image.zig",   "src/app.zig",            "src/display.zig",
        "src/input/touch.zig",
    }) |path| try std.testing.expect(is_layout(path));
    for ([_][]const u8{
        "src/ui/style.zig",     "src/ui/icons.zig", "src/gfx/jpeg.zig",
        "src/gfx/truetype.zig", "src/sys/os.zig",   "src/input/input.zig",
        "src/model/book.zig",   "tools/e2e.zig",    "build.zig",
    }) |path| try std.testing.expect(!is_layout(path));
}

test "a file of points of its own gives its numbers to its pt(, which excuses none elsewhere" {
    const source =
        \\const top_zone = pt(48);
        \\const hold_slop = 36;
        \\const bottom_strip = pt(28.8);
        \\const corner_width = 300;
        \\const pull_distance = pt(-19.2);
        \\const swipe_distance = adapt(200);
    ;
    const in_points = try check_zig("src/input/touch.zig", source, std.testing.allocator);
    defer std.testing.allocator.free(in_points);
    var bare: u32 = 0;
    for (in_points) |b| {
        if (b.rule == .layout_number) bare += 1;
    }
    const not_given_to_pt = [_][]const u8{ "36", "300", "200" };
    try std.testing.expectEqual(not_given_to_pt.len, bare);
    const in_ui = try check_zig("src/ui/menu.zig", source, std.testing.allocator);
    defer std.testing.allocator.free(in_ui);
    bare = 0;
    for (in_ui) |b| {
        if (b.rule == .layout_number) bare += 1;
    }
    try std.testing.expectEqual(@as(u32, 6), bare);
}

test "a method calling itself through its receiver, Self or @This() is recursion" {
    const source =
        \\const Tree = struct {
        \\    fn walk(t: *Tree) void {
        \\        assert(t.depth > 0);
        \\        assert(t.depth < 9);
        \\        t.walk();
        \\        Self.walk(t);
        \\        t.child.walk(); // Another's walk: not counted
        \\    }
        \\};
    ;
    try std.testing.expectEqual(@as(u32, 2), try count_in(source, .recursion));
}

test "an open range is a loop without a bound, as while (true) is" {
    const source =
        \\fn f() void {
        \\    assert(true);
        \\    assert(true);
        \\    for (0..) |_| {}
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .loop_unbounded));
}

test "an import named only after a dot elsewhere is still unused" {
    const source =
        \\const cover = @import("cover.zig");
        \\const style = @import("style.zig");
        \\fn f() u32 {
        \\    assert(true);
        \\    assert(true);
        \\    return style.cover.width;
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .import_unused));
}

test "a wrapped signature returning a type keeps its TitleCase" {
    const source =
        \\fn Wrapped(
        \\    comptime T: type,
        \\) type {
        \\    assert(@sizeOf(T) > 0);
        \\    assert(@sizeOf(T) < 9);
        \\    return T;
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 0), try count_in(source, .function_name));
}

test "a system call's result thrown away needs its reason, above or on the line" {
    const source =
        \\fn f(fd: i32) void {
        \\    assert(fd >= 0);
        \\    assert(fd < 9);
        \\    _ = linux.close(fd);
        \\    // Ignored: only read
        \\    _ = linux.close(fd);
        \\    _ = linux.close(fd); // Ignored: only read
        \\    _ = process.run(&argv, &out) orelse return;
        \\    const x = 1; // Ignored: nothing here to ignore
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .error_ignored));
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .marker_unused));
}

test "the app's memory comes from a budget, or says why it can't; the tests' helpers' needn't" {
    const source =
        \\fn a() void {
        \\    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        \\    // System memory: the self-test's own lists, beside the app's regions
        \\    var kept = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        \\    assert(true);
        \\    assert(true);
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(source, .allocator_unbudgeted));
    const needless =
        \\fn b() void {
        \\    // System memory: nothing
        \\    const x = 1;
        \\    assert(x == 1);
        \\    assert(x > 0);
        \\}
    ;
    try std.testing.expectEqual(@as(u32, 1), try count_in(needless, .marker_unused));
    const helper = try check_zig("src/testing/a.zig", source, std.testing.allocator);
    defer std.testing.allocator.free(helper);
    for (helper) |b| try std.testing.expect(b.rule != .allocator_unbudgeted);
}
