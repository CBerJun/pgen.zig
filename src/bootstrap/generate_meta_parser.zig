//! Generates the meta parser from the meta CFG.
const std = @import("std");
const pgen_core = @import("pgen_core");
const meta_cfg = @import("pgen_meta_cfg");

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    const allocator = gpa.allocator();
    defer _ = gpa.deinit();

    var arg_it = try init.minimal.args.iterateAllocator(allocator);
    defer arg_it.deinit();
    std.debug.assert(arg_it.skip());
    const out_file_name = arg_it.next() orelse fatal("expected one argument (out file)", .{});
    const file = try std.Io.Dir.cwd().createFile(init.io, out_file_name, .{});
    defer file.close(init.io);

    var ds: pgen_core.lr0.DataStructures(false) = .{
        .allocator = allocator,
        .symbol_spec = meta_cfg.meta_symbol_spec,
        .productions = meta_cfg.meta_productions,
        .lr0_compact_items = undefined,
    };
    defer ds.deinit();

    const follow_set = try ds.getFollowSet();
    const tarjan = try ds.getFirstTarjan();
    const reachability = try ds.getFirstReachability();

    var compact_items = try pgen_core.lr0.CompactItems.init(meta_cfg.meta_symbol_spec, meta_cfg.meta_productions, allocator);
    defer compact_items.deinit();

    var out_buffer: [512]u8 = undefined;
    var out_writer = file.writer(init.io, &out_buffer);
    const writer = &out_writer.interface;

    var zig_emitter: pgen_core.backend.ZigEmitter = .init(writer, 4);
    var parser_skeleton: pgen_core.backend.ParserSkeleton = .init(&zig_emitter, .{
        .token_extra = &.{
            "payload: union {",
            "    word: []const u8,",
            "    str: struct {",
            "        content: []const u8,",
            "        suffix: []const u8,",
            "    },",
            "    none: void,",
            "},",
            "loc: Loc,",
            "",
            "/// `ln` and `col` are 0-indexed.",
            "pub const Loc = struct {",
            "    ln: usize,",
            "    col: usize,",
            "",
            "    pub const start: @This() = .{.ln = 0, .col = 0};",
            "};",
            "",
            "pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {",
            "    switch (self.tag) {",
            "        .WORD => allocator.free(self.payload.word),",
            "        .STRING => {",
            "            allocator.free(self.payload.str.content);",
            "            allocator.free(self.payload.str.suffix);",
            "        },",
            "        else => {},",
            "    }",
            "}",
        },
        .cst_owns_token = true,
        // pgen will not work if anything exceeds u32 range since we
        // extensively use u32 type in source code (e.g. terminal count).
        .node_count_bits = 32,
        // We need `Parser.listAccepted` for fancy parse error diagnostic.
        .list_accepted = true,
    });
    var backend: pgen_core.backend.SlrBackend(
        // Meta parser currently does not need conflict resolution
        void,
        pgen_core.backend.PackerGotoHandler(pgen_core.lr0.InternedStates.Id),
    ) = .{
        .skeleton = &parser_skeleton,
        .follow_sets = &follow_set,
        .conflict_resolver = {},
        .goto_handler = .{},
        .action_packing = .@"packed",
    };
    defer backend.free();
    try pgen_core.lr0.lr0(
        meta_cfg.meta_symbol_spec,
        meta_cfg.meta_productions,
        compact_items,
        tarjan,
        reachability,
        @TypeOf(backend),
        &backend,
        allocator,
        null,
        false,
    );
    try writer.flush();
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}
