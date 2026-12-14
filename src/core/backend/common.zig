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
