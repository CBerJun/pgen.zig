//! Build pgen.zig's web demo. Requires Node.js `node` and `npx` on PATH.
//! TODO: custom node/npx path.
const std = @import("std");
const builtin = @import("builtin");

// Zig compiler's own build script can only be safely compiled by the matching
// Zig version, since Zig is not backward-compatible.
comptime {
    const pinned = std.SemanticVersion.parse(pinnedZig()) catch unreachable;
    if (builtin.zig_version.major != pinned.major or builtin.zig_version.minor != pinned.minor) {
        @compileError("pinned Zig " ++ pinned ++ " may not be safely compiled by host Zig " ++ builtin.zig_version_string);
    }
}

const NODE = "node";
const NPX = "npx";

pub fn build(b: *std.Build) void {
    const zig_version = pinnedZig();

    // The web demo must target WASM.
    const wasi_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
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
    const zig_dependency = b.dependency("zig", .{
        .target = wasi_target,
        .optimize = optimize,
        // Options borrowed from https://github.com/zigtools/playground/blob/60baeb6b2bba8686adb8557d9484688ff9106862/build.zig#L40
        .@"version-string" = zig_version,
        .@"no-lib" = true,
        .dev = "wasm",
    });
    const compiler = zig_dependency.artifact("zig").getEmittedBin();
    // Compiled programs' runtime dependency `compiler_rt`
    const compile_compiler_rt = b.addObject(.{
        .name = "compiler_rt",
        .root_module = b.createModule(.{
            .root_source_file = zig_dependency.path("lib/compiler_rt.zig"),
            .target = wasi_target,
            .optimize = optimize,
        }),
    });
    const compiler_rt_o = compile_compiler_rt.getEmittedBin();

    // --- Create the bundle
    // We pack all the heavy things for transportation. The bundle is a gzipped
    // custom binary blob.
    const run_pack_js = b.addSystemCommand(&.{NODE});
    run_pack_js.addFileArg(b.path("script/pack.mjs"));
    // +++ Arguments to pack.mjs:
    run_pack_js.addFileArg(bridge);
    run_pack_js.addFileArg(compiler);
    run_pack_js.addFileArg(compiler_rt_o);
    // The script is also responsible for packing in the entire Zig std lib tree.
    // It might leave out some files since we don't need them.
    run_pack_js.addDirectoryArg2(zig_dependency.path("lib/std"), .{});
    // +++
    const bundle = run_pack_js.addOutputFileArg2("bundle.gz", .{});
    // We have to inform zig build of any dependencies of pack.mjs, if it uses
    // any in the future.

    // --- Bundle the JS files (including Node dependencies) for browser (rollup)
    const run_rollup = b.addSystemCommand(&.{ NPX, "rollup" });
    run_rollup.addFileArg(b.path("src/pgen-demo.js"));
    run_rollup.addArg("-f");
    run_rollup.addArg("iife");
    run_rollup.addArg("-p");
    run_rollup.addArg("@rollup/plugin-node-resolve");
    run_rollup.addArg("--output.name");
    run_rollup.addArg("pgenDemo");
    run_rollup.addArg("-o");
    const bundle_js = run_rollup.addOutputFileArg2("pgen-demo.bundle.js", .{});

    // --- Create the static website
    const website_dir = b.addWriteFiles();
    // Copy static sources, and everything else is in the bundle
    _ = website_dir.addCopyFile(bundle, "bundle.gz");
    _ = website_dir.addCopyFile(bundle_js, "pgen-demo.bundle.js");
    // Template main is compiled at website runtime
    _ = website_dir.addCopyFile(b.path("src/template_main.zig"), "template_main.zig");
    _ = website_dir.addCopyDirectory(b.path("src"), "", .{
        .include_extensions = &.{
            ".html",
            ".css",
            // .js are bundled already
        },
    });
    b.installDirectory(.{
        .source_dir = website_dir.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "website",
    });

    // --- Convenient serve step
    const serve_step = b.step("serve", "serve the website on localhost:8000");
    const run_serve_js = b.addSystemCommand(&.{NODE});
    run_serve_js.addFileArg(b.path("script/serve.mjs"));
    run_serve_js.addDirectoryArg2(website_dir.getDirectory(), .{});
    serve_step.dependOn(&run_serve_js.step);
}

/// Get the pinned Zig compiler version from build.zig.zon; can run comptime
fn pinnedZig() []const u8 {
    const zon = @import("./build.zig.zon");
    const url = zon.dependencies.zig.url;
    const needle = "?ref=";
    const start = std.mem.find(u8, url, needle).? + needle.len;
    return url[start .. std.mem.findScalarPos(u8, url, start, '#') orelse url.len];
}
