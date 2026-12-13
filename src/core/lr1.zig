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
/// ALL lookahead sets into a `[]usize`, using the `std.DynamicBitSetUnmanaged`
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
    /// `std.DynamicBitSetUnmanaged`). Fixed 0 padding also allows us to send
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
    /// [u] is the effect of changing S[u]: it may affect at least 1 node, that
    /// is itself.
    predictions: [*]const []const Prediction,

    /// Effect of changing S[u] on S[v] for a certain v.
    const Prediction = struct {
        v: sym.Nonterminals.Id,
        /// Can S[u] reach S[v] through a bunch of edges whose beta is nullable?
        /// We may only know S[u] at query time, because at runtime S[A] is set
        /// equal to L (runtime known) for a core item [A -> alpha . B beta, L].
        null_propagate: bool,
        /// Union of all the FIRST(beta) generated by edges along a path u -> v.
        /// Must be nonempty. (Otherwise this prediction entry shouldn't be
        /// there at all; it also must be reachable for `null_propagate` to be true)
        /// TODO: `std.DynamicBitSetUnmanaged` -> `[]MaskInt` (memory saving)
        edge_generate: std.DynamicBitSetUnmanaged,

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            self.edge_generate.deinit(allocator);
            self.* = undefined;
        }
    };

    // Querying the data structure is now trivial:
    /// Update S (described above) representing the closure set, performing only
    /// union operations, from a source LR(1) item.
    pub fn query(
        self: @This(),
        S: [*]std.DynamicBitSetUnmanaged,
        source_lr0: lr0.CompactItems.Id,
        source_la: std.DynamicBitSetUnmanaged, // this is the L
        lr0_compact_items: lr0.CompactItems,
        suffix_first: SuffixFirst,
        suffix_nullable: SuffixNullable,
        /// A scratch pad of bit length # of terminals, borrowed
        scratch_la: std.DynamicBitSetUnmanaged,
    ) void {
        // `source_lr0` is something like A -> alpha . B beta_0, `source_la` is L
        const src_info = lr0_compact_items.info[source_lr0];
        if (src_info == .end) return;
        const symbol = src_info.midway;
        if (symbol == .terminal) return;
        const B = symbol.nonterminal;
        const beta_0 = lr0_compact_items.advanceDot(source_lr0);
        // As the initial move, we update S[B] with its lookahead by the basic
        // state transition rule: [B -> . C beta_1, FIRST(beta_0 L)]
        const first_beta0 = suffix_first.query(beta_0);
        // Essentially initial_la = FIRST(beta_0), if (nullable(beta_0)) initial_la union= L
        const initial_la = if (suffix_nullable.query(beta_0)) blk: {
            @memcpy(scratch_la.masks, first_beta0.masks);
            scratch_la.setUnion(source_la);
            break :blk scratch_la;
        } else first_beta0;
        if (initial_la.count() > 0) {
            // TODO: a dedicated bitset.isEmpty() check that returns early and
            // caches itself.
            // Empty lookahead gives spurious items, because `edge_generate` is
            // unioned into the destinations anyway.
            return;
        }
        for (self.predictions[B]) |prediction| {
            const dest = &S[prediction.v];
            dest.setUnion(prediction.edge_generate);
            if (prediction.null_propagate)
                dest.setUnion(initial_la);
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
    // pruning these edges also wouldn't affect `null_propagate`.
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
        productions: cfg.CfgProductions,
        lr0_compact_items: lr0.CompactItems,
        suffix_first: SuffixFirst,
        suffix_nullable: SuffixNullable,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!@This() {
        // TODO: avoid repeating some logic as LR(0)
        const n = symbol_spec.nonterminals.count;
        // Construct the first graph in the same way as LR(0), except that we
        // need to record the production associated with each edge, and that
        // edges with unproductive beta are removed.
        const graph: lr0.FirstGraph = try .empty(n, allocator);
        defer graph.free(allocator);
        // Edge to the LR(0) item whose symbol sequence after dot is the beta
        const edge_to_beta: [][]lr0.CompactItems.Id = try allocator.alloc([]lr0.CompactItems.Id, n);
        @memset(edge_to_beta, &.{});
        defer allocator.free(edge_to_beta);
        // TODO: do not explicitly build `graph_null` once we refactor digraph.zig
        // to become more flexible (would require edge iteration contract, kind
        // of annoying). PERHAPS do an abstract graph "interface" thingy?
        const graph_null: lr0.FirstGraph = try .empty(n, allocator);
        defer graph_null.free(allocator);

        for (0..n) |nt| {
            var succ: std.ArrayList(sym.Nonterminals.Id) = .empty;
            errdefer succ.deinit(allocator);
            var succ_null: std.ArrayList(sym.Nonterminals.Id) = .empty;
            errdefer succ_null.deinit(allocator);
            var edge_items: std.ArrayList(lr0.CompactItems.Id) = .empty;
            errdefer edge_items.deinit(allocator);

            var it = productions.of(symbol_spec, @intCast(nt));
            while (it.next()) |rule| {
                if (rule.rhs.len == 0)
                    continue;
                switch (rule.rhs[0]) {
                    .nonterminal => |x| {
                        const beta = lr0_compact_items.idOf(rule.id, 1);
                        const beta_nullable = suffix_nullable.query(beta);
                        if (beta_nullable or suffix_first.query(beta).count() > 0) {
                            // The if protects against unproductive nts; isn't
                            // needed if there's none.
                            try succ.append(allocator, x);
                            try edge_items.append(allocator, beta);
                            if (beta_nullable) {
                                try succ_null.append(allocator, x);
                            }
                        }
                    },
                    .terminal => {},
                }
            }
            graph.succ[nt] = try succ.toOwnedSlice(allocator);
            graph_null.succ[nt] = try succ_null.toOwnedSlice(allocator);
            edge_to_beta[nt] = try edge_items.toOwnedSlice(allocator);
        }
        // Now precompute reachability assuming non-nullable-beta edges don't exist.
        const null_tarjan = try graph_null.tarjanScc(allocator);
        defer null_tarjan.free(allocator);
        const null_reachability = try graph_null.reachability(null_tarjan, allocator);
        defer null_reachability.free(allocator);
        // We also need the reachability on the full graph.
        const full_tarjan = try graph.tarjanScc(allocator);
        defer full_tarjan.free(allocator);
        const full_reachability = try graph.reachability(full_tarjan, allocator);
        defer full_reachability.free(allocator);
        // Now onto the main loop for K described above
        // Use a scratchpad for each u, recording K(u, v) for all v where it
        // may be empty (in such case this v doesn't get a prediction entry).
        var scratch_bitsets = try allocator.alloc(std.DynamicBitSetUnmanaged, n);
        defer allocator.free(scratch_bitsets);
        var scratch_i: sym.Nonterminals.Id = 0;
        defer {
            for (0..scratch_i) |i| {
                scratch_bitsets[i].deinit(allocator);
            }
        }
        while (scratch_i < n) : (scratch_i += 1) {
            scratch_bitsets[scratch_i] = try std.DynamicBitSetUnmanaged.initEmpty(allocator, symbol_spec.terminals.count);
        }
        // Record whether each of scratch_bitsets is active. If nonactive, its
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
                    p.deinit(allocator);
                }
            }
        }
        while (u < n) : (u += 1) {
            scratch_active.unsetAll();
            const all_x = full_reachability.get(u, full_tarjan);
            var it_x = all_x.iterator(.{});
            while (it_x.next()) |x_usize| {
                const x: sym.Nonterminals.Id = @intCast(x_usize);
                for (graph.succ[x], edge_to_beta[x]) |y, beta| {
                    const all_v = null_reachability.get(y, null_tarjan);
                    var it_v = all_v.iterator(.{});
                    while (it_v.next()) |v_usize| {
                        const v: sym.Nonterminals.Id = @intCast(v_usize);
                        // Basically K(u, v) union= FIRST(beta)
                        if (!scratch_active.isSet(v)) {
                            scratch_active.set(v);
                            scratch_bitsets[v].unsetAll(); // Clean scrap from previous rows
                        }
                        scratch_bitsets[v].setUnion(suffix_first.query(beta));
                    }
                }
            }
            // Populate predictions[u] with scratchpad data
            // Allocate everything first.
            const row = &predictions[u];
            const num_entries: sym.Nonterminals.Id = @intCast(scratch_active.count()); // capped by # nt
            row.* = try allocator.alloc(Prediction, num_entries);
            errdefer allocator.free(row.*);
            {
                var row_i: sym.Nonterminals.Id = 0; // capped by # nt
                errdefer {
                    for (0..row_i) |i| {
                        row.*[i].deinit(allocator);
                    }
                }
                while (row_i < num_entries) : (row_i += 1) {
                    row.*[row_i].edge_generate = try std.DynamicBitSetUnmanaged.initEmpty(allocator, symbol_spec.terminals.count);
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
                @memcpy(prediction.edge_generate.masks, scratch_bitsets[v].masks);
                entry_id += 1;
            }
        }
        return .{ .n = n, .predictions = predictions.ptr };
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
