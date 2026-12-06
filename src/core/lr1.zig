//! LR(1) and its variants (LALR, etc.) related algorithms.
//! This builds on top of LR(0).

const std = @import("std");

const lr0 = @import("./lr0.zig");
const sym = @import("./sym.zig");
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

    pub fn init(compact_items: lr0.CompactItems, total_terminals: sym.Terminals.Id, nullable_per_nonterminal: std.DynamicBitSetUnmanaged, first_of_nonterminal: lr0.DpBasedSets, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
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

/// Holds two-way mapping between core sets and LR(1) states in an automaton.
/// Interning LR(1) actually depends interned LR(0) states, since we expect many
/// LR(1) states to be identical except for differences in lookahead sets.
///
/// For forward lookup (state ID => core set items): Store mapping from state
/// ID to LR(0) core set ID, and mapping from state ID to lookahead sets for
/// each item in that LR(0) core set. For hashing/allocation efficiency we pool
/// ALL lookahead sets into a `[]usize`, using the `std.DynamicBitsetUnmanaged`
/// wrapper only when manipulating it.
///
/// For backward lookup: Use a hash set of state IDs. On lookup we compare the
/// precomputed hash with the incoming (LR(0) core + lookahead sets) hash, and
/// only memcmp on hash collision.
pub const InternedStates = struct {
    allocator: std.mem.Allocator,
    /// Borrowed
    lr0_states: *const lr0.InternedStates,
    /// Pooled lookahead sets; all owned lookahead sets are here.
    lookahead_arena: std.ArrayList(std.DynamicBitSetUnmanaged.MaskInt),
    /// Mapping from LR(1) state ID to LR(0) state (core set) ID
    lr0_core: std.ArrayList(lr0.InternedStates.Id),
    /// Mapping from LR(1) state ID to index offset into `lookahead_arena`
    /// indicating the lookahead sets for each LR(0) core item, in the sorted
    /// order. So this actually contains x"LR(0) core set length" bitsets of
    /// length of "number of terminals". They are stored continuously, with
    /// *each individual bitset* padded with 0 (compatible with
    /// `std.DynamicBitsetUnmanaged`). Fixed 0 padding also allows us to send
    /// the entire memory block into the hasher.
    lookahead_offset: std.ArrayList(usize),
    /// Reverse mapping as planned in struct doc.
    core_to_id: std.HashMapUnmanaged(Id, void, IdHashContext, std.hash_map.default_max_load_percentage),
    /// Number of usize needed for one lookahead set. Length of `lookahead_arena`
    /// is always a multiple of this. Its value is capped by # of terminals.
    usize_per_lookahead_set: sym.Terminals.Id,

    /// LR(1) state ID type. At least as wide as LR(0)'s state ID type.
    pub const Id = lr0.InternedStates.Id;

    /// `lookahead_sets` is a packed array of bitsets as described above.
    fn hashLr1Item(lr0_core: InternedStates.Id, lookahead_sets: []const std.DynamicBitSetUnmanaged.MaskInt) u64 {
        return std.hash.Wyhash.hash(lr0_core, std.mem.sliceAsBytes(lookahead_sets));
    }

    /// Identity by the LR(1) core set content
    const IdHashContext = struct {
        owner: *const InternedStates,

        pub fn hash(self: @This(), id: Id) u64 {
            const lr0_core = self.owner.lr0_core.items[id];
            const chunk_length = self.owner.usize_per_lookahead_set * self.owner.lr0_states.coreOf(lr0_core).len;
            const lookahead_offset = self.owner.lookahead_offset.items[id];
            return hashLr1Item(lr0_core, self.owner.lookahead_arena[lookahead_offset..][0..chunk_length]);
        }

        pub fn eql(self: @This(), x: Id, y: Id) bool {
            if (x == y)
                return true;
            const x_lr0_core = self.owner.lr0_core.items[x];
            const y_lr0_core = self.owner.lr0_core.items[y];
            if (x_lr0_core != y_lr0_core) // LR(0) ID already interned
                return false;
            const chunk_length = self.owner.usize_per_lookahead_set * self.owner.lr0_states.coreOf(x_lr0_core).len;
            const x_offset = self.owner.lookahead_offset.items[x];
            const y_offset = self.owner.lookahead_offset.items[y];
            return std.mem.eql(
                std.DynamicBitSetUnmanaged.MaskInt,
                self.owner.lookahead_arena[x_offset..][0..chunk_length],
                self.owner.lookahead_arena[y_offset..][0..chunk_length],
            );
        }
    };

    /// A candidate LR(1) item to intern / test against the hashmap.
    const CandidateItem = struct {
        lr0_core: InternedStates.Id,
        /// Packed as described above.
        lookahead_sets: [*]std.DynamicBitSetUnmanaged.MaskInt,
    };

    /// Context used when checking a candidate LR(1) item against the hashmap.
    const CandidateContext = struct {
        owner: *const InternedStates,

        pub fn hash(self: @This(), candidate: CandidateItem) u64 {
            const chunk_length = self.owner.usize_per_lookahead_set * self.owner.lr0_states.coreOf(candidate.lr0_core).len;
            return hashLr1Item(candidate.lr0_core, candidate.lookahead_sets[0..chunk_length]);
        }

        pub fn eql(self: @This(), candidate: CandidateItem, existing_id: Id) bool {
            const existing_lr0_core = self.owner.lr0_core.items[existing_id];
            if (candidate.lr0_core != existing_lr0_core)
                return false;
            const chunk_length = self.owner.usize_per_lookahead_set * self.owner.lr0_states.coreOf(existing_lr0_core).len;
            const existing_offset = self.owner.lookahead_offset.items[existing_id];
            return std.mem.eql(
                std.DynamicBitSetUnmanaged.MaskInt,
                candidate.lookahead_sets[0..chunk_length],
                self.owner.lookahead_arena[existing_offset..][0..chunk_length],
            );
        }
    };

    pub fn init(allocator: std.mem.Allocator, lr0_states: *const lr0.InternedStates, num_terminals: sym.Terminals.Id) @This() {
        return .{
            .allocator = allocator,
            .lr0_states = lr0_states,
            .lookahead_arena = .empty,
            .lr0_core = .empty,
            .lookahead_offset = .empty,
            .core_to_id = .empty,
            .usize_per_lookahead_set = std.math.divCeil(sym.Terminals.Id, num_terminals, @as(comptime_int, @typeInfo(std.DynamicBitSetUnmanaged.MaskInt).int.bits)),
        };
    }

    /// Get LR(1) state ID from a LR(1) core set. Create a new state if not found.
    /// Input memory is borrowed.
    pub fn intern(self: *@This(), lr0_core: InternedStates.Id, lookahead_sets: []const std.DynamicBitSetUnmanaged.MaskInt) std.mem.Allocator.Error!Id {
        const candidate: CandidateItem = .{ .lr0_core = lr0_core, .lookahead_sets = lookahead_sets.ptr };
        const gop = try self.core_to_id.getOrPutContextAdapted(self.allocator, candidate, CandidateContext{ .owner = self }, IdHashContext{ .owner = self });
        if (gop.found_existing) {
            return gop.key_ptr.*;
        }
        // New state: allocate space for it
        const id: Id = @intCast(self.lr0_core.items.len);
        gop.key_ptr.* = id;
        try self.lookahead_offset.append(self.allocator, self.lookahead_arena.len);
        try self.lookahead_arena.appendSlice(self.allocator, lookahead_sets);
        try self.lr0_core.append(self.allocator, lr0_core);
        return id;
    }
};

// /// Canonical LR(1) builder. Relies on a built LR(0) automaton.
// pub fn lr1(
//     symbol_spec: sym.SymbolSpec,
//     productions: cfg.CfgProductions,
//     lr0_automaton: lr0.Automaton,
//     comptime Backend: type,
//     backend: *Backend,
//     /// Always disabled on freestanding target
//     debug_dump_states: bool,
// ) (Backend.Error || std.mem.Allocator.Error)!void {
// }
