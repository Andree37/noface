//! Whether a family's module has what a contract asks: every declaration the contract
//! names, each of exactly the contract's type, and no `pub var` anywhere in the module
//! or a type declared inside it, so a family keeps no state a caller could reach around
//! its verbs. Checked at compile time, for every family, on every build (platform.zig).
const std = @import("std");
const assert = std.debug.assert;

/// Fails the build unless module `M` has every declaration of contract `C`, each of
/// exactly the type `C` gives it, and declares no `pub var`.
pub fn conforms(comptime M: type, comptime C: type) void {
    comptime {
        const names = @typeInfo(C).@"struct".decl_names;
        assert(names.len > 0); // A contract asks for something
        for (names) |name| {
            if (!@hasDecl(M, name)) @compileError(@typeName(M) ++ " has no " ++ name);
            const want = @field(C, name);
            const got = @TypeOf(@field(M, name));
            if (got != want) {
                @compileError(@typeName(M) ++ "." ++ name ++ " is a " ++ @typeName(got) ++
                    ", not the contract's " ++ @typeName(want));
            }
        }
        no_vars(M);
    }
}

/// How deep types declared inside a module are looked into for a `pub var`.
const nesting_max = 4;

/// Fails the build if module `M`, or a type declared inside it, declares a `pub var`:
/// a family's state is its own.
fn no_vars(comptime M: type) void {
    comptime no_vars_in(M, @typeName(M), 0);
}

fn no_vars_in(comptime T: type, comptime module: []const u8, comptime depth: u32) void {
    comptime {
        assert(depth <= nesting_max);
        const names = switch (@typeInfo(T)) {
            inline .@"struct", .@"union", .@"enum", .@"opaque" => |info| info.decl_names,
            else => return,
        };
        for (names) |name| {
            const pointer = @typeInfo(@TypeOf(&@field(T, name))).pointer;
            if (!pointer.attrs.@"const") {
                @compileError(@typeName(T) ++ "." ++ name ++ " is a pub var");
            }
            // A type declared inside the module: its own declarations too. Not one it
            // names from elsewhere (std, another module), whose state isn't the family's
            const value = @field(T, name);
            if (@TypeOf(value) != type or depth == nesting_max) continue;
            const inside = std.mem.startsWith(u8, @typeName(value), module ++ ".");
            if (inside) no_vars_in(value, module, depth + 1);
        }
    }
}

const Example = struct {
    pub const look = fn (u32) bool;
    pub const end = fn () void;
};

const Conforming = struct {
    pub fn look(n: u32) bool {
        return n > 0;
    }
    pub fn end() void {}
    pub const extra: u32 = 1; // More than asked is the module's own
};

test "a module with every declaration, of exactly its type, conforms" {
    comptime conforms(Conforming, Example);
    try std.testing.expect(Conforming.look(1));
    try std.testing.expect(!Conforming.look(0));
}
