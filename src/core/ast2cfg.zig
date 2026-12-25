//! Convert EBNF AST to CFG.

// Internal details:
// The trivial way is to add an auxiliary nonterminal for every used AST node
// that is not already a nonterminal or terminal; but we can definitely
// optimize away some of these auxiliary nonterminals (aux nt). Example:
//
// ```text
// a: X Y | Z X
// b: X Y | Y
// ```
//
// Without optimization, we'd create auxiliary nonterminals for "X Y", "Z X",
// "X Y | Z X" and "X Y | Y", when only the one for "X Y" is somewhat
// necessary (otherwise we must repeat "X Y" twice in CFG).
//
// There are mainly two types of nodes which allow optimization *on its children*:
// `.zero_or_more` and `.choose`. A `.zero_or_more` having a `.concat` operand
// allows the `.concat` to introduce no aux nt. A `.choose` allows its children
// that are not a repeat node (`.zero_or_more` or `.one_or_more`) to introduce
// no aux nt. We don't handle recursive `.choose` since the AST interning
// should have normalized (flattened) it.
//
// The entire right-sand-side expression of a production can also be optimized,
// even if that RHS expression is a repeat node.
//
// We do 2 passes. In pass 1, determine how many times each interned AST node
// gets used (on the right hand side of an EBNF production). In pass 2, we
// actually convert, making sure not to introduce aux nts for nodes that have
// only 1 use, AND meet the above condition. (If an expression has 2+ uses,
// it's better to give it an aux so that we don't repeat work.)

const std = @import("std");
const cfg = @import("./cfg.zig");
const ast = @import("./ast.zig");
const sym = @import("./sym.zig");
const diagnostic = @import("./diagnostic.zig");
const cr = @import("./conflict_resolver.zig");

/// Managed CFG form with an arena allocator owning all memory of `productions`.
/// The `symbol_spec` is *derived* from the given symbol spec and is considered
/// to be borrowed/shared.
pub const CfgManaged = struct {
    symbol_spec: sym.SymbolSpec,
    productions: cfg.CfgProductions,
    arena: *std.heap.ArenaAllocator,
    /// Owner of `arena`.
    allocator: std.mem.Allocator,

    /// `sym_diagnostic` and `conflict_resolver` are modified *in place* if given.
    pub fn fromAst(symbol_spec: sym.SymbolSpec, productions: ast.EbnfProductions, sym_diagnostic: ?*sym.DiagnosticInfo, conflict_resolver: ?*cr.Resolver, pool: *ast.ExprPool, prune_unreachable: bool, aggregator: *diagnostic.Aggregator, allocator: std.mem.Allocator, scrap_allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        var arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(allocator);
        errdefer {
            arena.deinit();
            allocator.destroy(arena);
        }
        const new_symbol_spec, const cfg_productions = try astToCfg(symbol_spec, productions, sym_diagnostic, conflict_resolver, pool, prune_unreachable, aggregator, arena.allocator(), scrap_allocator);
        return .{
            .symbol_spec = new_symbol_spec,
            .productions = cfg_productions,
            .arena = arena,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *@This()) void {
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.* = undefined;
    }
};

/// Converts AST to CFG.
const AstToCfg = struct {
    symbol_spec: sym.SymbolSpec,
    productions: ast.EbnfProductions,
    sym_diagnostic: ?*sym.DiagnosticInfo,
    conflict_resolver: ?*cr.Resolver,
    pool: *ast.ExprPool,
    prune_unreachable: bool,
    /// Used to report unproductive or unreachable (only if `prune_unreachable`)
    /// nonterminals.
    aggregator: *diagnostic.Aggregator,

    allocator: std.mem.Allocator,
    scrap_allocator: std.mem.Allocator,
    epoch: ast.ExprPool.Epoch,
    aux_nt: sym.Nonterminals.Id,
    pm: ProductionsManager,
    /// Stack for pass 2.
    stack: std.ArrayList(Frame),

    /// Some rules about stack and frame:
    /// 1. `.terminal` and `.nonterminal` are never visited.
    /// 2. Each unique `ast.Expr` is visited at most once. That is,
    /// the `Frame{.expr = E, .i = 0, .target = anything}` can only appear
    /// once in stack throughout the conversion.
    const Frame = struct {
        expr: *const ast.Expr,
        i: usize,
        /// Target nonterminal to receive this expression.
        target: sym.Nonterminals.Id,
    };

    /// Regarding productions:
    /// A production is removed either because its RHS uses unproductive nts or
    /// because its LHS nt is unreachable. In both cases, reporting the nts is
    /// enough; so we don't include the productions in report. The nts refer to
    /// IDs BEFORE PRUNING THEM.
    pub fn init(symbol_spec: sym.SymbolSpec, productions: ast.EbnfProductions, sym_diagnostic: ?*sym.DiagnosticInfo, conflict_resolver: ?*cr.Resolver, pool: *ast.ExprPool, prune_unreachable: bool, aggregator: *diagnostic.Aggregator, allocator: std.mem.Allocator, scrap_allocator: std.mem.Allocator) @This() {
        return .{
            .symbol_spec = symbol_spec,
            .productions = productions,
            .sym_diagnostic = sym_diagnostic,
            .conflict_resolver = conflict_resolver,
            .pool = pool,
            .prune_unreachable = prune_unreachable,
            .aggregator = aggregator,
            .allocator = allocator,
            .scrap_allocator = scrap_allocator,
            .epoch = pool.obtainEpoch(),
            .aux_nt = symbol_spec.nonterminals.count,
            .pm = .{ .allocator = allocator },
            .stack = .empty,
        };
    }

    pub fn deinit(self: *@This()) void {
        self.pm.deinit();
        self.stack.deinit(self.scrap_allocator);
    }

    /// Pass 1: count number of uses of each expression (just a DFS)
    pub fn pass1(self: *@This()) std.mem.Allocator.Error!void {
        var stack: std.ArrayList(struct {
            expr: *const ast.Expr,
            i: usize,
        }) = .empty;
        defer stack.deinit(self.scrap_allocator);
        for (self.productions[0..self.symbol_spec.nonterminals.count]) |rhs| {
            try stack.append(self.scrap_allocator, .{ .expr = rhs, .i = 0 });
            while (stack.pop()) |frame| {
                const entry = self.pool.getEntry(frame.expr);
                if (entry.epoch != self.epoch) { // Stale result from another call, re-init
                    entry.uses = 0;
                    entry.epoch = self.epoch;
                }
                if (frame.i == 0)
                    // First time visiting
                    entry.uses += 1;
                switch (frame.expr.*) {
                    .nonterminal, .terminal, .epsilon => {},
                    .zero_or_more, .one_or_more => |sub_expr| {
                        try stack.append(self.scrap_allocator, .{ .expr = sub_expr, .i = 0 });
                    },
                    .concat, .choose => |sub_exprs| {
                        if (frame.i + 1 < sub_exprs.len) // Prep for next child
                            try stack.append(self.scrap_allocator, .{ .expr = frame.expr, .i = frame.i + 1 });
                        try stack.append(self.scrap_allocator, .{ .expr = sub_exprs[frame.i], .i = 0 });
                    },
                }
            }
        }
    }

    /// Pass 2: actually convert
    pub fn pass2(self: *@This()) std.mem.Allocator.Error!void {
        for (0..self.symbol_spec.nonterminals.count) |lhs| {
            try self.processEbnfProduction(@intCast(lhs), self.productions[lhs]);
        }
    }

    fn oneUse(self: *@This(), node: *const ast.Expr) bool {
        // `uses` could be 0, but that also indicates we shouldn't optimize
        return self.pool.getEntry(node).uses == 1;
    }

    /// Expect `target` already assigned to in the result `pm` after visiting.
    fn push(self: *@This(), node: *const ast.Expr, target: sym.Nonterminals.Id) std.mem.Allocator.Error!void {
        return switch (node.*) {
            .terminal => |t| self.pm.add(target, &.{.{ .terminal = t }}),
            .nonterminal => |nt| self.pm.add(target, &.{.{ .nonterminal = nt }}),
            else => self.stack.append(self.scrap_allocator, .{ .expr = node, .i = 0, .target = target }),
        };
    }

    /// Expect `getSymbol(target)` to be available after visiting.
    fn pushWithAux(self: *@This(), node: *const ast.Expr) std.mem.Allocator.Error!void {
        return switch (node.*) {
            .terminal, .nonterminal => {},
            else => {
                // `uses` gets set to 0 as a way to indicate `converted_nt` is already set.
                const entry = self.pool.getEntry(node);
                if (entry.uses == 0)
                    return;
                entry.uses = 0;
                entry.converted_nt = self.aux_nt;
                try self.stack.append(self.scrap_allocator, .{ .expr = node, .i = 0, .target = entry.converted_nt });
                self.aux_nt += 1;
            },
        };
    }

    /// Get converted symbol of an expression assuming it's either a `.terminal`,
    /// or its `converted_nt` is set.
    fn getSymbol(self: *@This(), interned_expr: *const ast.Expr) cfg.Symbol {
        return switch (interned_expr.*) {
            .terminal => |t| .{ .terminal = t },
            .nonterminal => |nt| .{ .nonterminal = nt },
            else => blk: {
                const entry = self.pool.getEntry(interned_expr);
                std.debug.assert(entry.uses == 0);
                break :blk .{ .nonterminal = entry.converted_nt };
            },
        };
    }

    /// `getSymbol(rhs)` must be available.
    fn addProductionByAux(self: *@This(), lhs: sym.Nonterminals.Id, rhs: *const ast.Expr) std.mem.Allocator.Error!void {
        return self.pm.add(lhs, &.{self.getSymbol(rhs)});
    }

    fn pushNextStage(self: *@This(), frame: Frame) std.mem.Allocator.Error!void {
        return self.stack.append(self.scrap_allocator, .{ .expr = frame.expr, .i = frame.i + 1, .target = frame.target });
    }

    fn processEbnfProduction(self: *@This(), lhs: sym.Nonterminals.Id, rhs: *const ast.Expr) std.mem.Allocator.Error!void {
        if (rhs.* == .epsilon) {
            try self.pm.add(lhs, &.{});
            return;
        }
        const rhs_1use = self.oneUse(rhs);
        // The initial frame, only directly assign (optimize) if `rhs_1use`.
        try if (rhs_1use) self.push(rhs, lhs) else self.pushWithAux(rhs);
        while (self.stack.pop()) |frame| {
            const entry = self.pool.getEntry(frame.expr);
            std.debug.assert(entry.epoch == self.epoch);
            switch (entry.expr) {
                .epsilon => try self.pm.add(frame.target, &.{}),
                // We never push them onto stack.
                .terminal, .nonterminal => unreachable,
                .one_or_more => |opr| {
                    // No need to special case `opr == .epsilon`, since
                    // AST should've converted that to just `.epsilon`.
                    if (frame.i == 0) {
                        // Entering: parse subexpression into nt
                        try self.pushNextStage(frame);
                        try self.pushWithAux(opr);
                    } else {
                        std.debug.assert(frame.i == 1);
                        // Exiting: add productions
                        const opr_nt = self.getSymbol(opr);
                        // L: X+ => L: X and L: L X.
                        try self.pm.add(frame.target, &.{opr_nt});
                        // THIS ONLY WORKS IF `frame.target` EXCLUSIVELY EXPANDS
                        // TO THIS `.one_or_more` node.
                        try self.pm.add(frame.target, &.{ .{ .nonterminal = frame.target }, opr_nt });
                    }
                },
                .concat => |operands| {
                    if (frame.i < operands.len) {
                        // Still has subnode to be converted: convert one
                        // No need to special case `operands[frame.i] == .epsilon`, since
                        // AST should've removed that from `operands`.
                        try self.pushNextStage(frame);
                        try self.pushWithAux(operands[frame.i]);
                    } else {
                        std.debug.assert(frame.i == operands.len);
                        // Exiting: combine everything to create productions
                        const x = try self.allocator.alloc(cfg.Symbol, operands.len);
                        errdefer self.allocator.free(x);
                        for (operands, 0..) |opr, i|
                            x[i] = self.getSymbol(opr);
                        try self.pm.addSlice(frame.target, x);
                    }
                },
                .zero_or_more => |opr| {
                    // `uses` could be 0, but that also indicates we shouldn't
                    // optimize :)
                    if (opr.* == .concat and self.oneUse(opr)) {
                        // Optimizable: no new aux nt for operand.
                        if (frame.i < opr.concat.len) {
                            // Still has subnode to be converted: convert one
                            // Note we don't introduce a frame for the `.concat` node.
                            // No need to special case `opr.concat[frame.i] == .epsilon`, since
                            // AST should've removed that from `opr.concat`.
                            try self.pushNextStage(frame);
                            try self.pushWithAux(opr.concat[frame.i]);
                        } else {
                            std.debug.assert(frame.i == opr.concat.len);
                            // Exiting: combine everything to create productions
                            // L: (A B C)* => L: epsilon and L: L A B C.
                            try self.pm.add(frame.target, &.{});
                            const x = try self.allocator.alloc(cfg.Symbol, opr.concat.len + 1);
                            errdefer self.allocator.free(x);
                            // THIS ONLY WORKS IF `frame.target` EXCLUSIVELY EXPANDS
                            // TO THIS `.zero_or_more` node.
                            x[0] = .{ .nonterminal = frame.target };
                            for (opr.concat, 1..) |sub_opr, i|
                                x[i] = self.getSymbol(sub_opr);
                            try self.pm.addSlice(frame.target, x);
                        }
                    } else {
                        // Normal non-optimized route.
                        if (frame.i == 0) {
                            // Entering: new aux nt for operand
                            // No need to special case `opr == .epsilon`, since
                            // AST should've converted that into just `.epsilon`.
                            try self.pushNextStage(frame);
                            try self.pushWithAux(opr);
                        } else {
                            std.debug.assert(frame.i == 1);
                            // Exiting: add productions
                            // L: X* => L: epsilon and L: L X.
                            try self.pm.add(frame.target, &.{});
                            // THIS ONLY WORKS IF `frame.target` EXCLUSIVELY EXPANDS
                            // TO THIS `.zero_or_more` node.
                            try self.pm.add(frame.target, &.{ .{ .nonterminal = frame.target }, self.getSymbol(opr) });
                        }
                    }
                },
                .choose => |operands| {
                    if (frame.i > 0) {
                        // Cleanup previously visited node.
                        // If previous subnode is not directly assigned, need to
                        // add production.
                        const sub_expr = operands[frame.i - 1];
                        if (sub_expr.* != .epsilon and !self.oneUse(sub_expr))
                            try self.addProductionByAux(frame.target, sub_expr);
                    }
                    if (frame.i < operands.len) {
                        // Still has subnode to be converted: convert one
                        // Directly assign if it has only 1 use.
                        try self.pushNextStage(frame);
                        const sub_expr = operands[frame.i];
                        if (sub_expr.* == .epsilon) {
                            try self.pm.add(frame.target, &.{});
                        } else if (self.oneUse(sub_expr) and sub_expr.* != .zero_or_more and sub_expr.* != .one_or_more) {
                            // Direct assign, but only if subexpression is not
                            // a repeat node. The repeat nodes assume their target
                            // exclusively expands to the repeat.
                            try self.push(sub_expr, frame.target);
                        } else {
                            try self.pushWithAux(sub_expr);
                        }
                    } else {
                        std.debug.assert(frame.i == operands.len);
                        // Exiting: we are done
                    }
                },
            }
        }
        if (!rhs_1use)
            try self.addProductionByAux(lhs, rhs);
    }

    /// Lastly, sort production list and generate the pact representation.
    pub fn getResult(self: *@This()) std.mem.Allocator.Error!struct { sym.SymbolSpec, cfg.CfgProductions } {
        const productivity_outcome = try self.removeUseless();
        switch (productivity_outcome) {
            .empty_language => {
                // Return an empty production list
                const pact = try self.allocator.alloc(cfg.CfgProductions.Id, self.symbol_spec.nonterminals.count);
                errdefer self.allocator.free(pact);
                @memset(pact, 0);
                return .{ self.symbol_spec, cfg.CfgProductions{ .count = 0, .lhs = &.{}, .pact = pact.ptr, .rhs = &.{} } };
            },
            .normal_language => {}, // should normally be this
        }
        const productions = try self.pm.productions.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(productions);
        const total_productions: cfg.CfgProductions.Id = @intCast(productions.len);
        const production_lhs = try self.pm.production_lhs.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(production_lhs);
        std.debug.assert(total_productions == production_lhs.len);
        const production_pact = try self.allocator.alloc(cfg.CfgProductions.Id, self.aux_nt);
        errdefer self.allocator.free(production_pact);
        // Now onto sorting
        const SortContext = struct {
            production_lhs: [*]sym.Nonterminals.Id,
            productions: [*][]cfg.Symbol,

            pub fn swap(this: @This(), i: usize, j: usize) void {
                std.mem.swap(sym.Nonterminals.Id, &this.production_lhs[i], &this.production_lhs[j]);
                std.mem.swap([]cfg.Symbol, &this.productions[i], &this.productions[j]);
            }
            pub fn lessThan(this: @This(), i: usize, j: usize) bool {
                return this.production_lhs[i] < this.production_lhs[j];
            }
        };
        std.sort.pdqContext(0, total_productions, SortContext{
            .production_lhs = production_lhs.ptr,
            .productions = productions.ptr,
        });
        // Now build pact by a single traversal of `production_lhs`.
        var prev_nt: sym.Nonterminals.Id = std.math.maxInt(sym.Nonterminals.Id);
        for (production_lhs, 0..) |nt, i| {
            if (prev_nt != nt) {
                @memset(production_pact[prev_nt +% 1 .. nt + 1], @intCast(i));
                prev_nt = nt;
            }
        }
        @memset(production_pact[prev_nt +% 1 .. self.aux_nt], total_productions);

        return .{ sym.SymbolSpec{
            .terminals = self.symbol_spec.terminals,
            .nonterminals = .{
                .entry = self.symbol_spec.nonterminals.entry,
                .count = self.aux_nt,
                .node_forming_count = self.symbol_spec.nonterminals.node_forming_count,
                .names = self.symbol_spec.nonterminals.names,
            },
        }, cfg.CfgProductions{
            .count = total_productions,
            .rhs = productions.ptr,
            .lhs = production_lhs.ptr,
            .pact = production_pact.ptr,
        } };
    }

    // Optimization: get rid of unproductive/unreachable nonterminals and
    // productions. Initially, this is intended as an optimization but it
    // slowly turns out that LR(1) and better algorithms can be complicated
    // if we want to support grammar with unproductive nt, so this step becomes
    // essential. Unreachable remains optional (`self.prune_unreachable`).
    // Only call after the grammar has been built.
    fn removeUseless(self: *@This()) std.mem.Allocator.Error!enum { empty_language, normal_language } {
        const n_rules = self.pm.productions.items.len;
        const n_nts = self.aux_nt; // aux_nt is total nts once we're done generating CFG
        const entry_nt = self.symbol_spec.nonterminals.entry;
        // Whether each nt is productive:
        var nt_productive = try std.DynamicBitSetUnmanaged.initEmpty(self.scrap_allocator, n_nts);
        defer nt_productive.deinit(self.scrap_allocator);
        // Whether each production/rule is productive (whether it does not
        // contain any unproductive nts):
        var rule_productive = try std.DynamicBitSetUnmanaged.initEmpty(self.scrap_allocator, n_rules);
        defer rule_productive.deinit(self.scrap_allocator);
        {
            // Algorithm: similar to Kahn's algorithm for topological sort
            // Maintain how many unresolved nts each production references on its
            // rhs, then precompute for each nt what productions use it (and how
            // many times). We keep marking nts as productive as long as there
            // exists a production with unresolved nt count = 0.
            // How many unresolved nts still on RHS of each rule?
            var count = try self.scrap_allocator.alloc(cfg.CfgProductions.RhsSize, n_rules);
            defer self.scrap_allocator.free(count);
            @memset(count, 0);
            // What rules used each nt?
            var uses = try self.scrap_allocator.alloc(std.ArrayList(cfg.CfgProductions.Id), n_nts);
            @memset(uses, .empty);
            defer {
                for (uses) |*row|
                    row.deinit(self.scrap_allocator);
                self.scrap_allocator.free(uses);
            }
            // First populate `uses` and `count`.
            for (0..n_rules) |rule_id| {
                const cnt = &count[rule_id];
                for (self.pm.productions.items[rule_id]) |rhs_sym| {
                    switch (rhs_sym) {
                        .nonterminal => |rhs_nt| {
                            cnt.* += 1;
                            try uses[rhs_nt].append(self.scrap_allocator, @intCast(rule_id));
                        },
                        .terminal => {},
                    }
                }
            }
            // Now we can do a work list to DFS while marking productive nts/rules
            var stack: std.ArrayList(cfg.CfgProductions.Id) = .empty;
            defer stack.deinit(self.scrap_allocator);
            // Populate with already productive productions (no nonterminal
            // on RHS at all).
            for (count, 0..) |cnt, rule_id| {
                if (cnt == 0) {
                    try stack.append(self.scrap_allocator, @intCast(rule_id));
                }
            }
            while (stack.pop()) |rule_id| {
                // So we know that `rule_id` is a productive rule.
                rule_productive.set(rule_id);
                const lhs = self.pm.production_lhs.items[rule_id];
                // So now this nt `lhs` is productive.
                if (!nt_productive.isSet(lhs)) {
                    // If not already marked, resolve uses of `lhs` on RHS.
                    nt_productive.set(lhs);
                    for (uses[lhs].items) |user_rule_id| {
                        const ptr = &count[user_rule_id];
                        ptr.* -= 1;
                        if (ptr.* == 0) { // All nts on RHS resolved
                            try stack.append(self.scrap_allocator, user_rule_id);
                        }
                    }
                }
            }
        }

        // We've now marked all productive nts and rules.
        // Consider the extreme case where the entry proves to be unproductive,
        // then the language is empty and there is no more processing needed;
        // we still accept since an empty language is technically still a valid
        // language. And there's no need for a detailed "what nts are unproductive"
        // warning in such case.
        if (!nt_productive.isSet(entry_nt)) {
            self.aggregator.add(.warning, "the language is empty because the entry nonterminal is unproductive", .{});
            return .empty_language;
        }
        try self.emitBadNtWarning(nt_productive, .unset, "the following nonterminals are unproductive: {s}");

        // Before we go for getting rid of unproductive things, we can actually
        // insert another optimization here, then relabel nts just once (saves
        // another traversal). Just make sure we ignore unproductive rules.
        // We may get rid of unreachable nts in grammar: those that aren't
        // referenced by the entry nt.
        // We must find unreachable after finding unproductive since unproductive
        // optimization may introduce new unreachable nts.
        var reachable: std.DynamicBitSetUnmanaged = undefined;
        // `reachable` is defined iff `self.prune_unreachable`.
        defer {
            if (self.prune_unreachable) {
                reachable.deinit(self.scrap_allocator);
            }
        }
        if (self.prune_unreachable) {
            reachable = try std.DynamicBitSetUnmanaged.initEmpty(self.scrap_allocator, n_nts);
            // For each nt, all productions that have it as lhs:
            // (Remember the CFG has not been built, so we have to precompute
            // it! Once `CfgProductions` is built this query is free)
            var defs = try self.scrap_allocator.alloc(std.ArrayList(cfg.CfgProductions.Id), n_nts);
            @memset(defs, .empty);
            defer {
                for (defs) |*row|
                    row.deinit(self.scrap_allocator);
                self.scrap_allocator.free(defs);
            }
            // Build `defs` first.
            for (0..n_rules) |rule_id| {
                if (!rule_productive.isSet(rule_id))
                    continue;
                try defs[self.pm.production_lhs.items[rule_id]].append(self.scrap_allocator, @intCast(rule_id));
            }

            // The following code assumes entry is reachable; the entry should
            // be considered unreachable only if it's unproductive, which we
            // have ruled out (and in that case everything is unreachable).

            // DFS starting from entry to mark used nts as reachable.
            var stack: std.ArrayList(sym.Nonterminals.Id) = .empty;
            defer stack.deinit(self.scrap_allocator);
            try stack.append(self.scrap_allocator, entry_nt);
            reachable.set(entry_nt);
            while (stack.pop()) |nt| {
                for (defs[nt].items) |rule_id| {
                    for (self.pm.productions.items[rule_id]) |symbol| {
                        switch (symbol) {
                            .terminal => {},
                            .nonterminal => |nt_used| if (!reachable.isSet(nt_used)) {
                                reachable.set(nt_used);
                                try stack.append(self.scrap_allocator, nt_used);
                            },
                        }
                    }
                }
            }

            // `reachable` is now built.
            // Any non-productive nt must not be reachable since we ignored
            // unproductive rules.
            std.debug.assert(nt_productive.supersetOf(reachable));
            nt_productive.toggleSet(reachable);
            // `nt_productive` HAS ITS MEANING CHANGED, now it selects all nts
            // that are productive but unreachable.
            try self.emitBadNtWarning(nt_productive, .set, "the following nonterminals are unreachable: {s}");
            {
                var it = nt_productive.iterator(.{});
                while (it.next()) |nt| {
                    // Also remove unreachable productions (with LHS an unreachable nt)
                    for (defs[nt].items) |rule_id|
                        rule_productive.unset(rule_id);
                }
            }
            // `rule_productive` HAS ITS MEANING CHANGED, now it selects all
            // rules that are both productive and reachable. We only use the
            // property that "if a rule is not in it, then it is useless".
        }
        // `nt_productive` keeps its meaning when `!prune_unreachable`.

        // Now we can modify the grammar.
        // For productions we move useless ones to the end of the list, then
        // truncate them.
        // We reference the following results from the previous analyses:
        const rules_to_keep = rule_productive; // all rules we keep
        const nts_to_keep = if (self.prune_unreachable) reachable else nt_productive; // all nts to keep
        {
            var it = rules_to_keep.iterator(.{
                .kind = .unset,
                // Backward iteration ensures the correctness of ordering
                // between `swapRemove`s.
                .direction = .reverse,
            });
            while (it.next()) |rule_id| {
                _ = self.pm.production_lhs.swapRemove(rule_id);
                _ = self.pm.productions.swapRemove(rule_id);
            }
        }
        // For nts, we can't delete node forming ones because they are named
        // and always part of the generated `Nonterminal` enum. We could delete
        // non node forming ones but that would require relabelling nts.
        // If we relabel nts, we'll need to also update `sym_diagnostic` and
        // `conflict_resolver`.
        nt_deletion: {
            const node_forming_cnt = self.symbol_spec.nonterminals.node_forming_count;
            const non_node_forming_cnt = self.aux_nt - node_forming_cnt;
            if (non_node_forming_cnt == 0)
                break :nt_deletion;
            // Each nt is relabelled by subtracting its ID by the number of
            // unproductive nts that have an ID less than it. We can precompute
            // that (build a prefix sum array). The `conflict_resolver` may need
            // to retain it.
            const psa_allocator = if (self.conflict_resolver) |x| x.relabeling_allocator else self.scrap_allocator;
            var psa = try psa_allocator.alloc(sym.Nonterminals.Id, non_node_forming_cnt); // Not nt id, but value capped by max # of nts
            var psa_owned = true;
            defer if (psa_owned) psa_allocator.free(psa);
            @memset(psa, 0);
            { // Mark useless nts in `psa`.
                var it = nts_to_keep.iterator(.{
                    .kind = .unset,
                    // Reverse so that non node forming nts come first; we can stop
                    // immediately once reached a node forming nt
                    .direction = .reverse,
                });
                while (it.next()) |nt| {
                    if (nt < node_forming_cnt)
                        break;
                    psa[nt - node_forming_cnt] = 1;
                }
            }
            // Now run prefix sum
            for (1..psa.len) |i| {
                psa[i] += psa[i - 1];
            }
            const n_deleted = psa[psa.len - 1];
            if (n_deleted == 0)
                break :nt_deletion;
            // Rewrite all the nts in productions
            // Unproductive nts themselves must not appear anywhere since
            // those productions that use them must be unproductive, and
            // they should've been removed already.
            for (self.pm.production_lhs.items) |*lhs| {
                if (lhs.* >= node_forming_cnt)
                    lhs.* -= psa[lhs.* - node_forming_cnt];
            }
            for (self.pm.productions.items) |rhs| {
                for (rhs) |*symbol| {
                    switch (symbol.*) {
                        .terminal => {},
                        .nonterminal => |*nt| {
                            if (nt.* >= node_forming_cnt)
                                nt.* -= psa[nt.* - node_forming_cnt];
                        },
                    }
                }
            }
            // Don't forget to adjust the number of aux nts.
            self.aux_nt -= n_deleted;
            // Update `sym_diagnostic.nodeless_nt_names`
            // Each node moves towards the front of list by the number in `psa`.
            if (self.sym_diagnostic) |sd| {
                const n = sd.nodeless_nt_names.len;
                var n_user_deleted: sym.Nonterminals.Id = 0;
                for (0..n) |i| {
                    const nt = i + node_forming_cnt;
                    const orig = &sd.nodeless_nt_names[i];
                    if (!nts_to_keep.isSet(nt)) {
                        sd.allocator.free(orig.*);
                        n_user_deleted += 1;
                        orig.* = &.{}; // Prevent double-free on error
                        continue;
                    }
                    const offset = psa[i];
                    if (offset > 0) {
                        sd.nodeless_nt_names[i - offset] = orig.*;
                        orig.* = &.{}; // Prevent double-free on error
                    }
                }
                sd.nodeless_nt_names = try sd.allocator.realloc(sd.nodeless_nt_names, n - n_user_deleted);
            }
            // Update `conflict_resolver`
            // For this we won't modify all occurrences since it might expensive
            // (need to remake the hashmap).
            // Simplest solution: We'll just keep the `psa` with conflict resolver.
            if (self.conflict_resolver) |cr_resolver| {
                cr_resolver.relabeling = .{ .base = node_forming_cnt, .psa = psa };
                psa_owned = false; // ownership transferred
            }
        }
        return .normal_language;
    }

    /// Help for `removeUseless` to emit a "unreachable/unproductive nt" warning.
    /// `which` and `nts` (length is # nts) determine which nonterminals are bad.
    /// `message` has a single "{s}" placeholder replaced by the nt list. No
    /// warning emitted if there's no bad nt.
    fn emitBadNtWarning(self: @This(), nts: std.DynamicBitSetUnmanaged, comptime which: std.bit_set.IteratorOptions.Type, comptime message: []const u8) std.mem.Allocator.Error!void {
        const bad_cnt = switch (which) {
            .unset => nts.bit_length - nts.count(),
            .set => nts.count(),
        };
        if (bad_cnt == 0) {
            return;
        }
        var it = nts.iterator(.{ .kind = which });
        var writer: std.Io.Writer.Allocating = .init(self.scrap_allocator);
        defer writer.deinit();
        var first = true;
        // Remember `symbol_spec` is the old AST spec, so its nt count naturally
        // excludes aux ones.
        const n_user_nts = self.symbol_spec.nonterminals.count;
        while (it.next()) |bad_nt| {
            // No aux nt: it's ok since all aux nts are good unless their
            // operand is bad, so there's no need to report aux nts.
            if (bad_nt >= n_user_nts)
                break;
            if (!first)
                writer.writer.writeAll(", ") catch return std.mem.Allocator.Error.OutOfMemory;
            first = false;
            self.writeNtDisplayName(&writer.writer, @intCast(bad_nt)) catch return std.mem.Allocator.Error.OutOfMemory;
        }
        self.aggregator.add(.warning, message, .{writer.written()});
    }

    fn writeNtDisplayName(self: @This(), writer: *std.Io.Writer, old_nt: sym.Nonterminals.Id) std.Io.Writer.Error!void {
        std.debug.assert(old_nt < self.symbol_spec.nonterminals.count);
        if (old_nt < self.symbol_spec.nonterminals.node_forming_count) {
            try writer.writeAll(self.symbol_spec.nonterminals.names[old_nt]);
            return;
        }
        const i = old_nt - self.symbol_spec.nonterminals.node_forming_count;
        if (self.sym_diagnostic) |sd| {
            if (i < sd.nodeless_nt_names.len) {
                try writer.writeAll(sd.nodeless_nt_names[i]);
                return;
            }
        }
        try writer.writeByte('?'); // shouldn't appear since we always build `sym_diagnostic`
    }
};

/// Represent production list being built.
const ProductionsManager = struct {
    allocator: std.mem.Allocator,
    productions: std.ArrayList([]cfg.Symbol) = .empty,
    production_lhs: std.ArrayList(sym.Nonterminals.Id) = .empty,

    pub fn deinit(self: *@This()) void {
        for (self.productions.items) |production|
            self.allocator.free(production);
        self.productions.deinit(self.allocator);
        self.production_lhs.deinit(self.allocator);
        self.* = undefined;
    }

    /// `rhs` is intended to be a static array.
    pub fn add(self: *@This(), lhs: sym.Nonterminals.Id, rhs: []const cfg.Symbol) std.mem.Allocator.Error!void {
        const slice = try self.allocator.dupe(cfg.Symbol, rhs);
        errdefer self.allocator.free(slice);
        try self.addSlice(lhs, slice);
    }

    /// `rhs` must be owned by `self.allocator`.
    pub fn addSlice(self: *@This(), lhs: sym.Nonterminals.Id, rhs: []cfg.Symbol) std.mem.Allocator.Error!void {
        try self.production_lhs.append(self.allocator, lhs);
        errdefer _ = self.production_lhs.pop();
        try self.productions.append(self.allocator, rhs);
    }
};

/// This mutates states in the `pool`'s entries, so it is not safe for
/// concurrent use. Mutates `sym_diagnostic`/`conflict_resolver` in place.
pub fn astToCfg(symbol_spec: sym.SymbolSpec, productions: ast.EbnfProductions, sym_diagnostic: ?*sym.DiagnosticInfo, conflict_resolver: ?*cr.Resolver, pool: *ast.ExprPool, prune_unreachable: bool, aggregator: *diagnostic.Aggregator, allocator: std.mem.Allocator, scrap_allocator: std.mem.Allocator) std.mem.Allocator.Error!struct { sym.SymbolSpec, cfg.CfgProductions } {
    var ast2cfg: AstToCfg = .init(symbol_spec, productions, sym_diagnostic, conflict_resolver, pool, prune_unreachable, aggregator, allocator, scrap_allocator);
    defer ast2cfg.deinit();
    try ast2cfg.pass1();
    try ast2cfg.pass2();
    return ast2cfg.getResult();
}
