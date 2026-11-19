const std = @import("std");

const Target = enum {
    // Supporting both LM20A and LM20B
    // Both SoC's are identical except for the AXONS peripheral (checked at comptime)
    lm20,
    l15,

    fn dir(self: Target) []const u8 {
        return switch (self) {
            .lm20 => "nRF54LM20",
            .l15 => "nRF54L15",
        };
    }
};

const Core = enum {
    application,
    flpr,

    fn resolvedTarget(self: Core, b: *std.Build) std.Build.ResolvedTarget {
        return switch (self) {
            .application => b.resolveTargetQuery(.{
                .cpu_arch = .thumb,
                .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 },
                .os_tag = .freestanding,
                .abi = .eabihf,
            }),
            .flpr => b.resolveTargetQuery(.{
                .cpu_arch = .riscv32,
                .cpu_model = .{ .explicit = &std.Target.riscv.cpu.rv32emc },
                .os_tag = .freestanding,
                .abi = .ilp32,
            }),
        };
    }
};

const CoreEnv = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    imports: [2]std.Build.Module.Import,
};

fn makeCoreEnv(
    b: *std.Build,
    genpac: *std.Build.Step.Compile,
    t: Target,
    core: Core,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) CoreEnv {
    const command = b.addRunArtifact(genpac);
    command.addFileArg(b.path(b.fmt("vendor/{s}/{t}.svd", .{ t.dir(), core })));
    const pac_src = command.addOutputFileArg(b.fmt("pac_{t}_{t}.zig", .{ t, core }));

    const pac = b.createModule(.{
        .root_source_file = pac_src,
        .target = target,
        .optimize = optimize,
    });

    const lib = b.createModule(.{
        .root_source_file = b.path("lib/root.zig"),
        .imports = &.{.{ .name = "pac", .module = pac }},
    });

    return .{
        .target = target,
        .optimize = optimize,
        .imports = .{
            .{ .name = "pac", .module = pac },
            .{ .name = "lib", .module = lib },
        },
    };
}

fn addFirmware(
    b: *std.Build,
    name: []const u8,
    root: []const u8,
    t: Target,
    env: *const CoreEnv,
    linker_script: std.Build.LazyPath,
    emit_relocs: bool,
) void {
    const exe = b.addExecutable(.{
        .name = b.fmt("{s}_{t}", .{ name, t }),
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = env.target,
            .optimize = env.optimize,
            .strip = if (emit_relocs) false else null,
            .imports = &env.imports,
        }),
    });

    if (emit_relocs) exe.link_emit_relocs = true;

    exe.setLinkerScript(linker_script);
    b.installArtifact(exe);
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const fw_optimize: std.builtin.OptimizeMode = if (optimize == .small) .small else .safe;
    const host = b.standardTargetOptions(.{});

    const app_target = Core.resolvedTarget(.application, b);
    const flpr_target = Core.resolvedTarget(.flpr, b);

    const genpac = b.addExecutable(.{
        .name = "genpac",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/genpac/main.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });

    const flasher = b.addExecutable(.{
        .name = "flasher",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/flasher/main.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });

    const flash = b.addRunArtifact(flasher);
    flash.addPassthruArgs();
    flash.step.dependOn(b.getInstallStep());
    b.step("flash", "run flasher").dependOn(&flash.step);

    b.installArtifact(flasher);

    for (std.meta.tags(Target)) |t| {
        const app_env = makeCoreEnv(b, genpac, t, .application, app_target, fw_optimize);
        _ = makeCoreEnv(b, genpac, t, .flpr, flpr_target, fw_optimize);

        const wf = b.addWriteFiles();
        const boot_ld = wf.add("boot.ld", b.fmt(
            \\INCLUDE "vendor/{s}/memory.ld"
            \\INCLUDE "vendor/common/boot.ld"
        , .{t.dir()}));

        const app_ld = wf.add("app.ld", b.fmt(
            \\INCLUDE "vendor/{s}/memory.ld"
            \\INCLUDE "vendor/common/app.ld"
        , .{t.dir()}));

        addFirmware(b, "boot", "boot/main.zig", t, &app_env, boot_ld, false);
        addFirmware(b, "kbd", "src/main.zig", t, &app_env, app_ld, true);
    }
}
