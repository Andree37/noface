//! Each model's processor, as the build needs it: the instruction set the app and its
//! helper are compiled for. It imports nothing but std and models.zig, so build.zig can
//! read it, as it reads models.zig.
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
