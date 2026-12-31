const std = @import("std");
const models = @import("src/model/models.zig");
const families = @import("src/model/families.zig");
const processor = @import("src/model/processor.zig");
const family_reach = @import("tools/check/family_reach.zig");
const own_paths = @import("src/sys/paths.zig");
const kindle_paths = @import("src/kindle/paths.zig");
const version_said = @import("build.zig.zon").version;
const assert = std.debug.assert;

/// The development tools in tools/ for every device, each built from tools/<name>.zig;
/// a family's own are in its `family_builds` row.
const tool_names = [_][]const u8{
    "panelshot",
    "touchsim",
    "e2e",
    "fbcap",
    "fbrec",
};

/// The tools in tools/ that run on this computer, each built from tools/<name>.zig.
const host_tool_names = [_][]const u8{
    "build_dictionary",
    "pgm2png",
    "package",
    "zip_table",
    "strip",
    "cjk_tables",
    "line_break_table",
    "web_article",
    "tour",
};

comptime {
    const installed_names = tool_names ++ host_tool_names;
    for (installed_names, 0..) |name, index| {
        for (installed_names[index + 1 ..]) |other| assert(!std.mem.eql(u8, name, other));
    }
}

/// What goes on the device, as `zig build` makes it.
const App = struct {
    noface: Noface,
    launcher: *std.Build.Step.Compile,
    /// The family's own helper program, if it has one (`Build.helper`).
    helper: ?*std.Build.Step.Compile,
};

/// What a device family's build needs.
const Build = struct {
    /// The device's system: the app and its launcher are static programs for it. Its processor
    /// is each model's (src/model/processor.zig).
    app: std.Target.Query,
    /// The helper it runs beside the app.
    helper: ?Helper,
    /// Its own development tools in tools/, for the device, besides every device's
    /// (`tool_names`), each built from tools/<name>.zig.
    tools: []const []const u8,
    /// The zip's folder holding the app: its storage's `app_dir` on the device's drive, whose
    /// last part src/platform.zig checks.
    package_root: []const u8,
    /// The files its package carries besides the programs (docs/DEVELOPING.md, "Packaging").
    package: []const Packed,
    /// Whether a release carries its models at all.
    ships: bool,
};

/// A helper program in C, linked against the device's own C library and not static, so it can
/// load the device's libraries as it runs.
const Helper = struct { name: []const u8, source: []const u8, target: std.Target.Query };

/// A file a package carries: its mode, its path in the zip, laid out as the device's
/// drive (`on_drive`), and its source in the repo.
const Packed = struct { mode: []const u8, zip_path: []const u8, source: []const u8 };

/// Where `path`, a place on a device whose drive, the folder a computer sees over USB, is
/// `drive`, sits in a zip laid out as that drive.
fn on_drive(comptime drive: []const u8, comptime path: []const u8) []const u8 {
    comptime assert(std.fs.path.isAbsolutePosix(drive));
    comptime assert(std.mem.startsWith(u8, path, drive ++ "/"));
    return path[drive.len + 1 ..];
}

const executable_mode = "755";
const plain_mode = "644";
/// The CJK face PDF text is drawn in where its fonts are left out (render/stand_in.zig).
const cjk_face_source = "src/render/stand_in/cjk/" ++ own_paths.app.cjk_face;
/// The face a PDF's fonts of dingbats are drawn in where they're left out.
const symbols_face_source = "src/render/stand_in/symbols/" ++ own_paths.app.symbols_face;

/// The shell file that opens noface on a Kindle, from its library and from KPM alike.
const kindle_starter = "device/kindle/noface.sh";

/// Every family's build, one row each: a new family fails here until it has one.
const family_builds = std.EnumArray(families.Family, Build).init(.{
    .kindle = .{
        .app = .{
            .cpu_arch = .arm,
            .os_tag = .linux,
            .abi = .musleabihf,
        },
        .helper = .{
            .name = "jxr2pgm",
            .source = "device/kindle/jxr/jxr2pgm.c",
            .target = .{
                .cpu_arch = .arm,
                .os_tag = .linux,
                .abi = .gnueabihf,
                .glibc_version = .{ .major = 2, .minor = 35, .patch = 0 },
            },
        },
        .tools = &.{"xtap"},
        .package_root = on_drive(kindle_paths.drive, kindle_paths.app_dir),
        .package = &.{
            .{
                .mode = plain_mode,
                .zip_path = on_drive(kindle_paths.drive, kindle_paths.autostart_conf),
                .source = "device/kindle/noface-autostart.conf",
            },
            .{
                .mode = executable_mode,
                .zip_path = on_drive(kindle_paths.drive, kindle_paths.starter),
                .source = kindle_starter,
            },
            .{
                .mode = executable_mode,
                .zip_path = on_drive(kindle_paths.drive, kindle_paths.kpm_shipped),
                .source = kindle_starter,
            },
            .{
                .mode = executable_mode,
                .zip_path = std.fs.path.basename(kindle_paths.library_item),
                .source = kindle_starter,
            },
        },
        .ships = true,
    },
    .pretend = .{
        .app = .{
            .cpu_arch = .arm,
            .os_tag = .linux,
            .abi = .musleabihf,
        },
        .helper = null,
        .tools = &.{},
        .package_root = "noface",
        .package = &.{},
        .ships = false,
    },
});

comptime {
    const folders_with_a_boundary_rule = family_reach.device_family_folders;
    const tags = std.meta.fieldNames(families.Family);
    assert(folders_with_a_boundary_rule.len == tags.len);
    for (folders_with_a_boundary_rule, tags) |folder, tag| assert(std.mem.eql(u8, folder, tag));
}

/// The build of `model`'s family, its programs compiled for the model's processor.
fn family_build(model: Layout) Build {
    var row = family_builds.get(families.family(model));
    assert(row.app.os_tag == .linux);
    assert(row.ships or row.package.len == 0);
    assert(row.app.cpu_model == .determined_by_arch_os);
    const cpu_model: std.Target.Query.CpuModel = .{ .explicit = processor.cpu(model) };
    row.app.cpu_model = cpu_model;
    if (row.helper) |*helper| {
        assert(helper.target.cpu_model == .determined_by_arch_os);
        helper.target.cpu_model = cpu_model;
    }
    return row;
}

/// The app, built once with its symbols and lines, and stripped of them for the device: the
/// same code at the same addresses, so a crash's are read in `symbols`.
const Noface = struct { app: std.Build.LazyPath, symbols: std.Build.LazyPath };

pub fn build(b: *std.Build) void {
    const chosen = b.option(
        Layout,
        "layout",
        "The device to lay the interface out for, and run on (device.Model)",
    ) orelse default_layout;
    layout_model = @tagName(chosen);
    const target = b.resolveTargetQuery(family_build(chosen).app);
    assert(takes_our_system_calls(target));
    const fast = b.option(
        bool,
        "fast",
        "Build the app without Zig's runtime safety checks",
    ) orelse false;
    const host = HostTools.init(b);
    build_app(b, &host, target, fast);
    const check = build_checks(b);
    const tools = build_tools(b, target);
    tools.dependOn(build_bench(b, target, pdf_bench));
    tools.dependOn(build_bench(b, target, picture_bench));
    tools.dependOn(build_bench(b, target, walk_bench));
    const conformance = build_conformance(b);
    const host_tools = build_host_tools(b, &host);
    build_package(b, &host);
    const scenarios = build_scenarios(b, target);
    const tests = build_tests(b, &host);
    tests.dependOn(build_fuzz(b));
    build_clean(b);
    const layouts = build_layouts(b);
    const gates = .{
        b.getInstallStep(), check, tools,   host_tools,
        scenarios,          tests, layouts, conformance,
    };
    build_gates(b, &gates);
}

/// Whether the app's own system calls are written for `target`.
fn takes_our_system_calls(target: std.Build.ResolvedTarget) bool {
    const built_for = target.result;
    return built_for.os.tag == .linux and built_for.cpu.arch == .arm and
        built_for.ptrBitWidth() == 32;
}

const default_layout: Layout = .paperwhite_12;
/// The model the interface is laid out for (src/model/device.zig `target`), set once from
/// `-Dlayout` as the build starts.
var layout_model: []const u8 = @tagName(default_layout);

/// Every model noface knows.
const Layout = models.Model;
const all_layouts = std.meta.fieldNames(Layout);

comptime {
    for (models.shipped, 0..) |model, index| {
        for (models.shipped[index + 1 ..]) |other| assert(model != other);
        assert(family_build(model).ships);
    }
}

/// The fields of Unicode's tables noface asks of uucode, which src/text/unicode.zig alone
/// imports: only these are built in.
const unicode_fields = [_][]const u8{
    "general_category",
    "bidi_class",
    "case_folding_simple",
    "simple_lowercase_mapping",
    "simple_uppercase_mapping",
    "is_default_ignorable",
    "decomposition_type",
    "decomposition_mapping",
    "script",
    "east_asian_width",
    "is_extended_pictographic",
};

/// Gives `module`, rooted in src/, what src/ imports by name: `layout`, which `model` it's laid
/// out for and the folder its zip holds it in, and uucode, built for the module's target.
fn src_imports(b: *std.Build, module: *std.Build.Module, model: []const u8) void {
    assert(model.len > 0);
    const uucode = b.dependency("uucode", .{
        .target = module.resolved_target.?,
        .optimize = module.optimize orelse .debug,
        .fields = @as([]const []const u8, &unicode_fields),
    });
    module.addImport("uucode", uucode.module("uucode"));
    const options = b.addOptions();
    options.addOption([]const u8, "model", model);
    const layout = std.meta.stringToEnum(Layout, model).?;
    options.addOption([]const u8, "package_root", family_build(layout).package_root);
    module.addOptions("layout", options);
    assert(module.import_table.get("layout") != null);
    assert(module.import_table.get("uucode") != null);
}

/// `zig build layouts`: the whole interface and its launcher built for every other model, with
/// the unit tests and the scenarios run on each; and `zig build layout-<model>`, for one.
fn build_layouts(b: *std.Build) *std.Build.Step {
    assert(all_layouts.len > 1);
    const layouts_step = b.step("layouts", "Lay out and test for every other model's screen");
    for (all_layouts) |model| {
        const built_by_the_install_step = std.mem.eql(u8, model, layout_model);
        if (built_by_the_install_step) continue;
        const layout = std.meta.stringToEnum(Layout, model).?;
        const one_name = b.fmt("layout-{s}", .{model});
        const one = b.step(one_name, b.fmt("Lay out and test for {s}", .{model}));
        const target = b.resolveTargetQuery(family_build(layout).app);
        assert(takes_our_system_calls(target));
        const module = b.createModule(.{
            .root_source_file = b.path("src/layouts.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .strip = true,
            .link_libc = true,
        });
        src_imports(b, module, model);
        const laid_out = b.addExecutable(.{
            .name = b.fmt("noface-{s}", .{model}),
            .root_module = module,
        });
        one.dependOn(&laid_out.step);
        one.dependOn(&launcher_for(b, layout).step);
        one.dependOn(&b.addRunArtifact(unit_tests(b, b.graph.host, model)).step);
        const name = b.fmt("noface-scenarios-{s}", .{model});
        if (host_scenarios(b, name, model)) |run| one.dependOn(&run.step);
        assert(one.dependencies.items.len >= 3);
        assert(one.dependencies.items.len <= 4);
        layouts_step.dependOn(one);
    }
    assert(layouts_step.dependencies.items.len == all_layouts.len - 1);
    return layouts_step;
}

/// `zig build gates`: every check a change passes before it's committed, as one step whose
/// exit status alone says whether all passed.
fn build_gates(b: *std.Build, gates: []const *std.Build.Step) void {
    assert(gates.len > 0);
    const gates_step = b.step("gates", "Build everything and run every check and test");
    for (gates) |gate| gates_step.dependOn(gate);
    assert(gates_step.dependencies.items.len == gates.len);
}

/// `zig build clean`: empties the build cache, wherever Zig itself says that is.
fn build_clean(b: *std.Build) void {
    const remove = b.addSystemCommand(&.{ "rm", "-rf" });
    remove.addDirectoryArg(.cache_root);
    remove.has_side_effects = true;
    const clean_step = b.step("clean", "Empty the build cache, which grows with every change");
    clean_step.dependOn(&remove.step);
    assert(clean_step.dependencies.items.len == 1);
    assert(remove.argv.items.len == 3);
}

/// The app, its launcher, and the picture helper it runs.
fn build_app(
    b: *std.Build,
    host: *const HostTools,
    target: std.Build.ResolvedTarget,
    fast: bool,
) void {
    assert(takes_our_system_calls(target));
    assert(target.result.isMuslLibC());
    const model = std.meta.stringToEnum(Layout, layout_model).?;
    const app = App{
        .noface = noface_for(b, host, target, layout_model, fast),
        .launcher = launcher_for(b, model),
        .helper = helper_for(b, family_build(model)),
    };
    b.getInstallStep().dependOn(&b.addInstallBinFile(app.noface.app, "noface").step);
    const symbols = b.addInstallBinFile(app.noface.symbols, "noface-symbols");
    b.getInstallStep().dependOn(&symbols.step);
    b.installArtifact(app.launcher);
    if (app.helper) |helper| b.installArtifact(helper);
}

/// The app laid out for `model`'s screen, `fast` leaving out Zig's runtime safety checks, with
/// the build ID and frame pointers a crash is read by (sys/crash.zig).
fn noface_for(
    b: *std.Build,
    host: *const HostTools,
    target: std.Build.ResolvedTarget,
    model: []const u8,
    fast: bool,
) Noface {
    assert(model.len > 0);
    const noface = b.addExecutable(.{
        .name = "noface",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = if (fast) .ReleaseFast else .ReleaseSafe,
            .strip = false,
            .link_libc = true,
            .omit_frame_pointer = false,
        }),
    });
    src_imports(b, noface.root_module, model);
    noface.build_id = .fast;
    const strip = b.addRunArtifact(host.tool("strip"));
    strip.addFileArg(noface.getEmittedBin());
    const stripped = strip.addOutputFileArg("noface");
    assert(strip.argv.items.len == 3);
    return .{ .app = stripped, .symbols = noface.getEmittedBin() };
}

/// The launcher, for `model`, built for its family's oldest processor: on whichever of the
/// family's devices a zip is copied onto, it runs, and says the app can't.
fn launcher_for(b: *std.Build, model: Layout) *std.Build.Step.Compile {
    const family = families.family(model);
    var members: [all_layouts.len]Layout = undefined;
    var count: u32 = 0;
    for (std.enums.values(Layout)) |member| {
        if (families.family(member) != family) continue;
        members[count] = member;
        count += 1;
    }
    assert(count > 0);
    var query = family_builds.get(family).app;
    assert(query.cpu_model == .determined_by_arch_os);
    query.cpu_model = .{ .explicit = processor.oldest(members[0..count]) };
    const target = b.resolveTargetQuery(query);
    assert(target.result.cpu.arch == .arm);
    const launcher = b.addExecutable(.{
        .name = "noface-launch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/launch.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .strip = true,
        }),
    });
    src_imports(b, launcher.root_module, @tagName(model));
    const needs_only_linux = !(launcher.root_module.link_libc orelse false);
    assert(needs_only_linux);
    return launcher;
}

/// The family's helper program, the same for every model of it; null for a family
/// with none.
fn helper_for(b: *std.Build, family: Build) ?*std.Build.Step.Compile {
    const helper = family.helper orelse return null;
    const compiled = b.addExecutable(.{
        .name = helper.name,
        .root_module = b.createModule(.{
            .target = b.resolveTargetQuery(helper.target),
            .optimize = .ReleaseFast,
            .strip = true,
            .link_libc = true,
        }),
    });
    compiled.root_module.addCSourceFile(.{
        .file = b.path(helper.source),
        .flags = &.{"-O2"},
    });
    assert(compiled.root_module.resolved_target.?.result.os.tag == .linux);
    return compiled;
}

/// `zig build host-tools`: the tools that run on this computer, in zig-out/bin.
fn build_host_tools(b: *std.Build, host: *const HostTools) *std.Build.Step {
    assert(host_tool_names.len > 0);
    const host_tools_step = b.step("host-tools", "Build the tools that run on this computer");
    for (host.tools) |tool| host_tools_step.dependOn(&b.addInstallArtifact(tool, .{}).step);
    assert(host_tools_step.dependencies.items.len == host_tool_names.len);
    return host_tools_step;
}

/// The tools that run on this computer, each compiled once, whatever asks for it, with src/ to
/// hand as `core`.
const HostTools = struct {
    tools: [host_tool_names.len]*std.Build.Step.Compile,

    fn init(b: *std.Build) HostTools {
        const core = b.createModule(.{
            .root_source_file = b.path("src/core.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        });
        src_imports(b, core, layout_model);
        var host: HostTools = undefined;
        for (&host.tools, host_tool_names) |*made, name| {
            made.* = b.addExecutable(.{
                .name = name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})),
                    .target = b.graph.host,
                    .optimize = .ReleaseSafe,
                    .imports = &.{.{ .name = "core", .module = core }},
                }),
            });
        }
        host.tool("zip_table").root_module.addAnonymousImport("devices_md", .{
            .root_source_file = b.path("docs/DEVICES.md"),
        });
        host.tool("tour").root_module.addAnonymousImport("caption_face", .{
            .root_source_file = b.path("src/render/stand_in/StandInSans-Bold.ttf"),
        });
        return host;
    }

    /// The tool `name` names: one of `host_tool_names`, or the build stops.
    fn tool(host: *const HostTools, comptime name: []const u8) *std.Build.Step.Compile {
        inline for (host_tool_names, 0..) |known, index| {
            if (comptime std.mem.eql(u8, known, name)) return host.tools[index];
        }
        @compileError("no host tool is named " ++ name);
    }
};

/// `zig build package`: a zip and the app's symbols for each shipped model, and the table of
/// the zips, in zig-out. A release's tag, as `-Dversion`, must say build.zig.zon's version.
fn build_package(b: *std.Build, host: *const HostTools) void {
    const version_help = "The version a package is for: build.zig.zon's, checked";
    const version = b.option([]const u8, "version", version_help) orelse version_said;
    assert(version.len > 0);
    if (!std.mem.eql(u8, version, version_said)) {
        const said = "-Dversion={s}, but build.zig.zon says {s}: raise it there first\n";
        std.debug.print(said, .{ version, version_said });
        std.process.exit(1);
    }
    const package_step = b.step(
        "package",
        "Pack the app as zig-out/noface-<version>-<model>.zip for each shipped model",
    );
    const table = b.addRunArtifact(host.tool("zip_table"));
    const table_file = table.addOutputFileArg("ZIPS.md");
    table.addArg(version);
    for (models.shipped) |layout| {
        const model = @tagName(layout);
        const family = family_build(layout);
        assert(family.ships);
        const target = b.resolveTargetQuery(family.app);
        const laid_out: App = .{
            .noface = noface_for(b, host, target, model, false),
            .launcher = launcher_for(b, layout),
            .helper = helper_for(b, family),
        };
        const zip_name = b.fmt("noface-{s}-{s}.zip", .{ version, model });
        const version_for = b.fmt("{s} for {s}", .{ version, model });
        const zip = pack_for(b, host, laid_out, family, zip_name, version_for);
        package_step.dependOn(&b.addInstallFile(zip, zip_name).step);
        const symbols_name = b.fmt("noface-{s}-{s}-symbols", .{ version, model });
        package_step.dependOn(&b.addInstallFile(laid_out.noface.symbols, symbols_name).step);
    }
    package_step.dependOn(&b.addInstallFile(table_file, "ZIPS.md").step);
    assert(package_step.dependencies.items.len == 2 * models.shipped.len + 1);
}

/// `app` packed as `zip_name`, its VERSION file saying `version`.
fn pack_for(
    b: *std.Build,
    host: *const HostTools,
    app: App,
    family: Build,
    zip_name: []const u8,
    version: []const u8,
) std.Build.LazyPath {
    assert(std.mem.endsWith(u8, zip_name, ".zip"));
    const pack = b.addRunArtifact(host.tool("package"));
    const zip = pack.addOutputFileArg(zip_name);
    pack.addArg(version);
    const root = family.package_root;
    pack.addArg(root);
    const launcher = app.launcher.getEmittedBin();
    pack_file(pack, executable_mode, in_app(b, root, "noface"), app.noface.app);
    pack_file(pack, executable_mode, in_app(b, root, "noface-launch"), launcher);
    if (app.helper) |helper| {
        pack_file(pack, executable_mode, in_app(b, root, helper.name), helper.getEmittedBin());
    }
    const cjk_face = in_app(b, root, own_paths.app.cjk_face);
    pack_file(pack, plain_mode, cjk_face, b.path(cjk_face_source));
    const symbols_face = in_app(b, root, own_paths.app.symbols_face);
    pack_file(pack, plain_mode, symbols_face, b.path(symbols_face_source));
    pack_file(pack, plain_mode, in_app(b, root, "LICENSE.md"), b.path("LICENSE.md"));
    const notices = "THIRD_PARTY_NOTICES.md";
    pack_file(pack, plain_mode, in_app(b, root, notices), b.path(notices));
    for (family.package) |file| {
        pack_file(pack, file.mode, file.zip_path, b.path(file.source));
    }
    assert(pack.argv.items.len > 3);
    return zip;
}

/// The path in the zip of `name`, one of the app's own files, in the app's folder `root`.
fn in_app(b: *std.Build, root: []const u8, name: []const u8) []const u8 {
    return b.fmt("{s}/{s}", .{ root, name });
}

/// One file for the package: its mode, its path in the zip, laid out as the device's
/// drive, and where it comes from.
fn pack_file(
    pack: *std.Build.Step.Run,
    mode: []const u8,
    path: []const u8,
    source: std.Build.LazyPath,
) void {
    assert(mode.len == 3);
    assert(path.len > 0);
    const below_the_drives_root = path[0] != '/';
    assert(below_the_drives_root);
    pack.addArg(mode);
    pack.addArg(path);
    pack.addFileArg(source);
}

/// `zig build check`: ownership boundaries, Tiger Style, zig fmt, and the tests compiled for
/// the Linuxes they aren't run on here.
fn build_checks(b: *std.Build) *std.Build.Step {
    const check_step = b.step("check", "Check that files only import what their folder may use");
    add_check(b, check_step, "boundaries", "src");
    add_check(b, check_step, "style", ".");
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("tools"), b.path("build.zig") },
        .check = true,
    });
    check_step.dependOn(&fmt.step);
    const of_ci: std.Target.Query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu };
    const of_a_device: std.Target.Query =
        .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .musleabihf };
    const compiled_only = [_]std.Target.Query{ of_ci, of_a_device };
    for (compiled_only) |query| {
        check_step.dependOn(&unit_tests(b, b.resolveTargetQuery(query), layout_model).step);
    }
    const each_check_and_its_tests = 2 * 2;
    const formatting = 1;
    const steps = each_check_and_its_tests + formatting + compiled_only.len;
    assert(check_step.dependencies.items.len == steps);
    return check_step;
}

/// The check tools/check/<name>.zig run on `folder` by `check_step`, every time, as it reads
/// the sources itself, and its own tests.
fn add_check(
    b: *std.Build,
    check_step: *std.Build.Step,
    name: []const u8,
    folder: []const u8,
) void {
    assert(name.len > 0);
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/check/{s}.zig", .{name})),
        .target = b.graph.host,
    });
    const run = b.addRunArtifact(b.addExecutable(.{ .name = name, .root_module = module }));
    run.addArg(folder);
    run.has_side_effects = true;
    check_step.dependOn(&run.step);
    check_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    assert(run.has_side_effects);
}

/// `zig build tools`: development tools for the device, kept out of the app.
fn build_tools(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step {
    assert(takes_our_system_calls(target));
    assert(tool_names.len > 0);
    const core = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    src_imports(b, core, layout_model);

    const tools_step = b.step("tools", "Build the development tools in tools/");
    const layout = std.meta.stringToEnum(Layout, layout_model).?;
    const own = family_build(layout).tools;
    for (own) |name| {
        const installed_names = tool_names ++ host_tool_names;
        for (installed_names) |other| assert(!std.mem.eql(u8, name, other));
    }
    const lists = [_][]const []const u8{ &tool_names, own };
    for (lists) |list| {
        for (list) |name| {
            const tool = b.addExecutable(.{
                .name = name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})),
                    .target = target,
                    .optimize = .ReleaseFast,
                    .strip = true,
                    .link_libc = true,
                }),
            });
            tool.root_module.addImport("core", core);
            tools_step.dependOn(&b.addInstallArtifact(tool, .{}).step);
        }
    }
    return tools_step;
}

/// A benchmark of the app's own code: its step, what it says, and its tool's name, the
/// file tools/<name>.zig and each build named after it.
const Bench = struct { step: []const u8, description: []const u8, name: []const u8 };

const pdf_bench: Bench = .{
    .step = "pdf-bench",
    .description = "Build the PDF benchmark for this computer and the device",
    .name = "pdf_bench",
};

const walk_bench: Bench = .{
    .step = "walk-bench",
    .description = "Build the PDF content walk benchmark for this computer and the device",
    .name = "walk_bench",
};

const picture_bench: Bench = .{
    .step = "picture-bench",
    .description = "Build the picture benchmark for this computer and the device",
    .name = "picture_bench",
};

/// Benchmark `bench`, built fast for this computer (<name>_host in zig-out/bin) and for the
/// device (<name>), and for the device with the app's own safety checks (<name>_safe).
fn build_bench(b: *std.Build, target: std.Build.ResolvedTarget, bench: Bench) *std.Build.Step {
    assert(takes_our_system_calls(target));
    const step = b.step(bench.step, bench.description);
    const builds = [_]struct {
        name: []const u8,
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
    }{
        .{
            .name = b.fmt("{s}_host", .{bench.name}),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        },
        .{ .name = bench.name, .target = target, .optimize = .ReleaseFast },
        .{ .name = b.fmt("{s}_safe", .{bench.name}), .target = target, .optimize = .ReleaseSafe },
    };
    for (builds) |made| {
        const core = b.createModule(.{
            .root_source_file = b.path("src/core.zig"),
            .target = made.target,
            .optimize = made.optimize,
            .link_libc = true,
        });
        src_imports(b, core, layout_model);
        const exe = b.addExecutable(.{
            .name = made.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tools/{s}.zig", .{bench.name})),
                .target = made.target,
                .optimize = made.optimize,
                .link_libc = true,
                .imports = &.{.{ .name = "core", .module = core }},
            }),
        });
        step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
    assert(step.dependencies.items.len == builds.len);
    return step;
}

/// `zig build conformance -- <command>`: public test suites run against noface's own code
/// (tools/conformance.zig), opt-in. Returned is its gate: the tool built and its tests run.
fn build_conformance(b: *std.Build) *std.Build.Step {
    const step = b.step("conformance", "Run the EPUB, PDF and PNG conformance suites (opt-in)");
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "conformance-optimize",
        "How the conformance tool is built (ReleaseSafe unless asked)",
    ) orelse std.builtin.OptimizeMode.ReleaseSafe;
    const core = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    src_imports(b, core, layout_model);
    const exe = b.addExecutable(.{
        .name = "conformance",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/conformance.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "core", .module = core }},
        }),
    });
    const run = b.addRunArtifact(exe);
    run.addArg("--font");
    run.addFileArg(b.path("src/testdata/fonts/Go-Regular.ttf"));
    run.addArg("--cjk-face");
    run.addFileArg(b.path(cjk_face_source));
    run.addArg("--symbols-face");
    run.addFileArg(b.path(symbols_face_source));
    run.addPassthruArgs();
    step.dependOn(&run.step);
    const tests = b.step("conformance-test", "Run the conformance tool's own unit tests");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module })).step);
    assert(step.dependencies.items.len == 1);
    const gate = b.step("conformance-build", "Build the conformance tool and run its tests");
    gate.dependOn(&exe.step);
    gate.dependOn(tests);
    assert(gate.dependencies.items.len == 2);
    return gate;
}

/// `zig build fuzz -- <format> [iterations] [seed] [corpus folder]`: inputs made to break
/// noface's readers (tools/fuzz.zig). Returned are its tests: a short run of each format.
fn build_fuzz(b: *std.Build) *std.Build.Step {
    const step = b.step("fuzz", "Fuzz a format's readers (opt-in): fuzz -- <format> [n] [seed]");
    const optimize: std.builtin.OptimizeMode = .ReleaseSafe;
    const core = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    src_imports(b, core, layout_model);
    const root = b.createModule(.{
        .root_source_file = b.path("tools/fuzz.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "core", .module = core }},
    });
    const exe = b.addExecutable(.{ .name = "fuzz", .root_module = root });
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    step.dependOn(&run.step);
    assert(step.dependencies.items.len == 1);
    const tests = b.addRunArtifact(b.addTest(.{ .name = "fuzz-test", .root_module = root }));
    return &tests.step;
}

/// `zig build scenarios`: the real app played by script on a screen in memory, built for the
/// device, and built and run on this computer where it can run them (`host_scenarios`).
fn build_scenarios(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step {
    assert(takes_our_system_calls(target));
    const scenarios_step = b.step(
        "scenarios",
        "Build the scenario tests, and run them on a Linux host",
    );
    const device_scenarios = scenario_exe(b, target, "noface-scenarios", layout_model);
    scenarios_step.dependOn(&b.addInstallArtifact(device_scenarios, .{}).step);
    if (host_scenarios(b, "noface-scenarios-host", layout_model)) |run| {
        scenarios_step.dependOn(&run.step);
        scenarios_step.dependOn(&b.addInstallArtifact(run.producer.?, .{}).step);
    }
    const host_os = b.graph.host.result;
    if (host_os.os.tag == .linux and host_os.cpu.arch == .x86_64) {
        const built_not_run = scenario_exe(b, b.graph.host, "noface-scenarios-64", layout_model);
        scenarios_step.dependOn(&built_not_run.step);
    }
    return scenarios_step;
}

/// `zig build test`: every unit test, listed in src/tests.zig, and every tool's own, on this
/// computer, a device's tools too: only what a test reaches is compiled.
fn build_tests(b: *std.Build, host: *const HostTools) *std.Build.Step {
    const test_step = b.step("test", "Run unit tests on the host");
    const tests = unit_tests(b, b.graph.host, layout_model);
    test_step.dependOn(&b.addRunArtifact(tests).step);
    for (host.tools) |tool| {
        const tool_tests = b.addTest(.{ .root_module = tool.root_module });
        test_step.dependOn(&b.addRunArtifact(tool_tests).step);
    }
    const core = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = b.graph.host,
        .link_libc = true,
    });
    src_imports(b, core, layout_model);
    for (tool_names) |name| {
        const tool_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tools/{s}.zig", .{name})),
            .target = b.graph.host,
            .link_libc = true,
            .imports = &.{.{ .name = "core", .module = core }},
        }) });
        test_step.dependOn(&b.addRunArtifact(tool_tests).step);
    }
    assert(test_step.dependencies.items.len == 1 + host_tool_names.len + tool_names.len);
    return test_step;
}

/// Every unit test, listed in src/tests.zig, built for `target` and laid out for `model`,
/// given by name the files outside src/ that tests check the code against.
fn unit_tests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    model: []const u8,
) *std.Build.Step.Compile {
    assert(model.len > 0);
    const tests = b.addTest(.{
        .name = b.fmt("test-{s}", .{model}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .link_libc = true,
        }),
    });
    src_imports(b, tests.root_module, model);
    tests.root_module.addAnonymousImport("noface_sh", .{
        .root_source_file = b.path(kindle_starter),
    });
    tests.root_module.addAnonymousImport("autostart_conf", .{
        .root_source_file = b.path("device/kindle/noface-autostart.conf"),
    });
    tests.root_module.addAnonymousImport("architecture_md", .{
        .root_source_file = b.path("docs/ARCHITECTURE.md"),
    });
    return tests;
}

fn scenario_exe(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    name: []const u8,
    model: []const u8,
) *std.Build.Step.Compile {
    assert(std.mem.startsWith(u8, name, "noface-scenarios"));
    assert(target.result.os.tag == .linux or target.result.os.tag == .macos);
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/scenarios.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .strip = true,
            .link_libc = true,
        }),
    });
    src_imports(b, exe.root_module, model);
    return exe;
}

/// The scenarios laid out for `model`, run on this computer: natively on a Mac, whose C library
/// makes the calls; on a 64-bit Linux as 32-bit x86, as a device's need; null on any other.
fn host_scenarios(b: *std.Build, name: []const u8, model: []const u8) ?*std.Build.Step.Run {
    assert(name.len > 0);
    assert(model.len > 0);
    const host_os = b.graph.host.result;
    if (host_os.os.tag == .linux and host_os.cpu.arch == .x86_64) {
        const x86 = b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = .linux, .abi = .musl });
        assert(x86.result.ptrBitWidth() == 32);
        return b.addRunArtifact(scenario_exe(b, x86, name, model));
    }
    if (host_os.os.tag == .macos) {
        return b.addRunArtifact(scenario_exe(b, b.graph.host, name, model));
    }
    return null;
}
