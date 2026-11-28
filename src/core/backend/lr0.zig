//! LR(0) (and excluding SLR) code emission backend.
const std = @import("std");

const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const common = @import("./common.zig");
const Packer = @import("./packer.zig").Packer;
const lr0 = @import("../lr0.zig");
const cfg = @import("../cfg.zig");
const sym = @import("../sym.zig");

/// A row in a LR(0) ACTION table (what to do in a state). No support for
/// conflict resolution (use `ActionRow` instead).
pub const Lr0ActionRow = union(enum) {
    /// Always reject
    reject,
    /// Always reduce using this production
    reduce: u32,
    /// Shift/Accept based on (indexed by) upcoming terminal, or reject.
    shift: std.ArrayList(struct {
        /// Terminal needed to see
        terminal: u32,
        /// New state to transition to, or undefined if `terminal` is End of
        /// Input (accepting)
        new_state: u32,
    }),

    pub fn free(self: *@This(), allocator: std.mem.Allocator) void {
        switch (self.*) {
            .shift => |*x| {
                x.deinit(allocator);
            },
            else => {},
        }
    }
};

/// Naive LR(0) backend that emits Zig source with
/// **no conflict resolution** using switch statements for all mappings.
pub fn Lr0Backend(comptime GotoHandler: type) type {
    return struct {
        skeleton: *ParserSkeleton,
        // Internal fields:
        /// A `states` of `null` means `beginTableGen` has not been called.
        states: ?*const std.ArrayList([]lr0.Item) = null,
        allocator: std.mem.Allocator = undefined,
        symbol_spec: *const sym.SymbolSpec = undefined,
        productions: *const cfg.CfgProductions = undefined,
        /// ACTION[state][terminal]
        action_table: std.ArrayList(Lr0ActionRow) = .empty,
        goto_handler: GotoHandler,
        /// If there is a conflict, it will be logged to here.
        conflict_report: ?common.ReportedConflict(lr0.Item) = null,
        /// How many times `beginState` has been called
        state_counter: u32 = 0,
        /// Packing preference for ACTION table
        action_packing: common.PackingTag,

        pub fn free(self: *@This()) void {
            if (self.states == null) {
                return;
            }
            self.states = null;
            for (self.action_table.items) |*row| {
                row.free(self.allocator);
            }
            self.action_table.deinit(self.allocator);
            self.goto_handler.free(self.allocator);
            if (self.conflict_report) |cr| {
                cr.free(self.allocator);
            }
        }

        pub const Error = error{LrConflict} || std.Io.Writer.Error || std.mem.Allocator.Error;

        pub fn beginTableGen(self: *@This(), symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, states: *const std.ArrayList([]lr0.Item), allocator: std.mem.Allocator) Error!void {
            self.states = states;
            self.allocator = allocator;
            self.symbol_spec = symbol_spec;
            self.productions = productions;
            if (std.meta.hasMethod(GotoHandler, "begin")) {
                // Optional GOTO handler initializer
                try self.goto_handler.begin(allocator, symbol_spec);
            }
        }
        pub fn beginState(self: *@This()) Error!void {
            self.state_counter += 1;
            try self.action_table.append(self.allocator, .reject);
            try self.goto_handler.newState(self.allocator);
        }
        pub fn acceptOnEoi(self: *@This()) Error!void {
            // `state` can be anything.
            try self.shift(self.symbol_spec.terminals.eoi, 0);
        }
        pub fn reduce(self: *@This(), production: u32) Error!void {
            const row = &self.action_table.items[self.action_table.items.len - 1];
            switch (row.*) {
                .reject => {
                    row.* = .{ .reduce = production };
                },
                .shift => unreachable, // all reduce calls come after all shifts calls
                .reduce => |other_prod| {
                    try self.reportConflict(
                        .{ .reduce = other_prod },
                        .{ .reduce = production },
                        null,
                    );
                    return error.LrConflict;
                },
            }
        }
        pub fn goto(self: *@This(), nt: u32, state: u32) Error!void {
            try self.goto_handler.goto(self.allocator, nt, state);
        }
        pub fn shift(self: *@This(), terminal: u32, state: u32) Error!void {
            const row = &self.action_table.items[self.action_table.items.len - 1];
            switch (row.*) {
                .reject => {
                    row.* = .{ .shift = .empty };
                },
                .shift => {},
                .reduce => |reduce_by| {
                    try self.reportConflict(
                        .{ .shift = state },
                        .{ .reduce = reduce_by },
                        terminal,
                    );
                    return error.LrConflict;
                },
            }
            try row.shift.append(self.allocator, .{ .terminal = terminal, .new_state = state });
        }
        pub fn endTableGen(self: *@This()) Error!void {
            try self.skeleton.writeProlog(self.symbol_spec, self.productions);
            try switch (self.action_packing) {
                .@"packed" => lr0ActionTableToActionMethodPacked(self.skeleton, self.symbol_spec, self.productions, self.action_table.items, self.allocator),
                .nested_switch => try lr0ActionTableToActionMethodSwitch(self.skeleton, self.symbol_spec, self.productions, self.action_table.items),
            };
            try self.goto_handler.writeGotoMethod(self.allocator, self.skeleton, self.symbol_spec);
            const num_states: u32 = @intCast(self.states.?.items.len);
            try self.skeleton.writeEpilog(num_states);
        }

        /// Report a conflict at current state. We don't have conflict resolution
        /// support since we assume if a state can reduce it must reduce for all
        /// lookahead tokens.
        fn reportConflict(self: *@This(), action1: common.Action, action2: common.Action, lookahead: ?u32) std.mem.Allocator.Error!void {
            const copied_core_set = try self.allocator.dupe(lr0.Item, self.states.?.items[self.state_counter - 1]);
            self.conflict_report = .{
                .action1 = action1,
                .action2 = action2,
                .lookahead = lookahead,
                .core_set = copied_core_set,
            };
        }
    };
}

fn lr0ActionTableToActionMethodSwitch(skeleton: *ParserSkeleton, symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, actions: []Lr0ActionRow) std.Io.Writer.Error!void {
    try skeleton.implementAction();
    try skeleton.z.writeLine("return switch (state) {");
    skeleton.z.indent(); // outer switch
    const num_states: u32 = @intCast(actions.len);
    const state_bits = skeleton.stateBits(num_states);
    const tag_bits = skeleton.tagBackingIntBits(symbol_spec);
    for (actions, 0..) |action_row, state| {
        try skeleton.z.writeIndent();
        try skeleton.z.out.print("{} => ", .{state});
        switch (action_row) {
            .reject => try skeleton.z.out.writeAll(".reject"),
            .reduce => |prod_id| try skeleton.writeReduceAction(productions, prod_id),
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

fn lr0ActionTableToActionMethodPacked(skeleton: *ParserSkeleton, symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, actions: []Lr0ActionRow, scrap_allocator: std.mem.Allocator) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
    var backend: Lr0ActionTablePackerBackend = .{
        .actions = actions,
        .eoi = symbol_spec.terminals.eoi,
    };
    var packer = try Packer(Lr0ActionTablePackerBackend).init(symbol_spec, productions, &backend, scrap_allocator);
    defer packer.deinit();
    try packer.makePack();
    try packer.emit(skeleton);
}

const Lr0ActionTablePackerBackend = struct {
    /// BORROWED action table
    actions: []Lr0ActionRow,
    /// EOI terminal ID
    eoi: u32,

    pub const ExceptionIterator = struct {
        row: *const Lr0ActionRow,
        /// `eoi` from the owner
        eoi: u32,
        /// Next index to return for `.shift` rows.
        i: u32 = 0,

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

    pub fn numStates(self: @This()) u32 {
        return @intCast(self.actions.len);
    }

    pub const QueryError = error{};

    pub fn rowDefault(self: *@This(), state: u32) QueryError!Packer(Lr0ActionTablePackerBackend).CompactAction {
        return switch (self.actions[state]) {
            .reduce => |production| .{ .reduce = production },
            .reject, .shift => .reject,
        };
    }

    pub fn rowExceptions(self: *@This(), state: u32) QueryError!ExceptionIterator {
        return .{ .row = &self.actions[state], .eoi = self.eoi };
    }
};
