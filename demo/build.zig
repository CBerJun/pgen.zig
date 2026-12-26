const std = @import("std");
const builtin = @import("builtin");

// Zig compiler's own build script can only be safely compiled by the matching
// Zig version, since Zig is not backward-compatible.
// comptime {
//     const pinned = std.SemanticVersion.parse(pinnedZig()) catch unreachable;
//     if (builtin.zig_version.major != pinned.major or builtin.zig_version.minor != pinned.minor) {
//         @compileError("pinned Zig " ++ pinned ++ " may not be safely compiled by host Zig " ++ builtin.zig_version_string);
//     }
// }

pub fn build(b: *std.Build) void {
    // const zig_version = pinnedZig();

    // The web demo must target WASM.
    // const wasi_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const freestanding_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    // `small` release mode by default; code size important on web
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .small });

    // --- Compile the bridge first, it doesn't need the Zig compiler in web

    const pgen = b.dependency("pgen", .{
        .target = freestanding_target,
        .optimize = optimize,
    });
    const pgen_module = pgen.module("pgen"); // matches the name in pgen.zig's build.zig
    const compile_bridge = b.addExecutable(.{
        .name = "pgen-bridge",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bridge.zig"),
            // The bridge requires no OS environment, so freestanding
            .target = freestanding_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "pgen", .module = pgen_module },
            },
        }),
    });
    compile_bridge.entry = .disabled; // No entry symbol
    compile_bridge.rdynamic = true; // For `export fn` to be exported in WASM automatically
    const bridge = compile_bridge.getEmittedBin();

    // --- Easy part is done, now build the compiler, which must target WASI
    // const zig_dependency = b.dependency("zig", .{
    //     .target = wasi_target,
    //     .optimize = optimize,
    //     // Options borrowed from https://github.com/zigtools/playground/blob/60baeb6b2bba8686adb8557d9484688ff9106862/build.zig#L40
    //     .@"version-string" = zig_version,
    //     .@"no-lib" = true,
    //     .dev = "wasm",
    // });
    // const compiler = zig_dependency.artifact("zig").getEmittedBin();
    // // Compiler's runtime dependency LLVM compiler_rt
    // const lib_compiler_rt = b.addObject(.{
    //     .name = "compiler_rt",
    //     .root_module = b.createModule(.{
    //         .root_source_file = zig_dependency.path("lib/compiler_rt.zig"),
    //         .target = wasi_target,
    //         .optimize = optimize,
    //     }),
    // });

    // --- Create the bundle

    // --- Create the static website
    const website = b.addWriteFiles();
    _ = website.addCopyFile(bridge, "bridge.wasm");
    _ = website.addCopyDirectory(b.path("src"), "", .{ .include_extensions = &.{
        ".html",
        ".js",
        ".css",
    } });
    b.installDirectory(.{
        .source_dir = website.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "website",
    });
}

// /// Get the pinned Zig compiler version from build.zig.zon; can run comptime
// fn pinnedZig() []const u8 {
//     const zon = @import("./build.zig.zon");
//     const url = zon.dependencies.zig.url;
//     const needle = "?ref=";
//     const start = std.mem.find(u8, url, needle).? + needle.len;
//     return url[start .. std.mem.findScalarPos(u8, url, start, '#') orelse url.len];
// }
