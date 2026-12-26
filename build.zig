const std = @import("std");

pub fn build(b: *std.Build) void {
    // --- Custom steps
    const gmp_step = b.step(
        "generate-meta-parser",
        "build a special compiler that accepts just an input file, supplying options to generate pgen.zig's own meta parser",
    );
    const demo_step = b.step(
        "demo-bridge",
        "install web demo bridge (internally used by demo/build.py)",
    );

    // --- Config
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const terminal_bits = b.option(
        u16,
        "terminal-bits",
        "number of bits in the unsigned integer type of the number of total token tag",
    ) orelse 32;
    const nonterminal_bits = b.option(
        u16,
        "nonterminal-bits",
        "number of bits in the unsigned integer type of the number of total nonterminals in CFG",
    ) orelse 32;
    const prebuilt_mp_path = b.option(
        []const u8,
        "prebuilt-meta-parser",
        "optional path to a pre-built meta parser to skip bootstrapping",
    );

    const options = b.addOptions();
    // Unreasonable values like 0 will fail compilation; also, if more than u32
    // is needed then bootstrap/meta_skeleton.zig's `node_count_bits` also needs
    // to change.
    options.addOption(u16, "terminal_bits", terminal_bits);
    options.addOption(u16, "nonterminal_bits", nonterminal_bits);

    // If a prebuilt meta parser exists we don't need to bootstrap.
    const meta_parser = if (prebuilt_mp_path) |path| std.Build.LazyPath{ .cwd_relative = path } else blk: {
        // --- Compile core for host
        // Interestingly, to bootstrap pgen.zig we need to compile the core twice,
        // once for the host and once for the target. Though sometimes the host and
        // the target are the same.
        const host_optimize: std.builtin.OptimizeMode = .Debug;
        const bootstrap_config = b.createModule(.{
            .root_source_file = b.path("src/bootstrap/boot_options.zig"),
            .target = b.graph.host,
            .optimize = host_optimize,
        });
        const core_mod_host = b.createModule(.{
            .root_source_file = b.path("src/core/root.zig"),
            .target = b.graph.host,
            .optimize = host_optimize,
            .imports = &.{
                .{ .name = "pgen_config", .module = bootstrap_config },
            },
        });
        const core_host_import: std.Build.Module.Import = .{ .name = "pgen_core", .module = core_mod_host };

        // --- Generate meta cfg
        const generate_meta_cfg_exe = b.addExecutable(.{
            .name = "generate_meta_cfg",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/bootstrap/generate_meta_cfg.zig"),
                .target = b.graph.host,
                .optimize = host_optimize,
            }),
        });
        const run_generate_meta_cfg = b.addRunArtifact(generate_meta_cfg_exe);
        const meta_cfg = run_generate_meta_cfg.addOutputFileArg("meta_cfg.zig");
        const meta_cfg_mod = b.createModule(.{
            .root_source_file = meta_cfg,
            .target = b.graph.host,
            .optimize = host_optimize,
            .imports = &.{core_host_import},
        });

        // --- Generate meta parser
        const generate_meta_parser_exe = b.addExecutable(.{
            .name = "generate_meta_parser",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/bootstrap/generate_meta_parser.zig"),
                .target = b.graph.host,
                .optimize = host_optimize,
                .imports = &.{
                    core_host_import,
                    .{ .name = "pgen_meta_cfg", .module = meta_cfg_mod },
                },
            }),
        });
        const run_generate_meta_parser = b.addRunArtifact(generate_meta_parser_exe);
        break :blk run_generate_meta_parser.addOutputFileArg("meta_parser.zig");
    };

    // --- Compile core for target; this is the second time compiling core if
    //     we are bootstrapping.
    const core_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    core_mod.addOptions("pgen_config", options);
    const core_target_import: std.Build.Module.Import = .{ .name = "pgen_core", .module = core_mod };

    // --- Compile meta parser for target
    const meta_parser_mod = b.createModule(.{
        .root_source_file = meta_parser,
        .target = target,
        .optimize = optimize,
        .imports = &.{core_target_import},
    });

    // --- The actual module compiled for target platform
    const mod = b.addModule("pgen", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            core_target_import,
            .{ .name = "pgen_meta_parser", .module = meta_parser_mod },
        },
    });
    const mod_import: std.Build.Module.Import = .{ .name = "pgen", .module = mod };
    const exe = b.addExecutable(.{
        .name = "pgenzig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{mod_import},
        }),
    });
    // Only `zig build` / `zig build install` installs the pgenzig executable.
    // (It won't work on wasm32-freestanding for instance)
    b.installArtifact(exe);

    // --- `generate-meta-parser`
    const gmp_exe = b.addExecutable(.{
        .name = "generate-meta-parser",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bootstrap/generate_meta_parser_cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{mod_import},
        }),
    });
    const install_gmp_exe = b.addInstallArtifact(gmp_exe, .{});
    gmp_step.dependOn(&install_gmp_exe.step);

    // --- Run directly or unit tests
    const run_step = b.step("run", "Run pgenzig CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // --- Web playground/demo
    // You must target wasm32-freestanding.
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const demo_bridge = b.addExecutable(.{
        .name = "pgen-bridge",
        .root_module = b.createModule(.{
            .root_source_file = b.path("demo/bridge.zig"),
            .target = wasm_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "pgen", .module = mod },
            },
        }),
    });
    demo_bridge.entry = .disabled; // No entry symbol
    demo_bridge.rdynamic = true; // For `export fn` to be exported in WASM automatically
    const install_demo_bridge = b.addInstallArtifact(demo_bridge, .{});
    demo_step.dependOn(&install_demo_bridge.step);
}
