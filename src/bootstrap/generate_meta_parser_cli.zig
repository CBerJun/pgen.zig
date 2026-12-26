//! Entry point for build step `zig build generate-meta-parser`.
//! Not really part of the bootstrapping process but related, so put here.
//! It also needs to be in sync with generate_meta_parser.zig (e.g. if we
//! switch to another LR algorithm, then both files must change).
//!
//! Usage: <input grammar path> <output meta parser .zig path>

const std = @import("std");
const builtin = @import("builtin");
// We need an existing meta parser for this, so the entire pgen is available.
const pgen = @import("pgen");
const meta_skeleton = @import("./meta_skeleton.zig");

var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});

const BUFFER_SIZE = 4096;

pub fn main(init: std.process.Init) u8 {
    // Setup allocator (see https://ziglang.org/download/0.14.0/release-notes.html#SmpAllocator)
    const gpa, const is_debug = gpa: {
        if (builtin.target.os.tag == .wasi) break :gpa .{ std.heap.wasm_allocator, false };
        break :gpa switch (builtin.mode) {
            .debug, .safe => .{ safe_allocator.allocator(), true },
            .fast, .small => .{ std.heap.smp_allocator, false },
        };
    };
    defer if (is_debug) {
        std.debug.assert(safe_allocator.deinit() == 0);
    };

    const stderr_file = std.Io.File.stderr();
    const stderr_buffer = gpa.alloc(u8, BUFFER_SIZE) catch {
        stderr_file.writeStreamingAll(init.io, "out of memory!\n") catch {};
        return 1;
    };
    defer gpa.free(stderr_buffer);
    var stderr_writer = stderr_file.writer(init.io, stderr_buffer);
    const stderr = &stderr_writer.interface;
    defer stderr.flush() catch {};

    var aggregator: pgen.diagnostic.Aggregator = .withLogging(gpa);
    defer {
        aggregator.printDiagnostics(stderr) catch {};
        aggregator.deinit();
    }

    // Minimal CLI parsing
    var iterator = init.minimal.args.iterateAllocator(gpa) catch {
        aggregator.add(.fatal, "out of memory to parse CLI", .{});
        return 1;
    };
    defer iterator.deinit();
    if (!iterator.skip()) {
        aggregator.add(.fatal, "expected argv[0] to exist", .{});
        return 1;
    }
    const in_path = iterator.next() orelse {
        aggregator.add(.fatal, "expected argv[1] to be input grammar path", .{});
        return 1;
    };
    const out_path = iterator.next() orelse {
        aggregator.add(.fatal, "expected argv[2] to be output Zig path", .{});
        return 1;
    };
    if (iterator.next() != null) {
        aggregator.add(.fatal, "too many CLI arguments", .{});
        return 1;
    }

    const in_file = std.Io.Dir.cwd().openFile(init.io, in_path, .{ .allow_directory = false }) catch |err| {
        aggregator.add(.fatal, "failed to open in file: {s}", .{@errorName(err)});
        return 1;
    };
    defer in_file.close(init.io);

    const out_file = std.Io.Dir.cwd().createFile(init.io, out_path, .{}) catch |err| {
        aggregator.add(.fatal, "failed to open out file: {s}", .{@errorName(err)});
        return 1;
    };
    defer out_file.close(init.io);

    // Prepare buffered readers/writers
    const read_buffer = gpa.alloc(u8, BUFFER_SIZE) catch {
        aggregator.add(.fatal, "out of memory for in buffer", .{});
        return 1;
    };
    defer gpa.free(read_buffer);
    var in_file_reader = in_file.reader(init.io, read_buffer);
    const reader = &in_file_reader.interface;
    const write_buffer = gpa.alloc(u8, BUFFER_SIZE) catch {
        aggregator.add(.fatal, "out of memory for out buffer", .{});
        return 1;
    };
    defer gpa.free(write_buffer);
    var out_file_writer = out_file.writer(init.io, write_buffer);
    const writer = &out_file_writer.interface;

    const driver: pgen.driver.Driver = .init(gpa, reader, stderr, writer, .{
        .algorithm = .slr,
        .cst_owns_token = meta_skeleton.cst_owns_token,
        .token_extra = meta_skeleton.token_extra,
        .dump_cfg = false,
        .dump_states = false,
        .packing = .@"packed",
        .rr_resolver_tag = .graph_scan, // doesn't matter, meta grammar is conflict-free
        .node_count_bits = meta_skeleton.node_count_bits,
        .indent_spaces = 4, // doesn't really matter
        .list_accepted = meta_skeleton.list_accepted,
        .prune_unreachable = false, // meta grammar has no unreachable to prune
    });
    driver.go() catch |err| {
        if (err != error.GrammarError) {
            // `GrammarError` is already logged.
            aggregator.add(.fatal, "parser generation failed: {s}", .{@errorName(err)});
        }
        return 1;
    };
    return 0;
}
