//! What a crash leaves in the log: why, which build, and where, as the addresses of
//! the calls that led to it (docs/DEVELOPING.md, "Reading a crash"), each written as it's
//! found with the plain `write` call, so a fault while walking a damaged stack leaves
//! what came before it.
const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const linux = @import("calls.zig");

/// The most callers a crash lists: the innermost, where the cause is.
const frames_max = 24;
/// The most stack one call takes, as a guard: a step further up is a damaged frame.
const frame_bytes_max = 1 << 20;
/// Where the log is: standard error, which the launcher sends to noface.log.
const log_fd = 2;

/// How far a report has got: a crash while reporting stops it.
var stage: enum { quiet, reporting } = .quiet;
/// The frame `main` runs in: no frame of noface's own is further up the stack.
var stack_top: usize = std.math.maxInt(usize);

/// Notes the top of noface's own stack, from `main`, so a walk stops there.
pub fn mark_stack_top(frame: usize) void {
    assert(frame != 0);
    assert(frame % @alignOf(usize) == 0);
    stack_top = frame;
}

/// Reports a panic, `first` being where it was called from when Zig says, and ends
/// noface.
pub fn on_panic(msg: []const u8, first: ?usize) noreturn {
    begin();
    for ([_][]const u8{ "panic: ", msg, "\n" }) |part| say(part);
    say_build();
    say_calls_to(first);
    std.process.abort();
}

/// Writes the call that failed, `first` where Zig named one, then those that led to it,
/// without the panic's own: inline, so it adds no frame to them.
inline fn say_calls_to(first: ?usize) void {
    assert(stage == .reporting);
    assert(first != 0);
    const own_frame = current_frame();
    var walk = Walk.from(own_frame, own_frame);
    if (first) |failed_call| {
        say_address(call_site(failed_call));
        walk.skip_through(failed_call);
    }
    walk.say_rest();
    assert(walk.steps <= frames_max);
}

/// Reports a signal (a bad read, a bus error, an illegal instruction) with the
/// registers it came with, and ends noface.
pub fn on_signal(addr: ?usize, name: []const u8, registers: anytype) noreturn {
    assert(name.len > 0);
    begin();
    assert(stage == .reporting);
    say(name);
    if (addr) |a| {
        say(" at address");
        say_address(a);
    }
    say("\n");
    say_build();
    if (registers) |r| {
        const faulting_instruction = r.getPc();
        say_address(faulting_instruction);
        const stack_pointer: usize = if (builtin.cpu.arch == .arm) r.r[13] else 0;
        var walk = Walk.from(r.getFp(), stack_pointer);
        walk.say_rest();
    }
    std.process.abort();
}

/// Begins a report, or ends noface when it has crashed inside one already.
fn begin() void {
    if (stage == .reporting) {
        say("\ncrashed again while reporting the crash: what's above is all of it\n");
        std.process.abort();
    }
    stage = .reporting;
}

/// Starts the line of addresses, with the build they're in.
fn say_build() void {
    assert(stage == .reporting);
    say("crash in build ");
    var id_buffer: [build_id_bytes_max]u8 = undefined;
    const id = build_id(&id_buffer);
    assert(id.len <= id_buffer.len);
    if (id.len == 0) say("(unknown)");
    for (id) |byte| say(&std.fmt.hex(byte));
    say(" at:");
}

/// The address of the call that returns to `return_address`: the instruction before
/// it, as a call can be a function's last, and its return the next function's first.
fn call_site(return_address: usize) usize {
    assert(return_address > 0);
    return return_address - 1;
}

/// A walk up the stack, frame by frame, from a frame pointer: on 32-bit ARM each call
/// keeps its caller's frame pointer (r11) and its return address side by side (`Frame`).
const Walk = struct {
    frame: usize,
    /// The lowest a frame can be: the stack pointer, or the walk's own start.
    low: usize,
    steps: u32 = 0,

    fn from(frame: usize, low: usize) Walk {
        const walk: Walk = .{ .frame = frame, .low = low };
        assert(walk.steps == 0);
        return walk;
    }

    /// What a frame pointer points at.
    const Frame = extern struct { caller: usize, return_address: usize };
    /// No frame: what the pointer of the outermost call's caller reads as.
    const no_frame = 0;

    /// The next caller's return address, or null where the frames end or stop looking
    /// like frames: not aligned, no further up, too far up, or above `main`.
    fn next(w: *Walk) ?usize {
        assert(w.steps <= frames_max);
        if (w.steps == frames_max) return null;
        const at = w.frame;
        if (at == no_frame or at % @alignOf(Frame) != 0) return null;
        const inside_stack = at >= w.low and at <= stack_top;
        if (!inside_stack) return null;
        const frame: *const Frame = @ptrFromInt(at);
        if (frame.return_address == 0) return null;
        w.steps += 1;
        const further_up = frame.caller > at and frame.caller - at <= frame_bytes_max;
        w.frame = if (further_up) frame.caller else no_frame;
        assert(w.steps <= frames_max);
        return frame.return_address;
    }

    /// Steps past the frames up to the one returning to `site`; where none does, back to
    /// the start, so the walk still says everything.
    fn skip_through(w: *Walk, site: usize) void {
        assert(site != 0);
        assert(w.steps == 0);
        const start = w.*;
        while (w.next()) |return_address| {
            if (return_address == site) return;
        }
        w.* = start;
    }

    /// Writes each call site left, as it's found.
    fn say_rest(w: *Walk) void {
        while (w.next()) |return_address| say_address(call_site(return_address));
        say("\n");
    }
};

/// The frame pointer of the caller's frame, on 32-bit ARM; 0 (no frames) elsewhere.
inline fn current_frame() usize {
    if (builtin.cpu.arch != .arm) return 0;
    return asm volatile ("mov %[fp], r11"
        : [fp] "=r" (-> usize),
    );
}

/// Writes " 0x..." for an address.
fn say_address(address: usize) void {
    const lead = " 0x";
    const digits_max = @bitSizeOf(usize) / 4;
    var buffer: [lead.len + digits_max]u8 = undefined;
    @memcpy(buffer[0..lead.len], lead);
    const digits = std.fmt.printInt(buffer[lead.len..], address, 16, .lower, .{});
    assert(digits > 0);
    assert(digits <= digits_max);
    say(buffer[0 .. lead.len + digits]);
}

/// How many times a short write to the log is tried again with what's left.
const say_tries = 4;

/// Writes `text` to the log as it is, retrying the rest of a short write a few times.
fn say(text: []const u8) void {
    assert(stage == .reporting);
    var left = text;
    for (0..say_tries) |_| {
        if (left.len == 0) return;
        const written = linux.write(log_fd, left.ptr, left.len);
        const write_failed = written == 0 or written > left.len;
        if (write_failed) return;
        left = left[written..];
    }
}

/// The longest build ID read, for a caller to hold one: a SHA-1's 20 bytes, with room
/// to spare.
pub const build_id_bytes_max = 32;
/// An ELF note's header: its name's length, its description's, and its type.
const note_header_size = 12;

/// This program's build ID, from its program headers as the kernel mapped them, into
/// `out`: empty when it has none or this isn't Linux.
pub fn build_id(out: []u8) []const u8 {
    assert(out.len > 0);
    if (builtin.os.tag != .linux) return out[0..0];
    const Phdr = if (@sizeOf(usize) == 4) std.elf.Elf32.Phdr else std.elf.Elf64.Phdr;
    const headers_at = auxiliary(std.elf.AT.PHDR);
    const count = auxiliary(std.elf.AT.PHNUM);
    if (headers_at == 0) return out[0..0];
    assert(headers_at % @alignOf(Phdr) == 0);
    const headers: [*]const Phdr = @ptrFromInt(headers_at);
    var loaded_past_linked: usize = 0;
    for (headers[0..count]) |h| {
        if (h.type == .PHDR) loaded_past_linked = headers_at -% h.vaddr;
    }
    for (headers[0..count]) |h| {
        if (h.type != .NOTE) continue;
        const notes: [*]const u8 = @ptrFromInt(h.vaddr +% loaded_past_linked);
        if (build_id_in(notes[0..h.filesz], out)) |id| return id;
    }
    return out[0..0];
}

/// The kernel's auxiliary value `kind` for this program, from the C library where it's
/// linked in: it starts the program then, and Zig's own getauxval is never told.
fn auxiliary(kind: u32) usize {
    if (builtin.link_libc) return std.c.getauxval(kind);
    return std.os.linux.getauxval(kind);
}

/// The build ID among the ELF notes in `notes`, into `out`, or null when there's none.
fn build_id_in(notes: []const u8, out: []u8) ?[]const u8 {
    assert(out.len > 0);
    var at: usize = 0;
    while (at + note_header_size <= notes.len) {
        const name_size = std.mem.readInt(u32, notes[at..][0..4], .little);
        const desc_size = std.mem.readInt(u32, notes[at + 4 ..][0..4], .little);
        const kind = std.mem.readInt(u32, notes[at + 8 ..][0..4], .little);
        const name_at = at + note_header_size;
        const desc_at = name_at + std.mem.alignForward(usize, name_size, 4);
        const end = desc_at + std.mem.alignForward(usize, desc_size, 4);
        if (end > notes.len) return null;
        const is_gnu = name_size == 4 and std.mem.eql(u8, notes[name_at..][0..4], "GNU\x00");
        if (kind == std.elf.NT_GNU_BUILD_ID and is_gnu and desc_size <= out.len) {
            @memcpy(out[0..desc_size], notes[desc_at..][0..desc_size]);
            return out[0..desc_size];
        }
        at = end;
    }
    assert(at <= notes.len);
    return null;
}

/// Three frames of a pretend stack, each called by the next, the last's caller damaged:
/// it points back down the stack.
const TestStack = struct {
    frames: [3]Walk.Frame,

    fn fill(s: *TestStack) void {
        s.frames = .{
            .{ .caller = s.at(1), .return_address = 0x1001 },
            .{ .caller = s.at(2), .return_address = 0x2002 },
            .{ .caller = s.at(0), .return_address = 0x3003 },
        };
    }

    fn at(s: *const TestStack, frame: u32) usize {
        return @intFromPtr(&s.frames[frame]);
    }
};

test "a walk follows frames up the stack, to the return of the last that looks like one" {
    var stack: TestStack = undefined;
    stack.fill();
    var walk = Walk.from(stack.at(0), stack.at(0));
    try std.testing.expectEqual(@as(?usize, 0x1001), walk.next());
    try std.testing.expectEqual(@as(?usize, 0x2002), walk.next());
    try std.testing.expectEqual(@as(?usize, 0x3003), walk.next());
    try std.testing.expectEqual(@as(?usize, null), walk.next());
}

test "skipping to a call lands after it; one that isn't there leaves the walk whole" {
    var stack: TestStack = undefined;
    stack.fill();
    var skipping = Walk.from(stack.at(0), stack.at(0));
    skipping.skip_through(0x1001);
    try std.testing.expectEqual(@as(?usize, 0x2002), skipping.next());
    var missing = Walk.from(stack.at(0), stack.at(0));
    missing.skip_through(0x9999);
    try std.testing.expectEqual(@as(?usize, 0x1001), missing.next());
}

test "a frame pointer unaligned, missing or below the stack is never read" {
    var stack: TestStack = undefined;
    stack.fill();
    var unaligned = Walk.from(stack.at(0) + 1, stack.at(0));
    try std.testing.expectEqual(@as(?usize, null), unaligned.next());
    var none = Walk.from(0, 0);
    try std.testing.expectEqual(@as(?usize, null), none.next());
    var below = Walk.from(stack.at(0), stack.at(1));
    try std.testing.expectEqual(@as(?usize, null), below.next());
}

test "a call site is the instruction before the return" {
    try std.testing.expectEqual(@as(usize, 0x21a0af), call_site(0x21a0b0));
}

test "the build ID is found among a program's notes, each padded to four bytes" {
    const padding = [_]u8{ 0, 0 };
    const another = [_]u8{ 4, 0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0 } ++ "Zig\x00" ++
        [_]u8{ 0xaa, 0xbb } ++ padding;
    const header = [_]u8{ 4, 0, 0, 0, 4, 0, 0, 0, 3, 0, 0, 0 };
    const id = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const notes = another ++ header ++ "GNU\x00" ++ id;
    var out: [build_id_bytes_max]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &id, build_id_in(notes, &out).?);
    const without_one = another;
    try std.testing.expect(build_id_in(without_one, &out) == null);
    const cut_short = notes[0 .. another.len + 10];
    try std.testing.expect(build_id_in(cut_short, &out) == null);
}
