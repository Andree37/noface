//! The SVGs that once broke noface's drawing, run first in every SVG fuzzing run, its
//! unit test's too (fuzz/svg.zig): each through every check, so none ever does again.
//! Each says what it once did.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Every regression, made in `alloc`.
pub fn all(alloc: Allocator) error{OutOfMemory}![]const []const u8 {
    const makers = [_]*const fn (Allocator) error{OutOfMemory}![]const u8{
        clip_past_the_picture,
        font_past_a_float,
        clip_on_the_root,
    };
    comptime assert(makers.len > 0);
    const inputs = try alloc.alloc([]const u8, makers.len);
    for (makers, inputs) |maker, *input| input.* = try maker(alloc);
    assert(inputs.len == makers.len);
    return inputs;
}

/// A clip path whose shape lies past the picture, inside a group clipped by it: its
/// clip, narrowed to nothing there, was taken for one within the clip around it, which
/// a clip past it isn't, and the drawing stopped on that.
fn clip_past_the_picture(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const svg = "<svg width='10' height='10'><clipPath id='c'><rect x='50' width='5' " ++
        "height='5'/></clipPath><g clip-path='url(#c)'><rect width='10' height='10'/>" ++
        "<rect width='5' height='5' clip-path='url(#c)'/></g></svg>";
    const made = try alloc.dupe(u8, svg);
    assert(made.len == svg.len);
    assert(std.mem.startsWith(u8, made, "<svg"));
    return made;
}

/// A text's font size a percentage of a float's largest, and its tspan's twice that: a
/// size past any float, which was kept as an infinite one, and asserted on.
fn font_past_a_float(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const svg = "<svg width='10' height='10'><text font-size='1e38%'>a<tspan " ++
        "font-size='3e38em'>b</tspan></text></svg>";
    const made = try alloc.dupe(u8, svg);
    assert(made.len == svg.len);
    return made;
}

/// A clip path on the root: its shapes' lengths were read in the viewport of the frame
/// drawing, before the root's frame was one, and none was there.
fn clip_on_the_root(alloc: Allocator) error{OutOfMemory}![]const u8 {
    const svg = "<svg width='10' height='10' clip-path='url(#c)'><clipPath id='c'>" ++
        "<rect width='50%' height='10'/></clipPath></svg>";
    const made = try alloc.dupe(u8, svg);
    assert(made.len == svg.len);
    return made;
}
