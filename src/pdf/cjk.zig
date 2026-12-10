//! The Chinese, Japanese and Korean character collections a PDF's composite fonts name
//! (ISO 32000-1, 9.7.3: `/CIDSystemInfo`'s `Adobe-GB1`, `Adobe-CNS1`, `Adobe-Japan1`
//! and `Adobe-Korea1`), and the CMaps the standard predefines for them by name (9.7.5.2,
//! table 118): names alone, which tools/cjk_tables.zig makes the tables of and
//! cjk_tables.zig reads them by.
//!
//! Each CMap's table is stored as what it changes of another's (its `base`), which a
//! code not found in it is looked up in next: a CMap set down (`-V`) changes a few
//! dozen codes of the one set across, and a UTF-16 one a few of the UCS-2 one's. A
//! table stored whole would be the most of noface's program.
const std = @import("std");
const assert = std.debug.assert;

/// A character collection: which characters a CID names (9.7.3).
pub const Ordering = enum {
    gb1, // Simplified Chinese
    cns1, // Traditional Chinese
    japan1,
    korea1,

    /// The collection `/CIDSystemInfo` names by `registry` and `ordering`; null for
    /// another, as `Identity`.
    pub fn named(registry: []const u8, ordering: []const u8) ?Ordering {
        if (!std.mem.eql(u8, registry, "Adobe")) return null;
        for (std.enums.values(Ordering)) |each| {
            if (std.mem.eql(u8, ordering, each.name())) return each;
        }
        return null;
    }

    /// Its name in `/CIDSystemInfo`'s `/Ordering`.
    pub fn name(ordering: Ordering) []const u8 {
        return switch (ordering) {
            .gb1 => "GB1",
            .cns1 => "CNS1",
            .japan1 => "Japan1",
            .korea1 => "Korea1",
        };
    }

    /// The name of Adobe's map of its CIDs to Unicode, which a font of it without a
    /// `ToUnicode` map is read through (9.10.2, its step c: `Adobe-Japan1-UCS2`).
    pub fn ucs2_name(comptime ordering: Ordering) []const u8 {
        return "Adobe-" ++ comptime ordering.name() ++ "-UCS2";
    }
};

/// A predefined CMap: its name, its collection, and the CMap its table is stored as
/// changes to, null for one stored whole.
pub const Predefined = struct {
    name: []const u8,
    ordering: Ordering,
    base: ?[]const u8 = null,
};

/// Every CMap of table 118 but `Identity-H` and `-V`, which are read without a table
/// (cmap.zig `Cmap.identity`).
pub const predefined = [_]Predefined{
    // Simplified Chinese
    .{ .name = "GB-EUC-H", .ordering = .gb1 },
    .{ .name = "GB-EUC-V", .ordering = .gb1, .base = "GB-EUC-H" },
    .{ .name = "GBpc-EUC-H", .ordering = .gb1 },
    .{ .name = "GBpc-EUC-V", .ordering = .gb1, .base = "GBpc-EUC-H" },
    .{ .name = "GBK-EUC-H", .ordering = .gb1 },
    .{ .name = "GBK-EUC-V", .ordering = .gb1, .base = "GBK-EUC-H" },
    .{ .name = "GBKp-EUC-H", .ordering = .gb1, .base = "GBK-EUC-H" },
    .{ .name = "GBKp-EUC-V", .ordering = .gb1, .base = "GBKp-EUC-H" },
    .{ .name = "GBK2K-H", .ordering = .gb1 },
    .{ .name = "GBK2K-V", .ordering = .gb1, .base = "GBK2K-H" },
    .{ .name = "UniGB-UCS2-H", .ordering = .gb1 },
    .{ .name = "UniGB-UCS2-V", .ordering = .gb1, .base = "UniGB-UCS2-H" },
    .{ .name = "UniGB-UTF16-H", .ordering = .gb1, .base = "UniGB-UCS2-H" },
    .{ .name = "UniGB-UTF16-V", .ordering = .gb1, .base = "UniGB-UTF16-H" },
    // Traditional Chinese
    .{ .name = "B5pc-H", .ordering = .cns1 },
    .{ .name = "B5pc-V", .ordering = .cns1, .base = "B5pc-H" },
    .{ .name = "HKscs-B5-H", .ordering = .cns1 },
    .{ .name = "HKscs-B5-V", .ordering = .cns1, .base = "HKscs-B5-H" },
    .{ .name = "ETen-B5-H", .ordering = .cns1 },
    .{ .name = "ETen-B5-V", .ordering = .cns1, .base = "ETen-B5-H" },
    .{ .name = "ETenms-B5-H", .ordering = .cns1, .base = "ETen-B5-H" },
    .{ .name = "ETenms-B5-V", .ordering = .cns1, .base = "ETenms-B5-H" },
    .{ .name = "CNS-EUC-H", .ordering = .cns1 },
    .{ .name = "CNS-EUC-V", .ordering = .cns1, .base = "CNS-EUC-H" },
    .{ .name = "UniCNS-UCS2-H", .ordering = .cns1 },
    .{ .name = "UniCNS-UCS2-V", .ordering = .cns1, .base = "UniCNS-UCS2-H" },
    .{ .name = "UniCNS-UTF16-H", .ordering = .cns1, .base = "UniCNS-UCS2-H" },
    .{ .name = "UniCNS-UTF16-V", .ordering = .cns1, .base = "UniCNS-UTF16-H" },
    // Japanese
    .{ .name = "83pv-RKSJ-H", .ordering = .japan1 },
    .{ .name = "90ms-RKSJ-H", .ordering = .japan1 },
    .{ .name = "90ms-RKSJ-V", .ordering = .japan1, .base = "90ms-RKSJ-H" },
    .{ .name = "90msp-RKSJ-H", .ordering = .japan1, .base = "90ms-RKSJ-H" },
    .{ .name = "90msp-RKSJ-V", .ordering = .japan1, .base = "90msp-RKSJ-H" },
    .{ .name = "90pv-RKSJ-H", .ordering = .japan1 },
    .{ .name = "Add-RKSJ-H", .ordering = .japan1 },
    .{ .name = "Add-RKSJ-V", .ordering = .japan1, .base = "Add-RKSJ-H" },
    .{ .name = "EUC-H", .ordering = .japan1 },
    .{ .name = "EUC-V", .ordering = .japan1, .base = "EUC-H" },
    .{ .name = "Ext-RKSJ-H", .ordering = .japan1 },
    .{ .name = "Ext-RKSJ-V", .ordering = .japan1, .base = "Ext-RKSJ-H" },
    .{ .name = "H", .ordering = .japan1 },
    .{ .name = "V", .ordering = .japan1, .base = "H" },
    .{ .name = "UniJIS-UCS2-H", .ordering = .japan1 },
    .{ .name = "UniJIS-UCS2-V", .ordering = .japan1, .base = "UniJIS-UCS2-H" },
    .{ .name = "UniJIS-UCS2-HW-H", .ordering = .japan1, .base = "UniJIS-UCS2-H" },
    .{ .name = "UniJIS-UCS2-HW-V", .ordering = .japan1, .base = "UniJIS-UCS2-HW-H" },
    .{ .name = "UniJIS-UTF16-H", .ordering = .japan1, .base = "UniJIS-UCS2-H" },
    .{ .name = "UniJIS-UTF16-V", .ordering = .japan1, .base = "UniJIS-UTF16-H" },
    // Korean
    .{ .name = "KSC-EUC-H", .ordering = .korea1 },
    .{ .name = "KSC-EUC-V", .ordering = .korea1, .base = "KSC-EUC-H" },
    .{ .name = "KSCms-UHC-H", .ordering = .korea1 },
    .{ .name = "KSCms-UHC-V", .ordering = .korea1, .base = "KSCms-UHC-H" },
    .{ .name = "KSCms-UHC-HW-H", .ordering = .korea1, .base = "KSCms-UHC-H" },
    .{ .name = "KSCms-UHC-HW-V", .ordering = .korea1, .base = "KSCms-UHC-HW-H" },
    .{ .name = "KSCpc-EUC-H", .ordering = .korea1 },
    .{ .name = "UniKS-UCS2-H", .ordering = .korea1 },
    .{ .name = "UniKS-UCS2-V", .ordering = .korea1, .base = "UniKS-UCS2-H" },
    .{ .name = "UniKS-UTF16-H", .ordering = .korea1, .base = "UniKS-UCS2-H" },
    .{ .name = "UniKS-UTF16-V", .ordering = .korea1, .base = "UniKS-UTF16-H" },
};

/// The most CMaps a lookup passes through: one, its base and its base's.
pub const depth_max = 3;

/// The place in `predefined` of the CMap named `name`; null for none.
pub fn index_of(name: []const u8) ?u32 {
    for (predefined, 0..) |each, index| {
        if (std.mem.eql(u8, each.name, name)) return @intCast(index);
    }
    return null;
}

comptime {
    @setEvalBranchQuota(1 << 16);
    for (predefined) |each| {
        // Each base is one of them, of the same collection, and no chain of them is
        // longer than a lookup passes through
        var at = each;
        for (1..depth_max) |_| {
            const base = predefined[index_of(at.base orelse break).?];
            assert(base.ordering == each.ordering);
            at = base;
        }
        assert(at.base == null);
    }
}

test "a collection is known by its registry and ordering, Adobe's alone" {
    try std.testing.expectEqual(Ordering.japan1, Ordering.named("Adobe", "Japan1").?);
    try std.testing.expectEqual(Ordering.korea1, Ordering.named("Adobe", "Korea1").?);
    try std.testing.expect(Ordering.named("Adobe", "Identity") == null);
    try std.testing.expect(Ordering.named("Other", "GB1") == null);
    try std.testing.expectEqualStrings("Adobe-CNS1-UCS2", Ordering.cns1.ucs2_name());
    try std.testing.expectEqual(@as(?u32, 0), index_of("GB-EUC-H"));
    try std.testing.expect(index_of("Identity-H") == null);
}
