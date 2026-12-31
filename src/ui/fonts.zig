//! The interface fonts every screen draws with.
const Font = @import("../gfx/font.zig").Font;
const Families = @import("../model/settings.zig").Families;

pub const Fonts = struct {
    /// The interface's bold.
    title: *Font,
    /// The interface's regular.
    small: *Font,
    caption: *Font,
    /// A book's title, in the reading typeface.
    hero: *Font,
    cover: *Font,
    /// The regulars of the typefaces on the Aa sheet's page of them, from `family_first`, at
    /// interface size: null where the interface's own stands in.
    families: []const ?*Font = &.{},
    family_first: u32 = 0,
    /// The typefaces on offer, for the Aa sheet's grid of them.
    family_names: Families = .{},
};
