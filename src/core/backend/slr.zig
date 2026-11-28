//! The one and only SLR backend (but it's generic :)
//! It handles the sole logic unique to SLR: querying the FOLLOW set on reduce.
const std = @import("std");

const common = @import("./common.zig");
const non_lr0 = @import("./non_lr0.zig");
const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const ActionHandler = @import("./action_handler.zig").ActionHandler;
const lr0_core = @import("../lr0.zig");
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");

/// Generic Zig backend for SLR parsers.
pub fn SlrBackend(comptime ConflictResolver: type, comptime GotoHandler: type) type {
    return struct {
        /// Controls output of source code
        skeleton: *ParserSkeleton,
        /// Precomputed FOLLOW sets for SLR
        follow_sets: *const lr0_core.DpBasedSets,
        /// Conflict resolver to forward to the action handler (borrowed)
        conflict_resolver: ConflictResolver,
        /// ACTION handler
        action_handler: ActionHandler(ConflictResolver) = undefined,
        /// GOTO handler
        goto_handler: GotoHandler,
        /// If there is a conflict, it will be logged to here.
        conflict_report: ?common.ReportedConflict(lr0_core.Item) = null,
        // Internal fields:
        /// A `states` of `null` means `beginTableGen` has not been called.
        states: ?*const std.ArrayList([]lr0_core.Item) = null,
        /// How many times `beginState` has been called
        state_counter: u32 = 0,
        allocator: std.mem.Allocator = undefined,
        symbol_spec: *const sym.SymbolSpec = undefined,
        productions: *const cfg.CfgProductions = undefined,
        /// Packing preference for ACTION table
        action_packing: common.PackingTag,

        pub fn free(self: *@This()) void {
            if (self.states == null) {
                return;
            }
            self.states = null;
            self.action_handler.free(self.allocator);
            self.goto_handler.free(self.allocator);
            if (self.conflict_report) |cr|
                cr.free(self.allocator);
        }

        pub const Error = error{LrConflict} || std.Io.Writer.Error || std.mem.Allocator.Error || (if (ConflictResolver == void) error{} else ConflictResolver.Error);

        pub fn beginTableGen(self: *@This(), symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, states: *const std.ArrayList([]lr0_core.Item), allocator: std.mem.Allocator) Error!void {
            self.states = states;
            self.allocator = allocator;
            self.symbol_spec = symbol_spec;
            self.productions = productions;
            self.action_handler = try ActionHandler(ConflictResolver).init(
                self.allocator,
                symbol_spec,
                productions,
                self.conflict_resolver,
            );
            if (std.meta.hasMethod(GotoHandler, "begin")) {
                // Optional GOTO handler initializer
                try self.goto_handler.begin(allocator, symbol_spec);
            }
        }
        pub fn beginState(self: *@This()) Error!void {
            self.state_counter += 1;
            try self.action_handler.newState(self.allocator);
            try self.goto_handler.newState(self.allocator);
        }
        pub fn goto(self: *@This(), nt: u32, state: u32) Error!void {
            try self.goto_handler.goto(self.allocator, nt, state);
        }
        fn onConflict(self: *@This()) std.mem.Allocator.Error!void {
            const copied_core_set = try self.allocator.dupe(lr0_core.Item, self.states.?.items[self.state_counter - 1]);
            self.conflict_report = common.ReportedConflict(lr0_core.Item){
                .action1 = self.action_handler.conflicting_action1,
                .action2 = self.action_handler.conflicting_action2,
                .core_set = copied_core_set,
                .lookahead = self.action_handler.conflicting_lookahead,
            };
        }
        pub fn acceptOnEoi(self: *@This()) Error!void {
            self.action_handler.acceptOnEoi(self.allocator) catch |err| {
                if (err == error.LrConflict) {
                    try self.onConflict();
                }
                return err;
            };
        }
        pub fn shift(self: *@This(), terminal: u32, state: u32) Error!void {
            self.action_handler.shift(self.allocator, terminal, state) catch |err| {
                if (err == error.LrConflict) {
                    try self.onConflict();
                }
                return err;
            };
        }
        pub fn reduce(self: *@This(), production: u32) Error!void {
            const nt = self.productions.lhs[production];
            const follow = self.follow_sets.get(nt);
            // Only reduce if lookahead token is in FOLLOW set of `nt`.
            self.action_handler.reduceMultiple(self.allocator, follow, production) catch |err| {
                if (err == error.LrConflict) {
                    try self.onConflict();
                }
                return err;
            };
        }
        pub fn endTableGen(self: *@This()) Error!void {
            try self.skeleton.writeProlog(self.symbol_spec, self.productions);
            try self.action_handler.done(self.allocator);
            try switch (self.action_packing) {
                .@"packed" => non_lr0.actionTableToActionMethodPacked(self.symbol_spec, self.productions, self.action_handler.action_table, self.skeleton, self.allocator),
                .nested_switch => non_lr0.actionTableToActionMethodSwitch(self.symbol_spec, self.productions, self.action_handler.action_table, self.skeleton),
            };
            try self.goto_handler.writeGotoMethod(self.allocator, self.skeleton, self.symbol_spec);
            const num_states: u32 = @intCast(self.states.?.items.len);
            try self.skeleton.writeEpilog(num_states);
        }
    };
}
