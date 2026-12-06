//! LR(1) and its variants (LALR, etc.) related algorithms.
//! This builds on top of LR(0).

const std = @import("std");

const lr0 = @import("./lr0.zig");
const cfg = @import("./cfg.zig");

/// If a `Symbol` is nullable from precomputed nullable analysis.
pub fn symbol_nullable(symbol: cfg.Symbol, nullable_per_nonterminal: std.DynamicBitSetUnmanaged) bool {
    return switch (symbol) {
        .terminal => false,
        .nonterminal => |nt| nullable_per_nonterminal.isSet(nt),
    };
}

/// In LR(1), FIRST queries may be on a *suffix* of the right hand side of a
/// production when we compute the closure, instead of just on nonterminals
/// like in LR(0). Therefore, we need an *additional* lookup table precomputing
/// those with DP.
pub const SuffixFirst = struct {
    /// The table is indexed by an LR(0) item ID. An entry corresponds to the
    /// FIRST set of the suffix after dot in that item. The bitset's length is
    /// number of terminals. For now, **augmented items give undefined value**.
    table: []std.DynamicBitSetUnmanaged,

    pub fn init(compact_items: lr0.CompactItems, total_terminals: u32, nullable_per_nonterminal: std.DynamicBitSetUnmanaged, first_of_nonterminal: lr0.DpBasedSets, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        const dp = try allocator.alloc(std.DynamicBitSetUnmanaged, compact_items.totalItems());
        var dp_init_index: usize = 0;
        errdefer {
            for (0..dp_init_index) |i| {
                dp[i].deinit(allocator);
            }
            allocator.free(dp);
        }
        while (dp_init_index < dp.len) : (dp_init_index += 1) {
            dp[dp_init_index] = try std.DynamicBitSetUnmanaged.initEmpty(allocator, total_terminals);
        }

        // Base case: dp[a -> x_0 x_1 ... x_n .] = empty set
        // Transition:
        //   dp[a -> x_0 ... . x_k ...] =
        //     FIRST(x_k) union dp[a -> ... x_k . x_k+1 ...] if symbol_nullable(x_k)
        //     FIRST(x_k) otherwise
        for (0..compact_items.totalProductions()) |prod_id| {
            const first_item = compact_items.idOf(prod_id, 0);
            const last_item = compact_items.idOfLast(prod_id);
            var i = last_item - 1;
            while (i >= first_item) : (i -= 1) {
                const symbol = compact_items.info[i].midway;
                switch (symbol) {
                    .terminal => |tid| dp[i].set(tid),
                    .nonterminal => |nt| {
                        dp[i].setUnion(first_of_nonterminal.get(nt));
                        if (nullable_per_nonterminal.isSet(nt)) {
                            dp[i].setUnion(dp[i + 1]);
                        }
                    },
                }
            }
        }
        return .{ .table = dp };
    }

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        for (self.table) |*bs| {
            bs.deinit(allocator);
        }
        allocator.free(self.table);
        self.* = undefined;
    }

    /// Query FIRST set of the symbol sequence after the dot in `item`.
    pub fn query(self: @This(), item: lr0.CompactItems.Id) std.DynamicBitSetUnmanaged {
        std.debug.assert(item != lr0.CompactItems.Id.augmented_0 and item != lr0.CompactItems.Id.augmented_1);
        return self.table[item];
    }
};

/// Similar to FIRST, suffix nullable also needs to be pre-computed. Like FIRST,
/// this is an *additional* table for LR(1) as it requires the LR(0) nullable
/// table first.
pub const SuffixNullable = struct {
    /// The table is indexed by an LR(0) item ID, same as FIRST above.
    /// Augmented items give undefined value.
    table: std.DynamicBitSetUnmanaged,

    pub fn init(compact_items: lr0.CompactItems, nullable_per_nonterminal: std.DynamicBitSetUnmanaged, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        const dp = try std.DynamicBitSetUnmanaged.initEmpty(allocator, compact_items.totalItems());
        errdefer dp.deinit(allocator);
        // Base case: dp[a -> x_0 x_1 ... x_n .] = true (empty suffix)
        // Transition:
        //   dp[a -> x_0 ... . x_k ...] = dp[a -> ... x_k . x_k+1 ...] AND symbol_nullable(x_k)
        for (0..compact_items.totalProductions()) |prod_id| {
            const first_item = compact_items.idOf(prod_id, 0);
            const last_item = compact_items.idOfLast(prod_id);
            dp.set(last_item); // base case
            var i = last_item - 1;
            while (i >= first_item) : (i -= 1) {
                const symbol = compact_items.info[i].midway;
                if (symbol_nullable(symbol, nullable_per_nonterminal)) {
                    dp.set(i);
                } else {
                    break; // all larger suffixes are non-nullable
                }
            }
        }
        return .{ .table = dp };
    }

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.table.deinit(allocator);
        self.* = undefined;
    }

    /// Query if the symbol sequence after the dot in `item` is nullable (can derive epsilon).
    pub fn query(self: @This(), item: lr0.CompactItems.Id) bool {
        std.debug.assert(item != lr0.CompactItems.Id.augmented_0 and item != lr0.CompactItems.Id.augmented_1);
        return self.table.isSet(item);
    }
};
