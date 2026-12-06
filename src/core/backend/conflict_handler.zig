const std = @import("std");

const common = @import("./common.zig");
const lr0_core = @import("../lr0.zig");
const conflict_resolver = @import("../conflict_resolver.zig");
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");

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
        conflict_report: ?common.ReportedConflict(lr0_core.Item) = null,
        /// How many times `beginState` has been called
        state_counter: lr0_core.InternedStates.Id = 0,

        pub fn deinit(self: *@This()) void {
            if (self.conflict_report) |*cr|
                cr.free(self.allocator);
            self.* = undefined;
        }

        pub fn beginTableGen(self: *@This(), productions: *const cfg.CfgProductions, compact_items: *const lr0_core.CompactItems, states: *const std.ArrayList([]const lr0_core.CompactItems.Id)) void {
            self.productions = productions;
            self.compact_items = compact_items;
            self.states = states;
        }

        pub fn beginState(self: *@This()) void {
            self.state_counter += 1;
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
            const core = self.states.?.items[self.state_counter - 1];
            const materialized_core = try self.allocator.alloc(lr0_core.Item, core.len);
            errdefer self.allocator.free(materialized_core);
            for (core, materialized_core) |item_id, *item_ptr| {
                item_ptr.* = self.compact_items.materialize(item_id);
            }
            self.conflict_report = common.ReportedConflict(lr0_core.Item){
                .action1 = action1,
                .action2 = action2,
                .core_set = materialized_core,
                .lookahead = lookahead,
            };
        }

        /// Transfer `conflict_report` to caller if possible; use `self.allocator`
        /// to deinit it.
        pub fn getOwnedReport(self: *@This()) ?common.ReportedConflict(lr0_core.Item) {
            defer self.conflict_report = null;
            return self.conflict_report;
        }
    };
}
