//! The framebuffer every Linux e-ink reader has at /dev/fb0: its size and depth, and the
//! memory a screen draws into, mapped. Which updates its panel driver takes is the
//! driver's (src/panels/).
const std = @import("std");
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.framebuffer);
const assert = std.debug.assert;
const file = @import("../sys/file.zig");
const linux = @import("../sys/calls.zig");
const device = @import("../model/device.zig");
const os = @import("../sys/os.zig");
const failed = os.failed;

const fb_path = "/dev/fb0";
/// What the framebuffer's driver calls itself, which says which panel driver it is.
const driver_name_path = "/sys/class/graphics/fb0/name";

/// A screen's visible size, as its driver reports it.
pub const Size = struct { width: u32, height: u32 };

/// Whether noface knows a device with a screen this size (model/device.zig), as it must to
/// start.
pub fn supported_size(width: u32, height: u32) bool {
    return device.with_screen(width, height) != null;
}

const fbioget_vscreeninfo: u32 = 0x4600;
const fbioget_fscreeninfo: u32 = 0x4602;
/// The kernel's fb_var_screeninfo and fb_fix_screeninfo, as the framebuffer's ioctls write
/// them: their sizes, and where the fields read are in each.
const var_info_bytes = 160;
const var_xres_at = 0;
const var_yres_at = 4;
const var_yoffset_at = 20;
const var_bits_per_pixel_at = 24;
const var_grayscale_at = 28;
const fix_info_bytes = 68;
const fix_smem_len_at = 20;
const fix_line_length_at = 44;

comptime {
    assert(var_bits_per_pixel_at + 4 <= var_info_bytes);
    assert(var_grayscale_at + 4 <= var_info_bytes);
    assert(fix_line_length_at + 4 <= fix_info_bytes);
}

/// What the framebuffer's driver says of its screen and memory, as it is: nothing checked.
pub const Info = struct {
    /// The visible screen, in pixels.
    width: u32,
    height: u32,
    /// The row the page shown starts at: a driver may flip between two pages.
    yoffset: u32,
    bits_per_pixel: u32,
    /// The driver's grayscale mode, which a panel driver may read for a mode of its own.
    grayscale: u32,
    /// Bytes from one row to the next, and the size of the memory the rows are in.
    stride: u32,
    memory_size: u32,
};

/// The framebuffer `fd`'s variable and fixed information, read anew each time, as the page
/// shown may move.
pub fn read_info(fd: i32) error{ VScreenInfo, FScreenInfo }!Info {
    assert(fd >= 0);
    var variable: [var_info_bytes]u8 align(4) = undefined;
    if (failed(linux.ioctl(fd, fbioget_vscreeninfo, @intFromPtr(&variable)))) {
        return error.VScreenInfo;
    }
    var fixed: [fix_info_bytes]u8 align(4) = undefined;
    if (failed(linux.ioctl(fd, fbioget_fscreeninfo, @intFromPtr(&fixed)))) {
        return error.FScreenInfo;
    }
    return .{
        .width = field(&variable, var_xres_at),
        .height = field(&variable, var_yres_at),
        .yoffset = field(&variable, var_yoffset_at),
        .bits_per_pixel = field(&variable, var_bits_per_pixel_at),
        .grayscale = field(&variable, var_grayscale_at),
        .stride = field(&fixed, fix_line_length_at),
        .memory_size = field(&fixed, fix_smem_len_at),
    };
}

fn field(bytes: []const u8, comptime at: u32) u32 {
    comptime assert(at % @sizeOf(u32) == 0);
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
pub fn read_size() ?Size {
    const rc = linux.open(fb_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (failed(rc)) return null;
    const fd: i32 = @intCast(rc);
    defer os.close(fd);
    const info = read_info(fd) catch return null;
    return .{ .width = info.width, .height = info.height };
}

/// Lets go of a framebuffer opened by `open`: its memory, then its device.
pub fn release(fd: i32, map: []align(4096) u8) void {
    assert(map.len > 0);
    const rc = linux.munmap(map.ptr, map.len);
    if (failed(rc)) log.info("not unmapped: {t}", .{os.errno_of(rc)});
    os.close(fd);
}

/// The framebuffer opened and mapped: its device, its memory, and the visible page in it.
pub const Mapped = struct {
    fd: i32,
    map: []align(4096) u8,
    /// The visible page of `map`.
    pixels: []u8,
    width: u32,
    height: u32,
    stride: u32,
};

pub const OpenError = error{
    UnsupportedDisplay,
    OpenFailed,
    PrepareFailed,
    VScreenInfo,
    FScreenInfo,
    UnexpectedDepth,
    UnsupportedScreenSize,
    UnexpectedStride,
    ScreenOutsideMemory,
    MmapFailed,
};

/// Opens and maps the framebuffer, if `accepts` takes its driver, once `prepare` has put it
/// in the form noface draws: a byte a pixel, upright, in a size noface knows.
pub fn open(
    accepts: *const fn ([]const u8) bool,
    prepare: *const fn (i32) bool,
) OpenError!Mapped {
    var name_buffer: [64]u8 = undefined;
    if (!accepts(driver_name(&name_buffer))) return error.UnsupportedDisplay;
    const rc = linux.open(fb_path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (failed(rc)) return error.OpenFailed;
    const fd: i32 = @intCast(rc);
    assert(fd >= 0);
    errdefer os.close(fd);
    if (!prepare(fd)) return error.PrepareFailed;

    const info = try read_info(fd);
    const width = info.width;
    const height = info.height;
    const yoffset = info.yoffset;
    const smem_len = info.memory_size;
    const stride = info.stride;
    if (info.bits_per_pixel != 8) return error.UnexpectedDepth;
    if (!supported_size(width, height)) return error.UnsupportedScreenSize;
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
