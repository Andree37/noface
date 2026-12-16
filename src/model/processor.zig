//! Each model's processor, as the build needs it: the instruction set the app and its
//! helper are compiled for, and the oldest of several, their launcher's. It imports
//! nothing but std and models.zig, so build.zig can read it, as it reads models.zig.
const std = @import("std");
const assert = std.debug.assert;
const models = @import("models.zig");

const Model = models.Model;

/// The processor the app is compiled for on `model`: its instructions, and the tuning
/// for its pipeline. A model's code uses every instruction its processor has (on the
/// Paperwhite, ARMv8's in 32-bit mode), so a model is given the processor read off a
/// real one; a model not read yet is given the oldest any Kindle noface knows has, the
/// Cortex-A7, whose instructions every later one runs.
pub fn cpu(model: Model) *const std.Target.Cpu.Model {
    const result = switch (model) {
        // Read off one (/proc/cpuinfo): CPU part 0xd03, two cores, its kernel 32-bit
        .paperwhite_12 => &std.Target.arm.cpu.cortex_a53,
        .basic_11, .scribe, .basic_10 => &std.Target.arm.cpu.cortex_a7,
        // The oldest, so the tests' second family is built for what any model runs
        .pretend_reader => &std.Target.arm.cpu.cortex_a7,
    };
    const features = features_of(result);
    // An ARMv7-A processor or a later one, which noface's system calls and atomics
    // are written for
    assert(std.Target.arm.featureSetHas(features, .has_v7));
    // With NEON, so the vector code compiles to it on each (`zig build layouts` builds
    // every model, so each is checked)
    assert(std.Target.arm.featureSetHas(features, .neon));
    return result;
}

/// The oldest processor of `among`'s: the one whose architecture every other one's
/// includes (ARMv7-A within ARMv8-A), so its instructions run on any of them; tuning
/// for one pipeline or another is no instruction, so it isn't compared. What a zip
/// carries that must start on any device of its family the zip is copied onto, the
/// launcher, which says on a device the app can't run on that it can't, is built for
/// the oldest of the family's models (build.zig).
pub fn oldest(among: []const Model) *const std.Target.Cpu.Model {
    assert(among.len > 0);
    const result = for (among) |model| {
        const architecture = architecture_of(cpu(model));
        const run_by_all = for (among) |other| {
            if (!architecture_of(cpu(other)).isSuperSetOf(architecture)) break false;
        } else true;
        if (run_by_all) break cpu(model);
    } else unreachable; // The models' architectures each include an earlier one's (test)
    // Its architecture is within every model's
    for (among) |model| {
        assert(architecture_of(cpu(model)).isSuperSetOf(architecture_of(result)));
    }
    assert(std.Target.arm.featureSetHas(features_of(result), .has_v7));
    return result;
}

/// The architecture `processor` runs, as the set of its architecture versions (each
/// `has_v...` feature: ARMv8-A's holds ARMv7-A's), its tuning left out.
fn architecture_of(processor: *const std.Target.Cpu.Model) std.Target.Cpu.Feature.Set {
    const features = features_of(processor);
    var architecture: std.Target.Cpu.Feature.Set = .empty;
    for (std.enums.values(std.Target.arm.Feature)) |feature| {
        const version = std.mem.startsWith(u8, @tagName(feature), "has_v");
        if (version and std.Target.arm.featureSetHas(features, feature)) {
            architecture.addFeature(@backingInt(feature));
        }
    }
    assert(!architecture.isEmpty()); // Every processor has an architecture
    assert(features.isSuperSetOf(architecture));
    return architecture;
}

/// Every feature `processor` has, those its architecture brings among them.
fn features_of(processor: *const std.Target.Cpu.Model) std.Target.Cpu.Feature.Set {
    assert(!processor.features.isEmpty()); // A processor names its architecture at least
    var features = processor.features;
    features.populateDependencies(&std.Target.arm.all_features);
    assert(features.isSuperSetOf(processor.features)); // Its own kept, others added
    return features;
}

test "every model has a processor" {
    for (std.enums.values(Model)) |model| _ = cpu(model);
}

test "the models have an oldest processor, one of theirs, its architecture in all of theirs" {
    // All the models at once, every family's among them
    const all = std.enums.values(Model);
    const found = oldest(all);
    const theirs = for (all) |model| {
        if (cpu(model) == found) break true;
    } else false;
    try std.testing.expect(theirs);
    // One model alone is its own oldest
    for (all) |model| try std.testing.expectEqual(cpu(model), oldest(&.{model}));
}
