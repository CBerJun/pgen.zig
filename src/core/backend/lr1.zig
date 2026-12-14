//! (Canonical) LR(1) backend.

const std = @import("std");

const common = @import("./common.zig");
const non_lr0 = @import("./non_lr0.zig");
const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const ActionHandler = @import("./action_handler.zig").ActionHandler;
const Lr1ConflictHandler = @import("./conflict_handler.zig").Lr1ConflictHandler;
const lr1_core = @import("../lr1.zig");
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");

/// Generic canonical LR(1) backend.
pub fn CanonicalLr1Backend(comptime ConflictResolver: type, comptime GotoHandler: type) type {
    return struct {
        skeleton: *ParserSkeleton,
        action_handler: ActionHandler(ConflictResolver, lr1_core.InternedStates.Id) = undefined,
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

        pub fn beginTableGen(self: *@This(), symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, states: *const lr1_core.InternedStates, allocator: std.mem.Allocator) Error!void {
            self.symbol_spec = symbol_spec;
            self.productions = productions;
            self.allocator = allocator;
            // self.action_handler = try ActionHandler(ConflictResolver, lr1_core.InternedStates.Id).init(
            //     self.allocator,
            //     symbol_spec,
            //     ??,
            // );
        }
    };
}
