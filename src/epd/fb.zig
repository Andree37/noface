//! The framebuffer every Linux e-ink reader has at /dev/fb0: its size and depth, and the
//! memory a screen draws into, mapped. Which updates its panel driver takes is the
//! driver's (src/panels/).
const std = @import("std");
const assert = std.debug.assert;
const file = @import("../sys/file.zig");
const linux = @import("../sys/calls.zig");
const device = @import("../model/device.zig");
const failed = @import("../sys/os.zig").failed;

const fb_path = "/dev/fb0";
/// What the framebuffer's driver calls itself, which says which panel driver it is.
const driver_name_path = "/sys/class/graphics/fb0/name";

/// A screen's visible size, as its driver reports it.
pub const Size = struct { width: u32, height: u32 };

/// Whether noface knows a device with a screen this size (model/device.zig): on any
/// other it refuses to start, and `noface doctor` says why.
pub fn supported_size(width: u32, height: u32) bool {
    return device.with_screen(width, height) != null;
}

const fbioget_vscreeninfo: u32 = 0x4600;
const fbioget_fscreeninfo: u32 = 0x4602;
/// The kernel's fb_var_screeninfo and fb_fix_screeninfo, as the framebuffer's ioctls
/// write them, and where the fields read are in each.
const var_info_bytes = 160;
const var_xres_at = 0;
const var_yres_at = 4;
const var_yoffset_at = 20;
const var_bits_per_pixel_at = 24;
const var_grayscale_at = 28;
const fix_info_bytes = 68;
const fix_smem_len_at = 20;
const fix_line_length_at = 44;
const VarInfo = [var_info_bytes]u8;

comptime {
    // Every field read lies inside the struct it's read from
    assert(var_bits_per_pixel_at + 4 <= var_info_bytes);
    assert(var_grayscale_at + 4 <= var_info_bytes);
    assert(fix_line_length_at + 4 <= fix_info_bytes);
}

/// The screen's variable information (its size and where the page shown starts).
fn read_var_info(fd: i32, out: *align(4) VarInfo) bool {
    assert(fd >= 0);
    return !failed(linux.ioctl(fd, fbioget_vscreeninfo, @intFromPtr(out)));
}

/// The screen's grayscale mode as its driver keeps it (fb_var_screeninfo's), which a
/// panel driver may read for a mode of its own (an inverted night mode, say): null when
/// it can't be read.
pub fn grayscale(fd: i32) ?u32 {
    assert(fd >= 0);
    var variable: VarInfo align(4) = undefined;
    if (!read_var_info(fd, &variable)) return null;
    return field(&variable, var_grayscale_at);
}

fn field(bytes: []const u8, comptime at: u32) u32 {
    comptime assert(at % 4 == 0); // Each a whole u32 of the kernel's struct
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

/// What the framebuffer's driver calls itself, trimmed, in `buffer`.
pub fn driver_name(buffer: []u8) []const u8 {
    assert(buffer.len > 0);
    const name = std.mem.trim(u8, file.read_system(driver_name_path, buffer), " \n\x00");
    assert(name.len <= buffer.len);
    return name;
}

/// The visible size of the screen behind /dev/fb0, or null when it can't be read.
// Assertions: it only reads the framebuffer's size, outside data, for the doctor.
pub fn read_size() ?Size {
    const rc = linux.open(fb_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(rc)) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd); // Ignored: only read from: a close that fails loses nothing
    var variable: VarInfo align(4) = undefined;
    if (!read_var_info(fd, &variable)) return null;
    return .{ .width = field(&variable, var_xres_at), .height = field(&variable, var_yres_at) };
}

/// The framebuffer opened and mapped: its device, its memory, and the visible page in it.
pub const Mapped = struct {
    fd: i32,
    map: []align(4096) u8,
    pixels: []u8, // The visible page only
    width: u32,
    height: u32,
    stride: u32,
};

pub const OpenError = error{
    UnsupportedDisplay,
    OpenFailed,
    VScreenInfo,
    FScreenInfo,
    UnexpectedDepth,
    UnsupportedScreenSize,
    UnexpectedStride,
    ScreenOutsideMemory,
    MmapFailed,
};

/// Opens and maps the framebuffer, if its driver is one `accepts` takes, its pixels a
/// byte each, and its screen a size noface knows.
pub fn open(accepts: *const fn ([]const u8) bool) OpenError!Mapped {
    var name_buffer: [64]u8 = undefined;
    if (!accepts(driver_name(&name_buffer))) return error.UnsupportedDisplay;
    const rc = linux.open(fb_path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (failed(rc)) return error.OpenFailed;
    const fd: i32 = @intCast(rc);
    assert(fd >= 0);
    // A screen it can't drive is let go of: the launcher opens one at every restore
    errdefer _ = linux.close(fd); // Ignored: nothing was drawn through it, so nothing is lost

    var variable: VarInfo align(4) = undefined;
    var fixed: [fix_info_bytes]u8 align(4) = undefined;
    if (!read_var_info(fd, &variable)) return error.VScreenInfo;
    const fixed_rc = linux.ioctl(fd, fbioget_fscreeninfo, @intFromPtr(&fixed));
    if (failed(fixed_rc)) return error.FScreenInfo;

    const width = field(&variable, var_xres_at);
    const height = field(&variable, var_yres_at);
    const yoffset = field(&variable, var_yoffset_at);
    const bpp = field(&variable, var_bits_per_pixel_at);
    const smem_len = field(&fixed, fix_smem_len_at);
    const stride = field(&fixed, fix_line_length_at);
    if (bpp != 8) return error.UnexpectedDepth;
    if (!supported_size(width, height)) return error.UnsupportedScreenSize;
    // The visible page, as the driver says where it is, lies in the memory it maps
    if (stride < width) return error.UnexpectedStride;
    if ((@as(u64, yoffset) + height) * stride > smem_len) return error.ScreenOutsideMemory;

    const address = linux.mmap(
        null,
        smem_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        fd,
        0,
    );
    if (failed(address)) return error.MmapFailed;
    const map = @as([*]align(4096) u8, @ptrFromInt(address))[0..smem_len];

    // The same arithmetic in u32 as a 32-bit device's usize, which slicing uses
    const start = yoffset * stride;
    const mapped: Mapped = .{
        .fd = fd,
        .map = map,
        .pixels = map[start..][0 .. height * stride],
        .width = width,
        .height = height,
        .stride = stride,
    };
    assert(mapped.pixels.len == mapped.height * mapped.stride);
    return mapped;
}
