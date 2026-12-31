//! Whole PDFs made at random for the PDF fuzzer (pdf_make.zig): their objects, each a
//! part noface reads, then written as a file with a table of one kind or another.
const std = @import("std");
const assert = std.debug.assert;
const flate = @import("core").pdf_test_files.flate;
const type1 = @import("core").type1;
const Allocator = std.mem.Allocator;

/// Numbers at the edges noface's readers bound: zero and one, a byte's, two bytes', 32 and 64
/// bits' most and least, the most objects a document numbers, reals past an f32's ends.
const edges = [_][]const u8{
    "0",
    "1",
    "-1",
    "2",
    "7",
    "8",
    "255",
    "256",
    "65535",
    "65536",
    "-65536",
    "2147483647",
    "-2147483648",
    "4294967295",
    "4294967296",
    "8388607",
    "8388608",
    "9223372036854775807",
    "-9223372036854775807",
    "0.5",
    "-0.0",
    "1000000000000000000000000000000000000000",
    "0.000000000001",
    "340282366920938463463374607431768211456",
    "99999999999999999999",
};

/// Names noface reads, and the empty one, which any dictionary may have as a key.
const names = [_][]const u8{
    "",           "Type",        "Page",        "Pages",      "Kids",        "Font",
    "XObject",    "Form",        "Image",       "Filter",     "FlateDecode", "Crypt",
    "Identity",   "Length",      "DecodeParms", "F",          "DP",          "ObjStm",
    "XRef",       "W",           "Index",       "Size",       "N",           "First",
    "Encoding",   "Differences", "ToUnicode",   "Widths",     "FirstChar",   "DescendantFonts",
    "Identity-H", "DeviceRGB",   "DeviceGray",  "DeviceCMYK", "Indexed",     "Pattern",
    "Resources",  "Contents",    "MediaBox",    "CropBox",    "Rotate",      "StdCF",
};

/// Words a file's damage could leave anywhere.
const keywords = [_][]const u8{
    " obj ", " endobj\n",       " stream\n", "\nendstream ", " xref\n", " trailer ",
    " R ",   " startxref\n0\n", " %%EOF\n",  " null ",       " true ",
};

/// The most objects of each kind a made PDF has.
const fonts_max = 3;
const forms_max = 4;
const pages_max = 4;
const operators_max = 60;

/// A number at an edge, or an ordinary one, as likely.
pub fn edge_number(random: *std.Random) []const u8 {
    assert(edges.len > 0);
    if (random.boolean()) return one_of(random, &edges);
    return one_of(random, &.{ "3", "10", "12", "72", "100", "612", "792", "1000" });
}

/// One of `choices`, any as likely.
fn one_of(random: *std.Random, choices: []const []const u8) []const u8 {
    assert(choices.len > 0);
    assert(choices.len <= std.math.maxInt(u32));
    return choices[random.uintLessThan(u32, @intCast(choices.len))];
}

/// A name after its slash: one noface reads, the empty one, or one of a few letters.
pub fn name(alloc: Allocator, random: *std.Random) ![]const u8 {
    if (random.uintLessThan(u32, 4) > 0) {
        return std.fmt.allocPrint(alloc, "/{s}", .{one_of(random, &names)});
    }
    return std.fmt.allocPrint(alloc, "/N{d}", .{random.uintLessThan(u32, 8)});
}

pub fn keyword(random: *std.Random) []const u8 {
    return one_of(random, &keywords);
}

/// Whether `text` has as many of `close` as of `open`, as what's written whole has.
fn paired(text: []const u8, open: []const u8, close: []const u8) bool {
    return std.mem.count(u8, text, open) == std.mem.count(u8, text, close);
}

/// The objects of a PDF being made, by number, each object's body once it's written.
const Maker = struct {
    alloc: Allocator,
    random: *std.Random,
    bodies: std.ArrayList([]const u8) = .empty,

    /// A number for an object written later (`set`).
    fn reserve(m: *Maker) !u32 {
        try m.bodies.append(m.alloc, "null");
        return @intCast(m.bodies.items.len);
    }

    fn set(m: *Maker, num: u32, body: []const u8) void {
        assert(num >= 1);
        assert(num <= m.bodies.items.len);
        m.bodies.items[num - 1] = body;
    }

    fn add(m: *Maker, body: []const u8) !u32 {
        const num = try m.reserve();
        m.set(num, body);
        return num;
    }

    fn print(m: *Maker, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(m.alloc, format, args);
    }

    fn chance(m: *Maker, percent: u32) bool {
        assert(percent <= 100);
        return m.random.uintLessThan(u32, 100) < percent;
    }

    fn number(m: *Maker) []const u8 {
        return edge_number(m.random);
    }

    /// A reference to one of the objects so far, or one past them, at times.
    fn any_ref(m: *Maker) ![]const u8 {
        const most: u32 = @intCast(m.bodies.items.len + 2);
        return m.print("{d} 0 R", .{1 + m.random.uintLessThan(u32, most)});
    }
};

/// A PDF made whole from `random`, in `alloc`.
pub fn pdf(alloc: Allocator, random: *std.Random) ![]const u8 {
    var m: Maker = .{ .alloc = alloc, .random = random };
    const catalog = try m.reserve();
    const root = try m.reserve();
    var fonts: std.ArrayList(u32) = .empty;
    for (0..random.uintLessThan(u32, fonts_max + 1)) |_| try fonts.append(alloc, try font(&m));
    const forms = try make_forms(&m, fonts.items);
    assert(forms.len <= forms_max);
    const resources = try resources_of(&m, fonts.items, forms);
    const pages = try page_tree(&m, root, resources, fonts.items, forms);
    m.set(catalog, try m.print("<< /Type /Catalog /Pages {d} 0 R >>", .{root}));
    var trailer: std.ArrayList(u8) = .empty;
    try trailer.print(alloc, "/Root {d} 0 R", .{catalog});
    if (m.chance(30)) {
        const info = try m.add(try m.print("<< /Title {s} /Author (a) >>", .{try string(&m)}));
        try trailer.print(alloc, " /Info {d} 0 R", .{info});
    }
    if (m.chance(10)) {
        const e = try m.add(try encrypt(&m));
        try trailer.print(alloc, " /Encrypt {d} 0 R /ID [<00112233> <44556677>]", .{e});
    }
    assert(pages > 0);
    return write(&m, trailer.items);
}

/// Forms, each drawing others (itself, at times), with the fonts and pictures to draw.
fn make_forms(m: *Maker, fonts: []const u32) ![]const u32 {
    assert(fonts.len <= fonts_max);
    const count = m.random.uintLessThan(u32, forms_max + 1);
    const nums = try m.alloc.alloc(u32, count);
    for (nums) |*n| n.* = try m.reserve();
    for (nums) |n| {
        const res = try resources_of(m, fonts, nums);
        const dict = try m.print("/Type /XObject /Subtype /Form /BBox [0 0 {s} {s}] " ++
            "/Matrix [1 0 0 1 {s} 0] /Resources {s} {s}", .{
            m.number(), m.number(), m.number(), res, try group(m),
        });
        m.set(n, try stream(m, dict, try content(m, @intCast(fonts.len), @intCast(nums.len))));
    }
    assert(m.bodies.items.len >= nums.len);
    return nums;
}

/// A form's transparency group (11.6.6), isolated and knockout or not, half the time.
fn group(m: *Maker) ![]const u8 {
    if (!m.chance(50)) return "";
    return m.print("/Group << /S /Transparency /I {s} /K {s} /CS {s} >>", .{
        pick(m, &group_flags), pick(m, &group_flags), pick(m, &group_spaces),
    });
}

const group_flags = [_][]const u8{ "true", "false", "1", "/x" };
const group_spaces = [_][]const u8{ "/DeviceGray", "/DeviceCMYK", "/", "[/Indexed]" };

/// Graphics states (8.4.5): `/G0` a line's, its opacities and a blend mode; `/G1` a soft mask
/// of a form's group or another object; `/G2` one of none.
fn graphics_states(m: *Maker, forms: []const u32) ![]const u8 {
    assert(forms.len <= forms_max);
    const modes = [_][]const u8{ "/Normal", "/Multiply", "/Screen", "/SoftLight", "/Color", "/" };
    const kinds = [_][]const u8{ "/Luminosity", "/Alpha", "/", "1" };
    const transfers = [_][]const u8{ "/Identity", "<< /FunctionType 2 /Domain [0 1] /N 1 >>" };
    const masked = if (forms.len > 0 and m.chance(80))
        try m.print("{d} 0 R", .{forms[m.random.uintLessThan(u32, @intCast(forms.len))]})
    else
        try m.any_ref();
    const states = try m.print("/ExtGState << /G0 << /D [[{s} {s}] {s}] /LW {s} /CA {s} /ca {s} " ++
        "/BM [{s} {s}] >> /G1 << /SMask << /S {s} /G {s} /BC [{s} {s}] /TR {s} >> >> " ++
        "/G2 << /SMask /None >> >> ", .{
        m.number(),          m.number(), m.number(),      m.number(),
        m.number(),          m.number(), pick(m, &modes), pick(m, &modes),
        pick(m, &kinds),     masked,     m.number(),      m.number(),
        pick(m, &transfers),
    });
    assert(paired(states, "<<", ">>"));
    return states;
}

/// Resources naming `fonts` as /F0 on and `forms` as /X0 on, with a picture, graphics
/// states and colour spaces.
fn resources_of(m: *Maker, fonts: []const u32, forms: []const u32) ![]const u8 {
    assert(fonts.len <= fonts_max);
    assert(forms.len <= forms_max);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(m.alloc, "<< /Font << ");
    for (fonts, 0..) |f, i| try out.print(m.alloc, "/F{d} {d} 0 R ", .{ i, f });
    if (m.chance(20)) try out.print(m.alloc, "/ {s} ", .{try m.any_ref()});
    try out.appendSlice(m.alloc, ">> /XObject << ");
    for (forms, 0..) |f, i| try out.print(m.alloc, "/X{d} {d} 0 R ", .{ i, f });
    if (m.chance(50)) try out.print(m.alloc, "/I0 {d} 0 R ", .{try image(m)});
    try out.appendSlice(m.alloc, ">> ");
    try out.appendSlice(m.alloc, try graphics_states(m, forms));
    try out.print(m.alloc, "/ColorSpace << /C0 [/Indexed /DeviceRGB {s} {s}] /C1 /DeviceCMYK " ++
        "/C2 [/ICCBased {s}] /C3 [/Separation /x /DeviceRGB null] >> >>", .{
        m.number(), try string(m), try m.any_ref(),
    });
    assert(paired(out.items, "<<", ">>"));
    return out.items;
}

/// The page tree: under `root`, pages, or a node of them the root at times names twice, whose
/// kids may lead back up. How many pages.
fn page_tree(m: *Maker, root: u32, res: []const u8, fonts: []const u32, forms: []const u32) !u32 {
    assert(root >= 1);
    assert(root <= m.bodies.items.len);
    assert(fonts.len <= fonts_max);
    assert(forms.len <= forms_max);
    const count = 1 + m.random.uintLessThan(u32, pages_max);
    var kids: std.ArrayList(u8) = .empty;
    for (0..count) |_| {
        const data = try content(m, @intCast(fonts.len), @intCast(forms.len));
        const c = try m.add(try stream(m, "", data));
        const contents = if (m.chance(20))
            try m.print("[{d} 0 R {s}]", .{ c, try m.any_ref() })
        else
            try m.print("{d} 0 R", .{c});
        const page = try m.add(try m.print("<< /Type /Page /Parent {d} 0 R /Contents {s} " ++
            "/Resources {s} /MediaBox [0 0 {s} {s}] /Rotate {s} >>", .{
            root, contents, res, m.number(), m.number(), m.number(),
        }));
        try kids.print(m.alloc, "{d} 0 R ", .{page});
    }
    const leads_back_up = m.chance(5);
    if (leads_back_up) try kids.print(m.alloc, "{d} 0 R ", .{root});
    const shared = m.chance(5);
    const array = if (shared) try m.add(try m.print("[{s}]", .{kids.items})) else 0;
    const list = if (shared)
        try m.print("{d} 0 R", .{array})
    else
        try m.print("[{s}]", .{kids.items});
    if (m.chance(30)) {
        const node = try m.add(try m.print("<< /Type /Pages /Parent {d} 0 R /Kids {s} >>", .{
            root, list,
        }));
        const named_twice = shared and m.chance(50);
        const also = if (named_twice) try m.print(" {d} 0 R", .{node}) else "";
        m.set(root, try m.print("<< /Type /Pages /Kids [{d} 0 R{s}] /Count {d} >>", .{
            node, also, count,
        }));
    } else {
        m.set(root, try m.print("<< /Type /Pages /Kids {s} /Count {s} >>", .{ list, m.number() }));
    }
    return count;
}

/// A font, simple or composite, with a `ToUnicode` map.
fn font(m: *Maker) !u32 {
    const to_unicode = try m.add(try stream(m, "", try unicode_map(m)));
    return if (m.random.boolean()) simple_font(m, to_unicode) else composite_font(m, to_unicode);
}

/// A simple font, of a standard face or its own widths and differences, its program any
/// object or a Type 1 program of its own.
fn simple_font(m: *Maker, to_unicode: u32) !u32 {
    assert(to_unicode >= 1);
    assert(to_unicode <= m.bodies.items.len);
    const subtypes = [_][]const u8{ "/Type1", "/TrueType", "/Type3", "/", "/MMType1" };
    const faces = [_][]const u8{ "/Helvetica", "/ABCDEF+Times-Roman", "/Courier", "/" };
    const program = if (m.random.boolean())
        try m.print("/FontFile2 {s}", .{try m.any_ref()})
    else
        try m.print("/FontFile {d} 0 R", .{try m.add(try stream(m, "", try type1_program(m)))});
    const base = pick(m, &.{ "/BaseEncoding /WinAnsiEncoding", "/BaseEncoding /Bogus", "" });
    return m.add(try m.print("<< /Type /Font /Subtype {s} /BaseFont {s} /FirstChar {s} " ++
        "/Widths [{s} {s} {s}] /Encoding << {s} " ++
        "/Differences [{s} /a /b {s} /fi /uni0041 {s} /g42] >> /ToUnicode {d} 0 R " ++
        "/FontDescriptor << /MissingWidth {s} {s} >> >>", .{
        pick(m, &subtypes), pick(m, &faces), m.number(), m.number(), m.number(),
        m.number(),         base,            m.number(), m.number(), m.number(),
        to_unicode,         m.number(),      program,
    }));
}

/// A composite font, its encoding a CMap of its own, its widths in runs.
fn composite_font(m: *Maker, to_unicode: u32) !u32 {
    assert(to_unicode >= 1);
    assert(to_unicode <= m.bodies.items.len);
    const encoding = try m.add(try stream(m, "", try cid_map(m)));
    const descendant = try m.add(try m.print("<< /Type /Font /Subtype /CIDFontType2 " ++
        "/DW {s} /W [{s} [{s} {s}] {s} {s} {s} {s} [{s}]] >>", .{
        m.number(), m.number(), m.number(), m.number(), m.number(),
        m.number(), m.number(), m.number(), m.number(),
    }));
    const encoding_given = if (m.random.boolean())
        try m.print("{d} 0 R", .{encoding})
    else
        "/Identity-H";
    return m.add(try m.print("<< /Type /Font /Subtype /Type0 /BaseFont /X /Encoding {s} " ++
        "/DescendantFonts [{d} 0 R] /ToUnicode {d} 0 R >>", .{
        encoding_given, descendant, to_unicode,
    }));
}

/// The glyph names a made Type 1 program's charstrings take: those of the characters the pages
/// show and the fonts' encodings name, `.notdef`, an accented glyph and its parts, and none.
const type1_glyph_names = [_][]const u8{
    ".notdef", "zero",  "one",    "two",    "three", "four", "five",  "six",    "seven", "eight",
    "nine",    "minus", "hyphen", "period", "A",     "B",    "C",     "D",      "a",     "b",
    "i",       "l",     "n",      "p",      "fi",    "g42",  "acute", "Aacute", "",
};
/// A charstring's start that draws: `0 500 hsbw 0 0 rmoveto` (Adobe Type 1 Font Format,
/// 6.2 and 6.4), so the commands after it draw from a point.
const type1_start = [_]u8{ 139, 248, 136, 13, 139, 139, 21 };
/// The random bytes eexec's plain text starts with, encrypted not all hex digits (Adobe Type 1
/// Font Format, 7.2), and those a charstring's does (5.3), the count `/lenIV` says at most.
const type1_private_lead = "\x10\x20\x30\x40";
const type1_charstring_lead: [4]u8 = @splat(0);

/// A Type 1 font program (Adobe Type 1 Font Format): its clear text with a matrix and an
/// encoding, Standard or its own, then its Private dictionary, encrypted, in binary or hex.
fn type1_program(m: *Maker) ![]const u8 {
    const private = try type1_private(m);
    var file: std.ArrayList(u8) = .empty;
    try file.print(m.alloc, "%!FontType1-1.0: F\n/FontMatrix [{s} 0 0 {s} 0 0] def\n/Encoding ", .{
        m.number(), m.number(),
    });
    try file.appendSlice(m.alloc, pick(m, &.{
        "StandardEncoding def\n",
        "256 array dup 65 /A put dup 97 /a put dup 300 /b put dup -1 /fi put readonly def\n",
    }));
    try file.appendSlice(m.alloc, "currentfile eexec\n");
    if (m.random.boolean()) {
        for (private) |byte| try file.print(m.alloc, "{X:0>2}", .{byte});
    } else try file.appendSlice(m.alloc, private);
    try file.appendSlice(m.alloc, "\n0000000000000000\ncleartomark\n");
    assert(file.items.len > private.len);
    return file.items;
}

/// A Private dictionary's subroutines and its charstrings, encrypted as a font's maker does,
/// its counts at the edges.
fn type1_private(m: *Maker) ![]const u8 {
    var private: std.ArrayList(u8) = .empty;
    comptime assert(!std.ascii.isHex(type1_private_lead[0]));
    try private.appendSlice(m.alloc, type1_private_lead);
    try private.print(m.alloc, "dup /Private 8 dict dup begin /lenIV {s} def /Subrs {s} array\n", .{
        pick(m, &.{ "4", "4", "-1", "0", "-2", "65536" }), m.number(),
    });
    for (0..m.random.uintLessThan(u32, 8)) |number| {
        try type1_entry(m, &private, try m.print("dup {d}", .{number}), "NP");
    }
    try private.print(m.alloc, "ND 2 index /CharStrings {s} dict dup begin\n", .{m.number()});
    for (type1_glyph_names) |glyph_name| {
        if (!m.chance(75)) continue;
        try type1_entry(m, &private, try m.print("/{s}", .{glyph_name}), "ND");
    }
    try private.appendSlice(m.alloc, "end end mark currentfile closefile\n");
    type1.encrypt(private.items, type1.keys.eexec);
    return private.items;
}

/// The command whose next byte is a command of its own (6.4).
const escape = 12;

/// A charstring after `head`, as a Private dictionary writes one: commands of every
/// kind, each after a few numbers, encrypted after their random bytes.
fn type1_entry(m: *Maker, out: *std.ArrayList(u8), head: []const u8, tail: []const u8) !void {
    assert(head.len > 0);
    assert(tail.len > 0);
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(m.alloc, &type1_charstring_lead);
    if (m.chance(75)) try bytes.appendSlice(m.alloc, &type1_start);
    for (0..m.random.uintLessThan(u32, 24)) |_| {
        for (0..m.random.uintLessThan(u32, 8)) |_| try type1_number(m, &bytes);
        const code = m.random.uintLessThan(u8, 32);
        try bytes.append(m.alloc, code);
        const escaped_known = [_]u8{ 0, 1, 2, 6, 7, 12, 16, 17, 33 };
        const escaped = escaped_known ++ [_]u8{m.random.int(u8)};
        if (code == escape) {
            try bytes.append(m.alloc, escaped[m.random.uintLessThan(u32, escaped.len)]);
        }
    }
    type1.encrypt(bytes.items, type1.keys.charstring);
    try out.print(m.alloc, "{s} {d} RD ", .{ head, bytes.items.len });
    try out.appendSlice(m.alloc, bytes.items);
    try out.print(m.alloc, " {s}\n", .{tail});
}

/// The first bytes of a charstring's numbers (6.2): of one byte, which is 0 at `number_zero`,
/// of two, and of a 32-bit one after it.
const number_first = 32;
const number_zero = 139;
const number_two_byte_first = 247;
const number_32_bit = 255;

/// A charstring's number: an OtherSubr's or a subroutine's, one of one byte or two, or a
/// 32-bit one.
fn type1_number(m: *Maker, bytes: *std.ArrayList(u8)) !void {
    comptime assert(number_first < number_zero);
    comptime assert(number_two_byte_first < number_32_bit);
    switch (m.random.uintLessThan(u32, 4)) {
        0 => try bytes.append(m.alloc, number_zero + m.random.uintLessThan(u8, 4)),
        1 => {
            const count = number_two_byte_first - number_first;
            try bytes.append(m.alloc, number_first + m.random.uintLessThan(u8, count));
        },
        2 => {
            const count = number_32_bit - number_two_byte_first;
            const first = number_two_byte_first + m.random.uintLessThan(u8, count);
            try bytes.appendSlice(m.alloc, &.{ first, m.random.int(u8) });
        },
        else => {
            try bytes.append(m.alloc, number_32_bit);
            try bytes.appendSlice(m.alloc, &std.mem.toBytes(m.random.int(u32)));
        },
    }
}

fn pick(m: *Maker, choices: []const []const u8) []const u8 {
    return one_of(m.random, choices);
}

/// Codes and characters as a CMap gives them at the edges: one to five bytes of hex, none and
/// half a byte.
const hex_codes_at_edges = [_][]const u8{
    "<00>",       "<FF>",       "<0000>", "<FFFF>",       "<0041>", "<00000000>",
    "<FFFFFFFF>", "<D83DDE00>", "<8140>", "<0102030405>", "<>",     "<4>",
};

/// A code or a character as a CMap gives it, at an edge or any of two bytes, as likely.
fn hex_code(m: *Maker) ![]const u8 {
    if (m.random.boolean()) return pick(m, &hex_codes_at_edges);
    return m.print("<{X:0>4}>", .{m.random.int(u16)});
}

/// A `ToUnicode` map: single codes, ranges (all of them at times), arrays.
fn unicode_map(m: *Maker) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(m.alloc, "/CIDInit /ProcSet findresource begin begincmap ");
    for (0..1 + m.random.uintLessThan(u32, 4)) |_| {
        try out.print(m.alloc, "1 beginbfchar {s} {s} endbfchar ", .{
            try hex_code(m), try hex_code(m),
        });
        try out.print(m.alloc, "2 beginbfrange {s} {s} {s} {s} {s} [{s} {s}] endbfrange ", .{
            try hex_code(m), try hex_code(m), try hex_code(m),
            try hex_code(m), try hex_code(m), try hex_code(m),
            try hex_code(m),
        });
    }
    try out.appendSlice(m.alloc, "endcmap end");
    assert(paired(out.items, "beginbfchar", "endbfchar"));
    assert(paired(out.items, "beginbfrange", "endbfrange"));
    return out.items;
}

/// An encoding CMap: codespaces of one to four bytes, CID ranges and single CIDs,
/// overlapping at times.
fn cid_map(m: *Maker) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(m.alloc, "begincmap 2 begincodespacerange {s} {s} {s} {s} endcodespacerange ", .{
        try hex_code(m), try hex_code(m), try hex_code(m), try hex_code(m),
    });
    for (0..1 + m.random.uintLessThan(u32, 4)) |_| {
        try out.print(m.alloc, "2 begincidrange {s} {s} {s} {s} {s} {s} endcidrange " ++
            "1 begincidchar {s} {s} endcidchar ", .{
            try hex_code(m), try hex_code(m), m.number(),      try hex_code(m),
            try hex_code(m), m.number(),      try hex_code(m), m.number(),
        });
    }
    try out.appendSlice(m.alloc, "endcmap");
    assert(paired(out.items, "begincidrange", "endcidrange"));
    assert(paired(out.items, "begincidchar", "endcidchar"));
    return out.items;
}

/// A picture: its size, depth and colour space at the edges, its data a few bytes,
/// raw or through a filter.
fn image(m: *Maker) !u32 {
    const spaces = [_][]const u8{
        "/DeviceGray",
        "/DeviceRGB",
        "/DeviceCMYK",
        "/",
        "[/Indexed /DeviceRGB 1 <ff0000>]",
    };
    const filters = [_][]const u8{
        "",
        "/Filter /DCTDecode",
        "/Filter /RunLengthDecode",
        "/Filter /CCITTFaxDecode",
        "/Filter /CCITTFaxDecode /DecodeParms << /K -1 /Columns 8 /BlackIs1 true >>",
        "/Filter /CCITTFaxDecode /DecodeParms << /K 1 /EndOfLine true " ++
            "/DamagedRowsBeforeError 2 /EndOfBlock false /Rows 4 >>",
        "/Filter /JPXDecode",
        "/Filter /JBIG2Decode",
        "/Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 1 0 R >>",
        "/Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 99 0 R >>",
    };
    const data = try m.alloc.alloc(u8, m.random.uintLessThan(u32, 64));
    m.random.bytes(data);
    const dict = try m.print("/Type /XObject /Subtype /Image /Width {s} /Height {s} " ++
        "/BitsPerComponent {s} /ColorSpace {s} {s}", .{
        m.number(), m.number(), m.number(), pick(m, &spaces), pick(m, &filters),
    });
    assert(paired(dict, "<<", ">>"));
    return m.add(try stream(m, dict, data));
}

/// A content stream of operators of every kind, with operands of the right kinds most
/// of the time, naming fonts, forms and colour spaces (`resources_of`), or one past them.
fn content(m: *Maker, fonts: u32, forms: u32) ![]const u8 {
    assert(fonts <= fonts_max);
    assert(forms <= forms_max);
    var out: std.ArrayList(u8) = .empty;
    for (0..m.random.uintLessThan(u32, operators_max)) |_| {
        const operator = try content_operator(m, fonts, forms);
        try out.appendSlice(m.alloc, operator);
        try out.append(m.alloc, '\n');
    }
    return out.items;
}

/// One operator and its operands.
fn content_operator(m: *Maker, fonts: u32, forms: u32) ![]const u8 {
    assert(fonts <= fonts_max);
    assert(forms <= forms_max);
    const n = m.number();
    const o = m.number();
    const font_index = m.random.uintAtMost(u32, fonts);
    const colour_spaces = 4;
    const space_index = m.random.uintAtMost(u32, colour_spaces);
    return switch (m.random.uintLessThan(u32, 24)) {
        0 => "q",
        1 => "Q",
        2 => m.print("{s} 0 0 {s} {s} {s} cm", .{ n, o, o, n }),
        3 => m.print("BT /F{d} {s} Tf {s} {s} Td", .{ font_index, n, o, n }),
        4 => m.print("{s} ({s}) Tj ET", .{ try string(m), n }),
        5 => m.print("[({s}) {s} <{X:0>4}> {s}] TJ", .{ n, o, m.random.int(u16), n }),
        6 => m.print("{s} Tr {s} Tc {s} Tw {s} Tz {s} TL {s} Ts T*", .{ n, n, n, n, n, n }),
        7 => m.print("/X{d} Do", .{m.random.uintAtMost(u32, forms)}),
        8 => "/I0 Do",
        9 => m.print("{s} {s} m {s} {s} l {s} {s} {s} {s} {s} {s} c h", .{
            n, o, n, o, n, o, n, o, n, o,
        }),
        10 => m.print("{s} {s} {s} {s} re W n", .{ n, o, o, n }),
        11 => "f",
        12 => "B*",
        13 => m.print("{s} w {s} J {s} j {s} M [{s} {s}] {s} d", .{ n, n, n, n, n, o, n }),
        14 => m.print("/G{d} gs", .{m.random.uintAtMost(u32, 2)}),
        15 => m.print("{s} g {s} {s} {s} RG {s} {s} {s} {s} k", .{ n, n, n, n, n, n, n, n }),
        16 => m.print("/C{d} cs {s} sc /C{d} CS {s} {s} SCN", .{
            space_index, n, space_index, n, o,
        }),
        17 => m.print("BI /W {s} /H {s} /BPC {s} /CS /G /F /AHx ID {s}> EI", .{ n, o, o, n }),
        18 => "/ Do / gs / cs / 1 Tf",
        19 => m.print("{s} {s} {s} {s} {s} {s} Tm", .{ n, n, n, n, n, n }),
        20 => "/P <</MCID 0>> BDC EMC BX unknown EX",
        21 => m.print("{s} {s} d0 {s} sh", .{ n, n, n }),
        22 => m.print("{s} {s} ({s}) \"", .{ n, n, n }),
        else => "[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[ ] TJ",
    };
}

/// A string: a literal one with escapes, a hex one, or UTF-16 after its mark.
fn string(m: *Maker) ![]const u8 {
    const strings = [_][]const u8{
        "(plain)", "(a\\(b\\)\\101\\\r\n)", "<FEFF0044D83DDE00>", "<EFBBBF41>",
        "<>",      "()",                    "(\\777)",            "<4142434>",
    };
    return pick(m, &strings);
}

/// An encryption dictionary of any version and revision, its key lengths and crypt
/// filters at the edges.
fn encrypt(m: *Maker) ![]const u8 {
    const methods = [_][]const u8{ "/V2", "/AESV2", "/AESV3", "/None", "/", "/Bogus" };
    const filters = [_][]const u8{ "/StdCF", "/Identity", "/", "/Missing" };
    const entry = try m.alloc.alloc(u8, 48);
    m.random.bytes(entry);
    const hex = std.fmt.bytesToHex(entry[0..32].*, .upper);
    const long_hex = std.fmt.bytesToHex(entry[0..48].*, .upper);
    const dict = try m.print("<< /Filter /Standard /V {s} /R {s} /Length {s} " ++
        "/CF << /StdCF << /CFM {s} /Length {s} >> >> /StmF {s} /StrF {s} " ++
        "/O <{s}> /U <{s}> /OE <{s}> /UE <{s}> /P {s} /EncryptMetadata {s} >>", .{
        m.number(),                     m.number(),        m.number(),        pick(m, &methods),
        m.number(),                     pick(m, &filters), pick(m, &filters), &long_hex,
        &long_hex,                      &hex,              &hex,              m.number(),
        pick(m, &.{ "false", "true" }),
    });
    assert(paired(dict, "<<", ">>"));
    return dict;
}

/// A stream object of `dict`'s entries and `data`, through a filter chosen at random, a chain
/// of them, one noface hasn't or none, its length right or wrong.
fn stream(m: *Maker, dict: []const u8, data: []const u8) ![]const u8 {
    assert(paired(dict, "<<", ">>"));
    var filter: []const u8 = "";
    var bytes = data;
    switch (m.random.uintLessThan(u32, 8)) {
        0, 1 => {
            filter = "/Filter /FlateDecode";
            bytes = try flate(m.alloc, data);
        },
        2 => {
            filter = "/Filter [/ASCIIHexDecode]";
            bytes = try m.print("{X}>", .{data});
        },
        3 => {
            filter = "/Filter [/ASCIIHexDecode /FlateDecode]";
            bytes = try m.print("{X}>", .{try flate(m.alloc, data)});
        },
        4 => filter = try m.print("/Filter {s} /DecodeParms << /Predictor {s} /Columns {s} >>", .{
            pick(m, &.{ "/FlateDecode", "/LZWDecode", "/Crypt", "/Bogus", "/" }),
            m.number(),
            m.number(),
        }),
        else => {},
    }
    assert(paired(filter, "<<", ">>"));
    const length = if (m.chance(10)) m.number() else try m.print("{d}", .{bytes.len});
    return m.print("<< {s} {s} /Length {s} >>\nstream\n{s}\nendstream", .{
        dict, filter, length, bytes,
    });
}

/// How a made PDF's objects are listed.
const Table = enum { classic, stream, packed_objects, none };

/// The PDF of `m`'s objects with `trailer`'s entries, listed by a table of a kind
/// chosen at random, its offsets right but at times wrong.
fn write(m: *Maker, trailer: []const u8) ![]const u8 {
    assert(m.bodies.items.len > 0);
    assert(paired(trailer, "<<", ">>"));
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(m.alloc, "%PDF-1.7\n%\xe2\xe3\xcf\xd3\n");
    const table = m.random.enumValue(Table);
    const packed_count: u32 = if (table == .packed_objects) pack(m) else 0;
    assert(packed_count <= packed_max);
    const offsets = try m.alloc.alloc(u32, m.bodies.items.len);
    for (m.bodies.items, offsets, 1..) |body, *o, num| {
        o.* = @intCast(out.items.len);
        if (num > m.bodies.items.len - packed_count and table == .packed_objects) continue;
        try out.print(m.alloc, "{d} 0 obj\n{s}\nendobj\n", .{ num, body });
    }
    var table_at: u32 = @intCast(out.items.len);
    switch (table) {
        .classic => try classic(m, &out, offsets, trailer),
        .stream, .packed_objects => {
            table_at = try stream_table(m, &out, offsets, trailer, packed_count);
        },
        .none => try out.print(m.alloc, "trailer\n<< {s} >>\n", .{trailer}),
    }
    const start = if (m.chance(10)) m.number() else try m.print("{d}", .{table_at});
    try out.print(m.alloc, "startxref\n{s}\n%%EOF\n", .{start});
    return out.items;
}

/// A classic table of `offsets`, then the trailer: at times a first number or count
/// at an edge.
fn classic(m: *Maker, out: *std.ArrayList(u8), offsets: []const u32, trailer: []const u8) !void {
    const first = if (m.chance(10)) m.number() else "0";
    const count = if (m.chance(10)) m.number() else try m.print("{d}", .{offsets.len + 1});
    try out.print(m.alloc, "xref\n{s} {s}\n0000000000 65535 f \n", .{ first, count });
    for (offsets) |o| try out.print(m.alloc, "{d:0>10} 00000 n \n", .{o});
    try out.print(m.alloc, "trailer\n<< /Size {d} {s} >>\n", .{ offsets.len + 1, trailer });
}

/// The most objects of a made PDF packed in an object stream.
const packed_max = 4;

/// How many of the last objects may be packed in an object stream, `packed_max` at most: as
/// many as aren't streams themselves (ISO 32000-1, 7.5.7).
fn pack(m: *const Maker) u32 {
    var count: u32 = 0;
    for (0..@min(packed_max, m.bodies.items.len)) |back| {
        const body = m.bodies.items[m.bodies.items.len - 1 - back];
        if (std.mem.indexOf(u8, body, "stream") != null) break;
        count += 1;
    }
    return count;
}

/// A cross-reference stream of `offsets`, the last `packed_count` objects in an object
/// stream written before it, whose filter is at times an object inside it.
fn stream_table(
    m: *Maker,
    out: *std.ArrayList(u8),
    offsets: []const u32,
    trailer: []const u8,
    packed_count: u32,
) !u32 {
    assert(offsets.len == m.bodies.items.len);
    assert(packed_count <= offsets.len);
    const total: u32 = @intCast(offsets.len);
    const object_stream = total + 1;
    const xref_num = total + 2;
    const object_stream_at: u32 = @intCast(out.items.len);
    if (packed_count > 0) {
        var heads: std.ArrayList(u8) = .empty;
        var bodies: std.ArrayList(u8) = .empty;
        for (total - packed_count..total) |i| {
            try heads.print(m.alloc, "{d} {d} ", .{ i + 1, bodies.items.len });
            try bodies.print(m.alloc, "{s}\n", .{m.bodies.items[i]});
        }
        const filter = if (m.random.boolean()) "" else try m.print("/Filter {d} 0 R ", .{total});
        try out.print(m.alloc, "{d} 0 obj\n<< /Type /ObjStm /N {d} /First {d} {s}/Length {d} >>" ++
            "\nstream\n{s}{s}\nendstream\nendobj\n", .{
            object_stream,                      packed_count, heads.items.len, filter,
            heads.items.len + bodies.items.len, heads.items,  bodies.items,
        });
    }
    var rows: std.ArrayList(u8) = .empty;
    try row(m, &rows, 0, 0, 0xffff);
    for (offsets, 0..) |o, i| {
        if (i >= total - packed_count) {
            try row(m, &rows, 2, object_stream, @intCast(i - (total - packed_count)));
        } else try row(m, &rows, 1, o, 0);
    }
    try row(m, &rows, 1, object_stream_at, 0);
    const table_at: u32 = @intCast(out.items.len);
    try row(m, &rows, 1, table_at, 0);
    assert(rows.items.len == (xref_num + 1) * row_bytes);
    const widths = if (m.chance(10)) try m.print("[{s} 4 2]", .{m.number()}) else "[1 4 2]";
    const index_wrong = try m.print("/Index [{s} {s}]", .{ m.number(), m.number() });
    const index = if (m.chance(10)) index_wrong else "";
    try out.print(m.alloc, "{d} 0 obj\n<< /Type /XRef /Size {d} /W {s} {s} {s} /Length {d} >>" ++
        "\nstream\n", .{ xref_num, xref_num + 1, widths, index, trailer, rows.items.len });
    try out.appendSlice(m.alloc, rows.items);
    try out.appendSlice(m.alloc, "\nendstream\nendobj\n");
    return table_at;
}

/// A cross-reference stream's row, as `/W [1 4 2]` lays it out: its fields' bytes in all.
const row_bytes = 1 + 4 + 2;

fn row(m: *Maker, rows: *std.ArrayList(u8), kind: u8, second: u32, third: u16) !void {
    try rows.append(m.alloc, kind);
    try rows.appendSlice(m.alloc, &std.mem.toBytes(std.mem.nativeToBig(u32, second)));
    try rows.appendSlice(m.alloc, &std.mem.toBytes(std.mem.nativeToBig(u16, third)));
}
