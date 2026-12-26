//! LR(1) and its variants (LALR, etc.) related algorithms.
//! This builds on top of LR(0).

const std = @import("std");
const builtin = @import("builtin");

const lr0 = @import("./lr0.zig");
const sym = @import("./sym.zig");
const cfg = @import("./cfg.zig");
const bitset_mod = @import("./bitset.zig");
const digraph = @import("./digraph.zig");
const Bitset = bitset_mod.Bitset;
const BitsetArray = bitset_mod.BitsetArray;
const BitsetArrayList = bitset_mod.BitsetArrayList;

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
    /// number of terminals.
    table: BitsetArray,

    pub fn init(compact_items: lr0.CompactItems, total_terminals: sym.Terminals.Id, nullable_per_nonterminal: std.DynamicBitSetUnmanaged, first_of_nonterminal: lr0.DpBasedSets, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        const dp = try BitsetArray.initEmpty(allocator, compact_items.totalItems(), total_terminals);
        errdefer dp.deinit(allocator);
        // Base case: dp[a -> x_0 x_1 ... x_n .] = empty set
        // Transition:
        //   dp[a -> x_0 ... . x_k ...] =
        //     FIRST(x_k) union dp[a -> ... x_k . x_k+1 ...] if symbol_nullable(x_k)
        //     FIRST(x_k) otherwise
        for (0..compact_items.totalProductions()) |prod_id_usize| {
            const prod_id: cfg.CfgProductions.Id = @intCast(prod_id_usize);
            const first_item = compact_items.idOf(prod_id, 0);
            const last_item = compact_items.idOfLast(prod_id);
            var i = last_item - 1;
            while (i >= first_item) : (i -= 1) {
                const symbol = compact_items.info[i].midway;
                const dp_i = dp.at(i);
                switch (symbol) {
                    .terminal => |tid| dp_i.set(tid, total_terminals),
                    .nonterminal => |nt| {
                        dp_i.setUnion(.fromStd(first_of_nonterminal.get(nt)), total_terminals);
                        if (nullable_per_nonterminal.isSet(nt)) {
                            dp_i.setUnion(dp.at(i + 1), total_terminals);
                        }
                    },
                }
            }
        }
        // Augmented S' -> . S has a meaningful suffix FIRST: FIRST(S).
        const entry_nt = compact_items.info[lr0.CompactItems.augmented_0].midway.nonterminal;
        dp.at(lr0.CompactItems.augmented_0).assign(.fromStd(first_of_nonterminal.get(entry_nt)), total_terminals);
        // Augmented S' -> S . is just like any other item whose dot is at the
        // end: the empty set; it's already 0-inited.
        std.debug.assert(dp.at(lr0.CompactItems.augmented_1).isEmpty(total_terminals));
        return .{ .table = dp };
    }

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.table.deinit(allocator);
        self.* = undefined;
    }

    /// Query FIRST set of the symbol sequence after the dot in `item`.
    pub fn query(self: @This(), item: lr0.CompactItems.Id) Bitset {
        return self.table.at(item);
    }
};

/// Similar to FIRST, suffix nullable also needs to be pre-computed. Like FIRST,
/// this is an *additional* table for LR(1) as it requires the LR(0) nullable
/// table first.
pub const SuffixNullable = struct {
    /// The table is indexed by an LR(0) item ID, same as FIRST above.
    table: std.DynamicBitSetUnmanaged,

    pub fn init(compact_items: lr0.CompactItems, nullable_per_nonterminal: std.DynamicBitSetUnmanaged, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        var dp = try std.DynamicBitSetUnmanaged.initEmpty(allocator, compact_items.totalItems());
        errdefer dp.deinit(allocator);
        // Base case: dp[a -> x_0 x_1 ... x_n .] = true (empty suffix)
        // Transition:
        //   dp[a -> x_0 ... . x_k ...] = dp[a -> ... x_k . x_k+1 ...] AND symbol_nullable(x_k)
        for (0..compact_items.totalProductions()) |prod_id_usize| {
            const prod_id: cfg.CfgProductions.Id = @intCast(prod_id_usize);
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
        // For augmented S' -> . S, suffix nullable is just nullable(S)
        const entry_nt = compact_items.info[lr0.CompactItems.augmented_0].midway.nonterminal;
        if (nullable_per_nonterminal.isSet(entry_nt))
            dp.set(lr0.CompactItems.augmented_0);
        // For augmented S' -> S ., suffix is always epsilon
        dp.set(lr0.CompactItems.augmented_1);
        return .{ .table = dp };
    }

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.table.deinit(allocator);
        self.* = undefined;
    }

    /// Query if the symbol sequence after the dot in `item` is nullable (can derive epsilon).
    pub fn query(self: @This(), item: lr0.CompactItems.Id) bool {
        return self.table.isSet(item);
    }
};

/// Holds two-way mapping between core sets and LR(1) states in an automaton.
/// Interning LR(1) actually depends interned LR(0) states, since we expect many
/// LR(1) states to be identical except for differences in lookahead sets.
///
/// For forward lookup (state ID => core set items): Store mapping from state
/// ID to LR(0) core set ID, and mapping from state ID to lookahead sets for
/// each item in that LR(0) core set.
///
/// For backward lookup: Use a hash set of state IDs. On lookup we compare the
/// precomputed hash with the incoming (LR(0) core + lookahead sets) hash, and
/// only memcmp on hash collision.
pub const InternedStates = struct {
    allocator: std.mem.Allocator,
    /// Borrowed
    lr0_states: *const lr0.InternedStates,
    /// Pooled lookahead sets; all owned lookahead sets are here.
    lookahead_arena: BitsetArrayList,
    /// Mapping from LR(1) state ID to LR(0) state (core set) ID
    lr0_core: std.ArrayList(lr0.InternedStates.Id),
    /// Mapping from LR(1) state ID to index offset into `lookahead_arena`
    /// indicating the lookahead sets for each LR(0) core item, in the sorted
    /// order. Suppose offset is i, then from "i" to "i + LR(0) core set len"
    /// are the lookahead sets corresponding to each item.
    lookahead_offset: std.ArrayList(usize),
    /// Reverse mapping as planned in struct doc.
    core_to_id: std.HashMapUnmanaged(Id, void, IdHashContext, std.hash_map.default_max_load_percentage),

    /// LR(1) state ID type. At least as wide as LR(0)'s state ID type.
    pub const Id = lr0.InternedStates.Id;

    /// `lookahead_sets` is a packed array of bitsets as described above.
    fn hashLr1Item(lr0_core: lr0.InternedStates.Id, lookahead_sets: BitsetArray) u64 {
        return std.hash.Wyhash.hash(lr0_core, std.mem.sliceAsBytes(lookahead_sets.all_masks));
    }
    fn hashLr1ItemNcLa(lr0_core: lr0.InternedStates.Id, lookahead_sets: []Bitset, T: sym.Terminals.Id) u64 {
        var hasher: std.hash.Wyhash = .init(lr0_core);
        for (lookahead_sets) |la| {
            hasher.update(std.mem.sliceAsBytes(la.getSlice(T)));
        }
        return hasher.final();
    }

    /// Identity by the LR(1) core set content
    const IdHashContext = struct {
        owner: *const InternedStates,

        pub fn hash(self: @This(), id: Id) u64 {
            const lr0_core = self.owner.lr0_core.items[id];
            const num_items = self.owner.lr0_states.coreOf(lr0_core).len;
            const lookahead_offset = self.owner.lookahead_offset.items[id];
            return hashLr1Item(lr0_core, self.owner.lookahead_arena.slice(lookahead_offset, lookahead_offset + num_items));
        }

        pub fn eql(self: @This(), x: Id, y: Id) bool {
            if (x == y)
                return true;
            const x_lr0_core = self.owner.lr0_core.items[x];
            const y_lr0_core = self.owner.lr0_core.items[y];
            if (x_lr0_core != y_lr0_core) // LR(0) ID already interned
                return false;
            const num_items = self.owner.lr0_states.coreOf(x_lr0_core).len;
            const x_offset = self.owner.lookahead_offset.items[x];
            const y_offset = self.owner.lookahead_offset.items[y];
            const x_lookahead_sets = self.owner.lookahead_arena.slice(x_offset, x_offset + num_items);
            const y_lookahead_sets = self.owner.lookahead_arena.slice(y_offset, y_offset + num_items);
            return x_lookahead_sets.eql(y_lookahead_sets);
        }
    };

    /// A candidate LR(1) item to intern / test against the hashmap.
    const CandidateItem = struct {
        lr0_core: lr0.InternedStates.Id,
        lookahead_sets: BitsetArray,
    };

    /// Context used when checking a `CandidateItem` against the hashmap.
    const CandidateContext = struct {
        owner: *const InternedStates,

        pub fn hash(_: @This(), candidate: CandidateItem) u64 {
            return hashLr1Item(candidate.lr0_core, candidate.lookahead_sets);
        }

        pub fn eql(self: @This(), candidate: CandidateItem, existing_id: Id) bool {
            const existing_lr0_core = self.owner.lr0_core.items[existing_id];
            if (candidate.lr0_core != existing_lr0_core)
                return false;
            const num_items = self.owner.lr0_states.coreOf(existing_lr0_core).len;
            const existing_offset = self.owner.lookahead_offset.items[existing_id];
            return candidate.lookahead_sets.eql(self.owner.lookahead_arena.slice(existing_offset, existing_offset + num_items));
        }
    };

    /// Similar in purpose to `CandidateItem` but `lookahead_sets` is slice of
    /// non-contiguous bitsets.
    const CandidateItemNcLa = struct {
        lr0_core: lr0.InternedStates.Id,
        lookahead_sets: [*]Bitset,
    };

    /// Context used when checking a `CandidateItemNcLa` against the hashmap.
    const CandidateContextNcLa = struct {
        owner: *const InternedStates,

        pub fn hash(self: @This(), candidate: CandidateItemNcLa) u64 {
            const num_items = self.owner.lr0_states.coreOf(candidate.lr0_core).len;
            const T: sym.Terminals.Id = @intCast(self.owner.lookahead_arena.bit_length);
            return hashLr1ItemNcLa(candidate.lr0_core, candidate.lookahead_sets[0..num_items], T);
        }

        pub fn eql(self: @This(), candidate: CandidateItemNcLa, existing_id: Id) bool {
            const existing_lr0_core = self.owner.lr0_core.items[existing_id];
            if (candidate.lr0_core != existing_lr0_core)
                return false;
            const num_items = self.owner.lr0_states.coreOf(existing_lr0_core).len;
            const existing_offset = self.owner.lookahead_offset.items[existing_id];
            const T: sym.Terminals.Id = @intCast(self.owner.lookahead_arena.bit_length);
            for (0..num_items) |i| {
                const candidate_la = candidate.lookahead_sets[i];
                const existing_la = self.owner.lookahead_arena.at(existing_offset + i);
                if (!candidate_la.eql(existing_la, T))
                    return false;
            }
            return true;
        }
    };

    pub fn init(allocator: std.mem.Allocator, lr0_states: *const lr0.InternedStates, num_terminals: sym.Terminals.Id) @This() {
        return .{
            .allocator = allocator,
            .lr0_states = lr0_states,
            .lookahead_arena = .empty(num_terminals),
            .lr0_core = .empty,
            .lookahead_offset = .empty,
            .core_to_id = .empty,
        };
    }

    pub fn deinit(self: *@This()) void {
        self.lookahead_arena.deinit(self.allocator);
        self.lr0_core.deinit(self.allocator);
        self.lookahead_offset.deinit(self.allocator);
        self.core_to_id.deinit(self.allocator);
        self.* = undefined;
    }

    pub const InternResult = struct {
        /// The interned state's ID
        id: Id,
        /// Whether this was a newly added state
        new: bool,
    };

    fn hashContext(self: *const @This()) IdHashContext {
        return .{ .owner = self };
    }

    /// Get LR(1) state ID from a LR(1) core set. Create a new state if not found.
    /// Input memory is borrowed.
    pub fn intern(self: *@This(), lr0_core: lr0.InternedStates.Id, lookahead_sets: BitsetArray) std.mem.Allocator.Error!InternResult {
        const candidate: CandidateItem = .{ .lr0_core = lr0_core, .lookahead_sets = lookahead_sets };
        const gop = try self.core_to_id.getOrPutContextAdapted(self.allocator, candidate, CandidateContext{ .owner = self }, self.hashContext());
        if (gop.found_existing) {
            return .{ .id = gop.key_ptr.*, .new = false };
        }
        // New state: allocate space for it
        const id: Id = @intCast(self.count());
        gop.key_ptr.* = id;
        try self.lookahead_offset.append(self.allocator, self.lookahead_arena.len);
        try self.lookahead_arena.appendSlice(self.allocator, lookahead_sets);
        try self.lr0_core.append(self.allocator, lr0_core);
        return .{ .id = id, .new = true };
    }

    /// Same as `intern` but `lookahead_sets` is a slice of non-contiguous bitsets.
    /// WE MAY RESIZE `lookahead_arena` WHILE ADDING THIS STATE AS A NEW STATE.
    /// IF `lookahead_sets` HAS REFERENCES TO THAT, YOU HAVE TO PRE-ALLOCATE SO
    /// WE DON'T READ FREED MEMORY.
    pub fn internNonContiguousLa(self: *@This(), lr0_core: lr0.InternedStates.Id, lookahead_sets: [*]Bitset) std.mem.Allocator.Error!InternResult {
        const num_items = self.lr0_states.coreOf(lr0_core).len;
        const candidate: CandidateItemNcLa = .{ .lr0_core = lr0_core, .lookahead_sets = lookahead_sets };
        const gop = try self.core_to_id.getOrPutContextAdapted(self.allocator, candidate, CandidateContextNcLa{ .owner = self }, self.hashContext());
        if (gop.found_existing) {
            return .{ .id = gop.key_ptr.*, .new = false };
        }
        // New state: allocate space for it
        const id: Id = @intCast(self.count());
        gop.key_ptr.* = id;
        try self.lookahead_offset.append(self.allocator, self.lookahead_arena.len);
        // std.debug.print("res/add: addl={} used={} cap={}\n", .{ num_items, self.lookahead_arena.all_masks.items.len, self.lookahead_arena.all_masks.capacity });
        for (lookahead_sets[0..num_items]) |la| {
            // We are resizing `lookahead_arena`: a problem if `la` references it.
            try self.lookahead_arena.append(self.allocator, la);
            // self.lookahead_arena.all_masks.appendSliceAssumeCapacity(la.getSlice(self.lookahead_arena.bit_length));
        }
        try self.lr0_core.append(self.allocator, lr0_core);
        return .{ .id = id, .new = true };
    }

    pub fn count(self: @This()) usize {
        return self.lr0_core.items.len;
    }

    /// Get the LR(1) core set associated with a state ID.
    /// Output bitset is borrowed and should be treated as readonly.
    /// `out_lookahead_sets` CAN BE INVALIDATED IF YOU ADD STATE!
    pub fn at(self: @This(), id: Id, out_lr0_core: *lr0.InternedStates.Id, out_lookahead_sets: *BitsetArray) void {
        std.debug.assert(id < self.count());
        out_lr0_core.* = self.lr0_core.items[id];
        const offset = self.lookahead_offset.items[id];
        const num_items = self.lr0_states.coreOf(out_lr0_core.*).len;
        out_lookahead_sets.* = self.lookahead_arena.slice(offset, offset + num_items);
    }
};

/// Precompute information to find the closure set of a LR(1) core efficiently.
pub const PrecomputedClosure = struct {
    // To see how this work, recall how LR(0)'s closure precompute works. We
    // build a digraph (`lr0.firstGraph`) of nonterminals, adding an edge
    // u -> v if u has a production starting with v. For each LR(0) core item,
    // we check what nt comes after the dot (if it's a terminal it doesn't
    // introduce any closure item), query the graph all nts reachable from that
    // nt, take the union of that over all core items. We then add all
    // productions of each nt in that union as an item, with dot at position 0.
    //
    // Important observation to take away: We can track nts u instead of their
    // rules u -> ..., since all rules of u are going to be added as item anyway.
    // This extends to LR(1): all rules of u will receive the same lookaheads.
    //
    // Therefore we don't need to explicitly build the closure, the most compact
    // representation is a mapping from each nt to a lookahead set, meaning all
    // rules of that nt should be added as closure item, with that lookahead set.
    // This becomes a state transition problem solvable with DP: Let S[u] be a
    // set of terminals associated with the nt u, such that the final closure
    // includes [u -> ..., S[u]] for each of u's production.
    //
    // We can precompute using the same graph as the LR(0) closure, but with
    // much more nuances (and much higher time/space complexity).
    //
    // Recall that a LR(1) core item [A -> alpha . B beta, L] adds
    // [B -> . gamma, FIRST(beta L)] to the closure for all productions
    // B -> gamma. If you investigate the chain behavior:
    //
    // A -> alpha_0 . B beta_0, L
    // B -> . C beta_1, FIRST(beta_0 L)
    // C -> . D beta_2, FIRST(beta_1 FIRST(beta_0 L))
    // ...
    //
    // FIRST is composited and concat with other sequences! Therefore, onto our
    // the DP transition of our graph: If A is the source item, then its successor
    // B's S[B] will be updated, depending on if beta_0 is nullable:
    // - If nullable, S[B] union= FIRST(beta_0) union S[A]
    // - Otherwise, S[B] union= FIRST(beta_0)
    // We can associate each edge u -> v with the production u -> alpha . v beta,
    // and S[u] "propagates through" the edge if nullable(beta). S[v] is unioned
    // with FIRST(beta) no matter what, so it is propagated all the way to all
    // nodes reachable from u following that edge, while S[u] only propagates to
    // nodes reachable from u using only edges whose beta is nullable.
    //
    // The easy reachability problem in LR(0) becomes a complex problem of
    // "predicting node A's affect on each of the nodes B, in terms of how S[A]
    // propagates to S[B]". Potentially, S[A] will propagate all the way to
    // S[B]. S[B] will always be unioned with FIRST(some edge's beta) if that
    // edge can reach B using only edges with nullable(beta).
    //
    // We can now design the precomputed data structure (they're expensive):
    /// Number of nts
    n: sym.Nonterminals.Id,
    /// Number of terminals
    total_terminals: sym.Terminals.Id,
    /// [u] is the effect of changing S[u]. May be empty. A node's effect on
    /// itself is not recorded (handled in `query`).
    predictions: [*]const []Prediction,

    /// Effect of changing S[u] on S[v] for a certain v.
    const Prediction = struct {
        v: sym.Nonterminals.Id,
        /// Can S[u] reach S[v] through a bunch of edges whose beta is nullable?
        /// We may only know S[u] at query time, because at runtime S[A] is set
        /// equal to L (runtime known) for a core item [A -> alpha . B beta, L].
        null_propagate: bool,
        /// Union of all the FIRST(beta) generated by edges along a path u -> v,
        /// such that only those edges that can reach v from a bunch of nullable-
        /// beta edges are included. Memory is owned. May be empty, in such case
        /// `null_propagate` must be true, since otherwise this entry shouldn't
        /// be in the `[]Prediction` anyway.
        edge_generate: Bitset,

        /// `T`: total terminals
        pub fn deinit(self: *@This(), T: sym.Terminals.Id, allocator: std.mem.Allocator) void {
            self.edge_generate.deinit(T, allocator);
            self.* = undefined;
        }
    };

    // Querying the data structure is now trivial:
    /// Update S (described above, dimension is [# nts][# terminals]) representing
    /// the closure set, performing only union operations, from a source LR(1) item.
    pub fn query(
        self: @This(),
        S: BitsetArray,
        /// If nt u is not already active, then S[u] is filled with 0 first,
        /// then unioned with whatever that needs to be unioned to it, then it
        /// is set.
        S_active: *std.DynamicBitSetUnmanaged,
        source_lr0: lr0.CompactItems.Id,
        source_la: Bitset, // this is the L
        lr0_compact_items: lr0.CompactItems,
        suffix_first: SuffixFirst,
        suffix_nullable: SuffixNullable,
        /// A scratch pad of bit length # of terminals, borrowed
        scratch_la: Bitset,
    ) void {
        const total_terminals = suffix_first.table.bit_length;
        // std.debug.print("query closure lr0_item={} la=", .{source_lr0});
        // source_la.debugDump(total_terminals);
        // std.debug.print("\n", .{});
        // An empty lookahead set means this item does not exist (impossible
        // in fully productive grammar).
        if (source_la.isEmpty(total_terminals)) return;
        // `source_lr0` is something like A -> alpha . B beta_0, `source_la` is L
        const src_info = lr0_compact_items.info[source_lr0];
        if (src_info == .end) return;
        const symbol = src_info.midway;
        const B = switch (symbol) {
            .terminal => return,
            .nonterminal => |nt| nt,
        };
        const beta_0 = lr0_compact_items.advanceDot(source_lr0);
        // As the initial move, we update S[B] with its lookahead by the basic
        // state transition rule: [B -> . C beta_1, FIRST(beta_0 L)]
        const first_beta0 = suffix_first.query(beta_0);
        // Essentially initial_la = FIRST(beta_0), if (nullable(beta_0)) initial_la union= L
        const initial_la = if (suffix_nullable.query(beta_0)) blk: {
            scratch_la.assign(first_beta0, total_terminals);
            scratch_la.setUnion(source_la, total_terminals);
            break :blk scratch_la;
        } else first_beta0;
        if (initial_la.isEmpty(total_terminals)) {
            // Empty lookahead gives spurious items, because `edge_generate`s are
            // unioned into the destinations anyway (and they shouldn't be).
            return;
        }
        // The update's effect on S[B] has not been applied yet!
        if (!S_active.isSet(B)) {
            S_active.set(B);
            S.at(B).clear(total_terminals);
        }
        S.at(B).setUnion(initial_la, total_terminals);
        // Now apply its effect on the rest of the S[nonterminals].
        for (self.predictions[B]) |prediction| {
            const dest = S.at(prediction.v);
            if (!S_active.isSet(prediction.v)) {
                S_active.set(prediction.v);
                dest.clear(total_terminals);
            }
            // std.debug.print("S[{}] union= ", .{prediction.v});
            // prediction.edge_generate.debugDump(total_terminals);
            // std.debug.print("\n", .{});
            dest.setUnion(prediction.edge_generate, total_terminals);
            if (prediction.null_propagate) {
                dest.setUnion(initial_la, total_terminals);
                // std.debug.print("S[{}] union= ", .{prediction.v});
                // initial_la.debugDump(total_terminals);
                // std.debug.print("\n", .{});
            }
        }
    }

    // We should now formalize the computation of `predictions`, so we can
    // implement the preprocessing routine. Starting with each node u, we need
    // to compute its complete list of predictions. Apparently, only nodes
    // reachable from u potentially gets a prediction entry, since other nodes'
    // S are not affected by a change in S[u].
    //
    // `null_propagate` is easy: it's derived directly from the reachability
    // of the digraph assuming the edges whose beta is non-nullable don't exist.
    //
    // For `edge_generate`: let K(u, v) = `predictions[u][v].edge_generate`,
    // then formally:
    //     K = union(FIRST(edge's beta) for all edges from x to y, such that:
    //               exists a path from u to x, and exists a path using only
    //               nullable-beta edges from y to v)
    // However, the item derivation chain fails if any beta is nonproductive
    // along the path from u to v.
    //
    // Essentially, we can treat edges whose beta is unproductive (empty FIRST
    // *and* non-nullable) as non-existent. `null_propagate` doesn't have the
    // issue since all edges with nullable(beta) are preserved anyway, but
    // pruning these edges also wouldn't affect `null_propagate`. We've decided
    // to take the assumption that the incoming CFG is productive: so this step
    // becomes a no-op.
    //
    // For implementation, we construct the graph explicitly first, with bad
    // edges pruned as mentioned above. We compute the reachability using
    // nullable-beta edges only first, since K(u, v) needs it. K looks very
    // scary to compute. But! It's hard to list the edges that contribute to a
    // certain K(u, v), but it's easy to enumerate u first, then find which v
    // each edge contributes to. So we actually just do a nested loop: loop u,
    // loop x (every node reachable from u), loop out-edges x -> y on x, loop v
    // (every node reachable from y using nullable-beta edges only), then use
    // the transition K(u, v) union= FIRST(beta of edge x -> y).

    pub fn fromCfg(
        symbol_spec: sym.SymbolSpec,
        suffix_first: SuffixFirst,
        suffix_nullable: SuffixNullable,
        // Construct the first graph in the same way as LR(0) but with edge
        // annotations, so that we can access each edge's beta.
        first_graph: lr0.FirstGraph(true),
        first_tarjan: digraph.TarjanSccResult(sym.Nonterminals.Id),
        first_reachability: digraph.ReachDpResult(sym.Nonterminals.Id),
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!@This() {
        const n = symbol_spec.nonterminals.count;
        const total_terminals = symbol_spec.terminals.count;
        // The null graph is obtained by wrapping the ordinary first graph
        // by excluding edges that have non-nullable beta during iteration.
        const null_graph_impl: NullFirstGraph = .{ .first_graph = first_graph, .suffix_nullable = suffix_nullable };
        const null_graph: digraph.AbstractDigraph(NullFirstGraph) = .{ .impl = null_graph_impl };
        // Now precompute reachability assuming non-nullable-beta edges don't exist.
        const null_tarjan = try null_graph.tarjanScc(allocator);
        defer null_tarjan.free(allocator);
        const null_reachability = try null_graph.reachability(null_tarjan, allocator);
        defer null_reachability.free(allocator);
        // Now onto the main loop for K described above
        // Use a scratchpad for each u, recording K(u, v) for all v where it
        // may be empty (in such case this v doesn't get a prediction entry).
        const scratch_bitsets = try BitsetArray.init(allocator, n, total_terminals);
        defer scratch_bitsets.deinit(allocator);
        // Record whether each of `scratch_bitsets` is active. If nonactive, its
        // bits are undefined.
        var scratch_active = try std.DynamicBitSetUnmanaged.initEmpty(allocator, n);
        defer scratch_active.deinit(allocator);
        var predictions = try allocator.alloc([]Prediction, n);
        @memset(predictions, &.{});
        errdefer allocator.free(predictions);
        var u: sym.Nonterminals.Id = 0;
        errdefer {
            for (0..u) |i| {
                for (predictions[i]) |*p| {
                    p.deinit(total_terminals, allocator);
                }
                allocator.free(predictions[i]);
            }
        }
        while (u < n) : (u += 1) {
            // std.debug.print("p-loop u={}\n", .{u});
            scratch_active.unsetAll();
            const all_x = first_reachability.get(u, first_tarjan);
            var it_x = all_x.iterator(.{});
            while (it_x.next()) |x_usize| {
                // std.debug.print("  p-loop x={}\n", .{x_usize});
                const x: sym.Nonterminals.Id = @intCast(x_usize);
                const mal = first_graph.impl.succ[x];
                for (mal.items(.to), mal.items(.data)) |y, beta| {
                    // std.debug.print("    p-loop y={}\n", .{y});
                    const all_v = null_reachability.get(y, null_tarjan);
                    var it_v = all_v.iterator(.{});
                    while (it_v.next()) |v_usize| {
                        // std.debug.print("      p-loop v={}\n", .{v_usize});
                        const v: sym.Nonterminals.Id = @intCast(v_usize);
                        const scratch_v = scratch_bitsets.at(v);
                        // Basically K(u, v) union= FIRST(beta)
                        if (!scratch_active.isSet(v)) {
                            scratch_active.set(v);
                            scratch_v.clear(total_terminals); // Clean scrap from previous rows
                        }
                        scratch_v.setUnion(suffix_first.query(beta), total_terminals);
                    }
                }
            }
            // Populate predictions[u] with scratchpad data
            // Allocate everything first.
            const row = &predictions[u];
            const num_entries: sym.Nonterminals.Id = @intCast(scratch_active.count()); // capped by # nt
            // std.debug.print("prediction u={} num_entries={}\n", .{ u, num_entries });
            row.* = try allocator.alloc(Prediction, num_entries);
            errdefer allocator.free(row.*);
            {
                var row_i: sym.Nonterminals.Id = 0; // capped by # nt
                errdefer {
                    for (0..row_i) |i| {
                        row.*[i].deinit(total_terminals, allocator);
                    }
                }
                while (row_i < num_entries) : (row_i += 1) {
                    row.*[row_i].edge_generate = try Bitset.init(total_terminals, allocator);
                }
            }
            var it_scratch = scratch_active.iterator(.{});
            var entry_id: sym.Nonterminals.Id = 0; // capped by # nt
            const null_reachability_u = null_reachability.get(u, null_tarjan);
            while (it_scratch.next()) |v_usize| {
                const v: sym.Nonterminals.Id = @intCast(v_usize);
                const prediction = &row.*[entry_id];
                prediction.v = v;
                prediction.null_propagate = null_reachability_u.isSet(v);
                prediction.edge_generate.assign(scratch_bitsets.at(v), total_terminals);
                entry_id += 1;
            }
        }
        // std.debug.print("built closure {any}\n", .{predictions});
        return .{ .n = n, .total_terminals = total_terminals, .predictions = predictions.ptr };
    }

    /// See `fromCfg`; implements the `AbstractDigraph` contract
    const NullFirstGraph = struct {
        first_graph: F,
        suffix_nullable: SuffixNullable,

        const F = lr0.FirstGraph(true);
        pub const V = F.Impl.V; // unsigned integer type capping max # of vertices
        pub const E = F.Impl.E; // unsigned integer type capping max # of edges
        pub fn numVertices(self: @This()) V {
            return self.first_graph.impl.numVertices();
        }
        pub const OutEdgeIterator = struct {
            /// Index in successor list capped by the number edges.
            index: E,

            pub fn next(self: *@This(), owner: NullFirstGraph, node: V) ?V {
                const succ = owner.first_graph.impl.succ[node];
                while (self.index < succ.len) {
                    defer self.index += 1;
                    if (owner.suffix_nullable.query(succ.items(.data)[self.index])) {
                        // Only accept this edge if nullable(beta)
                        return succ.items(.to)[self.index];
                    }
                }
                return null;
            }
        };
        pub fn outEdgesOf(_: @This(), _: V) OutEdgeIterator {
            return .{ .index = 0 };
        }
    };

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        const predictions = self.predictions[0..self.n];
        for (predictions) |slice| {
            for (slice) |*prediction| {
                prediction.deinit(self.total_terminals, allocator);
            }
            allocator.free(slice);
        }
        allocator.free(predictions);
        self.* = undefined;
    }
};

/// Canonical LR(1) builder. Relies on a built LR(0) automaton. `backend` works
/// in a very similar way as `lr0.lr0()`. **Assumes** that the grammar is
/// productive (has no unproductive nt).
///
/// Backend must implement the following methods (`self: *Backend` omitted;
/// note `InternedStates` here refers LR(1)'s, not LR(0)'s):
/// ```
/// fn beginTableGen(symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, lr0_compact_items: *const lr0.CompactItems, states: *const InternedStates, allocator: std.mem.Allocator) E!void
/// fn beginState(id: InternedStates.Id) E!void
/// fn acceptOnEoi() E!void
/// fn reduce(terminals: Bitset, production: cfg.CfgProductions.Id) E!void
/// fn goto(nt: sym.Nonterminals.Id, state: InternedStates.Id) E!void
/// fn shift(terminal: sym.Terminals.Id, state: InternedStates.Id) E!void
/// fn endState(id: InternedStates.Id) E!void
/// fn endTableGen(total_states: InternedStates.Id) E!void
/// ```
/// where `E` is `Backend.Error || std.mem.Allocator.Error`.
pub fn lr1(
    symbol_spec: sym.SymbolSpec,
    productions: cfg.CfgProductions,
    lr0_automaton: lr0.Automaton,
    compact_items: lr0.CompactItems,
    suffix_first: SuffixFirst,
    suffix_nullable: SuffixNullable,
    first_graph: lr0.FirstGraph(true),
    first_tarjan: digraph.TarjanSccResult(sym.Nonterminals.Id),
    first_reachability: digraph.ReachDpResult(sym.Nonterminals.Id),
    comptime Backend: type,
    backend: *Backend,
    allocator: std.mem.Allocator,
    /// Always disabled on freestanding target
    debug_dump_states: bool,
) (Backend.Error || std.mem.Allocator.Error)!void {
    const T = symbol_spec.terminals.count;
    const N = symbol_spec.nonterminals.count;
    var states: InternedStates = .init(allocator, &lr0_automaton.cores, T);
    defer states.deinit();
    var closure = try PrecomputedClosure.fromCfg(symbol_spec, suffix_first, suffix_nullable, first_graph, first_tarjan, first_reachability, allocator);
    defer closure.deinit(allocator);

    try backend.beginTableGen(&symbol_spec, &productions, &compact_items, &states, allocator);

    // Scratchpad data structures
    // General purpose scratchpad bitset of length `T`
    var scratch_la = try Bitset.init(T, allocator);
    defer scratch_la.deinit(T, allocator);
    // See `PrecomputedClosure`. We compute a mapping from each nonterminal
    // to a lookahead set per state. Each nonempty lookahead set means all
    // productions for that nt should be added with that lookahead set into
    // the closure of that state.
    const closure_lookaheads = try BitsetArray.init(allocator, N, T);
    defer closure_lookaheads.deinit(allocator);
    // We need to reset `closure_lookaheads` each state, so this is a bitset
    // tracking which nts have nonempty lookahead set, so that we can zero-
    // init it before using if it's not already active. To lookup
    // `closure_lookaheads`, you MUST check that nt is active first; otherwise
    // return the empty set.
    var closure_la_active = try std.DynamicBitSetUnmanaged.initEmpty(allocator, N);
    defer closure_la_active.deinit(allocator);

    // We process each state once, starting with 0 (entry state). New states
    // are added with incrementing IDs while we process states.

    // Add the entry state (augmented [S' -> . S, $]) labelled 0; the
    // corresponding LR(0) core set is also labelled 0 (LR(0) automaton's entry).
    scratch_la.clear(T);
    scratch_la.set(symbol_spec.terminals.eoi, T);
    const entry_intern = try states.intern(0, .ofOne(scratch_la, T));
    std.debug.assert(entry_intern.id == 0 and entry_intern.new);

    var state: InternedStates.Id = 0; // Current state we are working on
    while (state < states.count()) : (state += 1) {
        try backend.beginState(state);
        var lr0_state: lr0.InternedStates.Id = undefined;
        var lookahead_sets: BitsetArray = undefined; // MUST RENEW WHEN NEW STATE IS ADDED
        states.at(state, &lr0_state, &lookahead_sets);

        if (builtin.target.os.tag != .freestanding and debug_dump_states) {
            std.debug.print("state {} core\n", .{state});
            for (lr0_automaton.cores.coreOf(lr0_state), 0..) |lr0_item, item_index| {
                const item = compact_items.materialize(lr0_item); // This is expensive but it's for debugging anyway
                if (item.production == lr0.Item.augmented_production) {
                    std.debug.print("  p=augmented", .{});
                } else {
                    std.debug.print("  p={}", .{item.production});
                }
                std.debug.print(" dot={} la=", .{item.dot});
                lookahead_sets.at(item_index).debugDump(T);
                std.debug.print("\n", .{});
            }
        }

        // Iterate through the core set, a subset of closure, finding any reduces.
        var accept_on_eoi = false;
        const lr0_core = lr0_automaton.cores.coreOf(lr0_state);
        // std.debug.print("core iteration start state={} lr0_state={}\n", .{ state, lr0_state });
        for (lr0_core, 0..) |lr0_item, item_index| {
            const lookahead_set = lookahead_sets.at(item_index);
            // std.debug.print("core item i={} lr0_item={} la=", .{ item_index, lr0_item });
            // lookahead_set.debugDump(T);
            // std.debug.print("\n", .{});
            // This LR(1) item (with combined lookaheads) is given by
            // `lr0_item` + `lookahead_set`.
            if (lr0_item == lr0.CompactItems.augmented_1) {
                @branchHint(.unlikely);
                std.debug.assert(!accept_on_eoi);
                std.debug.assert(lookahead_set.count(T) == 1);
                std.debug.assert(lookahead_set.isSet(symbol_spec.terminals.eoi, T));
                accept_on_eoi = true;
            } else {
                switch (compact_items.info[lr0_item]) {
                    .end => |production| try backend.reduce(lookahead_set, production),
                    .midway => {},
                }
            }
        }

        // Built the closure set implicitly (build `closure_lookaheads`).
        closure_la_active.unsetAll(); // reset scratchpad
        for (lr0_core, 0..) |lr0_item, item_index| {
            const lookahead_set = lookahead_sets.at(item_index);
            closure.query(closure_lookaheads, &closure_la_active, lr0_item, lookahead_set, compact_items, suffix_first, suffix_nullable, scratch_la);
        }

        // Iterate through the closure, finding any reduces
        var nt_it = closure_la_active.iterator(.{});
        while (nt_it.next()) |nt| {
            const la = closure_lookaheads.at(nt);
            var it = productions.of(symbol_spec, @intCast(nt));
            while (it.next()) |rule| {
                // Dot is always at position 0 for non-core closure item
                if (rule.rhs.len == 0) {
                    try backend.reduce(la, rule.id);
                }
            }
        }

        if (accept_on_eoi) {
            try backend.acceptOnEoi();
        }

        // Explore the neighboring states of this state. Take advantage of the
        // LR(0) automaton that we've already built (and the dirty hacks we used
        // in `lr0` function :).
        // The outgoing transitions are exactly the same as the LR(0) automaton,
        // but we need to fill in the lookahead sets for each neighbor.
        // Note `lr0.Automaton.succ` guarantees that it puts all the terminal
        // edges first, then the nonterminal edges, so that all goto comes after
        // shifts.
        for (lr0_automaton.succ.items[lr0_state]) |edge| {
            const neighbor_lr0_core = lr0_automaton.cores.coreOf(edge.state);

            // Reserve capacity speculatively, then renew `lookahead_sets`;
            // This is because `neighbor_lookahead_sets` potentially references
            // `states.lookahead_arena`.
            try states.lookahead_arena.reserveSpeculatively(allocator, neighbor_lr0_core.len);
            // Renew it AFTER the capacity change; `lr0_state` won't change:
            states.at(state, &lr0_state, &lookahead_sets);

            const neighbor_lookahead_sets = try allocator.alloc(Bitset, neighbor_lr0_core.len);
            defer allocator.free(neighbor_lookahead_sets);
            // std.debug.print("edge to LR(0) state {}\n", .{edge.state});
            var got_valid_core = false; // Got a valid (non-empty lookahead) neighbor core item?
            for (edge.sources, 0..) |source, neighbor_index| {
                // std.debug.print("neighbor i={} src=", .{neighbor_index});
                const neighbor_la = &neighbor_lookahead_sets[neighbor_index];
                switch (source) {
                    .core => |index| {
                        // std.debug.print("core(index={})", .{index});
                        neighbor_la.* = lookahead_sets.at(index); // !! We are referencing the lookahead arena
                    },
                    .closure => |lhs| {
                        // std.debug.print("closure(lhs={})", .{lhs});
                        if (closure_la_active.isSet(lhs)) {
                            neighbor_la.* = closure_lookaheads.at(lhs);
                        } else {
                            // Shouldn't happen unless there's unproductive nts.
                            unreachable;
                            // neighbor_la = <borrowed empty bitset>;
                        }
                    },
                }
                // std.debug.print(" item={} la=", .{neighbor_lr0_core[neighbor_index]});
                // neighbor_la.debugDump(T);
                // std.debug.print("\n", .{});
                if (!neighbor_la.isEmpty(T)) got_valid_core = true;
            }
            if (!got_valid_core) {
                // Can only happen if there's unproductive nts.
                unreachable;
                // continue;
            }
            // std.debug.print("res: addl={}(words) used={} cap={}\n", .{ neighbor_lr0_core.len, states.lookahead_arena.all_masks.items.len, states.lookahead_arena.all_masks.capacity });
            const intern_result = try states.internNonContiguousLa(edge.state, neighbor_lookahead_sets.ptr);
            const neighbor_state = intern_result.id;
            if (intern_result.new) {
                // We've renewed `lookahead_sets` at the beginning of this loop
                // std.debug.print("spawned new state {}\n", .{neighbor_state});
            }
            try switch (edge.symbol) {
                .terminal => |terminal| backend.shift(terminal, neighbor_state),
                .nonterminal => |edge_nt| backend.goto(edge_nt, neighbor_state),
            };
        }
        try backend.endState(state);
    }

    try backend.endTableGen(state);
}
