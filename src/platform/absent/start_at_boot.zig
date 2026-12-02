//! Starting with the device, for a device family without a startup file of noface's:
//! conforms to platform/contracts.zig `StartAtBoot`. Every verb is neutral: the Aa
//! switch that asks for it isn't offered, but a settings file copied from another
//! device may have it on, which reaches `keep_current` as noface starts.

/// None to be installed.
pub fn installed() bool {
    return false;
}

/// None to install.
pub fn install() bool {
    return false;
}

/// None to keep current.
pub fn keep_current() void {}
