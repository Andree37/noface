//! Opening noface when the Kindle starts needs one small file in the system's startup
//! folder, /etc/upstart. It ships in noface's folder; switching the setting on copies
//! it there (after the reader agrees), so nobody edits system files by hand. The file
//! only runs `noface-launch autostart` (src/launcher/boot_guard.zig), which does
//! nothing while the setting is off, so switching it off leaves the file in place,
//! idle. Conforms to platform/contracts.zig `StartAtBoot`.
const std = @import("std");
const assert = std.debug.assert;
/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.start_at_boot);
const paths = @import("paths.zig");
const process = @import("../sys/process.zig");
const Kept = @import("kept_copy.zig").Kept;

/// At boot, the Kindle's home gets a moment to finish drawing before noface opens over it.
pub const boot_wait_ms: u32 = 20_000;

/// The startup file noface ships, and the system's copy of it.
const startup: Kept = .{
    .shipped = paths.autostart_conf,
    .copy = "/etc/upstart/noface-autostart.conf",
};

comptime {
    assert(std.mem.endsWith(u8, startup.shipped, ".conf"));
    assert(std.mem.endsWith(u8, startup.copy, ".conf"));
}

/// Whether the system's copy is there and the same as the one noface ships.
pub fn installed() bool {
    return startup.state() == .current;
}

/// Runs one step of the install. What it prints and how it ends aren't needed:
/// `install` compares the files afterwards, which is what counts.
fn install_run(argv: [*:null]const ?[*:0]const u8) void {
    assert(argv[0] != null);
    assert(argv[1] != null);
    var out: [256]u8 = undefined;
    const length = process.run(argv, &out);
    if (length) |count| assert(count <= out.len);
}

/// Copies the startup file into place. The system partition is read-only, so it's
/// remounted writable for the copy, and read-only again straight after. True when the
/// file is in place.
pub fn install() bool {
    if (installed()) return true;
    install_run(&.{ "/usr/sbin/mntroot", "rw" });
    const ok = startup.copy_over();
    install_run(&.{ "/usr/sbin/mntroot", "ro" });
    log.info("autostart: startup file {s}", .{if (ok) "installed" else "not installed"});
    return ok;
}

/// Puts the current startup file back where the system's is an older version's (an
/// update changed it), as the reader agreed to when they turned it on; says so in the
/// log. Not when the system's is missing: a reader may have deleted it on purpose.
/// Asked only with the setting on.
pub fn keep_current() void {
    if (startup.state() != .outdated) return;
    const ok = install();
    log.info("autostart: startup file out of date, reinstalled: {}", .{ok});
}
