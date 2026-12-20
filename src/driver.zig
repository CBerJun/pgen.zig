//! The driver combines all the steps of compilation and exposes a simple
//! interface for invocation.

const std = @import("std");
const pgen_core = @import("pgen_core");
const psr = @import("pgen_meta_parser");
const tokenizer_mod = @import("./tokenizer.zig");
const cst2ast = @import("./cst2ast.zig");
const explain = @import("./explain.zig");

/// Supported LR family algorithms
pub const Algorithm = enum {
    lr0,
    slr,
    lr1,
};

pub const Driver = struct {
    allocator: std.mem.Allocator,
    input: *std.Io.Reader,
    stderr: *std.Io.Writer,
    output: *std.Io.Writer,
    config: Config,

    /// OOM or IO error; errors related to the grammar itself is made human
    /// readable thru `stderr`.
    pub const Error = std.mem.Allocator.Error || std.Io.Writer.Error || error{ GrammarError, ReadFailed };

    pub const Config = struct {
        algorithm: Algorithm,
        cst_owns_token: bool,
        token_extra: []const []const u8,
        dump_cfg: bool,
        dump_states: bool,
        rr_resolver_tag: pgen_core.conflict_resolver.RRResolverTag,
        packing: pgen_core.backend.PackingTag,
        node_count_bits: u16,
        indent_spaces: u8,
        list_accepted: bool,
        prune_unreachable: bool,
    };

    pub fn init(allocator: std.mem.Allocator, input: *std.Io.Reader, stderr: *std.Io.Writer, output: *std.Io.Writer, config: Config) @This() {
        return .{
            .allocator = allocator,
            .input = input,
            .stderr = stderr,
            .output = output,
            .config = config,
        };
    }

    /// You must deinit the returned node.
    fn goCst(self: @This(), aggregator: *pgen_core.diagnostic.Aggregator) Error!psr.CstNode {
        var tokenizer: tokenizer_mod.Tokenizer = .{
            .reader = self.input,
            .payload_allocator = self.allocator,
            .scrap_allocator = self.allocator,
            .diagnostic_aggregator = aggregator,
        };
        var parser = try psr.Parser.init(self.allocator);
        defer parser.deinit(self.allocator);
        while (tokenizer.nextToken() catch |err| return switch (err) {
            error.InvalidSyntax => blk: {
                try aggregator.printDiagnostics(self.stderr);
                break :blk error.GrammarError;
            },
            else => |e| e,
        }) |token| {
            parser.feedSafe(self.allocator, token) catch |err| {
                defer token.deinit(self.allocator);
                return switch (err) {
                    error.PgenParseError => blk: {
                        try self.stderr.print("parse failed near line {} column {}\n", .{
                            // 0-indexed to 1-indexed
                            token.loc.ln + 1, token.loc.col + 1,
                        });
                        const Context = struct {
                            stderr: *std.Io.Writer,
                            write_failed: bool = false,
                            first: bool = true,

                            pub fn callback(ctx: *@This(), tag: psr.Token.Tag) bool {
                                if (ctx.first) {
                                    ctx.first = false;
                                } else {
                                    ctx.stderr.writeAll(", ") catch {
                                        ctx.write_failed = true;
                                        return false;
                                    };
                                }
                                tokenizer_mod.formatTokenTag(tag, ctx.stderr) catch {
                                    ctx.write_failed = true;
                                    return false;
                                };
                                return true;
                            }
                        };
                        // List all token tags that may follow.
                        try self.stderr.writeAll("expected ");
                        var ctx: Context = .{ .stderr = self.stderr };
                        try parser.listAccepted(self.allocator, &ctx, Context.callback);
                        if (ctx.write_failed)
                            return std.Io.Writer.Error.WriteFailed;
                        try self.stderr.writeAll(", not ");
                        try tokenizer_mod.formatToken(token, self.stderr);
                        try self.stderr.writeByte('\n');
                        break :blk error.GrammarError;
                    },
                    else => |e| e,
                };
            };
            if (token.tag == .@"$") {
                // The EOI token does not end up in the CST and needs to be freed
                // separately.
                token.deinit(self.allocator);
            }
        }
        return parser.retrieve();
    }

    pub fn go(self: @This()) Error!void {
        errdefer self.stderr.flush() catch {};
        // Prepare diagnostic aggregator
        var aggregator: pgen_core.diagnostic.Aggregator = .withLogging(self.allocator);
        defer aggregator.deinit();
        var cfg_managed, var symbol_spec, var sym_diagnostic, const conflict_resolver = blk: {
            var cst = try self.goCst(&aggregator);
            defer cst.deinit(self.allocator);
            var ast = cst2ast.EbnfManaged.fromCst(cst, self.allocator, self.allocator, &aggregator, self.config.rr_resolver_tag) catch |err| return switch (err) {
                error.Cst2AstSemanticError => blk2: {
                    try aggregator.printDiagnostics(self.stderr);
                    break :blk2 error.GrammarError;
                },
                else => |e| e,
            };
            defer ast.deinit();
            var sym_diagnostic = ast.ownedSymDiagnostic();
            const conflict_resolver = ast.ownedConflictResolver();
            var conflict_resolver_var: pgen_core.conflict_resolver.Resolver = if (conflict_resolver) |x| x else undefined;
            const cfg_managed = try pgen_core.ast2cfg.CfgManaged.fromAst(
                ast.symbol_spec,
                ast.productions,
                &sym_diagnostic,
                if (conflict_resolver) |_| &conflict_resolver_var else null,
                &ast.pool,
                self.config.prune_unreachable,
                self.allocator,
                self.allocator,
            );
            // We must retain symbol_spec because CFG's is derived from the AST's.
            break :blk .{
                cfg_managed,
                ast.ownedSymbolSpec(),
                sym_diagnostic,
                if (conflict_resolver) |_| conflict_resolver_var else null,
            };
        };
        defer symbol_spec.deinit(self.allocator);
        defer sym_diagnostic.deinit();
        defer {
            if (conflict_resolver) |c| {
                var conflict_resolver_var = c;
                conflict_resolver_var.deinit();
            }
        }
        defer cfg_managed.deinit();

        if (self.config.dump_cfg)
            try explain.cfg(self.allocator, self.stderr, cfg_managed.symbol_spec, cfg_managed.productions, sym_diagnostic);

        var compact_items = try pgen_core.lr0.CompactItems.init(cfg_managed.symbol_spec, cfg_managed.productions, self.allocator);
        defer compact_items.deinit();
        var zig_emitter: pgen_core.backend.ZigEmitter = .init(self.output, self.config.indent_spaces);
        var parser_skeleton: pgen_core.backend.ParserSkeleton = .init(&zig_emitter, .{
            .token_extra = self.config.token_extra,
            .cst_owns_token = self.config.cst_owns_token,
            .node_count_bits = self.config.node_count_bits,
            .list_accepted = self.config.list_accepted,
        });
        const has_cr_runtime = conflict_resolver != null;

        switch (self.config.algorithm) {
            // Trick to force `algo` to be comptime available.
            inline .lr0, .slr => |algo| {
                // LR(0) family
                var ds: pgen_core.lr0.DataStructures(false) = .{
                    .allocator = self.allocator,
                    .symbol_spec = cfg_managed.symbol_spec,
                    .productions = cfg_managed.productions,
                    .lr0_compact_items = undefined,
                };
                defer ds.deinit();
                const tarjan = try ds.getFirstTarjan();
                const first_reachability = try ds.getFirstReachability();
                switch (has_cr_runtime) {
                    // Well, the trick again.
                    inline else => |has_cr| {
                        switch (self.config.packing) {
                            inline else => |packing| {
                                try self.goLr0(algo, has_cr, packing, conflict_resolver, &parser_skeleton, &ds, &cfg_managed, compact_items, tarjan, first_reachability, sym_diagnostic);
                            },
                        }
                    },
                }
            },
            .lr1 => {
                // Set fg_record_edge_item to true, so that we only ever construct
                // one `lr0.FirstGraph` during LR(1).
                var ds: pgen_core.lr0.DataStructures(true) = .{
                    .allocator = self.allocator,
                    .symbol_spec = cfg_managed.symbol_spec,
                    .productions = cfg_managed.productions,
                    .lr0_compact_items = compact_items,
                };
                defer ds.deinit();
                const tarjan = try ds.getFirstTarjan();
                const first_reachability = try ds.getFirstReachability();
                var lr0_automaton = try pgen_core.lr0.Automaton.fromCfg(cfg_managed.symbol_spec, cfg_managed.productions, compact_items, tarjan, first_reachability, self.allocator);
                defer lr0_automaton.deinit();
                const lr0_nullable = try ds.getNullable();
                const lr0_first = try ds.getFirstSet();
                var suffix_first = try pgen_core.lr1.SuffixFirst.init(compact_items, cfg_managed.symbol_spec.terminals.count, lr0_nullable, lr0_first, self.allocator);
                defer suffix_first.deinit(self.allocator);
                var suffix_nullable = try pgen_core.lr1.SuffixNullable.init(compact_items, lr0_nullable, self.allocator);
                defer suffix_nullable.deinit(self.allocator);
                const first_graph = try ds.getFirstGraph();
                switch (has_cr_runtime) {
                    // Well, the trick again.
                    inline else => |has_cr| {
                        switch (self.config.packing) {
                            inline else => |packing| {
                                try self.goLr1(has_cr, packing, conflict_resolver, &parser_skeleton, &cfg_managed, lr0_automaton, compact_items, suffix_first, suffix_nullable, first_graph, tarjan, first_reachability, sym_diagnostic);
                            },
                        }
                    },
                }
            },
        }
        try self.output.flush();
    }

    const conflict_error_message = "table gen conflict: grammar is ambiguous or not compatible with the selected algorithm\n";

    /// This exists so we don't have a too-deep indent level
    /// Note that this function will be expanded several times during comptime
    /// evaluation! So put minimal logic here to reduce code size.
    fn goLr0(
        self: @This(),
        comptime algo: Algorithm,
        comptime has_cr: bool,
        comptime packing: pgen_core.backend.PackingTag,
        conflict_resolver: anytype,
        parser_skeleton: *pgen_core.backend.ParserSkeleton,
        ds: *pgen_core.lr0.DataStructures(false),
        cfg_managed: *pgen_core.ast2cfg.CfgManaged,
        compact_items: pgen_core.lr0.CompactItems,
        tarjan: pgen_core.digraph.TarjanSccResult(pgen_core.sym.Nonterminals.Id),
        first_reachability: pgen_core.digraph.ReachDpResult(pgen_core.sym.Nonterminals.Id),
        sym_diagnostic: pgen_core.sym.DiagnosticInfo,
    ) Error!void {
        const cr_passed = if (has_cr) conflict_resolver.? else {};
        const ConflictResolver = @TypeOf(cr_passed);
        const StateId = pgen_core.lr0.InternedStates.Id;
        const goto_handler = if (packing == .@"packed") pgen_core.backend.PackerGotoHandler(StateId){} else pgen_core.backend.SwitchGotoHandler(StateId){};
        const GotoHandler = @TypeOf(goto_handler);
        var backend = if (algo == .lr0) pgen_core.backend.Lr0Backend(ConflictResolver, GotoHandler){
            .skeleton = parser_skeleton,
            .goto_handler = goto_handler,
            .conflict_resolver = cr_passed,
            .action_packing = packing,
        } else blk: {
            const follow_set = try ds.getFollowSet();
            break :blk pgen_core.backend.SlrBackend(ConflictResolver, GotoHandler){
                .skeleton = parser_skeleton,
                .follow_sets = &follow_set,
                .goto_handler = goto_handler,
                .conflict_resolver = cr_passed,
                .action_packing = packing,
            };
        };
        defer backend.free();
        pgen_core.lr0.lr0(
            cfg_managed.symbol_spec,
            cfg_managed.productions,
            compact_items,
            tarjan,
            first_reachability,
            @TypeOf(backend),
            &backend,
            self.allocator,
            null,
            self.config.dump_states,
        ) catch |err| return switch (err) {
            error.LrConflict => blk: {
                try self.stderr.writeAll(conflict_error_message);
                // All our backends have `conflict_handler`, and the report is
                // allocated by the allocator we pass into `lr0.lr0()`.
                var cr = backend.conflict_handler.getOwnedReport().?;
                defer cr.free(self.allocator);
                try explain.conflictLr0(
                    self.allocator,
                    self.stderr,
                    cfg_managed.symbol_spec,
                    cfg_managed.productions,
                    sym_diagnostic,
                    cr,
                );
                break :blk error.GrammarError;
            },
            else => |e| e,
        };
    }

    fn goLr1(
        self: @This(),
        comptime has_cr: bool,
        comptime packing: pgen_core.backend.PackingTag,
        conflict_resolver: anytype,
        parser_skeleton: *pgen_core.backend.ParserSkeleton,
        cfg_managed: *pgen_core.ast2cfg.CfgManaged,
        lr0_automaton: pgen_core.lr0.Automaton,
        compact_items: pgen_core.lr0.CompactItems,
        suffix_first: pgen_core.lr1.SuffixFirst,
        suffix_nullable: pgen_core.lr1.SuffixNullable,
        first_graph: pgen_core.lr0.FirstGraph(true),
        first_tarjan: pgen_core.digraph.TarjanSccResult(pgen_core.sym.Nonterminals.Id),
        first_reachability: pgen_core.digraph.ReachDpResult(pgen_core.sym.Nonterminals.Id),
        sym_diagnostic: pgen_core.sym.DiagnosticInfo,
    ) Error!void {
        const cr_passed = if (has_cr) conflict_resolver.? else {};
        const ConflictResolver = @TypeOf(cr_passed);
        const StateId = pgen_core.lr1.InternedStates.Id;
        const goto_handler = if (packing == .@"packed") pgen_core.backend.PackerGotoHandler(StateId){} else pgen_core.backend.SwitchGotoHandler(StateId){};
        const GotoHandler = @TypeOf(goto_handler);
        var backend = pgen_core.backend.CanonicalLr1Backend(ConflictResolver, GotoHandler){
            .skeleton = parser_skeleton,
            .goto_handler = goto_handler,
            .conflict_resolver = cr_passed,
            .action_packing = packing,
        };
        defer backend.free();
        pgen_core.lr1.lr1(
            cfg_managed.symbol_spec,
            cfg_managed.productions,
            lr0_automaton,
            compact_items,
            suffix_first,
            suffix_nullable,
            first_graph,
            first_tarjan,
            first_reachability,
            @TypeOf(backend),
            &backend,
            self.allocator,
            self.config.dump_states,
        ) catch |err| return switch (err) {
            error.LrConflict => blk: {
                try self.stderr.writeAll(conflict_error_message);
                var cr = backend.conflict_handler.getOwnedReport().?;
                defer cr.deinit(self.allocator);
                try explain.conflictLr1(
                    self.allocator,
                    self.stderr,
                    cfg_managed.symbol_spec,
                    cfg_managed.productions,
                    sym_diagnostic,
                    cr,
                );
                break :blk error.GrammarError;
            },
            else => |e| e,
        };
    }
};
