//! Where the reader shows a PDF's page on the screen (render/view.zig `Area`): the
//! screen's rows above the footer, the narrowest of a book's margins kept as paper at a
//! page's sides and foot, and room for the clock over it. A pure function of the
//! screen's size and the settings, so the reader's view (pdf_view.zig), the PDF
//! benchmark, the conformance tool and the PDF fuzzer show pages in the one area.
const std = @import("std");
const assert = std.debug.assert;
const device = @import("../../model/device.zig");
const settings_model = @import("../../model/settings.zig");
const style = @import("../../ui/style.zig");
const view = @import("../../render/view.zig");
const session = @import("session.zig");

/// The area a page is shown in on a screen `width` by `height`.
pub fn area(width: u32, height: u32) view.Area {
    assert(height > session.footer_height_px);
    assert(width > 0);
    const side: u32 = @intCast(settings_model.margins[0]);
    assert(side > 0);
    return .{
        .width = width,
        .height = height - session.footer_height_px,
        .side = side,
        .top = style.reading.top,
    };
}

/// The area a page is shown in on the screen of the device the build is laid out for:
/// the tools' (the benchmark, the conformance tool, the fuzzer), which draw with no
/// display to ask.
pub fn device_area() view.Area {
    const screen = device.screen(device.target);
    const shown = area(screen.width_px, screen.height_px);
    assert(shown.width == screen.width_px);
    assert(shown.height < screen.height_px);
    return shown;
}
