//! Shared ACTION table code emission logic for non-LR(0) algorithms.
const std = @import("std");

const common = @import("./common.zig");
const non_lr0 = @import("./non_lr0.zig");
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");

/// Specialized `ActionHandler(void)`.
fn ActionHandlerNoConflict(comptime ConflictHandler: fn (comptime type) type, comptime StateId: type) type {
    return struct {
        symbol_spec: *const sym.SymbolSpec,
        /// Borrowed
        conflict_handler: *ConflictHandler(void),

        // --- Internal
        /// ACTION[state][terminal]
        action_table: std.ArrayList(non_lr0.ActionRow(StateId)),
        /// Current ACTION row we're building, null if none exists
        current_row: BuildingActionRow,
        /// If we've started the first ACTION row.
        started_first_row: bool,

        /// A row in an ACTION table that is *being built*.
        const BuildingActionRow = struct {
            /// Length is number of terminals; records if each terminal has a
            /// corresponding action. For conflict detection.
            occupied: std.DynamicBitSetUnmanaged,
            /// The actual action row.
            row: ?non_lr0.ActionRow(StateId),

            pub fn init(allocator: std.mem.Allocator, num_terminals: sym.Terminals.Id) std.mem.Allocator.Error!@This() {
                const occupied = try std.DynamicBitSetUnmanaged.initEmpty(allocator, num_terminals);
                errdefer occupied.deinit(allocator);
                return .{
                    .occupied = occupied,
                    .row = null,
                };
            }

            pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                defer self.* = undefined;
                self.occupied.deinit(allocator);
                if (self.row) |row| {
                    var row_ = row;
                    row_.deinit(allocator);
                }
            }

            /// Start a building row.
            pub fn beginRow(self: *@This()) void {
                self.occupied.unsetAll();
                self.row = .empty;
            }

            /// End the current building row, returning the resulting row (ownership
            /// is transferred).
            pub fn endRow(self: *@This()) non_lr0.ActionRow(StateId) {
                defer self.row = null;
                return self.row.?;
            }
        };

        pub fn init(allocator: std.mem.Allocator, symbol_spec: *const sym.SymbolSpec, conflict_handler: *ConflictHandler(void)) std.mem.Allocator.Error!@This() {
            const building_row = try BuildingActionRow.init(allocator, symbol_spec.terminals.count);
            errdefer building_row.deinit(allocator);
            return .{
                .symbol_spec = symbol_spec,
                .conflict_handler = conflict_handler,
                .action_table = .empty,
                .current_row = building_row,
                .started_first_row = false,
            };
        }

        pub fn free(self: *@This(), allocator: std.mem.Allocator) void {
            for (self.action_table.items) |*row| {
                row.deinit(allocator);
            }
            self.action_table.deinit(allocator);
            self.current_row.deinit(allocator);
        }

        pub const ActionError = error{LrConflict} || std.mem.Allocator.Error;

        fn potentialEndOfPreviousRow(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            if (self.started_first_row) {
                @branchHint(.likely);
                try self.action_table.append(allocator, self.current_row.endRow());
            } else {
                self.started_first_row = true;
            }
        }
        pub fn newState(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            try self.potentialEndOfPreviousRow(allocator);
            self.current_row.beginRow();
        }
        pub fn shift(self: *@This(), allocator: std.mem.Allocator, terminal: sym.Terminals.Id, new_state: StateId) ActionError!void {
            if (self.current_row.occupied.isSet(terminal)) {
                // We have to find the reduce rule that is in conflict
                const reduce = self.current_row.row.?.searchForReduce(terminal).?;
                const outcome = self.conflict_handler.onShiftReduce(terminal, reduce);
                std.debug.assert(outcome == error.LrConflict);
                return error.LrConflict;
            }
            self.current_row.occupied.set(terminal);
            try self.current_row.row.?.shifts.append(allocator, .{ .terminal = terminal, .new_state = new_state });
        }
        pub fn reduceMultiple(self: *@This(), allocator: std.mem.Allocator, terminals: std.DynamicBitSetUnmanaged, production: cfg.CfgProductions.Id) ActionError!void {
            { // Conflict detection
                var row_copy = try self.current_row.occupied.clone(allocator);
                defer row_copy.deinit(allocator);
                row_copy.setIntersection(terminals);
                // If conflict, find one example lookahead to report on
                if (row_copy.findFirstSet()) |terminal| {
                    // Must be a reduce-reduce conflict since all shift calls come
                    // after the reduce call.
                    const other_reduce = self.current_row.row.?.searchForReduce(@intCast(terminal)).?;
                    const outcome = self.conflict_handler.onReduceReduce(production, other_reduce, @intCast(terminal));
                    std.debug.assert(outcome == error.LrConflict);
                    return error.LrConflict;
                }
            }
            const n_lookaheads = terminals.count();
            var lookaheads = try allocator.alloc(sym.Terminals.Id, n_lookaheads);
            errdefer allocator.free(lookaheads);
            var it = terminals.iterator(.{});
            var i: sym.Terminals.Id = 0;
            while (it.next()) |terminal| {
                lookaheads[i] = @intCast(terminal);
                i += 1;
            }
            self.current_row.occupied.setUnion(terminals);
            try self.current_row.row.?.reduces.append(allocator, .{
                .lookaheads = lookaheads,
                .production = production,
            });
        }
        pub fn acceptOnEoi(self: *@This(), allocator: std.mem.Allocator) ActionError!void {
            // New `state` can be any
            return self.shift(allocator, self.symbol_spec.terminals.eoi, 0);
        }
        pub fn done(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            try self.potentialEndOfPreviousRow(allocator);
        }
    };
}

/// Emit Zig code to handle any LR-style ACTION table. A `ConflictResolver`
/// of `void` means no conflict resolution.
pub fn ActionHandler(comptime ConflictHandler: fn (comptime type) type, comptime ConflictResolver: type, comptime StateId: type) type {
    if (ConflictResolver == void) {
        // We have specialized the case when no conflict resolution is needed
        // (optimized code/data model).
        return ActionHandlerNoConflict(ConflictHandler, StateId);
    }
    return struct {
        symbol_spec: *const sym.SymbolSpec,
        /// Borrowed
        conflict_handler: *ConflictHandler(ConflictResolver),
        /// ACTION[state][terminal]
        action_table: std.ArrayList(non_lr0.ActionRow(StateId)),

        // --- Internal
        /// Lazy array of length (number of terminals) for conflict detection
        /// and resolution. It is called lazy because it persists across
        /// states.
        lazy: []LazyEntry,
        /// Whether the corresponding `lazy` array slot contains a valid entry.
        /// We don't use `[]?LazyEntry` because they costs 4 bytes to be added
        /// per item when only 1 bit of those is needed.
        has_lazy: std.DynamicBitSetUnmanaged,
        /// Currently building row.
        current_row: BuildingActionRow,
        /// If we've started the first ACTION row.
        started_first_row: bool,

        /// Refers to an ACTION cell that is a reduce. See `.lazy`.
        const LazyEntry = struct {
            /// For which state is this?
            state: StateId,
            /// Index in `row.reduces` for that state's `ActionRow(StateId)`.
            /// Capped by number of columns i.e. number of terminals.
            group_index: sym.Terminals.Id,
        };
        /// An ACTION row being built (corresponds to current state).
        const BuildingActionRow = struct {
            /// The shifts ArrayList's ownership is transferred to the completed
            /// row directly.
            shifts: std.ArrayList(common.ShiftCell(StateId)),
            /// This array list never has its objects deinited to prevent
            /// reallocation over different states. Its len represents how
            /// many have been inited.
            raw_reduces: std.ArrayList(ReduceGroup),
            /// Actual length of `raw_reduces` with contents.
            reduce_len: sym.Terminals.Id,

            /// Similar to `GroupedReduce` but allows efficient modification on
            /// `.lookaheads` (for conflict resolution).
            const ReduceGroup = struct {
                /// Production ID used to reduce.
                production: cfg.CfgProductions.Id,
                /// We can't do ArrayList because we want efficient random removal.
                /// A BBST works here but that's kind of expensive in constant. In
                /// the end I decided we should just keep bitset from upstream
                /// (follow set).
                lookaheads: std.DynamicBitSetUnmanaged,

                pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                    self.lookaheads.deinit(allocator);
                    self.* = undefined;
                }
            };

            pub const init: @This() = .{
                .shifts = .empty,
                .raw_reduces = .empty,
                .reduce_len = 0,
            };

            pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                self.shifts.deinit(allocator);
                for (self.raw_reduces.items) |*reduce_group| {
                    reduce_group.deinit(allocator);
                }
                self.raw_reduces.deinit(allocator);
            }

            pub fn addReduce(self: *@This(), allocator: std.mem.Allocator, production: cfg.CfgProductions.Id, lookaheads: std.DynamicBitSetUnmanaged) std.mem.Allocator.Error!void {
                if (self.reduce_len == self.raw_reduces.items.len) {
                    // If not enough space, allocate new
                    // initEmpty is not important (bits can be undefined)
                    var new_lookaheads = try std.DynamicBitSetUnmanaged.initEmpty(allocator, lookaheads.bit_length);
                    errdefer new_lookaheads.deinit(allocator);
                    try self.raw_reduces.append(allocator, .{
                        .lookaheads = new_lookaheads,
                        .production = undefined,
                    });
                }
                const group = &self.raw_reduces.items[self.reduce_len];
                group.production = production;
                const num_masks = std.math.divCeil(usize, lookaheads.bit_length, @typeInfo(std.DynamicBitSetUnmanaged.MaskInt).int.bits) catch unreachable;
                @memcpy(group.lookaheads.masks[0..num_masks], lookaheads.masks[0..num_masks]);
                self.reduce_len += 1;
            }

            pub fn popReduce(self: *@This()) void {
                self.reduce_len -= 1;
            }

            pub fn getReduce(self: @This(), index: sym.Terminals.Id) *ReduceGroup {
                return &self.raw_reduces.items[index];
            }

            /// End the current building row and return the resulting row
            /// (ownership transferred).
            pub fn endRow(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!non_lr0.ActionRow(StateId) {
                var reduces_slice = try allocator.alloc(non_lr0.GroupedReduces, self.reduce_len);
                errdefer allocator.free(reduces_slice);
                const reduces: std.ArrayList(non_lr0.GroupedReduces) = .fromOwnedSlice(reduces_slice);
                var i: sym.Terminals.Id = 0;
                errdefer {
                    for (0..i) |j| {
                        allocator.free(reduces_slice[j].lookaheads);
                    }
                }
                while (i < self.reduce_len) : (i += 1) {
                    const raw = self.raw_reduces.items[i];
                    var lookaheads = try allocator.alloc(sym.Terminals.Id, raw.lookaheads.count());
                    errdefer allocator.free(lookaheads);
                    var it = raw.lookaheads.iterator(.{});
                    var j: sym.Terminals.Id = 0;
                    while (it.next()) |lookahead| {
                        lookaheads[j] = @intCast(lookahead);
                        j += 1;
                    }
                    reduces_slice[i] = .{
                        .production = raw.production,
                        .lookaheads = lookaheads,
                    };
                }
                defer {
                    // On success:
                    self.reduce_len = 0;
                    self.shifts = .empty;
                }
                return .{
                    .shifts = self.shifts,
                    .reduces = reduces,
                };
            }
        };

        pub fn init(allocator: std.mem.Allocator, symbol_spec: *const sym.SymbolSpec, conflict_handler: *ConflictHandler(ConflictResolver)) std.mem.Allocator.Error!@This() {
            const lazy = try allocator.alloc(LazyEntry, symbol_spec.terminals.count);
            errdefer allocator.free(lazy);
            const has_lazy = try std.DynamicBitSetUnmanaged.initEmpty(allocator, symbol_spec.terminals.count);
            errdefer has_lazy.deinit(allocator);
            return .{
                .symbol_spec = symbol_spec,
                .conflict_handler = conflict_handler,
                .action_table = .empty,
                .lazy = lazy,
                .has_lazy = has_lazy,
                .current_row = .init,
                .started_first_row = false,
            };
        }

        pub fn free(self: *@This(), allocator: std.mem.Allocator) void {
            for (self.action_table.items) |*row| {
                row.deinit(allocator);
            }
            self.action_table.deinit(allocator);
            self.current_row.deinit(allocator);
            self.has_lazy.deinit(allocator);
            allocator.free(self.lazy);
            self.* = undefined;
        }

        pub const ActionError = error{LrConflict} || std.mem.Allocator.Error || ConflictResolver.Error;

        fn potentialEndOfPreviousRow(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            if (self.started_first_row) {
                @branchHint(.likely);
                var row = try self.current_row.endRow(allocator);
                errdefer row.deinit(allocator);
                try self.action_table.append(allocator, row);
            } else {
                self.started_first_row = true;
            }
        }
        pub fn newState(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            try self.potentialEndOfPreviousRow(allocator);
        }
        // Remember reduce callbacks get called prior to shift callbacks for
        // any given state.
        pub fn reduceMultiple(self: *@This(), allocator: std.mem.Allocator, terminals: std.DynamicBitSetUnmanaged, production: cfg.CfgProductions.Id) ActionError!void {
            const state: StateId = @intCast(self.action_table.items.len);
            var it = terminals.iterator(.{});
            const group_index = self.current_row.reduce_len;
            try self.current_row.addReduce(allocator, production, terminals);
            var won_at_least_once = false;
            while (it.next()) |terminal| {
                // Check for conflict
                var this_rule_won = true;
                if (self.has_lazy.isSet(terminal)) {
                    const existing = self.lazy[terminal];
                    if (existing.state == state) {
                        // Oops, reduce-reduce conflict!
                        const reduce_group = self.current_row.getReduce(existing.group_index);
                        const which: u1 = try self.conflict_handler.onReduceReduce(reduce_group.production, production, @intCast(terminal));
                        if (which == 1) {
                            // Replace with new reduce
                            reduce_group.lookaheads.unset(terminal);
                        } else {
                            // Retain the old reduce
                            this_rule_won = false;
                            self.current_row.getReduce(group_index).lookaheads.unset(terminal);
                        }
                    } else {
                        // Nothing to do since the lazy entry will be
                        // overwritten anyway.
                    }
                } else {
                    self.has_lazy.set(terminal);
                }
                // Update the lazy array
                if (this_rule_won) {
                    self.lazy[terminal] = .{ .state = state, .group_index = group_index };
                    won_at_least_once = true;
                }
            }
            // Small optimization: make sure the rule is not useless (empty
            // lookahead set) (removing this does not change the correctness)
            if (!won_at_least_once) {
                self.current_row.popReduce();
            }
        }
        pub fn shift(self: *@This(), allocator: std.mem.Allocator, terminal: sym.Terminals.Id, new_state: StateId) ActionError!void {
            const state: StateId = @intCast(self.action_table.items.len);
            // Check for conflict
            // The shift action does not go into the lazy array at all since
            // all shift-reduce conflicts are detected in `shift`, thanks to
            // the fact that shift calls come after reduce calls.
            var do_shift = true;
            if (self.has_lazy.isSet(terminal)) {
                const existing = self.lazy[terminal];
                if (existing.state == state) {
                    // Oops, shift-reduce conflict
                    const reduce_group = self.current_row.getReduce(existing.group_index);
                    const which = try self.conflict_handler.onShiftReduce(terminal, reduce_group.production);
                    switch (which) {
                        .shift => {
                            // Replace reduce with shift
                            reduce_group.lookaheads.unset(terminal);
                        },
                        .reduce => {
                            // Retain reduce
                            do_shift = false;
                        },
                    }
                } else { // Expired lazy entry
                    // This is optional:
                    self.has_lazy.unset(terminal);
                }
            }
            if (do_shift) {
                try self.current_row.shifts.append(allocator, .{ .terminal = terminal, .new_state = new_state });
            }
        }
        pub fn acceptOnEoi(self: *@This(), allocator: std.mem.Allocator) ActionError!void {
            // `new_state` can be anything (shifting on EOI = accept)
            return self.shift(allocator, self.symbol_spec.terminals.eoi, 0);
        }
        pub fn done(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            try self.potentialEndOfPreviousRow(allocator);
        }
    };
}
