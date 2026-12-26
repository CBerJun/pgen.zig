//! (Canonical) LR(1) backend.

const std = @import("std");

const common = @import("./common.zig");
const non_lr0 = @import("./non_lr0.zig");
const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const ActionHandler = @import("./action_handler.zig").ActionHandler;
const Lr1ConflictHandler = @import("./conflict_handler.zig").Lr1ConflictHandler;
const lr0_core = @import("../lr0.zig");
const lr1_core = @import("../lr1.zig");
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");
const Bitset = @import("../bitset.zig").Bitset;

/// Generic canonical LR(1) backend.
pub fn CanonicalLr1Backend(comptime ConflictResolver: type, comptime GotoHandler: type) type {
    return struct {
        skeleton: *ParserSkeleton,
        action_handler: ActionHandler(Lr1ConflictHandler, ConflictResolver, lr1_core.InternedStates.Id) = undefined,
        goto_handler: GotoHandler,
        conflict_resolver: ConflictResolver,
        conflict_handler: Lr1ConflictHandler(ConflictResolver) = undefined,
        /// Packing preference for ACTION table
        action_packing: common.PackingTag,
        // Internal fields:
        /// Nullable to keep track if `beginTableGen` was ever invoked
        symbol_spec: ?*const sym.SymbolSpec = null,
        productions: *const cfg.CfgProductions = undefined,
        allocator: std.mem.Allocator = undefined,

        pub const Error = error{LrConflict} || std.Io.Writer.Error || std.mem.Allocator.Error || (if (ConflictResolver == void) error{} else ConflictResolver.Error);

        pub fn free(self: *@This()) void {
            if (self.symbol_spec == null) {
                return;
            }
            self.symbol_spec = null;
            self.action_handler.free(self.allocator);
            self.goto_handler.free(self.allocator);
            self.conflict_handler.deinit();
        }

        pub fn beginTableGen(self: *@This(), symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, compact_items: *const lr0_core.CompactItems, states: *const lr1_core.InternedStates, allocator: std.mem.Allocator) Error!void {
            self.symbol_spec = symbol_spec;
            self.productions = productions;
            self.allocator = allocator;
            self.action_handler = try ActionHandler(Lr1ConflictHandler, ConflictResolver, lr1_core.InternedStates.Id).init(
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
            // Enable CLR(1)-specific optimizations; disabling shouldn't affect
            // correctness.
            self.skeleton.error_recovery_style = .clr1;
        }

        pub fn beginState(self: *@This(), id: lr1_core.InternedStates.Id) Error!void {
            // std.debug.print("beginState {}\n", .{id});
            try self.action_handler.newState();
            try self.goto_handler.newState(id, self.allocator);
            self.conflict_handler.setCurrentState(id);
        }
        pub fn goto(self: *@This(), nt: sym.Nonterminals.Id, state: lr1_core.InternedStates.Id) Error!void {
            // std.debug.print("goto {} {}\n", .{ nt, state });
            try self.goto_handler.goto(self.allocator, nt, state);
        }
        pub fn acceptOnEoi(self: *@This()) Error!void {
            // std.debug.print("acceptOnEoi\n", .{});
            try self.action_handler.acceptOnEoi(self.allocator);
        }
        pub fn shift(self: *@This(), terminal: sym.Terminals.Id, state: lr1_core.InternedStates.Id) Error!void {
            // std.debug.print("shift la={} state={}\n", .{ terminal, state });
            // errdefer std.debug.print("maybe S/R conflict\n", .{});
            try self.action_handler.shift(self.allocator, terminal, state);
        }
        pub fn reduce(self: *@This(), lookahead: Bitset, production: cfg.CfgProductions.Id) Error!void {
            // errdefer std.debug.print("maybe R/R conflict\n", .{});
            const T = self.symbol_spec.?.terminals.count;
            // std.debug.print("reduce la=", .{});
            // lookahead.debugDump(T);
            // std.debug.print(" production={}\n", .{production});
            try self.action_handler.reduceMultiple(self.allocator, lookahead.toStd(T), production);
        }
        pub fn endState(self: *@This(), _: lr1_core.InternedStates.Id) Error!void {
            try self.action_handler.endState(self.allocator);
        }
        pub fn endTableGen(self: *@This(), total_states: lr1_core.InternedStates.Id) Error!void {
            const symbol_spec = self.symbol_spec.?;
            try self.skeleton.writeProlog(symbol_spec, self.productions);
            const actions = self.action_handler.action_table.items;
            try switch (self.action_packing) {
                .@"packed" => non_lr0.actionTableToActionMethodPacked(lr1_core.InternedStates.Id, symbol_spec, actions, self.skeleton, self.allocator),
                .nested_switch => non_lr0.actionTableToActionMethodSwitch(lr1_core.InternedStates.Id, symbol_spec, actions, self.skeleton),
            };
            if (try self.skeleton.implementListNonRejectTerminals()) {
                try non_lr0.actionTableToListNonRejectTerminals(lr1_core.InternedStates.Id, self.skeleton, actions);
                try self.skeleton.endMethod();
            }
            try self.goto_handler.writeGotoMethod(self.allocator, self.skeleton, symbol_spec, total_states);
            try self.skeleton.writeEpilog(total_states);
        }
    };
}
