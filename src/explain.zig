//! Displays information about complex LR internals in a user friendly way.

const std = @import("std");
const pgen_core = @import("pgen_core");
const formatString = @import("./tokenizer.zig").formatString;

/// Dump various data in a CFG in a human readable way.
const CfgDumper = struct {
    symbol_spec: pgen_core.sym.SymbolSpec,
    productions: pgen_core.cfg.CfgProductions,
    /// Having the diagnostic gives more readable output.
    sym_diagnostic: ?pgen_core.sym.DiagnosticInfo,
    /// Length is `symbol_spec.terminals.literal.len`. See `writeToken`.
    literal_token_thresholds: [*]pgen_core.sym.Terminals.Id,
    /// Here user nt count means number of nts that have a display name!
    user_nt_count: pgen_core.sym.Nonterminals.Id,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, symbol_spec: pgen_core.sym.SymbolSpec, productions: pgen_core.cfg.CfgProductions, sym_diagnostic: ?pgen_core.sym.DiagnosticInfo) std.mem.Allocator.Error!@This() {
        const user_nt_count = symbol_spec.nonterminals.node_forming_count + (if (sym_diagnostic) |sd| @as(pgen_core.sym.Nonterminals.Id, @intCast(sd.nodeless_nt_names.len)) else 0);
        var literal_token_thresholds = try allocator.alloc(pgen_core.sym.Terminals.Id, symbol_spec.terminals.literal.len);
        errdefer allocator.free(literal_token_thresholds);
        var i: pgen_core.sym.Terminals.Id = 0;
        for (symbol_spec.terminals.literal, 0..) |lc, j| {
            literal_token_thresholds[j] = i;
            i += @intCast(lc.literals.len);
        }
        return .{
            .symbol_spec = symbol_spec,
            .productions = productions,
            .sym_diagnostic = sym_diagnostic,
            .literal_token_thresholds = literal_token_thresholds.ptr,
            .user_nt_count = user_nt_count,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.literal_token_thresholds[0..self.symbol_spec.terminals.literal.len]);
        self.* = undefined;
    }

    pub fn namelessNtCount(self: @This()) pgen_core.sym.Nonterminals.Id {
        return self.symbol_spec.nonterminals.count - self.user_nt_count;
    }

    pub fn namelessNtId(self: @This(), nt: pgen_core.sym.Nonterminals.Id) ?pgen_core.sym.Nonterminals.Id {
        return if (nt >= self.user_nt_count) nt - self.user_nt_count else null;
    }

    /// Write a single nonterminal in a user readable way.
    pub fn writeNt(self: @This(), writer: *std.Io.Writer, nt: pgen_core.sym.Nonterminals.Id) std.Io.Writer.Error!void {
        const nfc = self.symbol_spec.nonterminals.node_forming_count;
        try if (self.namelessNtId(nt)) |x| writer.print("#{}", .{x}) else writer.writeAll(if (nt < nfc) self.symbol_spec.nonterminals.names[nt] else self.sym_diagnostic.?.nodeless_nt_names[nt - nfc]);
    }

    /// Write a single terminal in a user readable way. This takes a non-O(1)
    /// amount of time (logarithmic time to the number of literal suffixes).
    pub fn writeToken(self: @This(), writer: *std.Io.Writer, tid: pgen_core.sym.Terminals.Id) std.Io.Writer.Error!void {
        const terminals = self.symbol_spec.terminals;
        if (tid == terminals.eoi) {
            return writer.writeByte('$');
        }
        const named_threshold = terminals.eoi - @as(pgen_core.sym.Terminals.Id, @intCast(terminals.named.len));
        if (tid >= named_threshold) {
            return writer.writeAll(terminals.named[tid - named_threshold]);
        }
        // Otherwise it's a literal token. Do a binary search to find out which
        // suffix it is. (First threshold that `tid` is less than)
        var lo: usize = 0;
        var hi: usize = terminals.literal.len;
        // [lo, hi] inclusive candidate range
        while (lo < hi) {
            const mid = lo + ((hi - lo) >> 1);
            if (tid < self.literal_token_thresholds[mid]) {
                hi = mid;
            } else {
                lo = mid + 1;
            }
        }
        std.debug.assert(lo > 0);
        // The correct suffix is at index `lo - 1`.
        const lc = terminals.literal[lo - 1];
        const in_lc_index = tid - self.literal_token_thresholds[lo - 1];
        try formatString(lc.literals[in_lc_index], lc.suffix, writer);
    }

    pub fn writeSymbol(self: @This(), writer: *std.Io.Writer, symbol: pgen_core.cfg.Symbol) std.Io.Writer.Error!void {
        return switch (symbol) {
            .nonterminal => |nt2| self.writeNt(writer, nt2),
            .terminal => |t| self.writeToken(writer, t),
        };
    }

    /// Write a single production.
    pub fn writeProduction(self: @This(), writer: *std.Io.Writer, rule: pgen_core.cfg.CfgProductions.Rule) std.Io.Writer.Error!void {
        try self.writeNt(writer, rule.lhs);
        try writer.writeAll(" ->");
        for (rule.rhs) |symbol| {
            try writer.writeByte(' ');
            try self.writeSymbol(writer, symbol);
        }
        if (rule.rhs.len == 0) {
            try writer.writeAll(" epsilon");
        }
    }
};

/// Since we introduce aux nts into the grammar during EBNF-to-CFG stage,
/// we'll need to explain each aux nt's definition otherwise the information
/// is useless.
const NonterminalExplainer = struct {
    /// Borrowed.
    cd: *const CfgDumper,
    /// Whether or not to include each nt in explanation.
    /// Length is **the number of non-node-forming nts**.
    include: std.DynamicBitSetUnmanaged,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, cd: *const CfgDumper) std.mem.Allocator.Error!@This() {
        var include = try std.DynamicBitSetUnmanaged.initEmpty(allocator, cd.namelessNtCount());
        errdefer include.deinit(allocator);
        return .{
            .cd = cd,
            .include = include,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *@This()) void {
        self.include.deinit(self.allocator);
        self.* = undefined;
    }

    /// Add an nt to explanation, and all nts that it relies on recursively.
    pub fn addNt(self: *@This(), nt: pgen_core.sym.Nonterminals.Id) std.mem.Allocator.Error!void {
        var stack: std.ArrayList(pgen_core.sym.Nonterminals.Id) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, nt);
        while (stack.pop()) |u| {
            if (self.cd.namelessNtId(u)) |slot| {
                if (!self.include.isSet(slot)) {
                    self.include.set(slot);
                    var it = self.cd.productions.of(self.cd.symbol_spec, u);
                    while (it.next()) |rule| {
                        for (rule.rhs) |symbol| {
                            switch (symbol) {
                                .nonterminal => |v| try stack.append(self.allocator, v),
                                .terminal => {},
                            }
                        }
                    }
                }
            }
        }
    }

    pub fn writeAndAddAction(self: *@This(), writer: *std.Io.Writer, action: pgen_core.backend.ReportedAction) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
        switch (action) {
            .shift => try writer.writeAll("shift"),
            .reduce => |prod_id| {
                try writer.writeAll("reduce by ");
                const rule = self.cd.productions.get(prod_id);
                try self.cd.writeProduction(writer, rule);
                try self.addRule(rule);
            },
        }
    }

    /// Add all nts used in a production rule.
    pub fn addRule(self: *@This(), rule: pgen_core.cfg.CfgProductions.Rule) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
        try self.addNt(rule.lhs);
        for (rule.rhs) |symbol| {
            switch (symbol) {
                .nonterminal => |nt| try self.addNt(nt),
                .terminal => {},
            }
        }
    }

    /// Write the explanation for aux nts.
    pub fn writeAuxNtExplanation(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.include.count() == 0) {
            return;
        }
        try writer.writeAll("Auxiliary CFG nonterminals:\n");
        var it = self.include.iterator(.{});
        while (it.next()) |x| {
            var it2 = self.cd.productions.of(self.cd.symbol_spec, @intCast(x + self.cd.user_nt_count));
            while (it2.next()) |rule| {
                try writer.writeAll("  ");
                try self.cd.writeProduction(writer, rule);
                try writer.writeByte('\n');
            }
        }
    }
};

fn lr0Item(
    symbol_spec: pgen_core.sym.SymbolSpec,
    productions: pgen_core.cfg.CfgProductions,
    cfg_dumper: CfgDumper,
    nt_explain: *NonterminalExplainer,
    writer: *std.Io.Writer,
    item: pgen_core.lr0.Item,
) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
    if (item.production == pgen_core.lr0.Item.augmented_production) {
        @branchHint(.unlikely);
        // Augmented production: S' -> S $
        std.debug.assert(item.dot <= 1); // Remember we never shift the EOI token
        try cfg_dumper.writeNt(writer, symbol_spec.nonterminals.entry);
        try writer.writeAll("' ->");
        if (item.dot == 0)
            try writer.writeAll(" .");
        try writer.writeByte(' ');
        try cfg_dumper.writeNt(writer, symbol_spec.nonterminals.entry);
        if (item.dot == 1)
            try writer.writeAll(" .");
        try writer.writeByte(' ');
        try cfg_dumper.writeToken(writer, symbol_spec.terminals.eoi);
    } else {
        const rule = productions.get(item.production);
        try cfg_dumper.writeNt(writer, rule.lhs);
        try writer.writeAll(" ->");
        for (rule.rhs, 0..) |symbol, i| {
            if (i == item.dot)
                try writer.writeAll(" .");
            try writer.writeByte(' ');
            try cfg_dumper.writeSymbol(writer, symbol);
        }
        if (rule.rhs.len == item.dot)
            try writer.writeAll(" .");
        try nt_explain.addRule(rule);
    }
}

pub fn conflictLr0(
    scrap_allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    symbol_spec: pgen_core.sym.SymbolSpec,
    productions: pgen_core.cfg.CfgProductions,
    sym_diagnostic: ?pgen_core.sym.DiagnosticInfo,
    report: pgen_core.backend.Lr0ConflictReport,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    var cfg_dumper = try CfgDumper.init(scrap_allocator, symbol_spec, productions, sym_diagnostic);
    defer cfg_dumper.deinit();
    var nt_explain = try NonterminalExplainer.init(scrap_allocator, &cfg_dumper);
    defer nt_explain.deinit();
    try writer.writeAll("Conflict at state with core set:\n");
    for (report.core_set) |core_item| {
        try writer.writeAll("  ");
        try lr0Item(symbol_spec, productions, cfg_dumper, &nt_explain, writer, core_item);
        try writer.writeByte('\n');
    }
    try conflictCommonTail(writer, productions, report.action1, report.action2, report.lookahead, &nt_explain, cfg_dumper);
}

fn conflictCommonTail(
    writer: *std.Io.Writer,
    productions: pgen_core.cfg.CfgProductions,
    action1: pgen_core.backend.ReportedAction,
    action2: pgen_core.backend.ReportedAction,
    /// Can be null for LR(0) reduce-reduce conflicts
    lookahead: ?pgen_core.sym.Terminals.Id,
    nt_explain: *NonterminalExplainer,
    cfg_dumper: CfgDumper,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    if (lookahead) |tid| {
        try writer.writeAll("On lookahead: ");
        try cfg_dumper.writeToken(writer, tid);
        try writer.writeByte('\n');
    }
    try writer.writeAll("Action 1: ");
    try nt_explain.writeAndAddAction(writer, action1);
    try writer.writeByte('\n');
    try writer.writeAll("Action 2: ");
    try nt_explain.writeAndAddAction(writer, action2);
    try writer.writeByte('\n');
    try nt_explain.writeAuxNtExplanation(writer);
    // Give hints on resolving the conflict manually if appropriate.
    // If auxiliary nts are involved in the conflicting reduce action, the user
    // must explicitly assign it a name before they can reduce.
    try writer.writeAll("You may want to rewrite the grammar, or, *only if appropriate*, explicitly resolve the conflict:\n");
    var rename_of_aux_required = false;
    var shift_reduce: ?u1 = null;
    for ([_]pgen_core.backend.ReportedAction{ action1, action2 }, 0..) |action, i| {
        switch (action) {
            .reduce => {
                const lhs = productions.lhs[action.reduce];
                if (lhs >= cfg_dumper.user_nt_count) {
                    try writer.writeAll("  Create a nonterminal for ");
                    try cfg_dumper.writeNt(writer, lhs);
                    try writer.writeAll(" (perhaps with `nodeless`), so that it has a name\n");
                    rename_of_aux_required = true;
                }
            },
            .shift => {
                // Record which action is shift
                shift_reduce = @intCast(i);
            },
        }
    }
    if (rename_of_aux_required) {
        try writer.writeAll("  Then, do the following, replacing the placeholder nonterminal(s) with the name(s) you set.\n");
    }
    if (shift_reduce) |shift_index| {
        const reduce = if (shift_index == 0) action2 else action1;
        const nt = productions.lhs[reduce.reduce];
        const tid = lookahead.?;
        try writer.writeAll("  Create a `precedence` section if you haven't already.\n");
        try writer.writeAll("  If we should shift: ");
        try writer.writeAll("Add `");
        try cfg_dumper.writeNt(writer, nt);
        try writer.writeAll(" < ");
        try cfg_dumper.writeToken(writer, tid);
        try writer.writeAll("`.\n");
        try writer.writeAll("  If we should reduce: ");
        try writer.writeAll("Add `");
        try cfg_dumper.writeNt(writer, nt);
        try writer.writeAll(" > ");
        try cfg_dumper.writeToken(writer, tid);
        try writer.writeAll("`.\n");
    } else { // Reduce-reduce
        const nt1 = productions.lhs[action1.reduce];
        const nt2 = productions.lhs[action2.reduce];
        try writer.writeAll("  Create a `priority` section if you haven't already.\n");
        try writer.writeAll("  If we should use action 1: ");
        try writer.writeAll("Add `");
        try cfg_dumper.writeNt(writer, nt1);
        try writer.writeAll(" > ");
        try cfg_dumper.writeNt(writer, nt2);
        try writer.writeAll("`.\n");
        try writer.writeAll("  If we should use action 2: ");
        try writer.writeAll("Add `");
        try cfg_dumper.writeNt(writer, nt1);
        try writer.writeAll(" < ");
        try cfg_dumper.writeNt(writer, nt2);
        try writer.writeAll("`.\n");
    }
}

pub fn conflictLr1(
    scrap_allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    symbol_spec: pgen_core.sym.SymbolSpec,
    productions: pgen_core.cfg.CfgProductions,
    sym_diagnostic: ?pgen_core.sym.DiagnosticInfo,
    report: pgen_core.backend.Lr1ConflictReport,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    var cfg_dumper = try CfgDumper.init(scrap_allocator, symbol_spec, productions, sym_diagnostic);
    defer cfg_dumper.deinit();
    var nt_explain = try NonterminalExplainer.init(scrap_allocator, &cfg_dumper);
    defer nt_explain.deinit();
    try writer.writeAll("Conflict at state with core set:\n");
    for (report.lr0_core, 0..) |lr0_core_item, core_index| {
        const la = report.lookahead_sets.at(core_index);
        try writer.writeAll("  [");
        try lr0Item(symbol_spec, productions, cfg_dumper, &nt_explain, writer, lr0_core_item);
        try writer.writeAll(", ");
        var it = la.iterator(symbol_spec.terminals.count, .{});
        it.start();
        var first = true;
        while (it.next()) |lookahead| {
            if (!first) try writer.writeByte('/');
            first = false;
            try cfg_dumper.writeToken(writer, @intCast(lookahead));
        }
        try writer.writeAll("]\n");
    }
    try conflictCommonTail(writer, productions, report.action1, report.action2, report.lookahead, &nt_explain, cfg_dumper);
}

pub fn cfg(
    scrap_allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    symbol_spec: pgen_core.sym.SymbolSpec,
    productions: pgen_core.cfg.CfgProductions,
    sym_diagnostic: ?pgen_core.sym.DiagnosticInfo,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    try writer.print("CFG dump (T={}, NT={}/{}, P={}, E={})\n", .{
        symbol_spec.terminals.count,
        symbol_spec.nonterminals.count,
        symbol_spec.nonterminals.node_forming_count,
        productions.count,
        symbol_spec.nonterminals.entry,
    });
    try writer.writeAll("  Nonterminals (node forming):\n");
    for (0..symbol_spec.nonterminals.node_forming_count) |nt| {
        try writer.print("    {s}: {}\n", .{ symbol_spec.nonterminals.names[nt], nt });
    }
    if (sym_diagnostic) |sd| {
        try writer.writeAll("  Nonterminals (user nodeless):\n");
        for (sd.nodeless_nt_names, symbol_spec.nonterminals.node_forming_count..) |name, nt| {
            try writer.print("    {s}: {}\n", .{ name, nt });
        }
    }
    var cfg_dumper = try CfgDumper.init(scrap_allocator, symbol_spec, productions, sym_diagnostic);
    defer cfg_dumper.deinit();
    try writer.writeAll("  Productions:\n");
    for (0..productions.count) |prod_id| {
        try writer.print("    [{}] ", .{prod_id});
        try cfg_dumper.writeProduction(writer, productions.get(@intCast(prod_id)));
        try writer.writeByte('\n');
    }
}
