const std = @import("std");
const models = @import("src/model/models.zig");
const families = @import("src/model/families.zig");
/// Each model's processor, which its app and helper are compiled for, and each
/// family's oldest, which its launcher is.
const processor = @import("src/model/processor.zig");
const family_reach = @import("tools/check/family_reach.zig");
/// The names of what the app carries beside its program, the CJK and symbols faces among
/// them.
const own_paths = @import("src/sys/paths.zig");
/// Where the Kindle keeps what its package brings, which its zip is laid out as.
const kindle_paths = @import("src/kindle/paths.zig");
/// The version of noface, said in one place: build.zig.zon.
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
    // Each tool is installed under its name, so no two may share one
    const all = tool_names ++ host_tool_names;
    for (all, 0..) |name, index| {
        for (all[index + 1 ..]) |other| assert(!std.mem.eql(u8, name, other));
    }
}

/// What goes on the device, as `zig build` makes it.
const App = struct {
    noface: Noface,
    launcher: *std.Build.Step.Compile,
    /// The family's own helper program, if it has one (`Build.helper`).
    helper: ?*std.Build.Step.Compile,
};

/// What a device family's build needs: what its programs are built for, the helper it
/// runs beside the app, the folder of its zip the app is in, the files its package
/// carries besides the programs, and whether a release carries its models at all.
const Build = struct {
    /// The device's system: the app and its launcher are static programs for it.
    app: std.Target.Query,
    helper: ?Helper,
    /// Its own development tools in tools/, for the device, besides every device's
    /// (`tool_names`), each built from tools/<name>.zig.
    tools: []const []const u8,
    /// The zip's folder holding the app: its storage's `app_dir` on the device's drive,
    /// whose last part src/platform.zig checks (given it as the `layout` option
    /// `package_root`).
    package_root: []const u8,
    package: []const Packed,
    ships: bool,
};

/// A helper program in C, built against the device's own C library, which it loads.
const Helper = struct { name: []const u8, source: []const u8, target: std.Target.Query };

/// A file a package carries: its mode, its path in the zip, laid out as the device's
/// drive (`on_drive`), and its source in the repo.
const Packed = struct { mode: []const u8, zip_path: []const u8, source: []const u8 };

/// Where `path`, a place on a device whose drive, the folder a computer sees over USB,
/// is `drive`, sits in a zip laid out as that drive: so a file copied over lands where
/// the family's paths say it is.
fn on_drive(comptime drive: []const u8, comptime path: []const u8) []const u8 {
    comptime assert(std.fs.path.isAbsolutePosix(drive));
    comptime assert(std.mem.startsWith(u8, path, drive ++ "/"));
    return path[drive.len + 1 ..];
}

const executable_mode = "755";
const plain_mode = "644";
/// The CJK face PDF text is drawn in where its fonts are left out (render/stand_in.zig),
/// packed beside the app and handed to the conformance tool.
const cjk_face_source = "src/render/stand_in/cjk/" ++ own_paths.app.cjk_face;
/// The face a PDF's fonts of dingbats are drawn in where they're left out, the same way.
const symbols_face_source = "src/render/stand_in/symbols/" ++ own_paths.app.symbols_face;

/// The shell file that opens noface on a Kindle, from its library and from KPM alike:
/// the one script noface keeps (docs/TIGER_STYLE.md).
const kindle_starter = "device/kindle/noface.sh";

/// Every family's build, one row each: a new family fails here until it has one.
const family_builds = std.EnumArray(families.Family, Build).init(.{
    .kindle = .{
        // Every Kindle noface knows: 32-bit ARM, its processor each model's own
        .app = .{
            .cpu_arch = .arm,
            .os_tag = .linux,
            .abi = .musleabihf,
        },
        // The picture helper. Built against the Kindle's own glibc, because it loads the
        // Kindle's JPEG XR decoder at run time, which a static musl program can't.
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
        // Taps the stock screens through their X server, beside noface's own taps
        .tools = &.{"xtap"},
        // Nothing in the zip shares a name with a folder already on the drive, so
        // copying never asks to replace one (Finder replacing "documents" would delete
        // the books): the app's folder, with the starter it keeps its copies from, and
        // the starter loose, which the reader copies into documents, and KPM's package
        // in the app's folder, which the reader copies into KPM's packages where the
        // library lists no shell files, as noface makes that copy only once it has run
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
    // The tests' second family, never shipped: built as a Kindle's system is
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
    // Each family's folder in src/ is named as its tag, and has a boundary rule
    const folders = family_reach.device_family_folders;
    const tags = std.meta.fieldNames(families.Family);
    assert(folders.len == tags.len);
    for (folders, tags) |folder, tag| assert(std.mem.eql(u8, folder, tag));
}

/// The build of `model`'s family, its programs compiled for the model's processor.
fn family_build(model: Layout) Build {
    var row = family_builds.get(families.family(model));
    assert(row.app.os_tag == .linux);
    assert(row.ships or row.package.len == 0); // A package only for a shipped family
    // A family's row leaves the processor to each model (src/model/processor.zig)
    assert(row.app.cpu_model == .determined_by_arch_os);
    const cpu_model: std.Target.Query.CpuModel = .{ .explicit = processor.cpu(model) };
    row.app.cpu_model = cpu_model;
    if (row.helper) |*helper| {
        assert(helper.target.cpu_model == .determined_by_arch_os);
        helper.target.cpu_model = cpu_model;
    }
    return row;
}

/// The app, built once with its symbols and lines, and stripped of them for the device:
/// the same code at the same addresses, so the addresses a crash logs (main.zig
/// `panic`) are read in `symbols` (docs/DEVELOPING.md).
const Noface = struct { app: std.Build.LazyPath, symbols: std.Build.LazyPath };

pub fn build(b: *std.Build) void {
    // A name of no model is refused here, the names it could be listed
    const chosen = b.option(
        Layout,
        "layout",
        "The device to lay the interface out for, and run on (device.Model)",
    ) orelse default_layout;
    layout_model = @tagName(chosen);
    const target = b.resolveTargetQuery(family_build(chosen).app);
    // Its system calls are written for 32-bit ARM
    assert(target.result.cpu.arch == .arm);
    assert(target.result.ptrBitWidth() == 32);
    // The app, with Zig's own bounds and overflow checks on: they cost page turns
    // nothing measurable. `-Dfast=true` builds without them.
    const fast = b.option(
        bool,
        "fast",
        "Build the app without Zig's runtime safety checks",
    ) orelse false;
    // The computer's tools, each built once whatever asks for it
    const host = HostTools.init(b);
    build_app(b, &host, target, fast);
    const check = build_checks(b);
    const tools = build_tools(b, target);
    tools.dependOn(build_bench(b, target, pdf_bench));
    tools.dependOn(build_bench(b, target, picture_bench));
    tools.dependOn(build_bench(b, target, walk_bench));
    // Its run is opt-in (it downloads the suites and runs for minutes); its build and its
    // own tests are a gate, so a change to the code it reads can't break it unseen
    const conformance = build_conformance(b);
    const host_tools = build_host_tools(b, &host);
    build_package(b, &host);
    const scenarios = build_scenarios(b, target);
    const tests = build_tests(b, &host);
    // Its long run is opt-in; its short run of each format is a unit test
    tests.dependOn(build_fuzz(b));
    build_clean(b);
    const layouts = build_layouts(b);
    // The computer's tools built whole too: their tests alone compile only what they reach,
    // so a broken `main` would first show at a release's `zig build package`
    const gates = .{
        b.getInstallStep(), check, tools,   host_tools,
        scenarios,          tests, layouts, conformance,
    };
    build_gates(b, &gates);
}

/// The model the interface is laid out for (src/model/device.zig `target`), set once
/// from `-Dlayout` as the build starts: the Paperwhite noface runs on, unless asked.
const default_layout: Layout = .paperwhite_12;
var layout_model: []const u8 = @tagName(default_layout);

/// Every model noface knows, the app's own declaration of them (src/model/models.zig):
/// `zig build layouts` lays the interface out for each but the one built.
const Layout = models.Model;
const all_layouts = std.meta.fieldNames(Layout);

comptime {
    // The models a release carries a zip for (src/model/models.zig `shipped`)
    for (models.shipped, 0..) |model, index| {
        for (models.shipped[index + 1 ..]) |other| assert(model != other); // One zip each
        assert(family_build(model).ships); // Of a family a release carries
    }
}

/// The fields of Unicode's tables noface asks of uucode, its one dependency (pinned in
/// build.zig.zon), which src/text/unicode.zig alone imports: only these are built in.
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

/// Gives `module`, rooted in src/, what src/ imports by name: the layout option
/// src/model/device.zig reads (which model's screen the interface is laid out for),
/// and uucode, Unicode's tables, built for the module's target.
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

/// `zig build layouts`: the whole interface laid out for every other model's screen,
/// built with its launcher, with the unit tests and the scenarios run on each (where
/// this computer runs scenarios), so none holds only on the model built for.
/// Every layout checks itself as it's built (nothing overlaps,
/// nothing runs off the screen, every control takes a fingertip, every named place is
/// a tap on its control: screens/places.zig), so a build that passes is a layout
/// that fits that model.
fn build_layouts(b: *std.Build) *std.Build.Step {
    assert(all_layouts.len > 1);
    const layouts_step = b.step("layouts", "Lay out and test for every other model's screen");
    var others: u32 = 0; // The layouts built here
    for (all_layouts) |model| {
        if (std.mem.eql(u8, model, layout_model)) continue; // Built and tested already
        const layout = std.meta.stringToEnum(Layout, model).?;
        others += 1;
        // Each model's own step too, so it can be built alone (CI runs them side by side)
        const one_name = b.fmt("layout-{s}", .{model});
        const one = b.step(one_name, b.fmt("Lay out and test for {s}", .{model}));
        const target = b.resolveTargetQuery(family_build(layout).app);
        assert(target.result.ptrBitWidth() == 32); // As the app's system calls are written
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
        // The launcher too, which reaches the family's parts through platform.zig
        one.dependOn(&launcher_for(b, layout).step);
        one.dependOn(&b.addRunArtifact(unit_tests(b, b.graph.host, model)).step);
        const name = b.fmt("noface-scenarios-{s}", .{model});
        if (host_scenarios(b, name, model)) |run| one.dependOn(&run.step);
        assert(one.dependencies.items.len >= 3);
        assert(one.dependencies.items.len <= 4);
        layouts_step.dependOn(one);
    }
    // Built and tested for every model but the one built
    assert(others == all_layouts.len - 1);
    assert(layouts_step.dependencies.items.len == others);
    return layouts_step;
}

/// `zig build gates`: every check a change passes before it's committed, the app and
/// the tools built, the checks, the unit tests and the scenarios, as one step whose exit
/// status alone says whether all passed: nothing is read off what they print.
fn build_gates(b: *std.Build, gates: []const *std.Build.Step) void {
    assert(gates.len > 0);
    const gates_step = b.step("gates", "Build everything and run every check and test");
    for (gates) |gate| gates_step.dependOn(gate);
    assert(gates_step.dependencies.items.len == gates.len);
}

/// `zig build clean`: empties the build cache. Zig keeps every version of everything
/// it has built there and never gives one up, so it grows by gigabytes as the code
/// changes; all of it is built again as it's next needed.
fn build_clean(b: *std.Build) void {
    const remove = b.addSystemCommand(&.{ "rm", "-rf" });
    // Zig's own idea of where its cache is, so nothing else can be named here
    remove.addDirectoryArg(.cache_root);
    remove.has_side_effects = true; // Runs every time it's asked for
    const clean_step = b.step("clean", "Empty the build cache, which grows with every change");
    clean_step.dependOn(&remove.step);
    assert(clean_step.dependencies.items.len == 1);
    assert(remove.argv.items.len == 3); // rm, its flags and the cache
}

/// The app, its launcher, and the picture helper it runs.
fn build_app(
    b: *std.Build,
    host: *const HostTools,
    target: std.Build.ResolvedTarget,
    fast: bool,
) void {
    assert(target.result.os.tag == .linux);
    assert(target.result.abi == .musleabihf); // Static: it runs on any of its devices
    const model = std.meta.stringToEnum(Layout, layout_model).?;
    const app = App{
        .noface = noface_for(b, host, target, layout_model, fast),
        .launcher = launcher_for(b, model),
        .helper = helper_for(b, family_build(model)),
    };
    b.getInstallStep().dependOn(&b.addInstallBinFile(app.noface.app, "noface").step);
    // Beside it, the same build with its symbols, to read a crash of this one in
    const symbols = b.addInstallBinFile(app.noface.symbols, "noface-symbols");
    b.getInstallStep().dependOn(&symbols.step);
    b.installArtifact(app.launcher);
    if (app.helper) |helper| b.installArtifact(helper);
}

/// The app laid out for `model`'s screen, with Zig's runtime safety checks unless
/// asked to be `fast`.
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
            .strip = false, // A copy is stripped below, so the symbols match its code
            .link_libc = true,
            // So a crash can walk back through the calls that led to it
            .omit_frame_pointer = false,
        }),
    });
    src_imports(b, noface.root_module, model);
    // An ID of this very build, which a crash logs and its symbols carry too, so a
    // crash is never read against another build's symbols (sys/crash.zig)
    noface.build_id = .fast;
    assert(noface.root_module.link_libc.?); // Asked for, as set above
    const strip = b.addRunArtifact(host.tool("strip"));
    strip.addFileArg(noface.getEmittedBin());
    const stripped = strip.addOutputFileArg("noface");
    assert(strip.argv.items.len == 3); // The tool, the program, the copy
    return .{ .app = stripped, .symbols = noface.getEmittedBin() };
}

/// The launcher, for `model`: starts the app and always puts the device's own screens
/// back. Small, and apart from the app, so nothing the app does can take it down. Built
/// for the family's oldest processor, not the model's, so it runs on any device of the
/// family a zip is copied onto, and there runs the doctor and says the app can't run.
fn launcher_for(b: *std.Build, model: Layout) *std.Build.Step.Compile {
    const family = families.family(model);
    var members: [all_layouts.len]Layout = undefined;
    var count: u32 = 0;
    for (std.enums.values(Layout)) |member| {
        if (families.family(member) != family) continue;
        members[count] = member;
        count += 1;
    }
    assert(count > 0); // The model itself at least
    var query = family_builds.get(family).app;
    // A family's row leaves the processor to the build (src/model/processor.zig)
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
    // Static, and needing nothing but Linux: libc not asked for (unset is not linked)
    assert(!(launcher.root_module.link_libc orelse false));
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
    assert(compiled.root_module.link_libc.?); // The device's own C library, as set above
    assert(compiled.root_module.resolved_target.?.result.os.tag == .linux);
    return compiled;
}

/// Tools that run on this computer: the dictionary builder, the snapshot converter, the
/// packer, the release's table and the stripper. Built into zig-out/bin with
/// `zig build host-tools`.
fn build_host_tools(b: *std.Build, host: *const HostTools) *std.Build.Step {
    assert(host_tool_names.len > 0);
    const host_tools_step = b.step("host-tools", "Build the tools that run on this computer");
    for (host.tools) |tool| host_tools_step.dependOn(&b.addInstallArtifact(tool, .{}).step);
    assert(host_tools_step.dependencies.items.len == host_tool_names.len);
    return host_tools_step;
}

/// The tools that run on this computer, each compiled once with src/ to hand as `core`,
/// itself made once: the dictionary builder folds words as the app's search does, and
/// the release's table names the models (the same on any layout, so the one built).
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
        // So tools/zip_table.zig can check docs/DEVICES.md's table of the models shipped
        host.tool("zip_table").root_module.addAnonymousImport("devices_md", .{
            .root_source_file = b.path("docs/DEVICES.md"),
        });
        // The tour's captions, in the sans face noface carries for PDFs (tools/tour/caption.zig)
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

/// `zig build package -Dversion=1.2.3`: everything built, then packed for each shipped
/// model as zig-out/noface-1.2.3-<model>.zip (see tools/package.zig), the zips a
/// release carries, with zig-out/ZIPS.md, the table of them its notes open with
/// (tools/zip_table.zig), and zig-out/noface-1.2.3-<model>-symbols: the same app with its
/// symbols and lines kept, to read a crash's addresses in (docs/DEVELOPING.md). The app
/// and launcher are laid out for each model, always with runtime safety checks (Zig's
/// cache reuses what `zig build` made alike).
fn build_package(b: *std.Build, host: *const HostTools) void {
    // The version is build.zig.zon's: a release's tag, passed here, must say the same,
    // so no package ships with a version its source doesn't have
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
    // The family's own, each where it goes on the drive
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
    assert(path[0] != '/'); // Below the drive's root
    pack.addArg(mode);
    pack.addArg(path);
    pack.addFileArg(source);
}

/// `zig build check`: ownership boundaries, Tiger Style and zig fmt.
fn build_checks(b: *std.Build) *std.Build.Step {
    // Ownership boundaries: `zig build check` fails when a file imports across one.
    const host = b.graph.host;
    assert(host.result.ptrBitWidth() >= 32);
    const boundaries_module = b.createModule(.{
        .root_source_file = b.path("tools/check/boundaries.zig"),
        .target = host,
    });
    const boundaries = b.addExecutable(.{ .name = "boundaries", .root_module = boundaries_module });
    const run_boundaries = b.addRunArtifact(boundaries);
    run_boundaries.addArg("src");
    const check_step = b.step("check", "Check that files only import what their folder may use");
    check_step.dependOn(&run_boundaries.step);
    const boundary_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/check/boundaries.zig"),
        .target = host,
    }) });
    check_step.dependOn(&b.addRunArtifact(boundary_tests).step);

    // Tiger Style (docs/TIGER_STYLE.md): `zig build check` fails on any break of a rule
    // anywhere, short of an exception marked in the code with its reason.
    const style_module = b.createModule(.{
        .root_source_file = b.path("tools/check/style.zig"),
        .target = host,
    });
    const style = b.addExecutable(.{ .name = "style", .root_module = style_module });
    const run_style = b.addRunArtifact(style);
    run_style.addArg(".");
    run_style.has_side_effects = true; // Reads the sources itself, so always runs
    check_step.dependOn(&run_style.step);
    const style_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/check/style.zig"),
        .target = host,
    }) });
    check_step.dependOn(&b.addRunArtifact(style_tests).step);
    // Formatting, as Tiger Style asks: the code is formatted as zig fmt has it
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("tools"), b.path("build.zig") },
        .check = true,
    });
    check_step.dependOn(&fmt.step);
    // The tests compile for CI's Linux and the device's too, not only this computer:
    // code only Linux builds (system calls by architecture) is checked before a push
    const linux_targets = [_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
        .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .musleabihf },
    };
    for (linux_targets) |query| {
        check_step.dependOn(&unit_tests(b, b.resolveTargetQuery(query), layout_model).step);
    }
    assert(run_style.has_side_effects); // Never skipped as cached
    return check_step;
}

/// Development tools, kept out of the app. Built with `zig build tools`.
fn build_tools(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step {
    assert(target.result.cpu.arch == .arm); // For the device, like the app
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
        // Installed under its name too
        for (tool_names ++ host_tool_names) |other| assert(!std.mem.eql(u8, name, other));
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

/// `zig build pdf-bench`: tools/pdf_bench.zig, which times each stage of opening and
/// reading a PDF.
const pdf_bench: Bench = .{
    .step = "pdf-bench",
    .description = "Build the PDF benchmark for this computer and the device",
    .name = "pdf_bench",
};

/// `zig build walk-bench`: tools/walk_bench.zig, which times a PDF page's content walk
/// a turn at a time, for the work it charges a page.
const walk_bench: Bench = .{
    .step = "walk-bench",
    .description = "Build the PDF content walk benchmark for this computer and the device",
    .name = "walk_bench",
};

/// `zig build picture-bench`: tools/picture_bench.zig, which times decoding pictures
/// into library covers and whole.
const picture_bench: Bench = .{
    .step = "picture-bench",
    .description = "Build the picture benchmark for this computer and the device",
    .name = "picture_bench",
};

/// Benchmark `bench`, built fast for this computer (zig-out/bin/<name>_host) and for
/// the device (zig-out/bin/<name>), and for the device with the app's own safety checks
/// (zig-out/bin/<name>_safe), each laid out as the app is.
fn build_bench(b: *std.Build, target: std.Build.ResolvedTarget, bench: Bench) *std.Build.Step {
    assert(target.result.cpu.arch == .arm); // For the device, like the app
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
        // As the app is built unless asked to be fast: its safety checks' cost seen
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

/// `zig build conformance -- <command>`: tools/conformance.zig, which runs public test
/// suites (the W3C's EPUB tests, pdf.js's PDFs, PngSuite) against noface's own code on
/// this computer, given the face text is drawn in, and reports what passes
/// (docs/DEVELOPING.md). Built with the app's own safety checks, so a broken file shows
/// as a crash with its place, not as wrong output. Running it is never a gate: it
/// downloads the suites (`fetch`) and runs for minutes (`run`). What it returns is: the
/// tool compiled whole and its own unit tests run (`zig build conformance-test`), as
/// the suites' code is noface's own and a change to it must not break the tool unseen.
fn build_conformance(b: *std.Build) *std.Build.Step {
    const step = b.step("conformance", "Run the EPUB, PDF and PNG conformance suites (opt-in)");
    // Debug keeps every frame of a crash's trace, where ReleaseSafe's inlining folds
    // them: slower, for reading where one crash happened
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
    // What follows `--` on the command line: the command, and options before it
    run.addPassthruArgs();
    step.dependOn(&run.step);
    // Its own unit tests (reading results and traces, matching text), opt-in with it
    const tests = b.step("conformance-test", "Run the conformance tool's own unit tests");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module })).step);
    assert(step.dependencies.items.len == 1);
    // The gate: built, not run, and its tests
    const gate = b.step("conformance-build", "Build the conformance tool and run its tests");
    gate.dependOn(&exe.step);
    gate.dependOn(tests);
    assert(gate.dependencies.items.len == 2);
    return gate;
}

/// `zig build fuzz -- <format> [iterations] [seed] [corpus folder]`: tools/fuzz.zig,
/// which runs noface's readers of outside files on inputs made to break them, and stops
/// at the first that crashes or hangs (docs/DEVELOPING.md, "Fuzzing"). Built with the
/// app's own safety checks, as the device runs it, so an overflow or an assertion an
/// input reaches is a crash here too. What it returns: its unit tests, a short run of
/// each format in the same build, which `zig build test` runs.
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
    // What follows `--` on the command line: the format, and how long to run it
    run.addPassthruArgs();
    step.dependOn(&run.step);
    assert(step.dependencies.items.len == 1);
    const tests = b.addRunArtifact(b.addTest(.{ .name = "fuzz-test", .root_module = root }));
    return &tests.step;
}

/// Scenario tests: the real app played by script on a screen in memory.
/// `zig build scenarios` builds the device's copy (zig-out/bin/noface-scenarios) and,
/// on a Linux or Mac computer, builds and runs one there too.
fn build_scenarios(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step {
    assert(target.result.cpu.arch == .arm); // The device's copy
    const scenarios_step = b.step(
        "scenarios",
        "Build the scenario tests, and run them on a Linux host",
    );
    const device_scenarios = scenario_exe(b, target, "noface-scenarios", layout_model);
    scenarios_step.dependOn(&b.addInstallArtifact(device_scenarios, .{}).step);
    // On Linux as 32-bit x86, which a 64-bit Linux runs as is: noface makes Linux's own
    // system calls there, written for the devices' 32-bit ARM, and this matches it. On a
    // Mac natively: its system calls go through the C library
    assert(target.result.ptrBitWidth() == 32);
    if (host_scenarios(b, "noface-scenarios-host", layout_model)) |run| {
        scenarios_step.dependOn(&run.step);
        // Installed too, to write reference screens on this computer (DEVELOPING.md)
        scenarios_step.dependOn(&b.addInstallArtifact(run.producer.?, .{}).step);
    }
    const host_os = b.graph.host.result;
    if (host_os.os.tag == .linux and host_os.cpu.arch == .x86_64) {
        // Built too, not run, for this computer's own 64 bits, as a Mac builds it: code
        // that compiles only where a usize is 32 bits fails here as well
        const wide = scenario_exe(b, b.graph.host, "noface-scenarios-64", layout_model);
        scenarios_step.dependOn(&wide.step);
    }
    return scenarios_step;
}

/// `zig build test`: every unit test, listed in src/tests.zig, on this computer.
fn build_tests(b: *std.Build, host: *const HostTools) *std.Build.Step {
    const test_step = b.step("test", "Run unit tests on the host");
    const tests = unit_tests(b, b.graph.host, layout_model);
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // The tools that run on this computer, each with its own tests
    for (host.tools) |tool| {
        const tool_tests = b.addTest(.{ .root_module = tool.root_module });
        test_step.dependOn(&b.addRunArtifact(tool_tests).step);
    }
    // The device tools, built for this computer to run their own tests: only what a
    // test reaches is compiled, so their device code needn't build here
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
    // Tests run on this computer, through its C library
    assert(tests.root_module.link_libc.?); // Asked for, as set above
    assert(tests.root_module.resolved_target != null);
    return test_step;
}

/// Every unit test, listed in src/tests.zig, built for `target` and laid out for `model`.
fn unit_tests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    model: []const u8,
) *std.Build.Step.Compile {
    assert(model.len > 0);
    const tests = b.addTest(.{
        // Named for the model it's laid out for, so a failure says which
        .name = b.fmt("test-{s}", .{model}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .link_libc = true,
        }),
    });
    src_imports(b, tests.root_module, model);
    // So src/kindle/paths.zig can check that what starts the launcher names it
    tests.root_module.addAnonymousImport("noface_sh", .{
        .root_source_file = b.path(kindle_starter),
    });
    tests.root_module.addAnonymousImport("autostart_conf", .{
        .root_source_file = b.path("device/kindle/noface-autostart.conf"),
    });
    // So src/platform.zig can check the docs' table of what each family provides
    tests.root_module.addAnonymousImport("architecture_md", .{
        .root_source_file = b.path("docs/ARCHITECTURE.md"),
    });
    assert(tests.root_module.link_libc.?); // Asked for, as set above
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

/// The scenarios laid out for `model`, run on this computer, where it can run them:
/// natively on a Mac, as 32-bit x86 on a 64-bit Linux, as a device's system calls
/// need. Null on any other computer.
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
