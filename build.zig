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
    cm33,
    flpr,

    fn arch(self: Core) []const u8 {
        return switch (self) {
            .cm33 => "cm33",
            .flpr => "rv32",
        };
    }

    fn resolvedTarget(self: Core, b: *std.Build) std.Build.ResolvedTarget {
        return switch (self) {
            .cm33 => b.resolveTargetQuery(.{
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

fn coreImports(
    b: *std.Build,
    genpac: *std.Build.Step.Compile,
    target: Target,
    core: Core,
) [2]std.Build.Module.Import {
    const command = b.addRunArtifact(genpac);
    command.addArg(core.arch());
    command.addFileArg(b.path(b.fmt("vendor/{s}/{t}.svd", .{ target.dir(), core })));
    const pac_src = command.addOutputFileArg(b.fmt("pac_{t}_{t}.zig", .{ target, core }));

    const pac = b.createModule(.{ .root_source_file = pac_src });
    const lib = b.createModule(.{
        .root_source_file = b.path("lib/root.zig"),
        .imports = &.{.{ .name = "pac", .module = pac }},
    });

    return .{
        .{ .name = "pac", .module = pac },
        .{ .name = "lib", .module = lib },
    };
}

const FirmwareOpts = struct {
    name: []const u8,
    core: Core = .cm33,
    target: Target,
    optimize: std.builtin.OptimizeMode,
    imports: []const std.Build.Module.Import,
    relocs: bool = true,
};

fn addFirmware(b: *std.Build, opts: FirmwareOpts) void {
    const exe = b.addExecutable(.{
        .name = b.fmt("{s}_{t}", .{ opts.name, opts.target }),
        .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{opts.name})),
            .target = opts.core.resolvedTarget(b),
            .optimize = opts.optimize,
            .strip = if (opts.relocs) false else null,
            .imports = opts.imports,
        }),
    });

    if (opts.relocs) exe.link_emit_relocs = true;

    exe.setLinkerScript(b.path(b.fmt("vendor/{s}/{s}.ld", .{ opts.target.dir(), opts.name })));
    b.installArtifact(exe);
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const fw_optimize: std.builtin.OptimizeMode = if (optimize == .small) .small else .safe;
    const host = b.standardTargetOptions(.{});

    const genpac = b.addExecutable(.{
        .name = "genpac",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/genpac/main.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });

    const kctl = b.addExecutable(.{
        .name = "kctl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/kctl/main.zig"),
            .target = host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "Memory", .module = b.createModule(.{
                    .root_source_file = b.path("lib/Memory.zig"),
                    .target = host,
                    .optimize = optimize,
                }) },
                .{ .name = "bootprotocol", .module = b.createModule(.{
                    .root_source_file = b.path("src/boot/protocol.zig"),
                    .target = host,
                    .optimize = optimize,
                }) },
            },
        }),
    });

    const run_kctl = b.addRunArtifact(kctl);
    run_kctl.addPassthruArgs();
    run_kctl.step.dependOn(b.getInstallStep());
    b.step("kctl", "run kctl").dependOn(&run_kctl.step);

    b.installArtifact(kctl);

    for (std.meta.tags(Target)) |t| {
        const cm33 = coreImports(b, genpac, t, .cm33);
        const flpr = coreImports(b, genpac, t, .flpr);

        addFirmware(b, .{ .name = "stub", .target = t, .optimize = .small, .imports = &cm33, .relocs = false });
        addFirmware(b, .{ .name = "boot", .target = t, .optimize = fw_optimize, .imports = &cm33 });
        addFirmware(b, .{ .name = "kbrd", .target = t, .optimize = fw_optimize, .imports = &cm33 });
        addFirmware(b, .{ .name = "flpr", .target = t, .optimize = fw_optimize, .core = .flpr, .imports = &flpr });
    }
}
