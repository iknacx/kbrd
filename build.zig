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

const LinkerKind = enum { boot, app };

const App = struct {
    name: []const u8,
    root: []const u8,
    core: Core = .application,
    linker: LinkerKind = .app,
    target: ?Target = null,
    imports: []const std.Build.Module.Import = &.{},
};

const BuildOpts = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: bool,
};

fn generatePAC(
    b: *std.Build,
    generator: *std.Build.Step.Compile,
    opts: BuildOpts,
    t: Target,
    core: Core,
) *std.Build.Module {
    const svd_path = b.fmt("vendor/{s}/{t}.svd", .{ t.dir(), core });
    const command = b.addRunArtifact(generator);
    command.addFileArg(b.path(svd_path));
    const output = command.addOutputFileArg(b.fmt("pac_{t}_{t}.zig", .{ t, core }));

    return b.addModule(b.fmt("{t}_{t}", .{ t, core }), .{
        .root_source_file = output,
        .strip = opts.strip,
        .target = opts.target,
        .optimize = opts.optimize,
    });
}

fn addFirmware(
    b: *std.Build,
    app: App,
    t: Target,
    opts: BuildOpts,
    linker_script: std.Build.LazyPath,
    base_imports: []const std.Build.Module.Import,
) void {
    const exe = b.addExecutable(.{
        .name = b.fmt("{s}_{t}", .{ app.name, t }),
        .root_module = b.createModule(.{
            .root_source_file = b.path(app.root),
            .target = opts.target,
            .optimize = opts.optimize,
            .strip = opts.strip,
            .imports = base_imports,
        }),
    });

    for (app.imports) |imp| exe.root_module.addImport(imp.name, imp.module);

    const bin = b.addObjCopy(exe.getEmittedBin(), .{ .format = .binary });

    b.getInstallStep().dependOn(&b.addInstallBinFile(
        bin.getOutput(),
        b.fmt("{s}_{t}.bin", .{ app.name, t }),
    ).step);

    exe.setLinkerScript(linker_script);
    b.installArtifact(exe);
}

pub fn build(b: *std.Build) void {
    // Avoid compiling in debug mode
    const optimize = b.standardOptimizeOption(.{});
    const strip = optimize == .small;

    const host = b.standardTargetOptions(.{});

    const app_opts: BuildOpts = .{
        .target = Core.application.resolvedTarget(b),
        .optimize = if (optimize == .small) .small else .safe,
        .strip = strip,
    };

    const flpr_opts: BuildOpts = .{
        .target = Core.flpr.resolvedTarget(b),
        .optimize = if (optimize == .small) .small else .safe,
        .strip = strip,
    };

    // Tools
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
        const pac_app = generatePAC(b, genpac, app_opts, t, .application);
        const pac_flpr = generatePAC(b, genpac, flpr_opts, t, .flpr);

        const driver_module = b.createModule(.{
            .root_source_file = b.path("src/driver/root.zig"),
            .imports = &.{
                .{ .name = "pac", .module = pac_app },
            },
        });

        const wf = b.addWriteFiles();
        const boot_ld = wf.add("boot.ld", b.fmt(
            \\INCLUDE "vendor/{s}/memory.ld"
            \\INCLUDE "vendor/common/boot.ld"
        , .{t.dir()}));

        const app_ld = wf.add("app.ld", b.fmt(
            \\INCLUDE "vendor/{s}/memory.ld"
            \\INCLUDE "vendor/common/app.ld"
        , .{t.dir()}));

        const app_imports: []const std.Build.Module.Import = &.{
            .{ .name = "pac", .module = pac_app },
            .{ .name = "driver", .module = driver_module },
        };

        const flpr_imports: []const std.Build.Module.Import = &.{
            .{ .name = "pac", .module = pac_flpr },
            .{ .name = "driver", .module = driver_module },
        };

        const apps = [_]App{
            .{ .name = "boot", .root = "src/boot/main.zig", .linker = .boot },
            .{ .name = "kbd", .root = "src/kbd/main.zig" },
        };

        for (apps) |app| {
            if (app.target) |only| if (only != t) continue;

            if (app.core == .flpr) {
                const fail = b.addFail("FLPR core not available yet");
                b.getInstallStep().dependOn(&fail.step);
                return;
            }

            const core_opts, const base_imports = switch (app.core) {
                .application => .{ app_opts, app_imports },
                .flpr => .{ flpr_opts, flpr_imports },
            };

            const ld = switch (app.linker) {
                .boot => boot_ld,
                .app => app_ld,
            };
            addFirmware(b, app, t, core_opts, ld, base_imports);
        }
    }
}
