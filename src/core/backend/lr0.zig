//! LR(0) with no conflict resolution (and excluding SLR) code emission backend.
//! We assume if a state can reduce it must reduce for all lookahead tokens.
const std = @import("std");

const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const common = @import("./common.zig");
const Packer = @import("./packer.zig").Packer;
const Lr0ConflictHandler = @import("./conflict_handler.zig").Lr0ConflictHandler;
const lr0 = @import("../lr0.zig");
const cfg = @import("../cfg.zig");
const sym = @import("../sym.zig");

/// A row in a LR(0) ACTION table (what to do in a state). No support for
/// conflict resolution (use `ActionRow` instead).
pub const Lr0ActionRow = union(enum) {
    /// Always reject
    reject,
    /// Always reduce using this production
    reduce: cfg.CfgProductions.Id,
    /// Shift/Accept based on (indexed by) upcoming terminal, or reject.
    shift: std.ArrayList(common.ShiftCell(lr0.InternedStates.Id)),

    pub fn free(self: *@This(), allocator: std.mem.Allocator) void {
        switch (self.*) {
            .shift => |*x| {
                x.deinit(allocator);
            },
            else => {},
        }
    }
};

/// Naive LR(0) backend that emits Zig source with **no conflict resolution**.
pub fn Lr0BackendNoConflict(comptime GotoHandler: type) type {
    return struct {
        skeleton: *ParserSkeleton,
        conflict_resolver: void = {},
        // Internal fields:
        allocator: std.mem.Allocator = undefined,
        /// Nullable to keep track if `beginTableGen` was ever invoked
        symbol_spec: ?*const sym.SymbolSpec = null,
        productions: *const cfg.CfgProductions = undefined,
        /// ACTION[state][terminal]
        action_table: std.ArrayList(Lr0ActionRow) = .empty,
        goto_handler: GotoHandler,
        conflict_handler: Lr0ConflictHandler(void) = undefined,
        /// Packing preference for ACTION table
        action_packing: common.PackingTag,

        pub fn free(self: *@This()) void {
            if (self.symbol_spec == null) {
                return;
            }
            self.symbol_spec = null;
            for (self.action_table.items) |*row| {
                row.free(self.allocator);
            }
            self.action_table.deinit(self.allocator);
            self.goto_handler.free(self.allocator);
            self.conflict_handler.deinit();
        }

        pub const Error = error{LrConflict} || std.Io.Writer.Error || std.mem.Allocator.Error;

        pub fn beginTableGen(self: *@This(), symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, compact_items: *const lr0.CompactItems, states: *const std.ArrayList([]const lr0.CompactItems.Id), allocator: std.mem.Allocator) Error!void {
            self.allocator = allocator;
            self.symbol_spec = symbol_spec;
            self.productions = productions;
            if (std.meta.hasMethod(GotoHandler, "begin")) {
                // Optional GOTO handler initializer
                try self.goto_handler.begin(allocator, symbol_spec);
            }
            self.conflict_handler = .{ .allocator = allocator, .conflict_resolver = {} };
            self.conflict_handler.beginTableGen(productions, compact_items, states);
            // Enable pure-LR(0)-specific optimizations; disabling shouldn't
            // affect correctness.
            self.skeleton.error_recovery_style = .pure_lr0;
        }
        pub fn beginState(self: *@This(), id: lr0.InternedStates.Id) Error!void {
            try self.action_table.append(self.allocator, .reject);
            try self.goto_handler.newState(id, self.allocator);
            self.conflict_handler.setCurrentState(id);
        }
        pub fn acceptOnEoi(self: *@This()) Error!void {
            // `state` can be anything.
            try self.shift(self.symbol_spec.?.terminals.eoi, 0);
        }
        pub fn reduce(self: *@This(), production: cfg.CfgProductions.Id) Error!void {
            const row = &self.action_table.items[self.action_table.items.len - 1];
            switch (row.*) {
                .reject => {
                    row.* = .{ .reduce = production };
                },
                .shift => unreachable, // all reduce calls come after all shifts calls
                .reduce => |other_prod| {
                    const outcome = self.conflict_handler.onReduceReduce(other_prod, production, null);
                    std.debug.assert(outcome == error.LrConflict);
                    return error.LrConflict;
                },
            }
        }
        pub fn goto(self: *@This(), nt: sym.Nonterminals.Id, state: lr0.InternedStates.Id) Error!void {
            try self.goto_handler.goto(self.allocator, nt, state);
        }
        pub fn shift(self: *@This(), terminal: sym.Terminals.Id, state: lr0.InternedStates.Id) Error!void {
            const row = &self.action_table.items[self.action_table.items.len - 1];
            switch (row.*) {
                .reject => {
                    row.* = .{ .shift = .empty };
                },
                .shift => {},
                .reduce => |reduce_by| {
                    const outcome = self.conflict_handler.onShiftReduce(terminal, reduce_by);
                    std.debug.assert(outcome == error.LrConflict);
                    return error.LrConflict;
                },
            }
            try row.shift.append(self.allocator, .{ .terminal = terminal, .new_state = state });
        }
        pub fn endState(_: @This(), _: lr0.InternedStates.Id) Error!void {}
        pub fn endTableGen(self: *@This(), total_states: lr0.InternedStates.Id) Error!void {
            const symbol_spec = self.symbol_spec.?;
            try self.skeleton.writeProlog(symbol_spec, self.productions);
            const actions = self.action_table.items;
            try switch (self.action_packing) {
                .@"packed" => lr0ActionTableToActionMethodPacked(self.skeleton, symbol_spec, actions, self.allocator),
                .nested_switch => lr0ActionTableToActionMethodSwitch(self.skeleton, symbol_spec, actions),
            };
            if (try self.skeleton.implementListNonRejectTerminals()) {
                try lr0ActionTableToListNonRejectTerminals(self.skeleton, actions);
                try self.skeleton.endMethod();
            }
            try self.goto_handler.writeGotoMethod(self.allocator, self.skeleton, symbol_spec, total_states);
            try self.skeleton.writeEpilog(total_states);
        }
    };
}

fn lr0ActionTableToActionMethodSwitch(skeleton: *ParserSkeleton, symbol_spec: *const sym.SymbolSpec, actions: []Lr0ActionRow) std.Io.Writer.Error!void {
    try skeleton.implementAction();
    try skeleton.z.writeLine("return switch (state) {");
    skeleton.z.indent(); // outer switch
    const num_states: lr0.InternedStates.Id = @intCast(actions.len);
    const state_bits = skeleton.stateBits(num_states);
    const tag_bits = skeleton.tagBackingIntBits(symbol_spec);
    for (actions, 0..) |action_row, state| {
        try skeleton.z.writeIndent();
        try skeleton.z.out.print("{} => ", .{state});
        switch (action_row) {
            .reject => try skeleton.z.out.writeAll(".reject"),
            .reduce => |prod_id| try skeleton.writeReduceAction(prod_id),
            .shift => |shifts| {
                try skeleton.z.out.writeAll("switch (lookahead) {");
                for (shifts.items) |entry| {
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
                if (shifts.items.len < (@as(usize, 1) << @intCast(tag_bits))) {
                    try skeleton.z.out.writeAll("else => .reject");
                }
                try skeleton.z.out.writeAll("}");
            },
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

fn lr0ActionTableToActionMethodPacked(skeleton: *ParserSkeleton, symbol_spec: *const sym.SymbolSpec, actions: []Lr0ActionRow, scrap_allocator: std.mem.Allocator) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
    var backend: Lr0ActionTablePackerBackend = .{
        .actions = actions,
        .eoi = symbol_spec.terminals.eoi,
    };
    var packer = try Packer(Lr0ActionTablePackerBackend).init(symbol_spec, &backend, scrap_allocator);
    defer packer.deinit();
    try packer.makePack();
    try packer.emit(skeleton);
}

const Lr0ActionTablePackerBackend = struct {
    /// BORROWED action table
    actions: []Lr0ActionRow,
    /// EOI terminal ID
    eoi: sym.Terminals.Id,

    pub const StateId = lr0.InternedStates.Id;

    pub const ExceptionIterator = struct {
        row: *const Lr0ActionRow,
        /// `eoi` from the owner
        eoi: sym.Terminals.Id,
        /// Next index to return for `.shift` rows. Value is capped by column
        /// size i.e. max number of terminals.
        i: sym.Terminals.Id = 0,

        pub fn next(self: *@This()) ?Packer(Lr0ActionTablePackerBackend).ActionEntry {
            return switch (self.row.*) {
                // No exception when the entire row is the same action
                .reduce, .reject => null,
                .shift => |shifts| if (self.i == shifts.items.len) null else blk: {
                    const s = shifts.items[self.i];
                    self.i += 1;
                    break :blk .{
                        .check = s.terminal,
                        .action = if (s.terminal == self.eoi) .accept else .{ .shift = s.new_state },
                    };
                },
            };
        }
    };

    pub fn numStates(self: @This()) lr0.InternedStates.Id {
        return @intCast(self.actions.len);
    }

    pub const QueryError = error{};

    pub fn rowDefault(self: *@This(), state: lr0.InternedStates.Id) QueryError!Packer(Lr0ActionTablePackerBackend).CompactAction {
        return switch (self.actions[state]) {
            .reduce => |production| .{ .reduce = production },
            .reject, .shift => .reject,
        };
    }

    pub fn rowExceptions(self: *@This(), state: lr0.InternedStates.Id) QueryError!ExceptionIterator {
        return .{ .row = &self.actions[state], .eoi = self.eoi };
    }
};

fn lr0ActionTableToListNonRejectTerminals(skeleton: *ParserSkeleton, actions: []Lr0ActionRow) std.Io.Writer.Error!void {
    try skeleton.z.writeIndent();
    try skeleton.z.out.writeAll("const lookup = [_]?[]const Token.TagSize{");
    for (actions) |row| {
        switch (row) {
            .reject => try skeleton.z.out.writeAll("&.{}"),
            .reduce => try skeleton.z.out.writeAll("null"),
            .shift => |shifts| {
                try skeleton.z.out.writeAll("&[_]Token.TagSize{");
                for (shifts.items) |shift| {
                    try skeleton.z.out.print("{},", .{shift.terminal});
                }
                try skeleton.z.out.writeByte('}');
            },
        }
        try skeleton.z.out.writeByte(',');
    }
    try skeleton.z.out.writeAll("};\n"); // end const lookup
    try skeleton.listNonRejectTerminalsByLookup(true);
}
