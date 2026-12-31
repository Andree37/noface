//! Strips a 32-bit ARM program of its symbols and lines, for the Kindle, keeping its code
//! byte for byte, so that a crash's addresses are read in the unstripped program: Zig's
//! `objcopy` can't strip this kind of file, and a compiler asked to leave them out makes
//! slightly different code. Usage: strip <program> <out>
const std = @import("std");
const assert = std.debug.assert;

/// The header of a 32-bit ELF file, where the fields read are.
const ident_class = 4;
const ident_data = 5;
const class_32 = 1;
const data_little = 1;
const phoff_at = 28;
const shoff_at = 32;
const phentsize_at = 42;
const phnum_at = 44;
const shentsize_at = 46;
const shnum_at = 48;
const shstrndx_at = 50;
const header_size = 52;
/// A program header: where its bytes are in the file, and how many.
const phdr_size = 32;
const phdr_offset_at = 4;
const phdr_filesz_at = 16;
/// The largest program read: the app is a few megabytes, with its lines some tens.
const program_bytes_max = 256 << 20;

comptime {
    assert(shstrndx_at + 2 == header_size);
    assert(phdr_filesz_at + 4 <= phdr_size);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 3) {
        std.debug.print("usage: strip <program> <out>\n", .{});
        std.process.exit(2);
    }
    const io = init.io;
    const limit: std.Io.Limit = .limited(program_bytes_max);
    const program = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, limit);
    assert(args.len == 3);
    const stripped = try strip(program);
    assert(stripped.len <= program.len);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = args[2],
        .data = stripped,
        .flags = .{ .permissions = .executable_file },
    });
}

/// `program`, changed in place, cut where its last mapped byte ends: its symbols, lines and
/// section table all come after that. The table is gone from the header.
fn strip(program: []u8) error{NotElf32}![]u8 {
    if (program.len < header_size) return error.NotElf32;
    if (!std.mem.eql(u8, program[0..4], "\x7fELF")) return error.NotElf32;
    if (program[ident_class] != class_32) return error.NotElf32;
    if (program[ident_data] != data_little) return error.NotElf32;
    const phoff = read32(program, phoff_at);
    const phnum = read16(program, phnum_at);
    if (read16(program, phentsize_at) != phdr_size) return error.NotElf32;
    const headers_end = @as(u64, phoff) + @as(u64, phnum) * phdr_size;
    if (headers_end > program.len) return error.NotElf32;
    var end: u64 = @max(header_size, headers_end);
    for (0..phnum) |index| {
        const at = phoff + @as(u32, @intCast(index)) * phdr_size;
        const offset = read32(program, at + phdr_offset_at);
        const size = read32(program, at + phdr_filesz_at);
        end = @max(end, @as(u64, offset) + size);
    }
    if (end > program.len) return error.NotElf32;
    const shoff = read32(program, shoff_at);
    const sections_among_code = shoff != 0 and shoff < end;
    if (sections_among_code) return error.NotElf32;
    write16(program, shentsize_at, 0);
    write16(program, shnum_at, 0);
    write16(program, shstrndx_at, 0);
    std.mem.writeInt(u32, program[shoff_at..][0..4], 0, .little);
    assert(end <= program.len);
    assert(end >= header_size);
    return program[0..@intCast(end)];
}

fn read32(bytes: []const u8, at: u32) u32 {
    assert(at + 4 <= bytes.len);
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn read16(bytes: []const u8, at: u32) u16 {
    assert(at + 2 <= bytes.len);
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn write16(bytes: []u8, at: u32, value: u16) void {
    assert(at + 2 <= bytes.len);
    std.mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

/// Where the tests' program has its code, its one program header maps, and its section
/// table, past "symbols".
const test_code_at = 84;
const test_code_end = 184;
const test_sections_at = 300;

/// A small valid program for the tests.
fn test_program() [400]u8 {
    var program: [400]u8 = @splat(0xaa);
    assert(program.len > test_sections_at);
    @memcpy(program[0..4], "\x7fELF");
    program[ident_class] = class_32;
    program[ident_data] = data_little;
    std.mem.writeInt(u32, program[phoff_at..][0..4], header_size, .little);
    write16(&program, phentsize_at, phdr_size);
    write16(&program, phnum_at, 1);
    std.mem.writeInt(u32, program[shoff_at..][0..4], test_sections_at, .little);
    write16(&program, shnum_at, 3);
    const phdr = header_size;
    std.mem.writeInt(u32, program[phdr + phdr_offset_at ..][0..4], test_code_at, .little);
    const code_size = test_code_end - test_code_at;
    std.mem.writeInt(u32, program[phdr + phdr_filesz_at ..][0..4], code_size, .little);
    assert(read16(&program, phnum_at) == 1);
    return program;
}

test "a program is cut where its last mapped byte ends, its section table dropped" {
    var program = test_program();
    const code = program[test_code_at..test_code_end].*;
    const kept = try strip(&program);
    try std.testing.expectEqual(@as(usize, test_code_end), kept.len);
    try std.testing.expectEqualSlices(u8, &code, kept[test_code_at..test_code_end]);
    try std.testing.expectEqual(@as(u32, 0), read32(kept, shoff_at));
    try std.testing.expectEqual(@as(u16, 0), read16(kept, shnum_at));
}

test "a file that isn't a 32-bit little-endian ELF program is refused" {
    var short: [10]u8 = @splat(0);
    try std.testing.expectError(error.NotElf32, strip(&short));
    var not_elf = test_program();
    not_elf[0] = 0;
    try std.testing.expectError(error.NotElf32, strip(&not_elf));
    var wide = test_program();
    const class_64 = 2;
    wide[ident_class] = class_64;
    try std.testing.expectError(error.NotElf32, strip(&wide));
    var big_endian = test_program();
    const data_big = 2;
    big_endian[ident_data] = data_big;
    try std.testing.expectError(error.NotElf32, strip(&big_endian));
    var odd_headers = test_program();
    write16(&odd_headers, phentsize_at, phdr_size + 4);
    try std.testing.expectError(error.NotElf32, strip(&odd_headers));
}

test "headers or mapped bytes past the end, or sections among the code, are refused" {
    var headers_past = test_program();
    const too_many = 20;
    try std.testing.expect(header_size + too_many * phdr_size > headers_past.len);
    write16(&headers_past, phnum_at, too_many);
    try std.testing.expectError(error.NotElf32, strip(&headers_past));
    var mapped_past = test_program();
    const phdr = header_size;
    std.mem.writeInt(u32, mapped_past[phdr + phdr_filesz_at ..][0..4], 1000, .little);
    try std.testing.expectError(error.NotElf32, strip(&mapped_past));
    var sections_inside = test_program();
    const among_code = 120;
    try std.testing.expect(among_code > test_code_at and among_code < test_code_end);
    std.mem.writeInt(u32, sections_inside[shoff_at..][0..4], among_code, .little);
    try std.testing.expectError(error.NotElf32, strip(&sections_inside));
}
