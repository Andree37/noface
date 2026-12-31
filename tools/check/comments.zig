//! The rules of comments (docs/TIGER_STYLE.md, "Comments"): none in or beside code but the
//! bare citation of a spec, and a short description above a file or a declaration.
const std = @import("std");
const assert = std.debug.assert;

/// The files and folders held to these rules, a folder ending in `/`.
pub const clean = [_][]const u8{
    "build.zig",
    "src/app.zig",
    "src/article_download.zig",
    "src/base/",
    "src/battery_log.zig",
    "src/core.zig",
    "src/dict_download.zig",
    "src/display.zig",
    "src/doctor.zig",
    "src/epd/",
    "src/epub/",
    "src/font_files.zig",
    "src/formats.zig",
    "src/gfx/",
    "src/input/",
    "src/kindle/",
    "src/languages.zig",
    "src/launch.zig",
    "src/launcher/",
    "src/layout/",
    "src/layouts.zig",
    "src/library/",
    "src/logging.zig",
    "src/main.zig",
    "src/model/",
    "src/opds_catalogs.zig",
    "src/panels/",
    "src/pdf/",
    "src/platform.zig",
    "src/platform/",
    "src/pretend/",
    "src/reading_lists.zig",
    "src/regions.zig",
    "src/render/",
    "src/scenarios.zig",
    "src/scenarios/",
    "src/screens/",
    "src/setup.zig",
    "src/source_lines.zig",
    "src/sys/",
    "src/testdata/",
    "src/testing/",
    "src/tests.zig",
    "src/text/",
    "src/typefaces.zig",
    "src/ui/",
    "src/user_data.zig",
    "src/web/",
    "src/wifi_saver.zig",
    "tools/build_dictionary.zig",
    "tools/check/",
    "tools/cjk_tables.zig",
    "tools/conformance.zig",
    "tools/conformance/",
    "tools/e2e.zig",
    "tools/fbcap.zig",
    "tools/fbrec.zig",
    "tools/fuzz.zig",
    "tools/fuzz/",
    "tools/line_break_table.zig",
    "tools/package.zig",
    "tools/panelshot.zig",
    "tools/pdf_bench.zig",
    "tools/pgm2png.zig",
    "tools/picture_bench.zig",
    "tools/strip.zig",
    "tools/touchsim.zig",
    "tools/tour.zig",
    "tools/tour/",
    "tools/walk_bench.zig",
    "tools/web_article.zig",
    "tools/xtap.zig",
    "tools/zip_table.zig",
};

pub const Kind = enum { comment_in_code, description_long, description_excuse };

/// A comment that breaks a rule, on a line counted from 1.
pub const Found = struct { kind: Kind, line: u32 };

const file_lines_max = 4;
const declaration_lines_max = 2;
/// The most letters in a section's number: those of `LB15a`.
const section_letters_max = 3;

/// Words by which a description tells of a case apart, or why the code is as it is.
const excuses = [_][]const u8{
    "anyway",       "because",         "but for", "even if",     "even though",
    "even when",    "except",          "for now", "hack",        "instead",
    "just in case", "for some reason", "kludge",  "otherwise",   "special case",
    "temporarily",  "unless",          "usually", "work around", "workaround",
};

/// The marks of work left undone, in capitals as they're written.
const undone = [_][]const u8{ "FIXME", "TODO", "XXX" };

/// What a citation starts with: the names of the specs noface follows.
const specs = [_][]const u8{
    "Adobe",     "BCP",                "CSS",        "CSS Cascading",
    "CSS Color", "CSS Counter Styles", "CSS Fonts",  "CSS Generated Content",
    "CSS Lists", "CSS Namespaces",     "CSS Values", "Encoding",
    "EPUB",      "FIPS",               "HTML",       "ISO",
    "Infra",     "JPEG",               "OCF",        "OPDS",
    "OpenType",  "PDF",                "PNG",        "RFC",
    "RSS",       "SVG",                "T.4",        "T.6",
    "T.800",     "T.81",               "T.88",       "TrueType",
    "UAX",       "Unicode",            "WebP",       "XML",
};
/// The words a citation may have between its sections.
const between_sections = [_][]const u8{ "and", "annex", "figure", "table", "to" };

/// Whether the file at `path` is held to these rules.
pub fn is_clean(path: []const u8) bool {
    for (clean) |place| {
        const folder = std.mem.endsWith(u8, place, "/");
        if (folder and std.mem.startsWith(u8, path, place)) return true;
        if (std.mem.eql(u8, path, place)) return true;
    }
    return false;
}

/// The comments in `source` that break a rule, in order. The caller frees the list.
pub fn check(source: [:0]const u8, gpa: std.mem.Allocator) ![]Found {
    assert(source.len <= std.math.maxInt(u32));
    var found: std.ArrayList(Found) = .empty;
    errdefer found.deinit(gpa);
    var description: Description = .{};
    defer description.text.deinit(gpa);
    var tokens: std.zig.Tokenizer = .init(source);
    var line: u32 = 1;
    var at: u32 = @intCast(tokens.index);
    for (0..source.len + 1) |_| {
        const token = tokens.next();
        assert(token.loc.start >= at);
        const between = source[at..token.loc.start];
        try check_between(between, line, &found, gpa);
        line += count_lines(between);
        const text = source[token.loc.start..token.loc.end];
        const lines_max: u32 = switch (token.tag) {
            .doc_comment => declaration_lines_max,
            .container_doc_comment => file_lines_max,
            else => 0,
        };
        if (lines_max != description.count_max) try description.end(&found, gpa);
        if (lines_max > 0) try description.add(text, line, lines_max, gpa);
        line += count_lines(text);
        at = @intCast(token.loc.end);
        if (token.tag == .eof) break;
    } else unreachable;
    assert(at == source.len);
    std.mem.sort(Found, found.items, {}, is_before);
    return found.toOwnedSlice(gpa);
}

fn is_before(_: void, a: Found, b: Found) bool {
    return a.line < b.line;
}

fn count_lines(text: []const u8) u32 {
    return @intCast(std.mem.countScalar(u8, text, '\n'));
}

/// Notes each comment in `between`, the text from one token to the next, from `line` on.
fn check_between(
    between: []const u8,
    line: u32,
    found: *std.ArrayList(Found),
    gpa: std.mem.Allocator,
) !void {
    assert(line > 0);
    var lines = std.mem.splitScalar(u8, between, '\n');
    var number = line;
    while (lines.next()) |text| : (number += 1) {
        const comment = std.mem.trim(u8, text, " \r\t");
        if (comment.len == 0) continue;
        assert(std.mem.startsWith(u8, comment, "//"));
        if (is_citation(comment)) continue;
        try found.append(gpa, .{ .kind = .comment_in_code, .line = number });
    }
}

/// The lines of description above a file's code or a declaration, joined as they're read.
const Description = struct {
    text: std.ArrayList(u8) = .empty,
    line: u32 = 0,
    count: u32 = 0,
    count_max: u32 = 0,

    fn add(
        description: *Description,
        text: []const u8,
        line: u32,
        count_max: u32,
        gpa: std.mem.Allocator,
    ) !void {
        assert(line > 0);
        assert(text.len >= "///".len);
        if (description.count == 0) description.line = line;
        description.count += 1;
        description.count_max = count_max;
        try description.text.appendSlice(gpa, std.mem.trim(u8, text["///".len..], " \r"));
        try description.text.append(gpa, ' ');
    }

    /// Notes what the description read breaks, and empties it for the next.
    fn end(description: *Description, found: *std.ArrayList(Found), gpa: std.mem.Allocator) !void {
        assert((description.count == 0) == (description.count_max == 0));
        assert((description.count == 0) == (description.line == 0));
        if (description.count > description.count_max) {
            try found.append(gpa, .{ .kind = .description_long, .line = description.line });
        }
        if (has_excuse(description.text.items)) {
            try found.append(gpa, .{ .kind = .description_excuse, .line = description.line });
        }
        description.text.clearRetainingCapacity();
        description.* = .{ .text = description.text };
    }
};

/// Whether `text` has one of `excuses` or `undone`, as whole words outside its backticks.
fn has_excuse(text: []const u8) bool {
    const ticks = std.mem.countScalar(u8, text, '`');
    var pieces = std.mem.splitScalar(u8, text, '`');
    for (0..ticks + 1) |index| {
        const piece = pieces.next().?;
        const closed = index < ticks;
        if (index % 2 == 1 and closed) continue;
        for (excuses) |excuse| if (has_words(piece, excuse, same_letter)) return true;
        for (undone) |mark| if (has_words(piece, mark, same_byte)) return true;
    }
    return false;
}

fn same_byte(a: u8, b: u8) bool {
    return a == b;
}

/// Whether `a` and `b` are one letter in either case, a hyphen as a space.
fn same_letter(a: u8, b: u8) bool {
    const spaced = if (a == '-') ' ' else a;
    return std.ascii.toLower(spaced) == std.ascii.toLower(b);
}

fn has_words(text: []const u8, words: []const u8, same: *const fn (u8, u8) bool) bool {
    assert(words.len > 0);
    if (text.len < words.len) return false;
    for (0..text.len - words.len + 1) |index| {
        const end = index + words.len;
        const found = for (text[index..end], words) |a, b| {
            if (!same(a, b)) break false;
        } else true;
        const starts = index == 0 or !std.ascii.isAlphanumeric(text[index - 1]);
        const ends = end == text.len or !std.ascii.isAlphanumeric(text[end]);
        if (found and starts and ends) return true;
    }
    return false;
}

/// Whether `comment` names a spec and its sections, and nothing more.
fn is_citation(comment: []const u8) bool {
    const lead = "// ";
    if (!std.mem.startsWith(u8, comment, lead)) return false;
    const text = comment[lead.len..];
    for (specs) |spec| {
        if (!std.mem.startsWith(u8, text, spec)) continue;
        if (is_sections(text[spec.len..])) return true;
    }
    return false;
}

/// Whether `text` is sections alone, a spec's version among them.
fn is_sections(text: []const u8) bool {
    if (text.len == 0 or std.ascii.isAlphanumeric(text[0])) return false;
    var words = std.mem.tokenizeAny(u8, text, " ,()");
    var sections: u32 = 0;
    while (words.next()) |word| {
        if (is_section(word)) {
            sections += 1;
        } else if (!is_one_of(&between_sections, word)) return false;
    }
    return sections > 0;
}

/// Whether `word` numbers a section, as `8.9.7`, `LB15a`, `32000-1` and `A` do.
fn is_section(word: []const u8) bool {
    var letters: u32 = 0;
    for (word) |c| {
        if (std.ascii.isAlphabetic(c)) letters += 1;
    }
    if (word.len == 1 and std.ascii.isUpper(word[0])) return true;
    return letters <= section_letters_max and
        std.mem.indexOfAny(u8, word, "0123456789") != null;
}

fn is_one_of(list: []const []const u8, word: []const u8) bool {
    for (list) |one| if (std.mem.eql(u8, one, word)) return true;
    return false;
}

/// How to mend the cause of a break of each rule.
pub const advice: std.EnumArray(Kind, []const u8) = .init(.{
    .comment_in_code =
    \\code says it itself; find what the comment makes up for, and mend that:
    \\      a value or a step it explains: give it a name (a constant, a field, a function)
    \\      something that always holds, a bound among it: an assert, or a type
    \\      what happens to some input: a test whose name says it
    \\      a case apart: find the assumption it breaks, so one path takes every input
    \\      an error or a result let go: return it, log it, or answer with what is then missing
    \\      how the parts work together: docs/ARCHITECTURE.md
    ,
    .description_long =
    \\a declaration is described in 2 lines, a file in 4; more means it does too much, or
    \\      tells how: split it, name its parts, and leave the how to code, asserts and tests
    ,
    .description_excuse =
    \\a description says what a thing is; a case apart or a reason in it is code to mend:
    \\      take the case away, give it its own type or function, or show it in a test
    ,
});

fn expect_found(expected: []const Found, source: [:0]const u8) !void {
    const gpa = std.testing.allocator;
    const found = try check(source, gpa);
    defer gpa.free(found);
    try std.testing.expectEqualSlices(Found, expected, found);
}

test "a comment in or beside code is found, on its line" {
    try expect_found(&.{
        .{ .kind = .comment_in_code, .line = 2 },
        .{ .kind = .comment_in_code, .line = 3 },
        .{ .kind = .comment_in_code, .line = 5 },
    },
        \\const a = 1;
        \\// Why it's one
        \\const b = 2; // And this two
        \\const c = 3;
        \\//// Four slashes describe nothing
    );
}

test "a marker and a formatter's switch are comments as any other" {
    try expect_found(&.{
        .{ .kind = .comment_in_code, .line = 1 },
        .{ .kind = .comment_in_code, .line = 2 },
    },
        \\// zig fmt: off
        \\const at: usize = 0; // usize: an index
    );
}

test "slashes in strings, characters and multiline strings are no comment" {
    try expect_found(&.{}, "const url = \"https://a.b//c\"; const slash = '/';");
    try expect_found(&.{},
        \\const text =
        \\    \\// not one, nor /// this
        \\    \\//! nor this
        \\;
    );
    const after_string = "const a = \"\\\"//\"; // One";
    try expect_found(&.{.{ .kind = .comment_in_code, .line = 1 }}, after_string);
}

test "a citation stands alone, with no word besides its sections" {
    const citations = [_][:0]const u8{
        "// CSS 2.1, 5.5",
        "// UAX #14, LB15a to LB17",
        "// RFC 3629",
        "// ISO 32000-1, 8.9.7, table 89",
        "// CSS Counter Styles 3, 6.1",
        "// T.88, 6.2",
        "// ISO 32000-1, annex A",
        "// CSS Fonts 4, 5.2",
    };
    for (citations) |citation| try expect_found(&.{}, citation);
    const others = [_][:0]const u8{
        "// CSS 2.1, 5.5: read as gray",
        "// CSS",
        "// CSSOM 2",
        "// 5.5",
        "// See CSS 2.1, 5.5",
        "// CSS 2.1, 5.5 because 2 books need it",
        "//CSS 2.1",
        "// CSS 2.1, 2-books-need-this",
    };
    for (others) |other| try expect_found(&.{.{ .kind = .comment_in_code, .line = 1 }}, other);
}

test "a file that starts with a byte order mark is read past it" {
    try expect_found(&.{.{ .kind = .comment_in_code, .line = 1 }}, "\u{feff}const a = 1; // One");
}

test "a description is as long as it may be, blank lines inside it no way round" {
    try expect_found(&.{}, "//! a\n//! b\n//! c\n//! d\n/// a\n/// b\nconst a = 1;");
    try expect_found(&.{
        .{ .kind = .description_long, .line = 1 },
        .{ .kind = .description_long, .line = 7 },
    }, "//! a\n//! b\n//! c\n//! d\n//! e\nconst b = 2;\n/// a\n/// b\n\n/// c\nconst a = 1;");
}

test "an excuse is found over a line's end, whole words only, not in code's own words" {
    const broken = [_]Found{.{ .kind = .description_excuse, .line = 1 }};
    try expect_found(&broken, "/// The width, for\n/// now.\nconst a = 1;");
    try expect_found(&broken, "/// Unless it's one.\nconst a = 1;");
    try expect_found(&broken, "/// A special-case of it.\nconst a = 1;");
    try expect_found(&broken, "/// The `width, for now.\nconst a = 1;");
    try expect_found(&broken, "/// The width. TODO: measure.\nconst a = 1;");
    try expect_found(&.{}, "/// The todo service's temporary file.\nconst a = 1;");
    try expect_found(&.{}, "/// Its exceptions, and `unless`, a hackney.\nconst a = 1;");
}

test "a folder is clean with all in it, a file alone" {
    try std.testing.expect(is_clean("src/text/css.zig"));
    try std.testing.expect(is_clean("tools/check/comments.zig"));
    try std.testing.expect(!is_clean("src/textual.zig"));
    try std.testing.expect(!is_clean("tools/checked.zig"));
}
