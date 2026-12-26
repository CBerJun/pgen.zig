//! Generic LR(0) backend, with or without conflict resolution. This file can
//! be thought of as a mirror of slr.zig for LR(0).
const std = @import("std");

const Lr0ConflictHandler = @import("./conflict_handler.zig").Lr0ConflictHandler;
const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const Packer = @import("./packer.zig").Packer;
const common = @import("./common.zig");
const lr0 = @import("./lr0.zig");
const lr0_core = @import("../lr0.zig");
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");

/// Generic Zig backend for LR(0) parsers.
pub fn Lr0Backend(comptime ConflictResolver: type, comptime GotoHandler: type) type {
    // Specialized optimized row representation when no conflict resolution is
    // required.
    if (ConflictResolver == void) {
        return lr0.Lr0BackendNoConflict(GotoHandler);
    }
    return struct {
        skeleton: *ParserSkeleton,
        // We won't use the SLR's action handler here because that takes
        // advantage of bitsets from precomputed FOLLOW sets.
        action_handler: ActionHandler(ConflictResolver) = undefined,
        goto_handler: GotoHandler,
        conflict_resolver: ConflictResolver,
        conflict_handler: Lr0ConflictHandler(ConflictResolver) = undefined,
        // Internal fields:
        allocator: std.mem.Allocator = undefined,
        /// Nullable to keep track if `beginTableGen` was ever invoked
        symbol_spec: ?*const sym.SymbolSpec = null,
        productions: *const cfg.CfgProductions = undefined,
        /// Packing preference for ACTION table
        action_packing: common.PackingTag,

        pub fn free(self: *@This()) void {
            if (self.symbol_spec == null) {
                return;
            }
            self.symbol_spec = null;
            self.action_handler.deinit(self.allocator);
            self.goto_handler.free(self.allocator);
            self.conflict_handler.deinit();
        }

        pub const Error = error{LrConflict} || std.Io.Writer.Error || std.mem.Allocator.Error || (if (ConflictResolver == void) error{} else ConflictResolver.Error);

        pub fn beginTableGen(self: *@This(), symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, compact_items: *const lr0_core.CompactItems, states: *const std.ArrayList([]const lr0_core.CompactItems.Id), allocator: std.mem.Allocator) Error!void {
            self.allocator = allocator;
            self.symbol_spec = symbol_spec;
            self.productions = productions;
            self.action_handler = ActionHandler(ConflictResolver).init(
                symbol_spec,
                &self.conflict_handler,
            );
            if (std.meta.hasMethod(GotoHandler, "begin")) {
                // Optional GOTO handler initializer
                try self.goto_handler.begin(allocator, symbol_spec);
            }
            self.conflict_handler = .{ .allocator = allocator, .conflict_resolver = self.conflict_resolver };
            self.conflict_handler.beginTableGen(productions, compact_items, states);
        }
        pub fn beginState(self: *@This(), id: lr0_core.InternedStates.Id) Error!void {
            try self.action_handler.newState(self.allocator);
            try self.goto_handler.newState(id, self.allocator);
            self.conflict_handler.setCurrentState(id);
        }
        pub fn goto(self: *@This(), nt: sym.Nonterminals.Id, state: lr0_core.InternedStates.Id) Error!void {
            try self.goto_handler.goto(self.allocator, nt, state);
        }
        pub fn acceptOnEoi(self: *@This()) Error!void {
            try self.action_handler.acceptOnEoi(self.allocator);
        }
        pub fn shift(self: *@This(), terminal: sym.Terminals.Id, state: lr0_core.InternedStates.Id) Error!void {
            try self.action_handler.shift(self.allocator, terminal, state);
        }
        pub fn reduce(self: *@This(), production: cfg.CfgProductions.Id) Error!void {
            // In LR(0), if there's reduce you reduce for all lookaheads. We
            // don't immediately list all terminals to leave optimization
            // opportunity to the action handler.
            try self.action_handler.reduce(self.allocator, production);
        }
        pub fn endState(_: @This(), _: lr0_core.InternedStates.Id) Error!void {}
        pub fn endTableGen(self: *@This(), total_states: lr0_core.InternedStates.Id) Error!void {
            const symbol_spec = self.symbol_spec.?;
            try self.skeleton.writeProlog(symbol_spec, self.productions);
            const actions = self.action_handler.action_table.items;
            try switch (self.action_packing) {
                // We use `non_lr0` stuff despite this being lr0, since `non_lr0`
                // is for everything beyond pure LR(0) without conflict resolution.
                .@"packed" => actionTableToActionMethodPacked(self.skeleton, symbol_spec, actions, self.allocator),
                .nested_switch => actionTableToActionMethodSwitch(self.skeleton, symbol_spec, actions),
            };
            if (try self.skeleton.implementListNonRejectTerminals()) {
                try actionTableToListNonRejectTerminals(self.skeleton, actions);
                try self.skeleton.endMethod();
            }
            try self.goto_handler.writeGotoMethod(self.allocator, self.skeleton, symbol_spec, total_states);
            try self.skeleton.writeEpilog(total_states);
        }
    };
}

/// A row in a LR(0) ACTION table, with conflict resolution.
const ActionRow = struct {
    /// By default, reduce using this production; reject if `reject`
    opt_reduce: cfg.CfgProductions.Id,
    /// Shift/Accept based on upcoming terminal
    shifts: std.ArrayList(common.ShiftCell(lr0_core.InternedStates.Id)),

    const reject = std.math.maxInt(cfg.CfgProductions.Id);

    /// An empty row always rejects
    const empty: @This() = .{ .opt_reduce = reject, .shifts = .empty };

    fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.shifts.deinit(allocator);
        self.* = undefined;
    }
};

/// ACTION table handler for LR(0) with conflict resolution. We used a special
/// handler instead of `non_lr0.ActionHandler` because LR(0) property allows
/// further optimization (special route).
fn ActionHandler(comptime ConflictResolver: type) type {
    return struct {
        symbol_spec: *const sym.SymbolSpec,
        /// Borrowed
        conflict_handler: *Lr0ConflictHandler(ConflictResolver),
        /// ACTION[state][terminal]
        /// For LR(0) each row contains at most 1 reduce group.
        action_table: std.ArrayList(ActionRow),

        fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            for (self.action_table.items) |*row| {
                row.deinit(allocator);
            }
            self.action_table.deinit(allocator);
            self.* = undefined;
        }
        fn init(symbol_spec: *const sym.SymbolSpec, conflict_handler: *Lr0ConflictHandler(ConflictResolver)) @This() {
            return .{
                .symbol_spec = symbol_spec,
                .conflict_handler = conflict_handler,
                .action_table = .empty,
            };
        }
        fn newState(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            try self.action_table.append(allocator, .empty);
        }

        const ActionError = error{LrConflict} || std.mem.Allocator.Error || ConflictResolver.Error;

        fn currentRow(self: @This()) *ActionRow {
            return &self.action_table.items[self.action_table.items.len - 1];
        }
        // Remember reduce callbacks get called prior to shift callbacks for
        // any given state.
        fn reduce(self: *@This(), allocator: std.mem.Allocator, production: cfg.CfgProductions.Id) ActionError!void {
            _ = allocator;
            const row = self.currentRow();
            if (row.opt_reduce != ActionRow.reject and try self.conflict_handler.onReduceReduce(production, row.opt_reduce, null) == 1) {
                return; // The original reduce wins
            }
            row.opt_reduce = production;
        }
        fn shift(self: *@This(), allocator: std.mem.Allocator, terminal: sym.Terminals.Id, new_state: lr0_core.InternedStates.Id) ActionError!void {
            const row = self.currentRow();
            if (row.opt_reduce != ActionRow.reject and try self.conflict_handler.onShiftReduce(terminal, row.opt_reduce) == .reduce) {
                return; // The original reduce wins
            }
            try row.shifts.append(allocator, .{ .new_state = new_state, .terminal = terminal });
        }
        fn acceptOnEoi(self: *@This(), allocator: std.mem.Allocator) ActionError!void {
            // `new_state` can be anything (shifting on EOI = accept)
            return self.shift(allocator, self.symbol_spec.terminals.eoi, 0);
        }
    };
}

fn writeRowDefault(skeleton: *ParserSkeleton, opt_reduce: cfg.CfgProductions.Id) std.Io.Writer.Error!void {
    if (opt_reduce == ActionRow.reject) {
        try skeleton.z.out.writeAll(".reject");
    } else {
        try skeleton.writeReduceAction(opt_reduce);
    }
}

fn actionTableToActionMethodSwitch(skeleton: *ParserSkeleton, symbol_spec: *const sym.SymbolSpec, actions: []ActionRow) std.Io.Writer.Error!void {
    try skeleton.implementAction();
    try skeleton.z.writeLine("return switch (state) {");
    skeleton.z.indent(); // outer switch
    const num_states: lr0_core.InternedStates.Id = @intCast(actions.len);
    const state_bits = skeleton.stateBits(num_states);
    const tag_bits = skeleton.tagBackingIntBits(symbol_spec);
    for (actions, 0..) |action_row, state| {
        try skeleton.z.writeIndent();
        try skeleton.z.out.print("{} => ", .{state});
        // We may not need an inner switch
        if (action_row.shifts.items.len == 0) {
            try writeRowDefault(skeleton, action_row.opt_reduce);
        } else {
            try skeleton.z.out.writeAll("switch (lookahead) {");
            for (action_row.shifts.items) |entry| {
                try skeleton.z.out.print("{} => ", .{entry.terminal});
                if (entry.terminal == symbol_spec.terminals.eoi) { // Accept
                    @branchHint(.unlikely);
                    try skeleton.z.out.writeAll(".accept");
                } else {
                    try skeleton.writeShiftAction(entry.new_state);
                }
                try skeleton.z.out.writeAll(", ");
            }
            // Zig disallows extraneous else prong
            if (action_row.shifts.items.len < (@as(usize, 1) << @intCast(tag_bits))) {
                try skeleton.z.out.writeAll("else => ");
                try writeRowDefault(skeleton, action_row.opt_reduce);
            }
            try skeleton.z.out.writeByte('}');
        }
        try skeleton.z.out.writeAll(",\n");
    }
    // Zig disallows extraneous else prong
    if (num_states < (@as(usize, 1) << @intCast(state_bits))) {
        try skeleton.z.writeLine("else => unreachable");
    }
    skeleton.z.dedent(); // end outer switch
    try skeleton.z.writeLine("};");
    try skeleton.endMethod();
}

fn actionTableToActionMethodPacked(skeleton: *ParserSkeleton, symbol_spec: *const sym.SymbolSpec, actions: []ActionRow, scrap_allocator: std.mem.Allocator) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
    var backend: ActionPackerBackend = .{
        .actions = actions,
        .eoi = symbol_spec.terminals.eoi,
    };
    var packer = try Packer(ActionPackerBackend).init(symbol_spec, &backend, scrap_allocator);
    defer packer.deinit();
    try packer.makePack();
    try packer.emit(skeleton);
}

const ActionPackerBackend = struct {
    /// BORROWED action table
    actions: []ActionRow,
    /// EOI terminal ID
    eoi: sym.Terminals.Id,

    pub const StateId = lr0_core.InternedStates.Id;

    pub const ExceptionIterator = struct {
        row: *const ActionRow,
        /// `eoi` from the owner
        eoi: sym.Terminals.Id,
        /// Next index to return in `.shifts`. Value is bounded by column size,
        /// i.e. number of terminals
        i: sym.Terminals.Id = 0,

        pub fn next(self: *@This()) ?Packer(ActionPackerBackend).ActionEntry {
            if (self.i == self.row.shifts.items.len) {
                return null;
            }
            const s = self.row.shifts.items[self.i];
            self.i += 1;
            return .{
                .check = s.terminal,
                .action = if (s.terminal == self.eoi) .accept else .{ .shift = s.new_state },
            };
        }
    };

    pub fn numStates(self: @This()) lr0_core.InternedStates.Id {
        return @intCast(self.actions.len);
    }

    pub const QueryError = error{};

    pub fn rowDefault(self: *@This(), state: lr0_core.InternedStates.Id) QueryError!Packer(@This()).CompactAction {
        const r = self.actions[state].opt_reduce;
        return if (r == ActionRow.reject) .reject else .{ .reduce = r };
    }

    pub fn rowExceptions(self: *@This(), state: lr0_core.InternedStates.Id) QueryError!ExceptionIterator {
        return .{ .row = &self.actions[state], .eoi = self.eoi };
    }
};

fn actionTableToListNonRejectTerminals(skeleton: *ParserSkeleton, actions: []ActionRow) std.Io.Writer.Error!void {
    try skeleton.z.writeIndent();
    try skeleton.z.out.writeAll("const lookup = [_]?[]const Token.TagSize{");
    for (actions) |row| {
        if (row.opt_reduce == ActionRow.reject) {
            // No default action => only shifts work
            try skeleton.z.out.writeAll("&[_]Token.TagSize{");
            for (row.shifts.items) |shift| {
                try skeleton.z.out.print("{},", .{shift.terminal});
            }
            try skeleton.z.out.writeByte('}');
        } else {
            // Has default action => everything works
            try skeleton.z.out.writeAll("null");
        }
        try skeleton.z.out.writeByte(',');
    }
    try skeleton.z.out.writeAll("};\n"); // end const lookup
    try skeleton.listNonRejectTerminalsByLookup(true);
}
