//! The one and only SLR backend (but it's generic :)
//! It handles the sole logic unique to SLR: querying the FOLLOW set on reduce.
const std = @import("std");

const common = @import("./common.zig");
const non_lr0 = @import("./non_lr0.zig");
const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const ActionHandler = @import("./action_handler.zig").ActionHandler;
const Lr0ConflictHandler = @import("./conflict_handler.zig").Lr0ConflictHandler;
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
        action_handler: ActionHandler(Lr0ConflictHandler, ConflictResolver, lr0_core.InternedStates.Id) = undefined,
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
            self.action_handler.free(self.allocator);
            self.goto_handler.free(self.allocator);
            self.conflict_handler.deinit();
        }

        pub const Error = error{LrConflict} || std.Io.Writer.Error || std.mem.Allocator.Error || (if (ConflictResolver == void) error{} else ConflictResolver.Error);

        pub fn beginTableGen(self: *@This(), symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, compact_items: *const lr0_core.CompactItems, states: *const std.ArrayList([]const lr0_core.CompactItems.Id), allocator: std.mem.Allocator) Error!void {
            self.allocator = allocator;
            self.symbol_spec = symbol_spec;
            self.productions = productions;
            self.action_handler = try ActionHandler(Lr0ConflictHandler, ConflictResolver, lr0_core.InternedStates.Id).init(
                self.allocator,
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
            try self.action_handler.newState();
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
            const nt = self.productions.lhs[production];
            const follow = self.follow_sets.get(nt);
            // Only reduce if lookahead token is in FOLLOW set of `nt`.
            try self.action_handler.reduceMultiple(self.allocator, follow, production);
        }
        pub fn endState(self: *@This(), _: lr0_core.InternedStates.Id) Error!void {
            try self.action_handler.endState(self.allocator);
        }
        pub fn endTableGen(self: *@This(), total_states: lr0_core.InternedStates.Id) Error!void {
            const symbol_spec = self.symbol_spec.?;
            try self.skeleton.writeProlog(symbol_spec, self.productions);
            const actions = self.action_handler.action_table.items;
            try switch (self.action_packing) {
                .@"packed" => non_lr0.actionTableToActionMethodPacked(lr0_core.InternedStates.Id, symbol_spec, actions, self.skeleton, self.allocator),
                .nested_switch => non_lr0.actionTableToActionMethodSwitch(lr0_core.InternedStates.Id, symbol_spec, actions, self.skeleton),
            };
            if (try self.skeleton.implementListNonRejectTerminals()) {
                try non_lr0.actionTableToListNonRejectTerminals(lr0_core.InternedStates.Id, self.skeleton, actions);
                try self.skeleton.endMethod();
            }
            try self.goto_handler.writeGotoMethod(self.allocator, self.skeleton, symbol_spec, total_states);
            try self.skeleton.writeEpilog(total_states);
        }
    };
}
