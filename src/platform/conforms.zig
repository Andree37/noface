//! Whether a family's module has what a contract asks: every declaration the contract
//! names, each of exactly the contract's type, and no `pub var` anywhere in the module,
//! so a family keeps no state a caller could reach around its verbs. Checked at compile
//! time, for every family, on every build (src/platform.zig).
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

/// Fails the build if module `M` declares a `pub var`: a family's state is its own.
fn no_vars(comptime M: type) void {
    comptime {
        for (@typeInfo(M).@"struct".decl_names) |name| {
            const pointer = @typeInfo(@TypeOf(&@field(M, name))).pointer;
            if (!pointer.attrs.@"const") {
                @compileError(@typeName(M) ++ "." ++ name ++ " is a pub var");
            }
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
