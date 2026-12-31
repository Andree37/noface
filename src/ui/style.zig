//! Layout and tones every screen shares, so they stay in step. A tint is how far what's drawn
//! is lightened toward white (`Page.tint`).
const std = @import("std");
const assert = std.debug.assert;
const device = @import("../model/device.zig");
const geometry = @import("../base/geometry.zig");

const tenths_of_mm_per_inch = 254;
const fingertip_tenths_of_mm_min = 84;

comptime {
    const steps = [_]comptime_int{
        space.hair,  space.tiny, space.small, space.snug, space.medium,
        space.roomy, space.wide, space.wider, space.band, space.tall,
    };
    for (steps[0 .. steps.len - 1], steps[1..]) |smaller, larger| assert(smaller < larger);
    assert(fingertip * tenths_of_mm_per_inch >= screen.dpi * fingertip_tenths_of_mm_min);
}

/// The screen every layout is worked out for: that of the model this build is for.
pub const screen = device.screen(device.target);
/// As untyped numbers, as layout arithmetic takes them in signed and unsigned alike.
pub const screen_width: comptime_int = screen.width_px;
pub const screen_height: comptime_int = screen.height_px;
/// A length in typographic points, a 72nd of an inch, as this screen's pixels: the
/// interface's sizes are written in these, here and nowhere else.
pub fn pt(comptime points: comptime_float) comptime_int {
    comptime assert(points >= 0);
    return comptime screen.px_from_pt(points);
}

/// The steps every gap, inset and band is made of, smallest to largest, any two of them far
/// enough apart to be told apart.
pub const space = struct {
    pub const hair = pt(1);
    pub const tiny = pt(2);
    pub const small = pt(3);
    pub const snug = pt(4);
    pub const medium = pt(6);
    pub const roomy = pt(8);
    pub const wide = pt(12);
    pub const wider = pt(16);
    pub const band = pt(24);
    pub const tall = pt(32);
};

/// The sizes of the interface's text, in points, so text is the same printed size on
/// every device. The reading text's own sizes are the reader's (model/settings.zig).
pub const text = struct {
    pub const caption = pt(6.25);
    pub const footer = pt(6.75);
    pub const small = pt(8.25);
    pub const title = pt(8.25);
    /// A typeface's name in itself, and a note's text.
    pub const sample = pt(8.75);
    pub const body = pt(11);
    pub const hero = pt(13.5);
    /// Running mode's phrase, read from a stride away.
    pub const phrase = pt(20.25);
};

/// The interface's lines, as a share of their text's size: a line of `size` text and
/// the next are this far apart.
pub const leading = 1.2;
pub fn line_step(comptime size: comptime_int) comptime_int {
    comptime assert(size > 0);
    return @intFromFloat(@round(size * leading));
}

/// The room left clear either side of the interface's text.
pub const margin = pt(17.25);
/// The least a control takes taps across: about 8.5 mm, a fingertip.
pub const fingertip = space.band;
/// The reading page: the room over its text for the clock and under it for the footer, and
/// what's drawn among its lines.
pub const reading = struct {
    pub const top = pt(21.5);
    pub const bottom = pt(36);
    /// A paragraph's first line's.
    pub const indent = pt(14.5);
    pub const underline_thick = underline;
    /// The top of the line under a highlight, up from the foot of its line's height.
    pub const underline_above_foot = pt(2.5);
    /// How far round a note's mark a tap still opens it.
    pub const mark_reach = pt(7.25);

    comptime {
        assert(underline_above_foot > underline_thick);
        assert(top < bottom);
    }
};

/// A book's cover as the library shows it, in the grid and as the book to continue,
/// which is the larger: covers are decoded at these sizes (ui/covers.zig).
pub const cover = struct {
    pub const width = pt(60.5);
    pub const height = pt(80);
    pub const hero_width = pt(64.75);
    pub const hero_height = pt(85.75);

    comptime {
        assert(hero_width > width);
        assert(hero_height > height);
    }
};

/// A button with a word or two on it: an inch across.
pub const button_width = pt(72);
/// A slider's bar runs this far in from each edge of the screen.
pub const slider_inset = pt(26.5);

/// The clock, battery and Wi-Fi strip along the top of the home screen and the
/// screens opened over it, which stay under it.
pub const status_height = pt(23);

/// The clock over a page, in a band from the screen's top, and the line through its middle,
/// which the toolbar's clock and status icons sit on too.
pub const page_clock = struct {
    pub const top = space.snug;
    pub const height = space.wide;
    pub const middle = top + height / 2;
};

pub const black = 0x00;
pub const white = 0xff;
/// Thin dividing lines, and a sheet's grab bar.
pub const rule = 0xb0;
/// Tint over choices that aren't selected.
pub const faded = 0x50;
/// Tint over secondary text: a caption, a hint, a sample.
pub const quiet = 0x60;
/// Tint over a control that can't be used now.
pub const disabled = 0xc8;
/// Tint over the cover of a book that's been read.
pub const finished_cover = 0xa0;
/// Tint over what a sheet or card rises over: still seen, faintly.
pub const under_sheet = 0xc8;
/// The line under a footnote's header.
pub const note_rule = 0xa0;
/// The line across the quick panel.
pub const panel_rule = 0x80;
/// A typed cover's paper: a shade off white, read as white.
pub const type_paper = 0xf0;
/// A progress bar's track, under its black fill.
pub const track = 0xb8;
/// The reading calendar's days, by how long was read in them, from none: grays going darker
/// in the panel's own sixteen.
pub const reading_ramp = [_]u8{ 0xee, 0xbb, 0x88, 0x55, 0x00 };
/// Tint over a search field's hint.
pub const placeholder = 0x90;
/// What the keyboard's keys, white, sit on.
pub const key_tray = 0xe2;
pub const key_shadow = 0xa8;
/// The keys that aren't characters: delete, shift, the layers.
pub const key_special = 0xc4;

/// A thin line: a rule, an icon's stroke.
pub const stroke = pt(0.5);
/// The finest line the panel draws, one of its pixels, for a gray rule that only divides.
pub const fine_line = 1;
/// The outline of boxes and cards.
pub const border = pt(0.75);
/// The line under the selected choice, and under a highlight's words.
pub const underline = pt(1.25);
/// The outline round a book as it's tapped.
pub const flash_bar = pt(1.5);
/// A sheet's, rising from the bottom.
pub const sheet_corner = pt(8.75);
/// Those of buttons, bubbles and tiles.
pub const button_corner = pt(5.75);
/// A keyboard key's.
pub const key_corner = pt(3.25);
/// Those of a chart's bars.
pub const bar_corner = pt(2.5);

/// A point of the screen: the middle of a control's taps, where a script or a test taps
/// it by name (screens/places.zig), so it follows the control wherever layout puts it.
pub const Point = geometry.Point;

/// A rectangle of the screen, in its pixels: where something is drawn, and so where it
/// takes taps.
pub const Rect = geometry.Rect;
