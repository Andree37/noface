//! Type 1 fonts, as a PDF embeds one in `/FontFile` (ISO 32000-1, 9.9), read by Adobe's
//! "Adobe Type 1 Font Format" (1990) and its "Type 1 Font Format Supplement" (1994):
//! the program's clear text and its eexec-encrypted part (7.2), whole, in PFB segments
//! or with its encrypted part in hex; its Private dictionary's subroutines and its
//! charstrings (5.3 and 5.4), and its own encoding (5.2); and each glyph's charstring
//! (chapter 6) run into the outline a CFF glyph's is (cff.zig `Context`), so it goes
//! through the one rasterizer. Hints are ignored, as CFF's are: flex is drawn as its
//! two curves and hint replacement only calls its subroutine, as OtherSubrs 0 to 3
//! mean (8.3, 8.1). Every read stays inside the program: a damaged font is refused, or
//! draws blank glyphs, never reads past its end.
const std = @import("std");
const assert = std.debug.assert;
const cff = @import("cff.zig");
const standard_strings = @import("cff_strings.zig").names;
const Vertex = @import("outline.zig").Vertex;
const Allocator = std.mem.Allocator;

/// The keys of eexec and of the charstrings, and the constants of the cipher both use
/// (7.1).
const eexec_key = 55665;
const charstring_key = 4330;
const cipher_c1 = 52845;
const cipher_c2 = 22719;
/// The random bytes eexec's plain text starts with (7.2), and a charstring's by default
/// (`/lenIV`, 5.3); -1 for charstrings given plain.
const eexec_random_bytes = 4;
const len_iv_default = 4;
const len_iv_plain = -1;
/// PFB segments (Adobe Technical Note #5040, 3.3): each a marker, its kind and its
/// length in 4 bytes, little-endian; the last of kind 3.
const pfb_marker = 0x80;
const pfb_header_bytes = 6;
const pfb_end = 3;
/// The BuildChar operand stack's most, and how deep subroutines may call (appendix 1).
const stack_max = 24;
const subr_depth_max = 10;
/// The most operators one glyph may run, subroutines and all: more is a damaged font
/// looping through its subroutines.
const operators_max = 1 << 20;
/// A code of a simple font: a byte.
pub const codes = 256;
/// The points a flex records (8.3): its reference point, then each curve's two control
/// points and end.
const flex_points = 7;

/// Charstring commands (6.4, 6.5): one byte, or `escape` and a second.
const command = struct {
    pub const hstem = 1;
    pub const vstem = 3;
    pub const vmoveto = 4;
    pub const rlineto = 5;
    pub const hlineto = 6;
    pub const vlineto = 7;
    pub const rrcurveto = 8;
    pub const closepath = 9;
    pub const callsubr = 10;
    pub const @"return" = 11;
    pub const escape = 12;
    pub const hsbw = 13;
    pub const endchar = 14;
    pub const rmoveto = 21;
    pub const hmoveto = 22;
    pub const vhcurveto = 30;
    pub const hvcurveto = 31;
    /// The first byte that's a number, not a command (6.2).
    pub const numbers_from = 32;
    /// A number in the 4 bytes after it, a 32-bit integer.
    pub const number_long = 255;
};
const escaped = struct {
    pub const dotsection = 0;
    pub const vstem3 = 1;
    pub const hstem3 = 2;
    pub const seac = 6;
    pub const sbw = 7;
    pub const div = 12;
    pub const callothersubr = 16;
    pub const pop = 17;
    pub const setcurrentpoint = 33;
};
/// The OtherSubrs a font's subroutines call that change what's drawn (8.3, 8.1).
const other = struct {
    const flex_end = 0;
    const flex_start = 1;
    const flex_point = 2;
};

comptime {
    assert(stack_max == 24); // As appendix 1 limits it
    assert(subr_depth_max == 10);
    assert(command.numbers_from > command.hvcurveto);
    assert(len_iv_plain < 0);
}

/// A stretch of a font's `data`.
pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,

    fn of(span: Span, data: []const u8) []const u8 {
        assert(span.start <= data.len);
        assert(span.len <= data.len - span.start);
        return data[span.start..][0..span.len];
    }
};

/// A glyph: its name, past the slash, and its charstring, decrypted, past its random
/// bytes.
pub const Glyph = struct { name: Span, charstring: Span };

/// What a Type 1 font's glyphs are drawn from: its program's clear text, then its
/// encrypted part decrypted, each charstring and subroutine decrypted in place; and
/// where each subroutine and each glyph's charstring is in it. A glyph's number is its
/// place in `glyphs`, `.notdef` first, 0, as CFF numbers it (5176, 13) and as a PDF's
/// glyphs take 0 for none drawn.
pub const Font = struct {
    data: []const u8,
    clear_len: u32,
    subrs: []const Span,
    glyphs: []const Glyph,
    /// Its `/FontMatrix` (5.3), from character space to text space: null for a font
    /// that gives none (`font_matrix`).
    matrix: ?[6]f32,
};

/// Font program `program` read in `alloc`; null for one that isn't a Type 1 program, or
/// is damaged past finding its glyphs.
pub fn init(alloc: Allocator, program: []const u8) error{OutOfMemory}!?Font {
    assert(program.len <= std.math.maxInt(u32));
    const file = try joined(alloc, program);
    const clear_len = clear_text_len(file) orelse return null;
    const data = try decrypted(alloc, file, clear_len) orelse return null;
    var private = try read_private(alloc, data, clear_len + eexec_random_bytes);
    if (private.len_iv < len_iv_plain) return null; // No count of bytes: damaged
    if (private.glyphs.items.len == 0) return null;
    try notdef_first(alloc, &private.glyphs, data);
    for (private.subrs.items) |*span| span.* = charstring_decrypted(data, span.*, private.len_iv);
    for (private.glyphs.items) |*glyph| {
        glyph.charstring = charstring_decrypted(data, glyph.charstring, private.len_iv);
    }
    const font: Font = .{
        .data = data,
        .clear_len = clear_len,
        .subrs = private.subrs.items,
        .glyphs = private.glyphs.items,
        .matrix = font_matrix(data[0..clear_len]),
    };
    assert(font.glyphs.len <= cff.glyphs_max);
    assert(font.clear_len < font.data.len);
    return font;
}

/// `glyphs` with `.notdef` first, glyph 0: moved there, or, for a font that lacks it, a
/// nameless one of no charstring put there.
fn notdef_first(alloc: Allocator, glyphs: *std.ArrayList(Glyph), data: []const u8) !void {
    assert(glyphs.items.len > 0);
    assert(glyphs.items.len < cff.glyphs_max); // Room for one more
    for (glyphs.items, 0..) |glyph, place| {
        if (std.mem.eql(u8, glyph.name.of(data), ".notdef")) {
            std.mem.swap(Glyph, &glyphs.items[0], &glyphs.items[place]);
            return;
        }
    }
    try glyphs.insert(alloc, 0, .{ .name = .{}, .charstring = .{} });
}

/// `font` with its data and tables copied into `alloc`, so it outlasts the memory it was
/// read in; every span is a place in the data, which the copy keeps.
pub fn copied(font: *const Font, alloc: Allocator) error{OutOfMemory}!Font {
    const copy: Font = .{
        .data = try alloc.dupe(u8, font.data),
        .clear_len = font.clear_len,
        .subrs = try alloc.dupe(Span, font.subrs),
        .glyphs = try alloc.dupe(Glyph, font.glyphs),
        .matrix = font.matrix,
    };
    assert(copy.data.len == font.data.len);
    assert(copy.glyphs.len == font.glyphs.len);
    return copy;
}

/// How many glyphs the font has, `.notdef`'s 0 among them: those past them have none.
pub fn glyph_count(font: *const Font) u32 {
    assert(font.glyphs.len > 0); // `.notdef`'s at least
    assert(font.glyphs.len <= cff.glyphs_max);
    return @intCast(font.glyphs.len);
}

/// Glyph `glyph`'s name, past its slash; "" for a `.notdef` the font lacked.
pub fn glyph_name(font: *const Font, glyph: u32) []const u8 {
    assert(glyph < glyph_count(font));
    const name = font.glyphs[glyph].name.of(font.data);
    assert(glyph == 0 or name.len > 0); // A literal name's
    return name;
}

/// The glyph named `name` past `.notdef`, the first of that name; 0 for none.
fn glyph_named(font: *const Font, name: []const u8) u32 {
    assert(font.glyphs.len <= cff.glyphs_max);
    for (font.glyphs[1..], 1..) |glyph, number| {
        if (std.mem.eql(u8, glyph.name.of(font.data), name)) return @intCast(number);
    }
    return 0;
}

/// The `/FontMatrix` a program's clear text `clear_text` gives (5.3), from character
/// space to text space: null for none, or one that isn't an array of six numbers.
fn font_matrix(clear_text: []const u8) ?[6]f32 {
    assert(clear_text.len <= std.math.maxInt(u32));
    var scanner: Scanner = .{ .text = clear_text };
    var before: Span = .{};
    // Each turn reads a token, at least a byte
    for (0..clear_text.len) |_| {
        const token = scanner.next() orelse break;
        if (scanner.is(before, "/FontMatrix")) {
            if (!scanner.is(token, "[")) return null;
            var matrix: [6]f32 = undefined;
            for (&matrix) |*number| {
                const read = scanner.next() orelse return null;
                number.* = std.fmt.parseFloat(f32, scanner.text_of(read)) catch return null;
            }
            return matrix;
        }
        before = token;
    }
    assert(scanner.cursor <= clear_text.len);
    return null;
}

/// The font's own encoding (5.2): each code's glyph name, "" for a code it gives none.
/// `StandardEncoding`'s by name, else the names its array is given, `dup code /name put`.
pub fn encoding(font: *const Font, names: *[codes][]const u8) void {
    assert(font.clear_len < font.data.len);
    var scanner: Scanner = .{ .text = font.data[0..font.clear_len] };
    // Up to the token after `/Encoding`, at least a byte a turn
    var given: ?Span = null;
    var before: Span = .{};
    for (0..font.clear_len) |_| {
        const token = scanner.next() orelse break;
        if (scanner.is(before, "/Encoding")) {
            given = token;
            break;
        }
        before = token;
    }
    const first = given orelse return standard_names(names);
    if (scanner.is(first, "StandardEncoding")) return standard_names(names);
    @memset(names, "");
    own_names(&scanner, names);
    assert(scanner.cursor <= font.clear_len);
}

fn standard_names(names: *[codes][]const u8) void {
    for (names, cff.standard_encoding) |*name, sid| name.* = standard_strings[sid];
    assert(std.mem.eql(u8, names['A'], "A"));
    assert(std.mem.eql(u8, names[0], ".notdef"));
}

/// An encoding array's names, `dup code /name put` each, up to the `def` that ends it.
fn own_names(scanner: *Scanner, names: *[codes][]const u8) void {
    assert(scanner.cursor <= scanner.text.len);
    // The three tokens before this one, the last first
    var recent: [3]Span = @splat(.{});
    // Each turn reads a token, at least a byte
    for (0..scanner.text.len) |_| {
        const token = scanner.next() orelse break;
        if (scanner.is(token, "def")) break;
        const put = scanner.is(token, "put") and scanner.is(recent[2], "dup");
        const name = scanner.text_of(recent[0]);
        if (put and name.len > 1 and name[0] == '/') {
            const code = scanner.int_of(recent[1]) orelse 0;
            if (code >= 0 and code < codes) names[@intCast(code)] = name[1..];
        }
        const shifted: [3]Span = .{ token, recent[0], recent[1] }; // Read before it's written
        recent = shifted;
    }
    assert(scanner.cursor <= scanner.text.len);
}

/// A program given in PFB segments, joined into the file they make in `alloc`; one
/// given whole, as it is. A segment cut short is joined as far as it goes.
fn joined(alloc: Allocator, program: []const u8) error{OutOfMemory}![]const u8 {
    if (program.len == 0 or program[0] != pfb_marker) return program;
    const file = try alloc.alloc(u8, program.len); // Never more than the segments hold
    var at: u32 = 0;
    var len: u32 = 0;
    // Each turn reads a segment's header, at least
    for (0..program.len / pfb_header_bytes) |_| {
        if (program.len - at < pfb_header_bytes) break;
        const header = program[at..][0..pfb_header_bytes];
        if (header[0] != pfb_marker or header[1] == pfb_end) break;
        const declared = std.mem.readInt(u32, header[2..6], .little);
        at += pfb_header_bytes;
        const taken: u32 = @min(declared, program.len - at);
        @memcpy(file[len..][0..taken], program[at..][0..taken]);
        at += taken;
        len += taken;
    }
    assert(len <= program.len);
    assert(at <= program.len);
    return file[0..len];
}

/// How long the clear text is: up to and through its `eexec`, which starts the
/// encrypted part (7.2); null for a program with none.
fn clear_text_len(file: []const u8) ?u32 {
    const word = "eexec";
    const at = std.mem.indexOf(u8, file, word) orelse return null;
    const len: u32 = @intCast(at + word.len);
    assert(len <= file.len);
    return len;
}

/// The clear text, then the encrypted part after it decrypted, in `alloc`: given in
/// binary or, when its first four bytes are hex digits, in hex (7.2), past the white
/// space after `eexec`. Null for one too short to hold its random bytes.
fn decrypted(alloc: Allocator, file: []const u8, clear_len: u32) error{OutOfMemory}!?[]u8 {
    assert(clear_len <= file.len);
    var at = clear_len;
    while (at < file.len and is_space(file[at])) at += 1;
    const cipher = file[at..];
    const hex = cipher.len >= eexec_random_bytes and
        for (cipher[0..eexec_random_bytes]) |c| {
            if (!std.ascii.isHex(c)) break false;
        } else true;
    const bytes_max: u32 = @intCast(if (hex) cipher.len / 2 else cipher.len);
    if (bytes_max <= eexec_random_bytes) return null;
    const data = try alloc.alloc(u8, clear_len + bytes_max);
    @memcpy(data[0..clear_len], file[0..clear_len]);
    const out = data[clear_len..];
    const len = if (hex) hex_bytes(cipher, out) else copied_bytes(cipher, out);
    if (len <= eexec_random_bytes) return null;
    decrypt(data[clear_len..][0..len], eexec_key);
    assert(len <= bytes_max);
    return data[0 .. clear_len + len];
}

fn copied_bytes(cipher: []const u8, out: []u8) u32 {
    assert(out.len == cipher.len);
    @memcpy(out, cipher);
    return @intCast(out.len);
}

/// Hex digits `text` gives, two a byte, white space passed over, up to the first other
/// character: the bytes written to `out`.
fn hex_bytes(text: []const u8, out: []u8) u32 {
    assert(out.len >= text.len / 2);
    var len: u32 = 0;
    var high: ?u8 = null;
    for (text) |c| {
        if (is_space(c)) continue;
        const nibble = std.fmt.charToDigit(c, 16) catch break;
        if (high) |first| {
            out[len] = first << 4 | nibble;
            len += 1;
            high = null;
        } else high = nibble;
    }
    assert(len <= out.len);
    return len;
}

/// Decrypts `bytes` in place by the cipher of key `key` (7.1).
fn decrypt(bytes: []u8, key: u16) void {
    assert(key == eexec_key or key == charstring_key);
    var r: u16 = key;
    for (bytes) |*byte| {
        const cipher = byte.*;
        byte.* = cipher ^ @as(u8, @truncate(r >> 8));
        r = (cipher +% r) *% cipher_c1 +% cipher_c2;
    }
    assert(bytes.len <= std.math.maxInt(u32));
}

/// Encrypts `bytes` in place by the cipher of key `key` (7.1), as a font's maker does:
/// the inverse of `decrypt`, for programs made to test the reader.
pub fn encrypt(bytes: []u8, key: u16) void {
    assert(key == eexec_key or key == charstring_key);
    var r: u16 = key;
    for (bytes) |*byte| {
        const cipher = byte.* ^ @as(u8, @truncate(r >> 8));
        byte.* = cipher;
        r = (cipher +% r) *% cipher_c1 +% cipher_c2;
    }
    assert(bytes.len <= std.math.maxInt(u32));
}

/// The keys a font's maker encrypts with, for programs made to test the reader.
pub const keys = struct {
    pub const eexec = eexec_key;
    pub const charstring = charstring_key;
};

/// Charstring `span` decrypted in place in `data`, past its `len_iv` random bytes;
/// given plain when `len_iv` is -1.
fn charstring_decrypted(data: []u8, span: Span, len_iv: i32) Span {
    assert(len_iv >= len_iv_plain);
    assert(span.start + span.len <= data.len);
    if (len_iv == len_iv_plain) return span;
    decrypt(data[span.start..][0..span.len], charstring_key);
    const skipped: u32 = @intCast(@min(len_iv, span.len));
    return .{ .start = span.start + skipped, .len = span.len - skipped };
}

fn is_space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == 0x0c or c == 0;
}

/// What the encrypted part's Private dictionary and `/CharStrings` give (5.3, 5.4):
/// lenIV, each subroutine by its number and each glyph by its place, their charstrings
/// still encrypted.
const Private = struct {
    len_iv: i32 = len_iv_default,
    subrs: std.ArrayList(Span) = .empty,
    glyphs: std.ArrayList(Glyph) = .empty,
    /// How many subroutines the first `/Subrs` holds, a 16-bit count at most.
    subrs_count: u32 = 0,
    section: Section = .before,

    /// Where the text read is. A font's subroutines are its first `/Subrs` array's: a
    /// font giving two, the second for printers past 635 dpi (the `hires` test Adobe's
    /// tools write), keeps the first at a screen's resolution, as its own PostScript
    /// does, which `restore`s the second away.
    const Section = enum { before, subrs, past_subrs, charstrings };
};

/// The Private dictionary and the charstrings of `data`'s decrypted part, from `from`:
/// read a token at a time, each binary string taken whole after its `RD` (or `-|`),
/// to the part's `closefile` or a string that runs past it.
fn read_private(alloc: Allocator, data: []const u8, from: u32) error{OutOfMemory}!Private {
    assert(from <= data.len);
    var scanner: Scanner = .{ .text = data, .cursor = from };
    var private: Private = .{};
    // The three tokens before this one, the last first
    var recent: [3]Span = @splat(.{});
    // Each turn reads a token, at least a byte
    for (0..data.len) |_| {
        const token = scanner.next() orelse break;
        if (scanner.is(token, "closefile")) break;
        if (scanner.is(token, "RD") or scanner.is(token, "-|")) {
            const string = scanner.binary(recent[0]) orelse break;
            try took(alloc, &scanner, &private, string, recent);
            recent = @splat(.{});
            continue;
        }
        if (scanner.int_of(token)) |number| {
            if (scanner.is(recent[0], "/lenIV")) private.len_iv = number;
            if (scanner.is(recent[0], "/Subrs") and private.section == .subrs) {
                private.subrs_count = @intCast(std.math.clamp(number, 0, cff.glyphs_max));
            }
        }
        if (scanner.is(token, "/Subrs")) private.section = switch (private.section) {
            .before => .subrs,
            .subrs, .past_subrs => .past_subrs,
            .charstrings => .charstrings,
        };
        if (scanner.is(token, "/CharStrings")) private.section = .charstrings;
        const shifted: [3]Span = .{ token, recent[0], recent[1] }; // Read before it's written
        recent = shifted;
    }
    assert(private.glyphs.items.len < cff.glyphs_max);
    return private;
}

/// Binary string `string`, taken after `recent`: a glyph's charstring after its
/// `/name` in `/CharStrings`, else a subroutine's after `dup` and its number, in
/// `/Subrs`; else nothing of the font's.
fn took(
    alloc: Allocator,
    scanner: *const Scanner,
    private: *Private,
    string: Span,
    recent: [3]Span,
) error{OutOfMemory}!void {
    assert(string.start + string.len <= scanner.text.len);
    const name = recent[1];
    if (private.section == .charstrings) {
        if (name.len < 2 or scanner.text[name.start] != '/') return;
        if (private.glyphs.items.len == cff.glyphs_max - 1) return; // Numbered in 16 bits
        const named: Span = .{ .start = name.start + 1, .len = name.len - 1 };
        return private.glyphs.append(alloc, .{ .name = named, .charstring = string });
    }
    if (private.section != .subrs) return;
    const count = private.subrs_count;
    if (!scanner.is(recent[2], "dup")) return;
    const number = scanner.int_of(name) orelse return;
    if (number < 0 or number >= count) return;
    const index: u32 = @intCast(number);
    if (index >= private.subrs.items.len) try private.subrs.appendNTimes(
        alloc,
        .{},
        index + 1 - private.subrs.items.len,
    );
    private.subrs.items[index] = string;
    assert(private.subrs.items.len <= count);
}

/// A font's text read a token at a time, as PostScript reads it (PostScript Language
/// Reference, 3.2): names, numbers and operators, literal names with their slash,
/// strings and dictionary brackets whole, and the others a character each; white space
/// and comments passed over.
const Scanner = struct {
    text: []const u8,
    cursor: u32 = 0,

    fn next(scanner: *Scanner) ?Span {
        scanner.skip_space();
        if (scanner.cursor >= scanner.text.len) return null;
        const start = scanner.cursor;
        const rest = scanner.text[start..];
        switch (rest[0]) {
            '(' => scanner.skip_string(),
            '<', '>' => {
                const doubled = rest.len > 1 and rest[1] == rest[0];
                if (doubled or rest[0] == '>') {
                    scanner.cursor += if (doubled) 2 else 1;
                } else {
                    const end = std.mem.indexOfScalar(u8, rest, '>') orelse rest.len - 1;
                    scanner.cursor += @intCast(end + 1);
                }
            },
            '/' => {
                scanner.cursor += 1;
                scanner.skip_regular();
            },
            else => if (is_regular(rest[0])) scanner.skip_regular() else {
                scanner.cursor += 1;
            },
        }
        assert(scanner.cursor > start);
        assert(scanner.cursor <= scanner.text.len);
        return .{ .start = start, .len = scanner.cursor - start };
    }

    fn skip_space(scanner: *Scanner) void {
        const text = scanner.text;
        assert(scanner.cursor <= text.len);
        while (scanner.cursor < text.len) {
            const c = text[scanner.cursor];
            if (c == '%') {
                const line = std.mem.indexOfAnyPos(u8, text, scanner.cursor, "\r\n");
                scanner.cursor = @intCast(line orelse text.len);
            } else if (is_space(c)) {
                scanner.cursor += 1;
            } else break;
        }
        assert(scanner.cursor <= text.len);
    }

    fn skip_regular(scanner: *Scanner) void {
        const text = scanner.text;
        while (scanner.cursor < text.len and is_regular(text[scanner.cursor])) scanner.cursor += 1;
        assert(scanner.cursor <= text.len);
    }

    /// A string in parentheses, those inside it balanced, a backslash's character
    /// passed over, to its end or the text's.
    fn skip_string(scanner: *Scanner) void {
        const text = scanner.text;
        assert(text[scanner.cursor] == '(');
        var depth: u32 = 0;
        while (scanner.cursor < text.len) {
            const c = text[scanner.cursor];
            scanner.cursor += 1;
            if (c == '\\') {
                scanner.cursor = @min(scanner.cursor + 1, text.len);
            } else if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        assert(scanner.cursor <= text.len);
    }

    /// The binary string after the `RD` just read, as long as `count` says, past the one
    /// space that ends the `RD` (5.4); null for a count that's none, or runs past the
    /// text.
    fn binary(scanner: *Scanner, count: Span) ?Span {
        assert(scanner.cursor <= scanner.text.len);
        const len = scanner.int_of(count) orelse return null;
        if (len < 0) return null;
        const start = scanner.cursor + 1;
        if (start > scanner.text.len) return null;
        if (len > scanner.text.len - start) return null;
        const string: Span = .{ .start = start, .len = @intCast(len) };
        scanner.cursor = start + string.len;
        assert(scanner.cursor <= scanner.text.len);
        return string;
    }

    fn text_of(scanner: *const Scanner, token: Span) []const u8 {
        return token.of(scanner.text);
    }

    fn is(scanner: *const Scanner, token: Span, word: []const u8) bool {
        assert(word.len > 0);
        return std.mem.eql(u8, scanner.text_of(token), word);
    }

    fn int_of(scanner: *const Scanner, token: Span) ?i32 {
        if (token.len == 0) return null;
        return std.fmt.parseInt(i32, scanner.text_of(token), 10) catch null;
    }
};

/// Whether `c` is a regular character, of a name or a number: not white space nor a
/// delimiter (PostScript Language Reference, 3.2.2).
fn is_regular(c: u8) bool {
    if (is_space(c)) return false;
    return std.mem.indexOfScalar(u8, "()<>[]{}/%", c) == null;
}

/// An accented glyph as `seac` asks for it (6.4): a base glyph and an accent glyph,
/// each by its StandardEncoding code, the accent's origin moved by (dx, dy).
const Accent = struct { dx: f32, dy: f32, base: u8, accent: u8 };

/// A flex being read (8.3): the point its moves have come to, which draw nothing, and
/// the points recorded.
const Flex = struct {
    x: f32,
    y: f32,
    points: [flex_points][2]f32 = undefined,
    count: u32 = 0,
};

/// The interpreter's state (6.1): the operand stack, where it's reading, the origin
/// its points are placed from (an accent's moved by `seac`), the side bearing its
/// `hsbw` gave, a flex being read, and what the last OtherSubr left for `pop`.
const Machine = struct {
    stack: [stack_max]f32 = undefined,
    count: u32 = 0,
    charstring: cff.Buffer,
    returns: [subr_depth_max]cff.Buffer = undefined,
    depth: u32 = 0,
    origin: [2]f32,
    side_bearing_x: f32 = 0,
    flex: ?Flex = null,
    results: [stack_max]f32 = undefined,
    results_count: u32 = 0,
    results_taken: u32 = 0,
    accent: ?Accent = null,

    /// The last `count` operands, null when there are fewer.
    fn top(machine: *const Machine, count: u32) ?[]const f32 {
        assert(count <= stack_max);
        assert(machine.count <= stack_max);
        if (machine.count < count) return null;
        return machine.stack[machine.count - count .. machine.count];
    }

    fn push(machine: *Machine, value: f32) Step {
        assert(machine.count <= stack_max);
        if (machine.count == stack_max) return .failed;
        machine.stack[machine.count] = value;
        machine.count += 1;
        return .keep;
    }
};

/// What one command did: carry on (clearing the stack or not), end the glyph, or fail
/// (a damaged charstring, drawn as nothing).
const Step = enum { clear, keep, done, failed };

/// How a charstring ended: drawn, drawn as an accented glyph still to be drawn, or
/// damaged.
const Ending = union(enum) { done, accented: Accent, failed };

/// Runs glyph `glyph`'s charstring into `context`, and for an accented glyph its base
/// and accent glyphs'. False for a damaged one.
pub fn run(font: *const Font, glyph: u32, context: *cff.Context) bool {
    assert(glyph > 0); // `.notdef`, 0, is never drawn
    assert(glyph < glyph_count(font));
    const accented = switch (run_charstring(font, glyph, .{ 0, 0 }, context)) {
        .done => return true,
        .failed => return false,
        .accented => |accent| accent,
    };
    // Its parts are found by name: each code's in StandardEncoding
    const base = glyph_named(font, standard_strings[cff.standard_encoding[accented.base]]);
    const accent = glyph_named(font, standard_strings[cff.standard_encoding[accented.accent]]);
    if (base == 0 or accent == 0) return false; // Parts the font hasn't: a damaged glyph
    // A part that's accented itself is drawn as its own outline only: parts are plain
    if (run_charstring(font, base, .{ 0, 0 }, context) == .failed) return false;
    return run_charstring(font, accent, .{ accented.dx, accented.dy }, context) != .failed;
}

/// Runs one charstring into `context`, its points placed from `origin`.
fn run_charstring(font: *const Font, glyph: u32, origin: [2]f32, context: *cff.Context) Ending {
    assert(glyph > 0);
    assert(glyph < font.glyphs.len);
    const charstring = font.glyphs[glyph].charstring.of(font.data);
    var machine: Machine = .{ .charstring = .{ .data = charstring }, .origin = origin };
    for (0..operators_max) |_| {
        // Read to its end with no `endchar`: damaged
        if (machine.charstring.cursor >= machine.charstring.data.len) return .failed;
        switch (run_command(font, context, &machine)) {
            .clear => machine.count = 0,
            .keep => {},
            .done => return if (machine.accent) |accent| .{ .accented = accent } else .done,
            .failed => return .failed,
        }
        assert(machine.count <= stack_max);
    }
    return .failed;
}

fn run_command(font: *const Font, context: *cff.Context, machine: *Machine) Step {
    assert(machine.count <= stack_max);
    assert(machine.depth <= subr_depth_max);
    const code = machine.charstring.get8();
    if (code >= command.numbers_from) return push_number(machine, code);
    return switch (code) {
        command.hstem, command.vstem => .clear, // Hints, ignored
        command.rmoveto, command.hmoveto, command.vmoveto => move_command(context, machine, code),
        command.rlineto, command.hlineto, command.vlineto => line_command(context, machine, code),
        command.rrcurveto,
        command.vhcurveto,
        command.hvcurveto,
        => curve_command(context, machine, code),
        // Closed as the next shape starts, or the glyph ends: the point stays (6.4)
        command.closepath => .clear,
        command.callsubr => call_subr(font, machine),
        command.@"return" => {
            if (machine.depth == 0) return .failed;
            machine.depth -= 1;
            machine.charstring = machine.returns[machine.depth];
            return .keep;
        },
        command.hsbw => {
            const operands = machine.top(2) orelse return .failed;
            machine.side_bearing_x = operands[0];
            context.start_at(machine.origin[0] + operands[0], machine.origin[1]);
            return .clear;
        },
        command.endchar => {
            context.close_shape();
            return .done;
        },
        command.escape => escaped_command(context, machine),
        else => .failed, // Reserved
    };
}

/// A number (6.2): a byte from 32 to 254 and the bytes it says follow, read as CFF reads
/// them, or 255 and a 32-bit integer.
fn push_number(machine: *Machine, code: u8) Step {
    assert(code >= command.numbers_from);
    assert(machine.charstring.cursor >= 1);
    if (code == command.number_long) {
        const number: i32 = @bitCast(machine.charstring.get(4));
        return machine.push(@floatFromInt(number));
    }
    machine.charstring.skip(-1);
    const number: i32 = @bitCast(cff.read_int(&machine.charstring));
    return machine.push(@floatFromInt(number));
}

/// `rmoveto`, `hmoveto` and `vmoveto`: a new shape, or, while a flex is read, its point
/// moved alone.
fn move_command(context: *cff.Context, machine: *Machine, code: u8) Step {
    assert(code == command.rmoveto or code == command.hmoveto or code == command.vmoveto);
    const delta: [2]f32 = switch (code) {
        command.rmoveto => (machine.top(2) orelse return .failed)[0..2].*,
        command.hmoveto => .{ (machine.top(1) orelse return .failed)[0], 0 },
        else => .{ 0, (machine.top(1) orelse return .failed)[0] },
    };
    assert(code == command.rmoveto or delta[0] == 0 or delta[1] == 0);
    if (machine.flex) |*flex| {
        flex.x += delta[0];
        flex.y += delta[1];
    } else context.move_to(delta[0], delta[1]);
    return .clear;
}

fn line_command(context: *cff.Context, machine: *Machine, code: u8) Step {
    assert(code == command.rlineto or code == command.hlineto or code == command.vlineto);
    const before = context.vertex_count;
    switch (code) {
        command.rlineto => {
            const operands = machine.top(2) orelse return .failed;
            context.line_to(operands[0], operands[1]);
        },
        command.hlineto => context.line_to((machine.top(1) orelse return .failed)[0], 0),
        else => context.line_to(0, (machine.top(1) orelse return .failed)[0]),
    }
    assert(context.vertex_count == before + 1);
    return .clear;
}

/// `rrcurveto`, and `vhcurveto` and `hvcurveto`, which start upright or level and end
/// the other way.
fn curve_command(context: *cff.Context, machine: *Machine, code: u8) Step {
    assert(code == command.rrcurveto or code == command.vhcurveto or code == command.hvcurveto);
    const before = context.vertex_count;
    switch (code) {
        command.rrcurveto => context.curve_to((machine.top(6) orelse return .failed)[0..6].*),
        command.vhcurveto => {
            const at = machine.top(4) orelse return .failed;
            context.curve_to(.{ 0, at[0], at[1], at[2], at[3], 0 });
        },
        else => {
            const at = machine.top(4) orelse return .failed;
            context.curve_to(.{ at[0], 0, at[1], at[2], 0, at[3] });
        },
    }
    assert(context.vertex_count == before + 1);
    return .clear;
}

/// `callsubr`: subroutine `subr#` run, the operands under its number left for it.
fn call_subr(font: *const Font, machine: *Machine) Step {
    assert(machine.depth <= subr_depth_max);
    const number = cff.to_int((machine.top(1) orelse return .failed)[0]);
    machine.count -= 1;
    if (machine.depth == subr_depth_max) return .failed;
    if (number < 0 or number >= font.subrs.len) return .failed;
    const subr = font.subrs[@intCast(number)].of(font.data);
    if (subr.len == 0) return .failed; // One `/Subrs` never gave
    machine.returns[machine.depth] = machine.charstring;
    machine.depth += 1;
    machine.charstring = .{ .data = subr };
    assert(machine.depth <= subr_depth_max);
    return .keep;
}

fn escaped_command(context: *cff.Context, machine: *Machine) Step {
    assert(machine.depth <= subr_depth_max);
    const code = machine.charstring.get8();
    assert(machine.count <= stack_max);
    switch (code) {
        escaped.dotsection, escaped.vstem3, escaped.hstem3 => return .clear, // Hints
        escaped.seac => return seac(machine),
        escaped.sbw => {
            const operands = machine.top(4) orelse return .failed;
            machine.side_bearing_x = operands[0];
            context.start_at(machine.origin[0] + operands[0], machine.origin[1] + operands[1]);
            return .clear;
        },
        escaped.div => {
            const operands = machine.top(2) orelse return .failed;
            if (operands[1] == 0) return .failed;
            const quotient = operands[0] / operands[1];
            machine.count -= 2;
            return machine.push(quotient);
        },
        escaped.callothersubr => return call_other(context, machine),
        escaped.pop => {
            if (machine.results_taken == machine.results_count) return .failed;
            machine.results_taken += 1;
            return machine.push(machine.results[machine.results_taken - 1]);
        },
        escaped.setcurrentpoint => {
            const at = machine.top(2) orelse return .failed;
            context.put_point(machine.origin[0] + at[0], machine.origin[1] + at[1]);
            return .clear;
        },
        else => return .failed, // Reserved
    }
}

/// `seac` (6.4): the accented glyph asked for, its accent placed from the base's origin
/// as Adobe's own rasterizers place it, by `adx` less the accent's side bearing `asb`
/// from this glyph's left side bearing point.
fn seac(machine: *Machine) Step {
    assert(machine.count <= stack_max);
    const operands = machine.top(5) orelse return .failed;
    const base = cff.to_int(operands[3]);
    const accent = cff.to_int(operands[4]);
    if (base < 0 or base >= codes) return .failed;
    if (accent < 0 or accent >= codes) return .failed;
    machine.accent = .{
        .dx = operands[1] + machine.side_bearing_x - operands[0],
        .dy = operands[2],
        .base = @intCast(base),
        .accent = @intCast(accent),
    };
    return .done;
}

/// `callothersubr` (6.5): `othersubr#` run on its `n` arguments, for its meaning, as the
/// font's own PostScript would. Flex's (8.3): 1 starts it, 2 records its point, 0 draws
/// its two curves and leaves its end for `pop pop setcurrentpoint`. Any other leaves
/// its arguments as they were given, as hint replacement's, 3, leaves the number of the
/// subroutine `pop callsubr` then runs (8.1).
fn call_other(context: *cff.Context, machine: *Machine) Step {
    const header = machine.top(2) orelse return .failed;
    const number = cff.to_int(header[1]);
    const count = cff.to_int(header[0]);
    machine.count -= 2;
    if (count < 0 or count > machine.count) return .failed;
    const arguments = machine.top(@intCast(count)).?;
    machine.count -= @intCast(count);
    machine.results_count = 0;
    machine.results_taken = 0;
    switch (number) {
        other.flex_start => machine.flex = .{ .x = context.x, .y = context.y },
        other.flex_point => {
            const flex = &(machine.flex orelse return .failed);
            if (flex.count == flex_points) return .failed;
            flex.points[flex.count] = .{ flex.x, flex.y };
            flex.count += 1;
        },
        other.flex_end => {
            const flex = machine.flex orelse return .failed;
            if (flex.count != flex_points or arguments.len != 3) return .failed;
            flex_drawn(context, &flex);
            machine.flex = null;
            @memcpy(machine.results[0..2], arguments[1..3]);
            machine.results_count = 2;
        },
        else => {
            @memcpy(machine.results[0..arguments.len], arguments);
            machine.results_count = @intCast(arguments.len);
        },
    }
    assert(machine.results_count <= stack_max);
    assert(machine.count <= stack_max);
    return .keep;
}

/// A flex's two curves (8.3): from the point it started at, through the points it
/// recorded after its reference point, each curve's two control points and its end.
fn flex_drawn(context: *cff.Context, flex: *const Flex) void {
    assert(flex.count == flex_points);
    const before = context.vertex_count;
    for (0..2) |curve| {
        const control_1 = flex.points[1 + 3 * curve];
        const control_2 = flex.points[2 + 3 * curve];
        const end = flex.points[3 + 3 * curve];
        context.curve_to(.{
            control_1[0] - context.x,    control_1[1] - context.y,
            control_2[0] - control_1[0], control_2[1] - control_1[1],
            end[0] - control_2[0],       end[1] - control_2[1],
        });
    }
    assert(context.vertex_count == before + 2);
}

/// Charstring `text`, numbers and commands by their names as the spec writes them
/// (`50 600 hsbw`), encoded (6.2) and encrypted after `len_iv_default` random bytes, as a
/// font's maker writes one, for programs made to test the reader.
fn test_charstring(alloc: Allocator, text: []const u8) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendNTimes(alloc, 0, len_iv_default);
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| {
        if (std.fmt.parseInt(i32, word, 10)) |value| {
            try test_number(alloc, &bytes, value);
        } else |_| try test_command(alloc, &bytes, word);
    }
    encrypt(bytes.items, charstring_key);
    assert(bytes.items.len >= len_iv_default);
    assert(bytes.items.len <= len_iv_default + text.len * 5);
    return bytes.items;
}

/// Number `value` as a charstring gives it (6.2): in one byte, two, or five.
fn test_number(alloc: Allocator, bytes: *std.ArrayList(u8), value: i32) !void {
    const before = bytes.items.len;
    if (value >= -107 and value <= 107) {
        try bytes.append(alloc, @intCast(value + 139));
    } else if (value >= 108 and value <= 1131) {
        const rest: u32 = @intCast(value - 108);
        try bytes.appendSlice(alloc, &.{ @intCast(247 + rest / 256), @intCast(rest % 256) });
    } else if (value <= -108 and value >= -1131) {
        const rest: u32 = @intCast(-value - 108);
        try bytes.appendSlice(alloc, &.{ @intCast(251 + rest / 256), @intCast(rest % 256) });
    } else {
        try bytes.append(alloc, command.number_long);
        try bytes.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToBig(i32, value)));
    }
    assert(bytes.items.len > before);
    assert(bytes.items.len <= before + 5);
}

/// Command `name`'s byte, or `escape` and its byte.
fn test_command(alloc: Allocator, bytes: *std.ArrayList(u8), name: []const u8) !void {
    const before = bytes.items.len;
    inline for (@typeInfo(command).@"struct".decl_names) |decl| {
        if (std.mem.eql(u8, decl, name)) try bytes.append(alloc, @field(command, decl));
    }
    inline for (@typeInfo(escaped).@"struct".decl_names) |decl| {
        if (std.mem.eql(u8, decl, name)) {
            try bytes.appendSlice(alloc, &.{ command.escape, @field(escaped, decl) });
        }
    }
    assert(bytes.items.len > before); // A command's name
    assert(bytes.items.len <= before + 2);
}

/// Subroutines 0 to 3 as Adobe's fonts write them (8.3, 8.1): flex's end, start and
/// point, and hint replacement's.
const test_subrs = [_][]const u8{
    "3 0 callothersubr pop pop setcurrentpoint return",
    "0 1 callothersubr return",
    "0 2 callothersubr return",
    "return",
};
/// A square, A; a flex and a hint replacement, B; an accent, acute; and A with it by
/// `seac`, Aacute.
const test_glyphs = [_][2][]const u8{
    .{ ".notdef", "0 500 hsbw endchar" },
    .{ "A", "50 600 hsbw 0 0 rmoveto 500 hlineto 700 vlineto -500 hlineto closepath endchar" },
    .{ "B", "0 500 hsbw 0 0 rmoveto 1 callsubr " ++
        "100 0 rmoveto 2 callsubr -50 20 rmoveto 2 callsubr 50 0 rmoveto 2 callsubr " ++
        "50 0 rmoveto 2 callsubr 50 0 rmoveto 2 callsubr 50 -20 rmoveto 2 callsubr " ++
        "50 0 rmoveto 2 callsubr 50 300 0 0 callsubr " ++
        "3 1 3 callothersubr pop callsubr 0 300 rlineto closepath endchar" },
    .{ "acute", "30 300 hsbw 0 600 rmoveto 100 hlineto 100 vlineto closepath endchar" },
    .{ "Aacute", "50 600 hsbw 30 200 50 65 194 seac" },
};

/// `binary` as a Private dictionary writes it: `head`, its count, `RD`, a space and
/// it, then `tail`.
fn test_entry(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    head: []const u8,
    binary: []const u8,
    tail: []const u8,
) !void {
    assert(head.len > 0);
    assert(tail.len > 0);
    try out.print(alloc, "{s} {d} RD ", .{ head, binary.len });
    try out.appendSlice(alloc, binary);
    try out.print(alloc, " {s}\n", .{tail});
}

/// The test font's program: its clear text, its own encoding naming A and B, then its
/// encrypted part, in binary or hex.
fn test_program(alloc: Allocator, hex: bool) ![]u8 {
    var private: std.ArrayList(u8) = .empty;
    // The random bytes eexec's text starts with, chosen so it reads as binary (7.2)
    try private.appendSlice(alloc, "\x10\x20\x30\x40");
    try private.appendSlice(alloc, "dup /Private 8 dict dup begin\n/lenIV 4 def\n/Subrs 4 array\n");
    for (test_subrs, 0..) |text, number| {
        const head = try std.fmt.allocPrint(alloc, "dup {d}", .{number});
        try test_entry(alloc, &private, head, try test_charstring(alloc, text), "NP");
    }
    // A second array, for printers past 635 dpi, which a screen's reading drops
    try private.appendSlice(alloc, "/Subrs 4 array\n");
    for (0..test_subrs.len) |number| {
        const head = try std.fmt.allocPrint(alloc, "dup {d}", .{number});
        try test_entry(alloc, &private, head, try test_charstring(alloc, "return"), "NP");
    }
    try private.appendSlice(alloc, "ND\n2 index /CharStrings 5 dict dup begin\n");
    for (test_glyphs) |glyph| {
        const head = try std.fmt.allocPrint(alloc, "/{s}", .{glyph[0]});
        try test_entry(alloc, &private, head, try test_charstring(alloc, glyph[1]), "ND");
    }
    try private.appendSlice(alloc, "end\nend\nmark currentfile closefile\n");
    encrypt(private.items, eexec_key);
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(alloc, "%!FontType1-1.0: Test 001.000\n" ++
        "/FontMatrix [0.00048828125 0 0 0.00048828125 0 0] readonly def\n" ++
        "/Encoding 256 array\n0 1 255 {1 index exch /.notdef put} for\n" ++
        "dup 65 /A put\ndup 66 /B put\nreadonly def\ncurrentfile eexec\n");
    if (hex) {
        for (private.items) |byte| try file.print(alloc, "{X:0>2}", .{byte});
    } else try file.appendSlice(alloc, private.items);
    try file.appendSlice(alloc, "\n0000000000000000\ncleartomark\n");
    assert(file.items.len > private.items.len);
    assert(private.items.len > test_glyphs.len);
    return file.items;
}

/// Glyph `glyph`'s outline, counted then drawn.
fn test_outline(alloc: Allocator, font: *const Font, glyph: u32) ![]const Vertex {
    var counting: cff.Context = .{ .out = .{ .bounds = null } };
    if (!run(font, glyph, &counting)) return error.Damaged;
    const vertices = try alloc.alloc(Vertex, counting.vertex_count);
    var drawing: cff.Context = .{ .out = .{ .vertices = vertices } };
    assert(run(font, glyph, &drawing));
    assert(drawing.vertex_count == vertices.len);
    return vertices;
}

fn test_at(vertex: Vertex) [2]i16 {
    return .{ vertex.x, vertex.y };
}

test "a Type 1 program's glyphs are read and drawn: lines, flex, hint replacement, seac" {
    // Flex drawn as its two curves shows the first `/Subrs` read, not the second
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const font = (try init(alloc, try test_program(alloc, false))).?;
    try std.testing.expectEqual(@as(u32, test_glyphs.len), glyph_count(&font));
    try std.testing.expectEqualStrings(".notdef", glyph_name(&font, 0));
    try std.testing.expectEqualStrings("A", glyph_name(&font, 1));
    try std.testing.expectEqual(@as(u32, 3), glyph_named(&font, "acute"));
    const matrix = font.matrix.?;
    try std.testing.expectEqual(@as(f32, 1.0 / 2048.0), matrix[0]);
    try std.testing.expectEqual(@as(f32, 0), matrix[1]);
    try std.testing.expectEqual(@as(f32, 1.0 / 2048.0), matrix[3]);
    var names: [codes][]const u8 = undefined;
    encoding(&font, &names);
    try std.testing.expectEqualStrings("A", names['A']);
    try std.testing.expectEqualStrings("B", names['B']);
    try std.testing.expectEqualStrings("", names['C']);
    // A square, closed back to its start
    const square = try test_outline(alloc, &font, 1);
    const corners = [_][2]i16{ .{ 50, 0 }, .{ 550, 0 }, .{ 550, 700 }, .{ 50, 700 }, .{ 50, 0 } };
    try std.testing.expectEqual(corners.len, square.len);
    for (square, corners) |vertex, corner| try std.testing.expectEqual(corner, test_at(vertex));
    // A flex's two curves through its recorded points, then on from its end
    const flex = try test_outline(alloc, &font, 2);
    try std.testing.expectEqual(5, flex.len);
    try std.testing.expectEqual(Vertex.Kind.cubic, flex[1].kind);
    try std.testing.expectEqual([2]i16{ 150, 20 }, test_at(flex[1]));
    try std.testing.expectEqual([2]i16{ 50, 20 }, [2]i16{ flex[1].cx, flex[1].cy });
    try std.testing.expectEqual([2]i16{ 300, 0 }, test_at(flex[2]));
    try std.testing.expectEqual([2]i16{ 250, 0 }, [2]i16{ flex[2].cx1, flex[2].cy1 });
    try std.testing.expectEqual([2]i16{ 300, 300 }, test_at(flex[3]));
    // The base, then the accent, its side bearing point `adx` from the composite's
    const accented = try test_outline(alloc, &font, 4);
    try std.testing.expectEqual(square.len + 4, accented.len);
    try std.testing.expectEqual(Vertex.Kind.move, accented[5].kind);
    try std.testing.expectEqual([2]i16{ 250, 650 }, test_at(accented[5]));
}

test "a Type 1 program in hex or in PFB segments reads as the same font" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const binary = try test_program(alloc, false);
    const plain = (try init(alloc, binary)).?;
    const hex = (try init(alloc, try test_program(alloc, true))).?;
    // PFB: the clear text in one segment, the rest in a second, then its end
    const split = clear_text_len(binary).? + 1;
    var pfb: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ binary[0..split], binary[split..] }, [_]u8{ 1, 2 }) |part, kind| {
        const len: u32 = @intCast(part.len);
        try pfb.appendSlice(alloc, &.{ pfb_marker, kind });
        try pfb.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
        try pfb.appendSlice(alloc, part);
    }
    try pfb.appendSlice(alloc, &.{ pfb_marker, pfb_end });
    const segments = (try init(alloc, pfb.items)).?;
    for ([_]Font{ hex, segments, try copied(&plain, alloc) }) |font| {
        try std.testing.expectEqual(glyph_count(&plain), glyph_count(&font));
        for (1..glyph_count(&plain)) |glyph| {
            const expected = try test_outline(alloc, &plain, @intCast(glyph));
            const got = try test_outline(alloc, &font, @intCast(glyph));
            try std.testing.expectEqualSlices(Vertex, expected, got);
        }
    }
}

test "a damaged Type 1 program is refused or drawn in part, never read past its end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const whole = try test_program(arena.allocator(), false);
    var prng = std.Random.DefaultPrng.init(0x7431);
    const random = prng.random();
    for (0..2000) |turn| {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const alloc = memory.allocator();
        const damaged = try alloc.dupe(u8, whole[0 .. whole.len - turn % whole.len]);
        for (0..1 + turn % 3) |_| damaged[random.uintLessThan(usize, damaged.len)] = random.int(u8);
        const font = try init(alloc, damaged) orelse continue;
        var names: [codes][]const u8 = undefined;
        encoding(&font, &names);
        for (1..glyph_count(&font)) |glyph| {
            var context: cff.Context = .{ .out = .{ .bounds = null } };
            _ = run(&font, @intCast(glyph), &context);
            _ = glyph_name(&font, @intCast(glyph));
        }
    }
}
