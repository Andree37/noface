//! Fails when a source file imports across an ownership boundary, or has tests that no list
//! names, so they'd never run. Run with `zig build check`. Who may import whom, and why, is in
//! docs/ARCHITECTURE.md, "Folders".
//! Usage: boundaries <src dir>
const std = @import("std");
const assert = std.debug.assert;
const family_reach = @import("family_reach.zig");

/// A folder, and the folders it may import.
const Rule = struct {
    folder: []const u8,
    allowed: []const []const u8,
};

const rules = fixed_rules ++ family_rules;

/// What a device family's folder may import besides its own files: the contracts it declares
/// its parts by, and what every device has.
const family_parts = .{ "platform", "input", "epd", "sys", "model" };

/// One rule for each device family's folder, alike.
const family_rules = rules: {
    const folders = family_reach.device_family_folders;
    var made: [folders.len]Rule = undefined;
    for (folders, &made) |folder, *rule| {
        rule.* = .{ .folder = folder, .allowed = &(.{folder} ++ family_parts) };
    }
    break :rules made;
};

const fixed_rules = [_]Rule{
    .{ .folder = "base", .allowed = &.{"base"} },
    .{ .folder = "text", .allowed = &.{"text"} },
    .{ .folder = "sys", .allowed = &.{"sys"} },
    .{ .folder = "model", .allowed = &.{"model"} },
    .{ .folder = "gfx", .allowed = &.{ "gfx", "sys" } },
    .{ .folder = "layout", .allowed = &.{ "layout", "model", "gfx" } },
    .{ .folder = "ui", .allowed = &.{ "ui", "model", "layout", "gfx" } },
    .{ .folder = "input", .allowed = &.{ "input", "sys", "model" } },
    .{ .folder = "platform", .allowed = &.{ "platform", "input", "epd", "sys", "model" } },
    .{ .folder = "launcher", .allowed = &.{ "launcher", "sys", "model" } },
    .{ .folder = "epd", .allowed = &.{ "epd", "sys", "model" } },
    .{ .folder = "panels", .allowed = &.{ "panels", "epd", "sys", "model" } },
    .{ .folder = "epub", .allowed = &.{ "epub", "model" } },
    .{ .folder = "web", .allowed = &.{ "web", "epub", "model" } },
    .{ .folder = "pdf", .allowed = &.{ "pdf", "model" } },
    .{ .folder = "render", .allowed = &.{ "render", "pdf", "gfx", "model" } },
    .{ .folder = "library", .allowed = &.{ "library", "sys", "model", "epub", "pdf", "render" } },
    .{ .folder = "testing", .allowed = &.{ "testing", "sys", "model" } },
    .{ .folder = "screens", .allowed = &(.{"screens"} ++ app_parts) },
    .{ .folder = "scenarios", .allowed = &(scenario_parts ++ app_parts) },
    .{ .folder = "testdata", .allowed = &.{"testdata"} },
    .{ .folder = "", .allowed = &app_parts },
};

/// A file of one folder another folder may import, though not the rest of its folder.
const Lent = struct {
    file: []const u8,
    to: []const []const u8,
};

/// The files lent, each to the folders that read through it alone.
const lent = [_]Lent{
    .{ .file = "gfx/picture_header.zig", .to = &.{ "epub", "library" } },
    .{ .file = "gfx/mq.zig", .to = &.{"pdf"} },
    .{ .file = "gfx/work_budget.zig", .to = &.{"pdf"} },
};

/// The most files a lent file reaches, itself among them: far more than one does.
const lent_reach_max = 64;

/// What the scenarios use besides the App's parts: the screens, and what's only for tests.
const scenario_parts = .{ "scenarios", "screens", "testing", "testdata" };

/// What the App's parts at the top of src/, and the screens on them, may use.
const app_parts = .{
    "",
    "sys",
    "model",
    "gfx",
    "layout",
    "ui",
    "input",
    "epd",
    "platform",
    "epub",
    "pdf",
    "render",
    "library",
    "launcher",
    "web",
};

/// The files at the top of src/ that put a program together, or give the tools what they use:
/// they may import anything.
const roots = [_][]const u8{
    "main.zig", "setup.zig", "scenarios.zig", "tests.zig", "core.zig", "layouts.zig",
};

const import_prefix = "@import(\"";
/// The one file that may import uucode, Unicode's tables.
const unicode_file = "text/unicode.zig";
const uucode_import = "@import(\"uucode\")";
/// What every folder may import: building blocks with no folder's knowledge in them.
const shared = [_][]const u8{ "base", "text" };
/// The longest path inside src/ an import may resolve to.
const resolved_size_max = 256;

comptime {
    for (rules) |rule| {
        const lists_itself_first = std.mem.eql(u8, rule.allowed[0], rule.folder);
        assert(lists_itself_first);
        const tests = std.mem.eql(u8, rule.folder, "testing") or
            std.mem.eql(u8, rule.folder, "scenarios");
        if (!tests) {
            for (rule.allowed) |allowed| assert(!std.mem.eql(u8, allowed, "testing"));
        }
    }
}

/// The top-level folder of a path inside src/, or "" for files at the top.
fn folder_of(path: []const u8) []const u8 {
    assert(path.len > 0);
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return "";
    const folder = path[0..slash];
    assert(folder.len < path.len);
    return folder;
}

/// Where an import in `file` points, relative to src/, or null if it leaves src/.
fn resolve(buffer: []u8, file: []const u8, target: []const u8) ?[]const u8 {
    assert(std.mem.endsWith(u8, file, ".zig"));
    assert(std.mem.endsWith(u8, target, ".zig"));
    const folder = std.fs.path.dirname(file) orelse "";
    const parts: []const []const u8 = &.{ "/src", folder, target };
    const joined = std.fs.path.resolvePosix(std.heap.page_allocator, parts) catch return null;
    if (!std.mem.startsWith(u8, joined, "/src/")) return null;
    const relative = joined["/src/".len..];
    assert(!std.mem.startsWith(u8, relative, "/"));
    if (relative.len > buffer.len) return null;
    @memcpy(buffer[0..relative.len], relative);
    return buffer[0..relative.len];
}

/// The files `source`, the file `file` under src/, imports by path, each resolved against src/
/// (`resolve`), good until the next. An import by name, or leaving src/, is passed over.
const Imports = struct {
    file: []const u8,
    source: []const u8,
    at: u32 = 0,
    buffer: [resolved_size_max]u8 = undefined,

    fn init(file: []const u8, source: []const u8) Imports {
        assert(std.mem.endsWith(u8, file, ".zig"));
        assert(source.len <= std.math.maxInt(u32));
        return .{ .file = file, .source = source };
    }

    fn next(imports: *Imports) ?[]const u8 {
        const source = imports.source;
        while (std.mem.indexOfPos(u8, source, imports.at, import_prefix)) |start| {
            const name_start = start + import_prefix.len;
            const end = std.mem.indexOfScalarPos(u8, source, name_start, '"') orelse return null;
            assert(end > imports.at);
            imports.at = @intCast(end);
            const target = source[name_start..end];
            const by_name = !std.mem.endsWith(u8, target, ".zig");
            if (by_name) continue;
            return resolve(&imports.buffer, imports.file, target) orelse continue;
        }
        return null;
    }
};

/// Problems in one file, as "file: imports target" lines. Returns how many.
pub fn check(
    file: []const u8,
    source: []const u8,
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
) !u32 {
    assert(std.mem.endsWith(u8, file, ".zig"));
    var reached = false;
    const found = try check_reach(file, source, out, allocator, &reached);
    assert(out.items.len >= found);
    return found;
}

/// As `check`, saying in `reached` whether `file` reaches a family's own folder, for the
/// lists' exactness (`main`).
fn check_reach(
    file: []const u8,
    source: []const u8,
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    reached: *bool,
) !u32 {
    assert(std.mem.endsWith(u8, file, ".zig"));
    const out_size_before = out.items.len;
    var found: u32 = try check_family(file, source, out, allocator, reached);
    if (!std.mem.startsWith(u8, file, "input/") and try writes_panel(allocator, source)) {
        found += 1;
        const said = "{s}: writes the touch panel's state (only src/input/ may: call its verbs)\n";
        try out.print(allocator, said, .{file});
    }
    const imports_uucode = std.mem.indexOf(u8, source, uucode_import) != null;
    if (imports_uucode and !std.mem.eql(u8, file, unicode_file)) {
        found += 1;
        try out.print(allocator, "{s}: imports uucode (only {s} may)\n", .{ file, unicode_file });
    }
    const from = folder_of(file);
    for (roots) |root| {
        if (std.mem.eql(u8, file, root)) return found;
    }
    const rule = for (rules) |r| {
        if (std.mem.eql(u8, r.folder, from)) break r;
    } else {
        try out.print(allocator, "{s}: src/{s}/ has no boundary rule\n", .{ file, from });
        return found + 1;
    };
    var imports: Imports = .init(file, source);
    while (imports.next()) |resolved| {
        const to = folder_of(resolved);
        const judged_by_file = family_reach.is_family_folder(to) and !std.mem.eql(u8, to, from);
        if (judged_by_file) continue;
        const everyones = for (shared) |folder| {
            if (std.mem.eql(u8, folder, to)) break true;
        } else false;
        const ok = everyones or is_lent(resolved, from) or for (rule.allowed) |allowed| {
            if (std.mem.eql(u8, allowed, to)) break true;
        } else false;
        if (!ok) {
            found += 1;
            const what = if (to.len == 0) "top-level files" else to;
            const format = "{s}: imports {s} ({s} may not use {s})\n";
            try out.print(allocator, format, .{ file, resolved, from, what });
        }
    }
    assert(out.items.len - out_size_before >= found);
    return found;
}

/// Whether `file` is lent to `folder`.
fn is_lent(file: []const u8, folder: []const u8) bool {
    assert(std.mem.endsWith(u8, file, ".zig"));
    for (lent) |l| {
        if (std.mem.eql(u8, l.file, file) and is_one_of(l.to, folder)) return true;
    }
    return false;
}

/// Problems with lent file `l`, as lines in `out`: each file it reaches, by its imports
/// and theirs, outside its own folder and the shared ones. Returns how many.
fn check_lent(
    io: std.Io,
    dir: std.Io.Dir,
    l: Lent,
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
) !u32 {
    const home = folder_of(l.file);
    assert(home.len > 0);
    for (l.to) |folder| assert(!std.mem.eql(u8, folder, home));
    var reached: std.ArrayList([]const u8) = .empty;
    try reached.append(allocator, l.file);
    var found: u32 = 0;
    var next: u32 = 0;
    while (next < reached.items.len) : (next += 1) {
        if (reached.items.len > lent_reach_max) return error.LentReachesTooMuch;
        const file = reached.items[next];
        const source = try dir.readFileAlloc(io, file, allocator, .limited(4 << 20));
        var imports: Imports = .init(file, source);
        while (imports.next()) |resolved| {
            if (is_one_of(reached.items, resolved)) continue;
            const to = folder_of(resolved);
            if (!std.mem.eql(u8, to, home) and !is_one_of(&shared, to)) {
                found += 1;
                const format = "{s}: lent, reaches {s} through {s} ({s} lends only {s}/)\n";
                try out.print(allocator, format, .{ l.file, resolved, file, l.file, home });
                continue;
            }
            try reached.append(allocator, try allocator.dupe(u8, resolved));
        }
    }
    assert(next == reached.items.len);
    return found;
}

/// A file's tokens, read with Zig's own tokenizer, over a copy of its text.
const Tokens = struct {
    text: [:0]const u8,
    all: []const std.zig.Token,

    fn read(allocator: std.mem.Allocator, source: []const u8) !Tokens {
        const text = try allocator.dupeSentinel(u8, source, 0);
        errdefer allocator.free(text);
        assert(text.len == source.len);
        assert(text[text.len] == 0);
        var tokens: std.ArrayList(std.zig.Token) = .empty;
        errdefer tokens.deinit(allocator);
        var tokenizer = std.zig.Tokenizer.init(text);
        for (0..text.len + 1) |_| {
            const token = tokenizer.next();
            if (token.tag == .eof) break;
            try tokens.append(allocator, token);
        }
        assert(tokens.items.len <= text.len);
        return .{ .text = text, .all = try tokens.toOwnedSlice(allocator) };
    }

    fn deinit(t: Tokens, allocator: std.mem.Allocator) void {
        allocator.free(t.all);
        allocator.free(t.text);
    }

    fn at(t: Tokens, i: u32) []const u8 {
        assert(i < t.all.len);
        return token_text(t.text, t.all[i]);
    }
};

/// Whether `source` asks what a family's module has: `@hasDecl` or `@hasField` of `platform`,
/// or of a name given to it or to a part of it.
fn asks_family(allocator: std.mem.Allocator, source: []const u8) !bool {
    const t = try Tokens.read(allocator, source);
    defer t.deinit(allocator);
    assert(t.text.len == source.len);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    try names.append(allocator, "platform");
    const all = t.all;
    for (all, 0..) |token, index| {
        const i: u32 = @intCast(index);
        if (token.tag != .keyword_const or i + 3 >= all.len) continue;
        if (all[i + 1].tag != .identifier or all[i + 2].tag != .equal) continue;
        const value = all[i + 3];
        const named = value.tag == .identifier and is_one_of(names.items, t.at(i + 3));
        const imported = value.tag == .builtin and std.mem.eql(u8, t.at(i + 3), "@import") and
            i + 5 < all.len and std.mem.endsWith(u8, t.at(i + 5), "platform.zig\"");
        if (named or imported) try names.append(allocator, t.at(i + 1));
    }
    for (all, 0..) |token, index| {
        const i: u32 = @intCast(index);
        if (token.tag != .builtin or i + 2 >= all.len) continue;
        const asks = std.mem.eql(u8, t.at(i), "@hasDecl") or std.mem.eql(u8, t.at(i), "@hasField");
        if (!asks or all[i + 1].tag != .l_paren or all[i + 2].tag != .identifier) continue;
        if (is_one_of(names.items, t.at(i + 2))) return true;
    }
    assert(names.items.len >= 1);
    return false;
}

/// Whether `source` writes a field of the touch panel's state (`.panel.<field> =`,
/// `+=` or `-=`): its owner, src/input/, keeps it, and others call its verbs.
fn writes_panel(allocator: std.mem.Allocator, source: []const u8) !bool {
    const t = try Tokens.read(allocator, source);
    defer t.deinit(allocator);
    assert(t.text.len == source.len);
    const all = t.all;
    assert(all.len <= source.len);
    for (all, 0..) |token, index| {
        const i: u32 = @intCast(index);
        if (token.tag != .identifier or i == 0 or i + 3 >= all.len) continue;
        if (!std.mem.eql(u8, t.at(i), "panel")) continue;
        if (all[i - 1].tag != .period or all[i + 1].tag != .period) continue;
        if (all[i + 2].tag != .identifier) continue;
        switch (all[i + 3].tag) {
            .equal, .plus_equal, .minus_equal => return true,
            else => {},
        }
    }
    return false;
}

fn token_text(text: []const u8, token: std.zig.Token) []const u8 {
    assert(token.loc.start <= token.loc.end);
    assert(token.loc.end <= text.len);
    return text[token.loc.start..token.loc.end];
}

fn is_one_of(names: []const []const u8, name: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

/// The per-file rules, before the folders': who may reach a family's own folder, who
/// may name a family, and that none but platform.zig asks what a family's module has.
fn check_family(
    file: []const u8,
    source: []const u8,
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    reached: *bool,
) !u32 {
    assert(std.mem.endsWith(u8, file, ".zig"));
    var found: u32 = 0;
    const selector = std.mem.eql(u8, file, "platform.zig");
    if (!selector and try asks_family(allocator, source)) {
        found += 1;
        const format = "{s}: asks what a family's module has (only platform.zig may)\n";
        try out.print(allocator, format, .{file});
    }
    const from = folder_of(file);
    var imports: Imports = .init(file, source);
    while (imports.next()) |resolved| {
        const to = folder_of(resolved);
        if (family_reach.is_family_folder(to) and !std.mem.eql(u8, to, from)) {
            reached.* = true;
            if (!family_reach.may_reach_family(file)) {
                found += 1;
                const format = "{s}: imports {s} (not on tools/check/family_reach.zig's lists)\n";
                try out.print(allocator, format, .{ file, resolved });
            }
        }
        if (family_reach.fake_family(resolved)) |family| {
            if (!family_reach.may_reach_fake(file, family)) {
                found += 1;
                const said = "{s}: imports {s} (a family's fake is reached only by " ++
                    "scenarios/family.zig and its own scenarios)\n";
                try out.print(allocator, said, .{ file, resolved });
            }
        }
        const names_family = std.mem.eql(u8, resolved, family_reach.families_file);
        if (names_family and !family_reach.lists(&family_reach.families_importers, file)) {
            found += 1;
            const said = "{s}: names a family (only platform.zig and scenarios/family.zig may)\n";
            try out.print(allocator, said, .{file});
        }
    }
    assert(out.items.len >= found);
    return found;
}

/// Whether a file has tests of its own.
fn has_tests(source: []const u8) bool {
    return std.mem.startsWith(u8, source, "test ") or
        std.mem.indexOf(u8, source, "\ntest \"") != null or
        std.mem.indexOf(u8, source, "\ntest {") != null;
}

/// The files a device family's own tests run by, read from src/.
const FamilyLists = struct {
    /// Its code's tests.zig.
    code: []const u8,
    /// Its fake device's (testing/<family>/tests.zig).
    fake: []const u8,
    /// Its family.zig, which picks its panel driver, whose tests run with the family's.
    declaration: []const u8,
};

/// The folders, inside src/, under which each family has a folder of its own: its code's, at
/// the top, and its fake device's.
const family_parents = [_][]const u8{ "", "testing/" };

/// Whether `file`'s tests run: listed in src/tests.zig, or in the tests.zig of its family's
/// folder; or, for a panel driver, picked by a family (`device_family_folders`, in order).
fn tests_run(tests_source: []const u8, family_lists: []const FamilyLists, file: []const u8) bool {
    assert(family_lists.len == family_reach.device_family_folders.len);
    assert(std.mem.endsWith(u8, file, ".zig"));
    if (std.mem.eql(u8, file, "tests.zig")) return true;
    if (listed(tests_source, file)) return true;
    for (family_reach.device_family_folders, family_lists) |family, lists| {
        for (family_parents) |parent| {
            const name = family_file_name(file, parent, family) orelse continue;
            const list = if (parent.len == 0) lists.code else lists.fake;
            return std.mem.eql(u8, name, "tests.zig") or listed(list, name);
        }
    }
    if (!std.mem.eql(u8, folder_of(file), "panels")) return false;
    for (family_lists) |lists| {
        if (picks(lists.declaration, file)) return true;
    }
    return false;
}

/// `file`'s name inside `family`'s folder under `parent`, or null if it's not in it.
fn family_file_name(file: []const u8, parent: []const u8, family: []const u8) ?[]const u8 {
    assert(family.len > 0);
    if (!std.mem.startsWith(u8, file, parent)) return null;
    const rest = file[parent.len..];
    if (!std.mem.startsWith(u8, rest, family)) return null;
    if (rest.len <= family.len or rest[family.len] != '/') return null;
    const name = rest[family.len + 1 ..];
    assert(name.len < file.len);
    return name;
}

/// Whether a family's declaration, in src/<family>/, imports `file` (inside src/).
fn picks(declaration: []const u8, file: []const u8) bool {
    assert(file.len > 0);
    assert(std.mem.endsWith(u8, file, ".zig"));
    var at: u32 = 0;
    while (std.mem.indexOfPos(u8, declaration, at, file)) |index| {
        at = @intCast(index + 1);
        const end = index + file.len;
        const up = "\"../";
        const from_family = index >= up.len and
            std.mem.eql(u8, declaration[index - up.len .. index], up);
        const quote_after = end < declaration.len and declaration[end] == '"';
        if (from_family and quote_after) return true;
    }
    return false;
}

/// Whether src/tests.zig lists `file`, so its tests run with `zig build test`.
fn listed(tests_source: []const u8, file: []const u8) bool {
    assert(file.len > 0);
    assert(std.mem.endsWith(u8, file, ".zig"));
    var at: u32 = 0;
    while (std.mem.indexOfPos(u8, tests_source, at, file)) |index| {
        at = @intCast(index + 1);
        const end = index + file.len;
        const quote_before = index > 0 and tests_source[index - 1] == '"';
        const quote_after = end < tests_source.len and tests_source[end] == '"';
        if (quote_before and quote_after) return true;
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 2) return error.Usage;
    const io = init.io;
    var dir = try std.Io.Dir.cwd().openDir(io, args[1], .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    var out: std.ArrayList(u8) = .empty;
    var problems: u32 = 0;
    const tests_source = try dir.readFileAlloc(io, "tests.zig", allocator, .limited(1 << 20));
    var family_lists: [family_reach.device_family_folders.len]FamilyLists = undefined;
    for (family_reach.device_family_folders, &family_lists) |family, *lists| {
        lists.* = .{
            .code = try read_family_file(io, dir, allocator, "{s}/tests.zig", family),
            .fake = try read_family_file(io, dir, allocator, "testing/{s}/tests.zig", family),
            .declaration = try read_family_file(io, dir, allocator, "{s}/family.zig", family),
        };
    }
    var unlisted: u32 = 0;
    var reaching: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const source = try dir.readFileAlloc(io, entry.path, allocator, .limited(4 << 20));
        var reached = false;
        problems += try check_reach(entry.path, source, &out, allocator, &reached);
        if (reached) try reaching.append(allocator, try allocator.dupe(u8, entry.path));
        if (has_tests(source) and !tests_run(tests_source, &family_lists, entry.path)) {
            unlisted += 1;
            const format = "{s}: has tests, but src/tests.zig doesn't list it, so they never run\n";
            try out.print(allocator, format, .{entry.path});
        }
    }
    problems += try stale(reaching.items, &out, allocator);
    for (lent) |l| problems += try check_lent(io, dir, l, &out, allocator);
    if (problems + unlisted > 0) {
        std.debug.print("{s}{d} imports cross a boundary, {d} files of tests left out\n", .{
            out.items,
            problems,
            unlisted,
        });
        std.process.exit(1);
    }
    assert(out.items.len == 0);
    std.debug.print("boundaries ok, every test listed\n", .{});
}

/// A family's file, its path `format` with the family's folder name put in.
fn read_family_file(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    comptime format: []const u8,
    family: []const u8,
) ![]const u8 {
    assert(family.len > 0);
    const path = try std.fmt.allocPrint(allocator, format, .{family});
    assert(std.mem.endsWith(u8, path, ".zig"));
    return dir.readFileAlloc(io, path, allocator, .limited(1 << 20));
}

/// Listed files that no longer reach a family's folder: each a problem, so the list stays
/// exact.
fn stale(
    reaching: []const []const u8,
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
) !u32 {
    const out_size_before = out.items.len;
    assert(family_reach.family_importers.len > 0);
    var found: u32 = 0;
    for (family_reach.family_importers) |listed_file| {
        if (family_reach.lists(reaching, listed_file)) continue;
        found += 1;
        const format = "{s}: listed in tools/check/family_reach.zig, but reaches no family\n";
        try out.print(allocator, format, .{listed_file});
    }
    assert(out.items.len - out_size_before >= found);
    return found;
}

fn expect_problems(expected: u32, file: []const u8, source: []const u8) !void {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try std.testing.expectEqual(expected, try check(file, source, &out, allocator));
}

test "imports are judged by folder, one without a rule letting nothing through" {
    try expect_problems(0, "model/a.zig", "const b = @import(\"b.zig\");");
    try expect_problems(1, "model/a.zig", "const k = @import(\"../kindle/kfx.zig\");");
    try expect_problems(1, "net/a.zig", "const b = @import(\"b.zig\");");
    try expect_problems(0, "scenarios/a.zig", "const t = @import(\"../testing/fake.zig\");");
    try expect_problems(1, "ui/a.zig", "const p = @import(\"../sys/os.zig\");");
    try expect_problems(0, "ui/a.zig", "const std = @import(\"std\");");
}

test "a family's folder is reached by the listed files alone" {
    try expect_problems(1, "screens/a.zig", "const k = @import(\"../kindle/kfx.zig\");");
    try expect_problems(0, "platform.zig", "const k = @import(\"kindle/family.zig\");");
    try expect_problems(1, "core.zig", "const k = @import(\"kindle/kfx.zig\");");
    try expect_problems(1, "scenarios.zig", "const k = @import(\"kindle/kfx.zig\");");
}

test "what runs noface is given the device's parts, and asks no family for them" {
    try expect_problems(1, "launcher/a.zig", "const p = @import(\"../platform.zig\");");
    try expect_problems(0, "launcher/a.zig", "const h = @import(\"../sys/heartbeat.zig\");");
}

test "a family is named, and asked what it has, by platform.zig alone, whatever name it's by" {
    try expect_problems(1, "screens/a.zig", "const f = @import(\"../model/families.zig\");");
    try expect_problems(1, "screens/a.zig", "const b = @hasDecl(platform.books, \"x\");");
    try expect_problems(1, "screens/a.zig", "const r = platform.reading_place;\n" ++
        "const b = @hasDecl(r, \"send\");");
    try expect_problems(1, "screens/a.zig", "const p = @import(\"../platform.zig\");\n" ++
        "const b = @hasDecl(\n    p.books,\n    \"x\",\n);");
    try expect_problems(0, "screens/a.zig", "const b = @hasDecl(S, \"takes\");");
}

test "the touch panel's state is written by its owner alone" {
    try expect_problems(1, "screens/a.zig", "fn f() void { a.input.panel.last_tick = 0; }");
    try expect_problems(0, "screens/a.zig", "fn f() void { a.input.panel.end_drag(); }");
    try expect_problems(0, "input/a.zig", "fn f() void { a.input.panel.last_tick = 0; }");
}

test "a family's fake is its own scenarios' alone, never the shared ones'" {
    try expect_problems(2, "kindle/a.zig", "const f = @import(\"../testing/kindle/fake.zig\");");
    try expect_problems(2, "screens/a.zig", "const f = @import(\"../testing/kindle/fake.zig\");");
    const kfx_book = "const b = @import(\"../testing/kindle/kfx_book.zig\");";
    try expect_problems(1, "scenarios/harness.zig", kfx_book);
    try expect_problems(0, "scenarios/family.zig", kfx_book);
    try expect_problems(0, "scenarios/kindle/a.zig", "const b = @import(" ++
        "\"../../testing/kindle/kfx_book.zig\");");
}

test "the App's parts are below the screens, and the roots above them" {
    try expect_problems(0, "screens/a.zig", "const a = @import(\"../app.zig\");");
    try expect_problems(1, "app.zig", "const r = @import(\"screens/reader.zig\");");
    try expect_problems(2, "display.zig", "const f = @import(\"testing/kindle/fake.zig\");");
    try expect_problems(0, "setup.zig", "const b = @import(\"screens/books.zig\");");
    try expect_problems(1, "tests.zig", "const f = @import(\"testing/kindle/fake.zig\");");
}

test "every folder reaches Unicode through text/, and only text/unicode.zig uucode" {
    try expect_problems(0, "gfx/a.zig", "const u = @import(\"../text/unicode.zig\");");
    try expect_problems(1, "text/a.zig", "const m = @import(\"../model/book.zig\");");
    try expect_problems(0, "text/unicode.zig", "const u = @import(\"uucode\");");
    try expect_problems(1, "model/a.zig", "const u = @import(\"uucode\");");
    try expect_problems(1, "core.zig", "const u = @import(\"uucode\");");
}

test "a file with tests must be listed" {
    try std.testing.expect(has_tests("const x = 1;\ntest \"a\" {}"));
    try std.testing.expect(!has_tests("// a test of nothing\nconst t = 1;"));
    const list = "    _ = @import(\"model/book.zig\");\n";
    try std.testing.expect(listed(list, "model/book.zig"));
    try std.testing.expect(!listed(list, "book.zig"));
    try std.testing.expect(!listed(list, "model/catalog.zig"));
}

test "a family's file is listed by its folder's own list, a panel driver by a family's pick" {
    const list = "    _ = @import(\"model/book.zig\");\n";
    var family_lists: [family_reach.device_family_folders.len]FamilyLists = undefined;
    for (&family_lists) |*l| l.* = .{
        .code = "    _ = @import(\"events.zig\");\n",
        .fake = "    _ = @import(\"fake.zig\");\n",
        .declaration = "const panel = @import(\"../panels/hwtcon.zig\");\n",
    };
    try std.testing.expect(tests_run(list, &family_lists, "kindle/events.zig"));
    try std.testing.expect(tests_run(list, &family_lists, "kindle/tests.zig"));
    try std.testing.expect(!tests_run(list, &family_lists, "kindle/lipc.zig"));
    try std.testing.expect(!tests_run(list, &family_lists, "screens/events.zig"));
    try std.testing.expect(tests_run(list, &family_lists, "testing/kindle/fake.zig"));
    try std.testing.expect(!tests_run(list, &family_lists, "testing/kindle/events.zig"));
    try std.testing.expect(!tests_run(list, &family_lists, "testing/fake.zig"));
    try std.testing.expect(tests_run(list, &family_lists, "panels/hwtcon.zig"));
    try std.testing.expect(!tests_run(list, &family_lists, "panels/other.zig"));
}
