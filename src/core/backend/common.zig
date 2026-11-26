//! Common data model shared by backends
const std = @import("std");

/// A single (valid) action in a LR-style ACTION table.
pub const Action = union(enum) {
    /// Shift to this new state; or accept if this action is for the End of
    /// Input token (in which case the value is undefined).
    shift: u32,
    /// Reduce using this production
    reduce: u32,
};

/// A conflict reported to the user with additional information on context
/// (i.e. core set of state). `Item` is set depending on whether it's LR(0)/SLR
/// or LR(1)/LALR. An `Action` of shifting the EOI token is treated as
/// accepting, as usual.
pub fn ReportedConflict(comptime Item: type) type {
    return struct {
        /// Owned slice
        core_set: []Item,
        /// Lookahead may be null for a reduce-reduce conflict under LR(0)
        lookahead: ?u32,
        action1: Action,
        action2: Action,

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
