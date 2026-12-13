//! Common data model shared by backends
const std = @import("std");

const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");

/// A single (valid) action in a LR-style ACTION table, for the purpose of
/// reporting conflicts.
pub const ReportedAction = union(enum) {
    /// Shift, or accept if this action is for the EOI token
    shift,
    /// Reduce using this production
    reduce: cfg.CfgProductions.Id,
};

/// A conflict reported to the user with additional information on context
/// (i.e. core set of state). `Item` is set depending on whether it's LR(0)/SLR
/// or LR(1)/LALR.
/// TODO: LR(1) prefers storing lookaheads as packed bitsets, so this []Item
/// model does not work.
pub fn ReportedConflict(comptime Item: type) type {
    return struct {
        /// Owned slice
        core_set: []Item,
        /// Lookahead may be null for a reduce-reduce conflict under LR(0)
        lookahead: ?sym.Terminals.Id,
        action1: ReportedAction,
        action2: ReportedAction,

        pub fn free(self: @This(), allocator: std.mem.Allocator) void {
            allocator.free(self.core_set);
        }
    };
}

/// ACTION/GOTO table packing strategy
pub const PackingTag = enum {
    /// Most efficient, packs tables into linear arrays
    @"packed",
    /// `switch` inside `switch`
    nested_switch,
};

pub fn ShiftCell(comptime StateId: type) type {
    return struct {
        /// Shifting EOI token means accepting, in that case `new_state` is undefined.
        terminal: sym.Terminals.Id,
        new_state: StateId,
    };
}
