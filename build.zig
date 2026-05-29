const std = @import("std");

var strip: bool = false;
var optimize: std.builtin.OptimizeMode = .ReleaseSafe;

pub fn moduleFromSVD(b: *std.Build, generator: *std.Build.Step.Compile, target: std.Build.ResolvedTarget, path: []const u8, module_name: []const u8) *std.Build.Module {
    const command = b.addRunArtifact(generator);
    command.addFileArg(b.path(path));
    const output = command.addOutputFileArg(b.fmt("generated_{s}.zig", .{module_name}));

    return b.addModule("nrf54l", .{
        .root_source_file = output,
        .strip = strip,
        .target = target,
        .optimize = optimize,
    });
}

pub fn build(b: *std.Build) void {
    strip = b.option(bool, "strip", "strip binary") orelse false;

    optimize = switch (b.standardOptimizeOption(.{})) {
        .ReleaseSmall => .ReleaseSmall,
        else => .ReleaseSafe,
    };

    const host = b.standardTargetOptions(.{});

    const rp2040_target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m0plus },
        .os_tag = .freestanding,
        .abi = .eabi,
    });

    const nrf54l_target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 },
        .os_tag = .freestanding,
        .abi = .eabihf,
    });

    // Generators
    const svd2zig = b.addExecutable(.{
        .name = "svd2zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/tools/svd.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });

    const elf2uf2 = b.addExecutable(.{
        .name = "elf2uf2",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/tools/uf2.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });

    // Modules
    const nrf54l = moduleFromSVD(b, svd2zig, nrf54l_target, "vendor/nrf54l/nrf54l_app.svd", "nrf54l");
    const rp2040 = moduleFromSVD(b, svd2zig, rp2040_target, "vendor/rp2040/rp2040.svd", "rp2040");

    const bridge = b.addExecutable(.{
        .name = "bridge",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bridge/main.zig"),
            .strip = strip,
            .target = rp2040_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "rp2040", .module = rp2040 },
            },
        }),
    });

    bridge.setLinkerScript(b.path("build/linker/bridge.ld"));
    const bridge_bin = bridge.addObjCopy(.{ .format = .bin });
    b.installArtifact(bridge);

    const gen_bridge_uf2 = b.addRunArtifact(elf2uf2);
    gen_bridge_uf2.addFileArg(bridge_bin.getOutput());
    const bridge_uf2 = gen_bridge_uf2.addOutputFileArg("bridge.uf2");

    const install_bridge_uf2 = b.addInstallBinFile(bridge_uf2, "bridge.uf2");
    b.getInstallStep().dependOn(&install_bridge_uf2.step);

    const boot = b.addExecutable(.{
        .name = "boot",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/boot/main.zig"),
            .target = nrf54l_target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "nrf54l", .module = nrf54l },
            },
        }),
    });

    boot.setLinkerScript(b.path("build/linker/boot.ld"));
    b.installArtifact(boot);

    const kbd = b.addExecutable(.{
        .name = "kbd",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kbd/main.zig"),
            .target = nrf54l_target,
            .optimize = optimize,
            .strip = strip,

            .imports = &.{
                .{ .name = "nrf54l", .module = nrf54l },
            },
        }),
    });

    kbd.setLinkerScript(b.path("build/linker/app.ld"));
    b.installArtifact(kbd);
}
