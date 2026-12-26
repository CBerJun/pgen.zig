const std = @import("std");

const common = @import("./common.zig");
const lr0_core = @import("../lr0.zig");
const lr1_core = @import("../lr1.zig");
const conflict_resolver = @import("../conflict_resolver.zig");
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");
const bitset_mod = @import("../bitset.zig");

/// A conflict reported to the user with additional information on context
/// (i.e. core set of state). For LR(0)-family only.
pub const Lr0ConflictReport = struct {
    /// Owned slice
    core_set: []lr0_core.Item,
    /// Lookahead may be null for a reduce-reduce conflict under LR(0)
    lookahead: ?sym.Terminals.Id,
    action1: common.ReportedAction,
    action2: common.ReportedAction,

    pub fn free(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.core_set);
    }
};

/// Common logic for LR(0) backends to resolve/report conflicts. This does not
/// implement a backend: it is intended to be used by other backends as a wrapper
/// for the `ConflictResolver` interface. `ConflictResolver` may be void.
pub fn Lr0ConflictHandler(comptime ConflictResolver: type) type {
    return struct {
        /// Used to allocate the report
        allocator: std.mem.Allocator,
        conflict_resolver: ConflictResolver,
        // Internal:
        productions: *const cfg.CfgProductions = undefined,
        compact_items: *const lr0_core.CompactItems = undefined,
        /// A `states` of `null` means `beginTableGen` has not been called.
        states: ?*const std.ArrayList([]const lr0_core.CompactItems.Id) = null,
        /// If there is a conflict, it will be logged to here.
        conflict_report: ?Lr0ConflictReport = null,
        /// The current state we are working on
        current_state: lr0_core.InternedStates.Id = undefined,

        pub fn deinit(self: *@This()) void {
            if (self.conflict_report) |cr|
                cr.free(self.allocator);
            self.* = undefined;
        }

        pub fn beginTableGen(self: *@This(), productions: *const cfg.CfgProductions, compact_items: *const lr0_core.CompactItems, states: *const std.ArrayList([]const lr0_core.CompactItems.Id)) void {
            self.productions = productions;
            self.compact_items = compact_items;
            self.states = states;
        }

        pub fn setCurrentState(self: *@This(), state: lr0_core.InternedStates.Id) void {
            self.current_state = state;
        }

        /// `LrConflict` means conflict resolver can't resolve it.
        pub const ResolutionError = error{LrConflict} || std.mem.Allocator.Error || (if (ConflictResolver == void) error{} else ConflictResolver.Error);

        /// Attempt to handle a *pending* reduce-reduce conflict *at current state*.
        pub fn onReduceReduce(self: *@This(), reduce0: cfg.CfgProductions.Id, reduce1: cfg.CfgProductions.Id, lookahead: ?sym.Terminals.Id) ResolutionError!u1 {
            if (ConflictResolver != void) {
                if (try self.conflict_resolver.resolveReduceReduce(.{ self.productions.lhs[reduce0], self.productions.lhs[reduce1] })) |which| {
                    return which;
                }
            }
            // Unresolved conflict
            try self.report(.{ .reduce = reduce0 }, .{ .reduce = reduce1 }, lookahead);
            return error.LrConflict;
        }

        pub fn onShiftReduce(self: *@This(), terminal: sym.Terminals.Id, reduce: cfg.CfgProductions.Id) ResolutionError!conflict_resolver.ShiftReduceDecision {
            if (ConflictResolver != void) {
                if (try self.conflict_resolver.resolveShiftReduce(terminal, self.productions.lhs[reduce])) |decision| {
                    return decision;
                }
            }
            // Unresolved conflict
            try self.report(.shift, .{ .reduce = reduce }, terminal);
            return error.LrConflict;
        }

        /// Report and store an *unresolved* conflict *at current state*.
        pub fn report(self: *@This(), action1: common.ReportedAction, action2: common.ReportedAction, lookahead: ?sym.Terminals.Id) std.mem.Allocator.Error!void {
            std.debug.assert(self.conflict_report == null);
            const core = self.states.?.items[self.current_state];
            const materialized_core = try self.allocator.alloc(lr0_core.Item, core.len);
            errdefer self.allocator.free(materialized_core);
            for (core, materialized_core) |item_id, *item_ptr| {
                item_ptr.* = self.compact_items.materialize(item_id);
            }
            self.conflict_report = Lr0ConflictReport{
                .action1 = action1,
                .action2 = action2,
                .core_set = materialized_core,
                .lookahead = lookahead,
            };
        }

        /// Transfer `conflict_report` to caller if possible; use `self.allocator`
        /// to deinit it.
        pub fn getOwnedReport(self: *@This()) ?Lr0ConflictReport {
            defer self.conflict_report = null;
            return self.conflict_report;
        }
    };
}

/// A conflict reported to the user for LR(1)-family.
pub const Lr1ConflictReport = struct {
    /// Owned memory
    lr0_core: []lr0_core.Item,
    /// Lookaheads for each item in `lr0_core`.
    lookahead_sets: bitset_mod.BitsetArray,
    action1: common.ReportedAction,
    action2: common.ReportedAction,
    lookahead: sym.Terminals.Id,

    pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.lr0_core);
        self.lookahead_sets.deinit(allocator);
    }
};

/// Common logic for LR(1)-family backends to resolve/report conflicts.
/// See `Lr0ConflictHandler`. Similar usage.
/// `ConflictResolver` can be void.
pub fn Lr1ConflictHandler(comptime ConflictResolver: type) type {
    return struct {
        /// Used to allocate the report
        allocator: std.mem.Allocator,
        conflict_resolver: ConflictResolver,
        // Internal:
        productions: *const cfg.CfgProductions = undefined,
        /// A `states` of `null` means `beginTableGen` has not been called.
        states: ?*const lr1_core.InternedStates = null,
        lr0_compact_items: *const lr0_core.CompactItems = undefined,
        /// If there is a conflict, it will be logged to here.
        conflict_report: ?Lr1ConflictReport = null,
        current_state: lr1_core.InternedStates.Id = undefined,

        pub fn deinit(self: *@This()) void {
            if (self.conflict_report) |cr|
                cr.deinit(self.allocator);
            self.* = undefined;
        }

        pub fn beginTableGen(self: *@This(), productions: *const cfg.CfgProductions, compact_items: *const lr0_core.CompactItems, states: *const lr1_core.InternedStates) void {
            self.productions = productions;
            self.lr0_compact_items = compact_items;
            self.states = states;
        }

        pub fn setCurrentState(self: *@This(), state: lr1_core.InternedStates.Id) void {
            self.current_state = state;
        }

        /// `LrConflict` means conflict resolver can't resolve it.
        pub const ResolutionError = error{LrConflict} || std.mem.Allocator.Error || (if (ConflictResolver == void) error{} else ConflictResolver.Error);

        /// Attempt to handle a *pending* reduce-reduce conflict *at current state*.
        pub fn onReduceReduce(self: *@This(), reduce0: cfg.CfgProductions.Id, reduce1: cfg.CfgProductions.Id, lookahead: sym.Terminals.Id) ResolutionError!u1 {
            if (ConflictResolver != void) {
                if (try self.conflict_resolver.resolveReduceReduce(.{ self.productions.lhs[reduce0], self.productions.lhs[reduce1] })) |which| {
                    return which;
                }
            }
            // Unresolved conflict
            try self.report(.{ .reduce = reduce0 }, .{ .reduce = reduce1 }, lookahead);
            return error.LrConflict;
        }

        pub fn onShiftReduce(self: *@This(), terminal: sym.Terminals.Id, reduce: cfg.CfgProductions.Id) ResolutionError!conflict_resolver.ShiftReduceDecision {
            if (ConflictResolver != void) {
                if (try self.conflict_resolver.resolveShiftReduce(terminal, self.productions.lhs[reduce])) |decision| {
                    return decision;
                }
            }
            // Unresolved conflict
            try self.report(.shift, .{ .reduce = reduce }, terminal);
            return error.LrConflict;
        }

        /// Report and store an *unresolved* conflict *at current state*.
        pub fn report(self: *@This(), action1: common.ReportedAction, action2: common.ReportedAction, lookahead: sym.Terminals.Id) std.mem.Allocator.Error!void {
            std.debug.assert(self.conflict_report == null);
            var lr0_state: lr0_core.InternedStates.Id = undefined;
            var lookahead_sets: bitset_mod.BitsetArray = undefined;
            self.states.?.at(self.current_state, &lr0_state, &lookahead_sets);
            const lr0_core_items = self.states.?.lr0_states.coreOf(lr0_state);
            const materialized_core = try self.allocator.alloc(lr0_core.Item, lr0_core_items.len);
            errdefer self.allocator.free(materialized_core);
            for (lr0_core_items, materialized_core) |item_id, *item_ptr| {
                item_ptr.* = self.lr0_compact_items.materialize(item_id);
            }
            const lookahead_sets_owned = try lookahead_sets.clone(self.allocator);
            errdefer self.allocator.free(lookahead_sets_owned);
            self.conflict_report = Lr1ConflictReport{
                .action1 = action1,
                .action2 = action2,
                .lr0_core = materialized_core,
                .lookahead = lookahead,
                .lookahead_sets = lookahead_sets_owned,
            };
        }

        /// Transfer `conflict_report` to caller if possible; use `self.allocator`
        /// to deinit it.
        pub fn getOwnedReport(self: *@This()) ?Lr1ConflictReport {
            defer self.conflict_report = null;
            return self.conflict_report;
        }
    };
}
