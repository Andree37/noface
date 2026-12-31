//! Each model's processor, as the build needs it: the instruction set the app and its
//! helper are compiled for, and the oldest of several, their launcher's. It imports
//! nothing but std and models.zig, so build.zig can read it, as it reads models.zig.
const std = @import("std");
const assert = std.debug.assert;
const models = @import("models.zig");

const Model = models.Model;

/// The processor the app is compiled for on `model`, instructions and tuning: read off a real
/// one, or for a model not read yet, one whose instructions every Kindle known runs.
pub fn cpu(model: Model) *const std.Target.Cpu.Model {
    const result = switch (model) {
        .paperwhite_12 => cpu_part_0xd03,
        .basic_11, .scribe, .basic_10 => oldest_known,
        .pretend_reader => oldest_known,
    };
    const features = features_of(result);
    const runs_system_calls_and_atomics = std.Target.arm.featureSetHas(features, .has_v7);
    const runs_vector_code = std.Target.arm.featureSetHas(features, .neon);
    assert(runs_system_calls_and_atomics);
    assert(runs_vector_code);
    return result;
}

/// The processor /proc/cpuinfo calls CPU part 0xd03: ARMv8's, here in 32-bit mode.
const cpu_part_0xd03 = &std.Target.arm.cpu.cortex_a53;
/// The oldest processor of any Kindle noface knows.
const oldest_known = &std.Target.arm.cpu.cortex_a7;

/// The oldest processor of `among`'s, whose architecture every other one's includes, so what's
/// built for it runs on any: the launcher, which must start to say the app can't (build.zig).
pub fn oldest(among: []const Model) *const std.Target.Cpu.Model {
    assert(among.len > 0);
    const result = for (among) |model| {
        const architecture = architecture_of(cpu(model));
        const run_by_all = for (among) |other| {
            if (!architecture_of(cpu(other)).isSuperSetOf(architecture)) break false;
        } else true;
        if (run_by_all) break cpu(model);
    } else @panic("no model's architecture is in every other's");
    for (among) |model| {
        assert(architecture_of(cpu(model)).isSuperSetOf(architecture_of(result)));
    }
    assert(std.Target.arm.featureSetHas(features_of(result), .has_v7));
    return result;
}

/// The architecture versions `processor` runs (each `has_v...` feature: ARMv8-A's hold
/// ARMv7-A's), its tuning left out.
fn architecture_of(processor: *const std.Target.Cpu.Model) std.Target.Cpu.Feature.Set {
    const features = features_of(processor);
    var architecture: std.Target.Cpu.Feature.Set = .empty;
    for (std.enums.values(std.Target.arm.Feature)) |feature| {
        const version = std.mem.startsWith(u8, @tagName(feature), "has_v");
        if (version and std.Target.arm.featureSetHas(features, feature)) {
            architecture.addFeature(@backingInt(feature));
        }
    }
    const names_an_architecture = !architecture.isEmpty();
    assert(names_an_architecture);
    assert(features.isSuperSetOf(architecture));
    return architecture;
}

/// Every feature `processor` has, those its architecture brings among them.
fn features_of(processor: *const std.Target.Cpu.Model) std.Target.Cpu.Feature.Set {
    var features = processor.features;
    features.populateDependencies(&std.Target.arm.all_features);
    const keeps_its_own = features.isSuperSetOf(processor.features);
    assert(keeps_its_own);
    return features;
}

test "every model has a processor" {
    for (std.enums.values(Model)) |model| _ = cpu(model);
}

test "the models have an oldest processor, one of theirs, its architecture in all of theirs" {
    const all = std.enums.values(Model);
    const found = oldest(all);
    const theirs = for (all) |model| {
        if (cpu(model) == found) break true;
    } else false;
    try std.testing.expect(theirs);
}

test "one model alone is its own oldest" {
    const all = std.enums.values(Model);
    for (all) |model| try std.testing.expectEqual(cpu(model), oldest(&.{model}));
}
