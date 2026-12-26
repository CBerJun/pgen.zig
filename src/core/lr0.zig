//! LR(0) and SLR related algorithms

const std = @import("std");
const builtin = @import("builtin");
const digraph = @import("./digraph.zig");
const cfg = @import("./cfg.zig");
const sym = @import("./sym.zig");

/// See `firstGraph`.
pub fn FirstGraph(comptime record_edge_items: bool) type {
    const EdgeData = if (record_edge_items) CompactItems.Id else void;
    return digraph.AbstractDigraph(digraph.Digraph(sym.Nonterminals.Id, cfg.CfgProductions.Id, EdgeData));
}

/// Graph of nonterminals.
/// Edge u -> v iff there is a production for u starting with v. This
/// graph can contain self loops and parallel edges. Each edge corresponds to
/// one distinct production "u -> v beta".
/// If `record_edge_items`, then each edge with underlying production "u -> v beta"
/// gets an edge data: the LR(0) item ID of the item "u -> v . beta". `compact_items`
/// should be undefined if `!record_edge_items`.
pub fn firstGraph(comptime record_edge_items: bool, symbol_spec: sym.SymbolSpec, productions: cfg.CfgProductions, compact_items: CompactItems, allocator: std.mem.Allocator) std.mem.Allocator.Error!FirstGraph(record_edge_items) {
    const F = FirstGraph(record_edge_items);
    const graph_impl: F.Impl = try .empty(symbol_spec.nonterminals.count, allocator);
    var graph: F = .{ .impl = graph_impl };
    errdefer graph.impl.deinit(allocator);
    for (0..symbol_spec.nonterminals.count) |nt_usize| {
        const nt: sym.Nonterminals.Id = @intCast(nt_usize);
        var it = productions.of(symbol_spec, nt);
        while (it.next()) |rule| {
            if (rule.rhs.len > 0) {
                switch (rule.rhs[0]) {
                    .nonterminal => |x| {
                        if (record_edge_items) {
                            const item = compact_items.idOf(rule.id, 1);
                            try graph.impl.addEdgeData(allocator, nt, x, item);
                        } else {
                            try graph.impl.addEdge(allocator, nt, x);
                        }
                    },
                    .terminal => {},
                }
            }
        }
    }
    return graph;
}

pub const DefUse = struct {
    /// `uses[i]` is list of production IDs that contain nonterminal `i`.
    /// Duplicate indicates multiple occurrences of same nonterminal.
    uses: []std.ArrayList(cfg.CfgProductions.Id),

    pub fn free(self: @This(), allocator: std.mem.Allocator) void {
        for (self.uses) |*list| {
            list.deinit(allocator);
        }
        allocator.free(self.uses);
    }

    pub fn fromCfg(symbol_spec: sym.SymbolSpec, productions: cfg.CfgProductions, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        const result = @This(){ .uses = try allocator.alloc(std.ArrayList(cfg.CfgProductions.Id), symbol_spec.nonterminals.count) };
        for (result.uses) |*list| {
            list.* = .empty;
        }
        errdefer result.free(allocator);
        for (0..symbol_spec.nonterminals.count) |nt_l| {
            var it = productions.of(symbol_spec, @intCast(nt_l));
            while (it.next()) |rule| {
                for (rule.rhs) |symbol| {
                    switch (symbol) {
                        .nonterminal => |nt_r| try result.uses[nt_r].append(allocator, rule.id),
                        .terminal => {},
                    }
                }
            }
        }
        return result;
    }
};

/// Compute if each nonterminal can derive epsilon. Relies on a valid `DefUse`.
pub fn nullableAnalysis(symbol_spec: sym.SymbolSpec, productions: cfg.CfgProductions, def_use: DefUse, allocator: std.mem.Allocator) std.mem.Allocator.Error!std.DynamicBitSetUnmanaged {
    // We shall use a method similar to topological sort.
    // Maintain a counter for each production, initially set to the
    // number of symbols on RHS.
    // While there is some rhs with count=0:
    //   Mark the lhs of that production as nullable
    //   For all productions that use this lhs on their rhs, subtract
    //   from their counter the number of occurrences of this lhs
    var nullable: std.DynamicBitSetUnmanaged = try .initEmpty(allocator, symbol_spec.nonterminals.count);
    errdefer nullable.deinit(allocator);

    var count = try allocator.alloc(cfg.CfgProductions.RhsSize, productions.count);
    defer allocator.free(count);
    // Initialize count to number of symbols on RHS for each production
    for (0..productions.count) |i| {
        count[i] = @intCast(productions.rhs[i].len);
    }

    var work_list: std.ArrayList(sym.Nonterminals.Id) = .empty;
    defer work_list.deinit(allocator);

    for (0..symbol_spec.nonterminals.count) |nt| {
        var it = productions.of(symbol_spec, @intCast(nt));
        while (it.next()) |rule| {
            if (rule.rhs.len == 0) {
                nullable.set(nt);
                try work_list.append(allocator, @intCast(nt));
                break;
            }
        }
    }

    while (work_list.pop()) |nt| {
        for (def_use.uses[nt].items) |prod_index| {
            const lhs = productions.lhs[prod_index];
            if (nullable.isSet(lhs)) { // Already nullable
                continue;
            }
            count[prod_index] -= 1;
            if (count[prod_index] == 0) {
                nullable.set(lhs);
                try work_list.append(allocator, lhs);
            }
        }
    }

    return nullable;
}

/// Compute FIRST set for each node.
/// For each production
///   X -> a_1 a_2 ... a_k
/// If a_1 is term then a_1 is in FIRST(X), otherwise FIRST(X) includes
/// FIRST(a_1). If a_1 is a nullable non-term, then keep checking a_2 in
/// the same way. This can keep going until a_k is done.
/// In practice, we build a digraph with non terms as nodes. There is an
/// edge u -> v iff FIRST(u) should include FIRST(v) due to the above
/// reasoning. We also track a set T[u] for each node u, which is the set
/// of all terminals that should be included in FIRST(u) due to the above
/// reasoning (getting a terminal in the production for u).
/// Now FIRST(u) = union(T[x] for all x reachable from u in the digraph)
/// We can compute this efficiently by running an SCC. Notice that all
/// nodes in the same SCC have the same FIRST set. Now process the
/// condensation graph in reverse topological order, setting dp(p) to be
///   union(union(T[x] for x in all nodes in SCC p),
///         union(dp(q) for q in all successor SCCs of p))
/// Now FIRST(u) is just dp(the SCC that u is in).
pub fn firstSet(symbol_spec: sym.SymbolSpec, productions: cfg.CfgProductions, nullable: std.DynamicBitSetUnmanaged, allocator: std.mem.Allocator) std.mem.Allocator.Error!DpBasedSets {
    const graph_impl: digraph.Digraph(sym.Nonterminals.Id, cfg.CfgProductions.TotalRhsSize, void) = try .empty(symbol_spec.nonterminals.count, allocator);
    var graph: digraph.AbstractDigraph(@TypeOf(graph_impl)) = .{ .impl = graph_impl };
    defer graph.impl.deinit(allocator);

    // TODO: use `BitsetArray`
    const T = try allocator.alloc(std.DynamicBitSetUnmanaged, symbol_spec.nonterminals.count);
    defer allocator.free(T);
    var i: sym.Nonterminals.Id = 0;
    defer {
        while (i > 0) : (i -= 1) {
            T[i - 1].deinit(allocator);
        }
    }
    while (i < symbol_spec.nonterminals.count) : (i += 1) {
        T[i] = try std.DynamicBitSetUnmanaged.initEmpty(allocator, symbol_spec.terminals.count);
    }

    for (0..symbol_spec.nonterminals.count) |u_usize| {
        const u: sym.Nonterminals.Id = @intCast(u_usize);
        var it = productions.of(symbol_spec, u);
        while (it.next()) |rule| {
            for (rule.rhs) |symbol| {
                switch (symbol) {
                    .terminal => |tid| {
                        T[u].set(tid);
                        break;
                    },
                    .nonterminal => |v| {
                        try graph.impl.addEdge(allocator, u, v);
                        if (!nullable.isSet(v)) {
                            break;
                        }
                    },
                }
            }
        }
    }

    const tarjan = try graph.tarjanScc(allocator);
    errdefer tarjan.free(allocator);

    const dp = try graph.reachDp(T.ptr, symbol_spec.terminals.count, tarjan, allocator);
    return .{
        .tarjan = tarjan,
        .dp = dp,
    };
}

/// Encapsulates precomputed FIRST and FOLLOW sets
pub const DpBasedSets = struct {
    // These members are owned
    tarjan: digraph.TarjanSccResult(sym.Nonterminals.Id),
    dp: digraph.ReachDpResult(sym.Nonterminals.Id),

    /// Get the set (as a bitset) associated with node `u`.
    pub fn get(self: @This(), u: sym.Nonterminals.Id) std.DynamicBitSetUnmanaged {
        return self.dp.get(u, self.tarjan);
    }

    pub fn free(self: @This(), allocator: std.mem.Allocator) void {
        self.tarjan.free(allocator);
        self.dp.free(allocator);
    }
};

/// Compute FOLLOW based on FIRST. Consider production
///   X -> ... Y a_1 a_2 ... a_k
/// If a_1 is term then a_1 is in FOLLOW(Y), otherwise FOLLOW(Y) should
/// include FIRST(a_1). If a_1 is a nullable non-term, then keep checking
/// a_2 in the same way. This can keep going until a_k is done. If
/// a_1...a_k are all nullable non-terms, then FOLLOW(Y) should include
/// FOLLOW(X). Be careful: in FOLLOW sets we may also include the special
/// end of input token, so consider the augmented productions.
/// Similar to how FIRST is computed, we build a digraph of non-terms with
/// edge u -> v iff FOLLOW(u) includes FOLLOW(v). We also let T[u] be the
/// union of all the FIRST sets + the terminals that should be included in
/// FOLLOW(u) due to the above reasoning.
/// The rest uses the same SCC + dp technique as FIRST.
pub fn followSet(symbol_spec: sym.SymbolSpec, productions: cfg.CfgProductions, nullable: std.DynamicBitSetUnmanaged, first_set: DpBasedSets, allocator: std.mem.Allocator) std.mem.Allocator.Error!DpBasedSets {
    const graph_impl: digraph.Digraph(sym.Nonterminals.Id, cfg.CfgProductions.TotalRhsSize, void) = try .empty(symbol_spec.nonterminals.count, allocator);
    var graph: digraph.AbstractDigraph(@TypeOf(graph_impl)) = .{ .impl = graph_impl };
    defer graph.impl.deinit(allocator);

    // TODO: use `BitsetArray`
    const T = try allocator.alloc(std.DynamicBitSetUnmanaged, symbol_spec.nonterminals.count);
    defer allocator.free(T);
    var i: sym.Nonterminals.Id = 0;
    defer {
        while (i > 0) : (i -= 1) {
            T[i - 1].deinit(allocator);
        }
    }
    while (i < symbol_spec.nonterminals.count) : (i += 1) {
        T[i] = try std.DynamicBitSetUnmanaged.initEmpty(allocator, symbol_spec.terminals.count);
    }

    // End of Input can follow entry nt by the augmented production
    T[symbol_spec.nonterminals.entry].set(symbol_spec.terminals.eoi);

    for (0..symbol_spec.nonterminals.count) |u_usize| {
        const u: sym.Nonterminals.Id = @intCast(u_usize);
        var it = productions.of(symbol_spec, u);
        while (it.next()) |rule| {
            if (rule.rhs.len == 0) {
                // Empty production does not contribute; necessary to
                // avoid unsigned int overflow
                continue;
            }

            // For a single production, we have to work backwards to
            // ensure only one linear scan is done.
            var running: std.DynamicBitSetUnmanaged = try .initEmpty(allocator, symbol_spec.terminals.count);
            defer running.deinit(allocator);

            var k = rule.rhs.len - 1;
            // A "blocking" symbol is a terminal or a non-nullable nonterminal
            var no_block = true; // If we haven't encountered any blocking symbol
            while (true) {
                const is_blocking = switch (rule.rhs[k]) {
                    .terminal => true,
                    .nonterminal => |nt| !nullable.isSet(nt),
                };
                if (is_blocking) {
                    running.unsetAll();
                }
                switch (rule.rhs[k]) {
                    .terminal => |tid| {
                        running.set(tid);
                    },
                    .nonterminal => |nt| {
                        running.setUnion(first_set.get(nt));
                        if (no_block) {
                            try graph.impl.addEdge(allocator, nt, u);
                        }
                    },
                }
                if (is_blocking) {
                    no_block = false;
                }
                if (k > 0) {
                    const prev_symbol = rule.rhs[k - 1];
                    switch (prev_symbol) {
                        .nonterminal => |nt| T[nt].setUnion(running),
                        .terminal => {},
                    }
                    k -= 1;
                } else {
                    break;
                }
            }
        }
    }

    const tarjan = try graph.tarjanScc(allocator);
    errdefer tarjan.free(allocator);

    const dp = try graph.reachDp(T.ptr, symbol_spec.terminals.count, tarjan, allocator);
    return .{
        .tarjan = tarjan,
        .dp = dp,
    };
}

/// Compacts all possible LR(0) items of a CFG into dense integer IDs.
/// This is not really demanded by LR(0)/SLR but becomes important in more
/// advanced algorithms starting from canonical LR(1); but LR(0)/SLR can still
/// benefit from it.
pub const CompactItems = struct {
    allocator: std.mem.Allocator,
    /// Metadata required by LR algorithms on an item; they don't actually need
    /// the exact production ID and dot position :)
    info: []Info,
    /// ID of item for that production with dot at 0. Length is "num productions
    /// (excluding the augmented production) + 1". The last item is `totalItems()`
    /// for ease of use.
    base: []Id,

    pub const Info = union(enum) {
        /// Symbol after the dot (if dot is midway in production). This avoids
        /// another lookup in `CfgProductions`.
        midway: cfg.Symbol,
        /// Production ID corresponding to this item. Undefined for `augmented_1`.
        end: cfg.CfgProductions.Id,
    };

    /// Works on **sorted** `[]Id` (using `idSort`).
    pub const SetHashContext = struct {
        pub fn hash(_: @This(), x: []const Id) u64 {
            std.debug.assert(std.meta.hasUniqueRepresentation(Id));
            return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(x));
        }
        pub fn eql(_: @This(), x: []const Id, y: []const Id) bool {
            return std.mem.eql(Id, x, y);
        }
    };

    /// Size of integer used for an item ID. # items is capped by total RHS length.
    pub const Id = cfg.CfgProductions.TotalRhsSize;
    /// Arbitrary ordering between items.
    pub const idSort = std.sort.asc(Id);
    /// The item S' -> . S $
    pub const augmented_0 = 0;
    /// The item S' -> S . $
    pub const augmented_1 = 1;
    // S' -> S $ . is impossible since we never shift $; we just accept.

    pub fn init(symbol_spec: sym.SymbolSpec, productions: cfg.CfgProductions, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        // Count `n` first.
        var n: Id = 2; // The two augmented items
        for (productions.rhs[0..productions.count]) |rhs| {
            // Each item X -> A1 A2 ... Ak corresponds to k+1 dot positions
            n += @intCast(rhs.len);
        }
        n += productions.count;
        // Allocate and populate
        var info = try allocator.alloc(Info, n);
        errdefer allocator.free(info);
        var base = try allocator.alloc(Id, productions.count + 1);
        errdefer allocator.free(base);
        info[0] = .{ .midway = .{ .nonterminal = symbol_spec.nonterminals.entry } };
        info[1] = .{ .end = undefined };
        n = 2;
        for (0..productions.count) |prod_id| {
            const rhs = productions.rhs[prod_id];
            base[prod_id] = n;
            for (0..rhs.len) |dot| {
                info[n] = .{ .midway = rhs[dot] };
                n += 1;
            }
            info[n] = .{ .end = @intCast(prod_id) };
            n += 1;
        }
        base[productions.count] = n;
        return .{
            .allocator = allocator,
            .info = info,
            .base = base,
        };
    }

    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.info);
        self.allocator.free(self.base);
        self.* = undefined;
    }

    /// Total number of possible LR(0) items for this grammar
    pub fn totalItems(self: @This()) usize {
        return self.info.len;
    }

    /// Total number of productions (excluding augmented)
    pub fn totalProductions(self: @This()) cfg.CfgProductions.Id {
        return @intCast(self.base.len - 1);
    }

    /// Get the item with current item's dot advanced one position to the right.
    pub fn advanceDot(self: @This(), id: Id) Id {
        std.debug.assert(self.info[id] == .midway);
        return id + 1;
    }

    /// Get the item with current item's dot pushed back one position to the left.
    pub fn pushBackDot(self: @This(), id: Id) Id {
        std.debug.assert(self.info[id - 1] == .midway);
        return id - 1;
    }

    /// Get the symbol before dot in an item; asserts dot not at beginning.
    pub fn symbolBeforeDot(self: @This(), id: Id) cfg.Symbol {
        return self.info[self.pushBackDot(id)].midway;
    }

    /// Convert a (non-augmented) item into its compact ID.
    pub fn idOf(self: @This(), production: cfg.CfgProductions.Id, dot: cfg.CfgProductions.RhsSize) Id {
        return self.base[production] + dot;
    }

    /// Return `idOf(production, <length of RHS of this production>)`.
    pub fn idOfLast(self: @This(), production: cfg.CfgProductions.Id) Id {
        // Relies on the extra item at the end of `base`.
        return self.base[production + 1] - 1;
    }

    /// This takes logarithmic time to the number of productions.
    pub fn materialize(self: @This(), id: Id) Item {
        if (id < 2) {
            return .{ .production = Item.augmented_production, .dot = @intCast(id) };
        }
        const cmp = struct {
            pub fn cmp(context: Id, item: Id) std.math.Order {
                return std.math.order(context, item);
            }
        }.cmp;
        const i = std.sort.upperBound(Id, self.base, id, cmp);
        // `self.base[i]` is the next production's base.
        return .{ .production = @intCast(i - 1), .dot = @intCast(id - self.base[i - 1]) };
    }
};

/// A materialized LR(0) item -- a production with a dot.
/// **Always be careful if you are handling the augmented production.**
pub const Item = struct {
    /// Production ID. This is an index into `cfg.CfgProductions.rhs`, or
    /// the augmented production "S' -> S $" if equal to `augmented_production`.
    production: cfg.CfgProductions.Id,
    /// Dot position (before i-th symbol of rhs, or at the end if i = rhs.len)
    dot: cfg.CfgProductions.RhsSize,

    pub const augmented_production = std.math.maxInt(cfg.CfgProductions.Id);

    /// Compare items in arbitrary order to allow item set equality/hashing.
    pub fn cmp(_: void, lhs: @This(), rhs: @This()) bool {
        return lhs.production < rhs.production or
            (lhs.production == rhs.production and lhs.dot < rhs.dot);
    }

    pub fn eql(self: @This(), other: @This()) bool {
        return self.production == other.production and self.dot == other.dot;
    }

    pub fn hash(self: @This()) u64 {
        const bits = (@as(u64, self.production) << 32) | self.dot;
        return std.hash.int(bits);
    }
};

/// Compute all nonterminals that can immediately appear after the dot in
/// any given item in the `core_set`. Store answer into `ans` (length must be
/// the number of nonterminals in grammar).
/// This essentially implicitly computes closure set of a core set of LR(0)
/// items:
///   closure = core_set U {nt -> . rhs | all nt -> rhs, return.isSet(nt)}.
/// Closure definition: initialize closure = core, then add in "X -> . alpha"
/// to the set if there is an item of the form "Y -> beta . X gamma".
/// Let `G` be `firstGraph(...)`. `tarjan` must be `G.tarjanScc(...)`.
/// `first_reachability` must be `G.reachability(tarjan, ...)`.
pub fn reachableNtsAfterDot(ans: *std.DynamicBitSetUnmanaged, compact_items: CompactItems, tarjan: digraph.TarjanSccResult(sym.Nonterminals.Id), first_reachability: digraph.ReachDpResult(sym.Nonterminals.Id), core_set: []const CompactItems.Id) void {
    ans.unsetAll();
    for (core_set) |item| {
        switch (compact_items.info[item]) {
            .end => {},
            .midway => |after_dot| switch (after_dot) {
                .nonterminal => |x| ans.setUnion(first_reachability.get(x, tarjan)),
                .terminal => {},
            },
        }
    }
}

/// The entry state's core set
const entry_core_set: [1]CompactItems.Id = .{CompactItems.augmented_0};

/// Holds two-way mapping between core sets and LR(0) states in an automaton.
pub const InternedStates = struct {
    /// Mapping from state ID to core set. All core sets are sorted by `CompactItems.idSort`.
    cores: std.ArrayList([]const CompactItems.Id),
    /// Reverse lookup of `cores`. Cores are sorted.
    core_to_id: std.HashMapUnmanaged([]const CompactItems.Id, Id, CompactItems.SetHashContext, std.hash_map.default_max_load_percentage),
    /// All core sets are either static or owned by this arena. Its `child_allocator`
    /// is used to allocate the array list.
    arena: std.heap.ArenaAllocator,

    /// LR(0) state / core set ID. At least as wide as `CompactItems.Id`.
    pub const Id = CompactItems.Id;

    pub fn init(allocator: std.mem.Allocator) @This() {
        return .{ .cores = .empty, .core_to_id = .empty, .arena = .init(allocator) };
    }

    pub fn deinit(self: *@This()) void {
        self.cores.deinit(self.getAllocator());
        self.core_to_id.deinit(self.getAllocator());
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn getAllocator(self: @This()) std.mem.Allocator {
        return self.arena.child_allocator;
    }

    /// Get core item set (sorted) of a LR(0) state.
    pub fn coreOf(self: @This(), lr0_state: Id) []const CompactItems.Id {
        return self.cores.items[lr0_state];
    }

    /// Get state ID from (sorted) core item set.
    pub fn idOf(self: @This(), core: []const CompactItems.Id) Id {
        return self.core_to_id.get(core).?;
    }
};

/// LR(0)/SLR parser generator *frontend*. In fact this function does not
/// distinguish between LR(0) and SLR at all -- it is up to the `backend` to
/// handle additional SLR logic. The frontend only gives the backend info on
/// what should be done at each state. The backend is responsible for
/// processing the info into a data structure, and providing a runtime.
///
/// Backend must implement the following methods (`self: *Backend` omitted):
/// ```
/// fn beginTableGen(symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, compact_items: *const CompactItems, states: *const std.ArrayList([]CompactItems.Id), allocator: std.mem.Allocator) E!void
/// fn beginState() E!void
/// fn acceptOnEoi() E!void
/// fn reduce(production: cfg.CfgProductions.Id) E!void
/// fn goto(nt: sym.Nonterminals.Id, state: InternedStates.Id) E!void
/// fn shift(terminal: sym.Terminals.Id, state: InternedStates.Id) E!void
/// fn endTableGen() E!void
/// ```
/// where `E` is `Backend.Error || std.mem.Allocator.Error`.
/// `beginTableGen` is called once at beginning. `endTableGen` is called once
/// in the end. In the middle describes a sequence of 1 or more states,
/// labelled consecutively starting from 0. Each state description begins with
/// `beginState`. Then comes a number of calls to `acceptOnEoi` (accept if
/// the lookahead is EOI), `reduce` (reduce using a given production, if you
/// want SLR, backend should only reduce for lookahead in FOLLOW set), `goto`
/// (GOTO table a.k.a state to go to if a nonterminal is produced), and `shift`
/// (shift the given token and go to the given state).
///
/// The calls that indicate the ACTION and GOTO of the state satisfy the
/// following pattern:
///     reduce* [acceptOnEoi] shift* goto*
///
/// Conflict detection is also backend's responsibility. If an error is
/// encountered, `backend.endTableGen` may not be called, in which case the
/// caller should still make sure any resources used by the backend is freed.
/// The entry state is always 0.
///
/// Guarantees for the method calls to `backend` for **a single state**:
/// - Nonterminals in calls to `goto` are all distinct
/// - Terminals in calls to `shift` are all distinct
/// - Production IDs in calls to `reduce` are all distinct
pub fn lr0(
    symbol_spec: sym.SymbolSpec,
    productions: cfg.CfgProductions,
    compact_items: CompactItems,
    tarjan: digraph.TarjanSccResult(sym.Nonterminals.Id),
    first_reachability: digraph.ReachDpResult(sym.Nonterminals.Id),
    comptime Backend: type,
    backend: *Backend,
    allocator: std.mem.Allocator,
    /// Optionally retain the generated core set of each state
    retained_cores: ?*InternedStates,
    /// Always disabled on freestanding target
    debug_dump_states: bool,
) (Backend.Error || std.mem.Allocator.Error)!void {
    // Are we building the automaton for LR(1) purpose? Hacky.
    const lr1_hack = Backend == Automaton.Backend;
    var cores: InternedStates = .init(allocator);
    defer {
        if (retained_cores) |ptr| {
            ptr.* = cores;
        } else {
            cores.deinit();
        }
    }

    // Mapping from state label (0 indexed) to core set (owned by `cores`)
    const states = &cores.cores;
    // Mapping from core set to state label (owned by `cores`)
    const states_map = &cores.core_to_id;

    // Add the initial state (augmented entry production) labelled 0
    try states_map.putNoClobber(allocator, &entry_core_set, 0);
    try states.append(allocator, &entry_core_set);

    try backend.beginTableGen(&symbol_spec, &productions, &compact_items, states, allocator);

    // "Scratch pad" data structures: These are reset for every state, but they
    // are allocated once outside the state iteration loop.
    var nts_after_dot = try std.DynamicBitSetUnmanaged.initEmpty(allocator, symbol_spec.nonterminals.count);
    defer nts_after_dot.deinit(allocator);
    // This contains incomplete core sets of neighboring states while we are
    // still adding items into them. All neighboring items are appended into
    // the same array list, since we can tell which neighbor it belongs to
    // using the item before dot for each one. All items are distinct.
    const total_items = compact_items.totalItems();
    var neighbor_core_combined = try std.ArrayList(CompactItems.Id).initCapacity(allocator, total_items);
    defer neighbor_core_combined.deinit(allocator);
    var neighbor_source = if (lr1_hack) try allocator.alloc(Automaton.Edge.ItemSource, total_items) else &.{};
    defer if (lr1_hack) allocator.free(neighbor_source);

    // The "work list" always consists of states labelled from `state` to
    // `total_state-1` (inclusive). For each state in work list, we find the
    // closure and explore its neighbor states, adding new states to the work
    // list by incrementing `states.items.len`.
    var state: InternedStates.Id = 0; // Current state we are working on
    while (state < states.items.len) : (state += 1) {
        const core_set = states.items[state];
        try backend.beginState();

        // std.debug.print not available on freestanding OS
        if (builtin.target.os.tag != .freestanding and debug_dump_states) {
            std.debug.print("state {} core\n", .{state});
            for (core_set) |item_id| {
                const item = compact_items.materialize(item_id); // This is expensive but it's for debugging anyway
                if (item.production == Item.augmented_production) {
                    std.debug.print("  p=augmented", .{});
                } else {
                    std.debug.print("  p={}", .{item.production});
                }
                std.debug.print(" dot={}\n", .{item.dot});
            }
        }

        neighbor_core_combined.clearRetainingCapacity();

        // Iterate through core set, which is a subset of closure
        var accept_on_eoi = false;
        // [A] `core_item` is increasing
        for (core_set, 0..) |core_item, core_item_index| {
            if (core_item == CompactItems.augmented_1) {
                @branchHint(.unlikely);
                std.debug.assert(!accept_on_eoi);
                accept_on_eoi = true;
            } else {
                switch (compact_items.info[core_item]) {
                    .end => |production| try backend.reduce(production),
                    .midway => {
                        if (lr1_hack) neighbor_source[neighbor_core_combined.items.len] = .{ .core = @intCast(core_item_index) };
                        neighbor_core_combined.appendAssumeCapacity(compact_items.advanceDot(core_item));
                    },
                }
            }
        }

        // Iterate through the rest of closure set, i.e. closure items that are
        // not in core set.
        reachableNtsAfterDot(&nts_after_dot, compact_items, tarjan, first_reachability, core_set);
        var nt_it = nts_after_dot.iterator(.{});
        // [B] `nt` is increasing
        while (nt_it.next()) |nt| {
            var it = productions.of(symbol_spec, @intCast(nt));
            // [C] `rule.id` is increasing, and over the outer loop `rule.id` is
            // also increasing (so `rule.id` from `nt2`'s first `rule` is larger
            // than `rule.id` from `nt1`'s last `rule`).
            while (it.next()) |rule| {
                // Dot is always at position 0 for non-core closure item
                if (rule.rhs.len == 0) {
                    try backend.reduce(rule.id);
                } else {
                    if (lr1_hack) neighbor_source[neighbor_core_combined.items.len] = .{ .closure = @intCast(nt) };
                    // [D] Take f(rule_id) = item_id(rule=rule_id, dot=1), then
                    // f is also monotonically increasing
                    neighbor_core_combined.appendAssumeCapacity(compact_items.idOf(rule.id, 1));
                }
            }
        }

        if (accept_on_eoi) {
            try backend.acceptOnEoi();
        }

        // Sort the entire `neighbor_core_combined` by the symbol before each
        // item's dot. This groups all rules with the same prev symbol together
        // and saves us from using a hashmap!
        //
        // [E] `CompactItems.idSort` is `std.sort.asc(CompactItems.Id)`.
        // As a result of [A]-[E] (all are hacky dependencies that can change),
        // item IDs added by core and those added by closure are *already sorted*
        // by `CompactItems.idSort`. So we *could have* just merged them, then
        // done a stable sort using only `symbolBeforeDot` in cmp function.
        //
        // HOWEVER, after some tradeoff analysis we retain the current composite
        // key + unstable sort approach, since the taking the other approach
        // complicates code, and the primary sort key (the `symbolBeforeDot`)
        // is already quite expensive and collisions are not that common, so
        // the extra `CompactItems.idSort` comparison becomes cheap relatively
        // and it's not worth it to save for that.
        const cmp = struct {
            pub fn cmp(context: CompactItems, x: CompactItems.Id, y: CompactItems.Id) bool {
                const a = context.symbolBeforeDot(x);
                const b = context.symbolBeforeDot(y);
                // Make terminals come first so shift calls are before goto
                return switch (a) {
                    .terminal => |t0| switch (b) {
                        .terminal => |t1| t0 < t1 or (t0 == t1 and CompactItems.idSort({}, x, y)),
                        .nonterminal => true,
                    },
                    .nonterminal => |n0| switch (b) {
                        .terminal => false,
                        .nonterminal => |n1| n0 < n1 or (n0 == n1 and CompactItems.idSort({}, x, y)),
                    },
                };
            }
        }.cmp;
        if (lr1_hack) {
            const SortContext = struct {
                compact_items: CompactItems,
                ncc: []CompactItems.Id,
                sources: []Automaton.Edge.ItemSource,
                pub fn lessThan(self: @This(), i: usize, j: usize) bool {
                    return cmp(self.compact_items, self.ncc[i], self.ncc[j]);
                }
                pub fn swap(self: @This(), i: usize, j: usize) void {
                    std.mem.swap(CompactItems.Id, &self.ncc[i], &self.ncc[j]);
                    std.mem.swap(Automaton.Edge.ItemSource, &self.sources[i], &self.sources[j]);
                }
            };
            std.mem.sortUnstableContext(0, neighbor_core_combined.items.len, SortContext{
                .compact_items = compact_items,
                .ncc = neighbor_core_combined.items,
                .sources = neighbor_source,
            });
        } else {
            std.mem.sortUnstable(CompactItems.Id, neighbor_core_combined.items, compact_items, cmp);
        }

        var i: usize = 0;
        const N = neighbor_core_combined.items.len;
        for (0..2) |pass| {
            while (i < N) {
                const symbol = compact_items.symbolBeforeDot(neighbor_core_combined.items[i]);
                if (pass == 0 and symbol == .nonterminal) {
                    break; // Done with shifts
                }
                // Find the contiguous block belonging to the same state
                var j = i + 1;
                while (j < N and std.meta.eql(compact_items.symbolBeforeDot(neighbor_core_combined.items[j]), symbol)) {
                    j += 1;
                }
                const core = neighbor_core_combined.items[i..j]; // Core set of this neighbor
                // `core` is already sorted by `CompactItems.idSort` when we
                // sorted the entire `neighbor_core_combined`.
                // Use `getOrPutAdapted` so we set the `key_ptr` ourself
                const gop = try states_map.getOrPutAdapted(allocator, core, CompactItems.SetHashContext{});
                if (!gop.found_existing) {
                    // Duplicate only on new state; remember `states` is owned by `cores`.
                    const arena_core = try cores.arena.allocator().dupe(CompactItems.Id, core);
                    gop.key_ptr.* = arena_core;
                    gop.value_ptr.* = @intCast(states.items.len);
                    try states.append(allocator, arena_core);
                }
                const to_state = gop.value_ptr.*;
                if (lr1_hack) {
                    const source = neighbor_source[i..j];
                    switch (pass) {
                        0 => try backend.shift(symbol.terminal, to_state, source),
                        1 => try backend.goto(symbol.nonterminal, to_state, source),
                        else => unreachable,
                    }
                } else {
                    switch (pass) {
                        0 => try backend.shift(symbol.terminal, to_state),
                        1 => try backend.goto(symbol.nonterminal, to_state),
                        else => unreachable,
                    }
                }
                i = j;
            }
        }
    }

    try backend.endTableGen();
}

/// LR(0) automaton exposing core sets of each state and the outgoing edges
/// from each state. Not used by LR(0)/SLR itself but needed by e.g. LR(1).
/// The result only makes sense under a specific grammar and `CompactItems`.
pub const Automaton = struct {
    /// Core of each state, owned
    cores: InternedStates,
    /// Adjacency list, items owned by `arena`, list owned by `arena.child_allocator`.
    /// Edges with terminal as `symbol` are all at the front for a certain row.
    succ: std.ArrayList([]const Edge),
    arena: std.heap.ArenaAllocator,

    pub const Edge = struct {
        /// Follow this edge if encountered this symbol; if EOI, then `state`
        /// is undefined and means we should accept and stop the automaton.
        symbol: cfg.Symbol,
        /// The neighbor state. Undefined if `symbol` is EOI.
        state: InternedStates.Id,
        /// The sources of each core LR(0) item in the neighbor `state`: whether
        /// it's from a core item in the previous state, or from a closure item
        /// not part of the core.
        sources: []const ItemSource,

        pub const ItemSource = union(enum) {
            /// This item comes from a core item in the source state. The value
            /// is the *index* of that item in the source state's sorted core set.
            /// Its value is of course, capped by the total # of items.
            core: CompactItems.Id,
            /// This item comes from a non-core item in the source state. The
            /// value is the LHS of that non-core item.
            closure: sym.Nonterminals.Id,
        };
    };

    pub fn deinit(self: *@This()) void {
        self.succ.deinit(self.arena.child_allocator);
        self.arena.deinit();
        self.cores.deinit();
        self.* = undefined;
    }

    /// See `fromCfg`. LR(0) backend used to build the automaton.
    const Backend = struct {
        automaton: *Automaton,
        /// If we've started the first state.
        started_first_state: bool,
        /// Current row's successors
        current_succ: std.ArrayList(Edge),
        /// EOI terminal ID
        eoi: sym.Terminals.Id,

        pub fn init(automaton: *Automaton) @This() {
            return .{ .automaton = automaton, .started_first_state = false, .current_succ = .empty, .eoi = undefined };
        }
        pub fn deinit(self: *@This()) void {
            self.current_succ.deinit(self.allocator());
            self.* = undefined;
        }

        pub const Error = error{};
        fn allocator(self: @This()) std.mem.Allocator {
            return self.automaton.arena.child_allocator;
        }
        fn arena(self: @This()) std.mem.Allocator {
            return self.automaton.arena.allocator();
        }
        pub fn beginTableGen(self: *@This(), symbol_spec: *const sym.SymbolSpec, _: *const cfg.CfgProductions, _: *const CompactItems, _: *const std.ArrayList([]const CompactItems.Id), _: std.mem.Allocator) Error!void {
            self.eoi = symbol_spec.terminals.eoi;
        }
        fn potentialEndOfPreviousRow(self: *@This()) std.mem.Allocator.Error!void {
            if (!self.started_first_state) {
                @branchHint(.unlikely);
                self.started_first_state = true;
                return;
            }
            const gpa = self.allocator();
            const slice = try self.arena().dupe(Edge, self.current_succ.items);
            try self.automaton.succ.append(gpa, slice);
            self.current_succ.clearRetainingCapacity();
        }
        pub fn beginState(self: *@This()) std.mem.Allocator.Error!void {
            try self.potentialEndOfPreviousRow();
        }
        pub fn acceptOnEoi(_: @This()) std.mem.Allocator.Error!void {}
        pub fn reduce(_: @This(), _: cfg.CfgProductions.Id) Error!void {}
        // `goto`, `shift` have hacks in `lr0`, thus the different parameter list.
        pub fn goto(self: *@This(), nt: sym.Nonterminals.Id, state: InternedStates.Id, source: []const Edge.ItemSource) std.mem.Allocator.Error!void {
            const sources_copy = try self.arena().dupe(Edge.ItemSource, source);
            try self.current_succ.append(self.allocator(), .{ .symbol = .{ .nonterminal = nt }, .state = state, .sources = sources_copy });
        }
        pub fn shift(self: *@This(), terminal: sym.Terminals.Id, state: InternedStates.Id, source: []const Edge.ItemSource) std.mem.Allocator.Error!void {
            const sources_copy = try self.arena().dupe(Edge.ItemSource, source);
            try self.current_succ.append(self.allocator(), .{ .symbol = .{ .terminal = terminal }, .state = state, .sources = sources_copy });
        }
        pub fn endTableGen(self: *@This()) std.mem.Allocator.Error!void {
            try self.potentialEndOfPreviousRow();
        }
    };

    /// Build the automaton from a CFG.
    pub fn fromCfg(
        symbol_spec: sym.SymbolSpec,
        productions: cfg.CfgProductions,
        compact_items: CompactItems,
        tarjan: digraph.TarjanSccResult(sym.Nonterminals.Id),
        first_reachability: digraph.ReachDpResult(sym.Nonterminals.Id),
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!@This() {
        var self: @This() = .{ .cores = undefined, .succ = .empty, .arena = .init(allocator) };
        errdefer self.deinit();
        var backend: Backend = .init(&self);
        defer backend.deinit();
        try lr0(
            symbol_spec,
            productions,
            compact_items,
            tarjan,
            first_reachability,
            Backend,
            &backend,
            allocator,
            &self.cores,
            false,
        );
        return self;
    }
};

/// Convenient data structure manager.
/// `fg_record_edge_item` is for `FirstGraph`.
pub fn DataStructures(comptime fg_record_edge_item: bool) type {
    return struct {
        allocator: std.mem.Allocator,
        symbol_spec: sym.SymbolSpec,
        productions: cfg.CfgProductions,
        /// Can be undefined if `!fg_record_edge_item`.
        lr0_compact_items: CompactItems,

        first_graph: ?FirstGraph(fg_record_edge_item) = null,
        first_tarjan: ?digraph.TarjanSccResult(sym.Nonterminals.Id) = null,
        first_reachability: ?digraph.ReachDpResult(sym.Nonterminals.Id) = null,
        def_use: ?DefUse = null,
        nullable: ?std.DynamicBitSetUnmanaged = null,
        first_set: ?DpBasedSets = null,
        follow_set: ?DpBasedSets = null,

        pub fn deinit(self: *@This()) void {
            if (self.first_graph) |g| g.impl.deinit(self.allocator);
            if (self.first_tarjan) |t| t.free(self.allocator);
            if (self.first_reachability) |r| r.free(self.allocator);
            if (self.def_use) |d| d.free(self.allocator);
            if (self.nullable) |*n| n.deinit(self.allocator);
            if (self.first_set) |f| f.free(self.allocator);
            if (self.follow_set) |f| f.free(self.allocator);
        }

        pub fn getFirstGraph(self: *@This()) std.mem.Allocator.Error!FirstGraph(fg_record_edge_item) {
            if (self.first_graph) |f|
                return f;
            const f = try firstGraph(fg_record_edge_item, self.symbol_spec, self.productions, self.lr0_compact_items, self.allocator);
            self.first_graph = f;
            return f;
        }

        pub fn getFirstTarjan(self: *@This()) std.mem.Allocator.Error!digraph.TarjanSccResult(sym.Nonterminals.Id) {
            if (self.first_tarjan) |t|
                return t;
            const t = try (try self.getFirstGraph()).tarjanScc(self.allocator);
            self.first_tarjan = t;
            return t;
        }

        pub fn getFirstReachability(self: *@This()) std.mem.Allocator.Error!digraph.ReachDpResult(sym.Nonterminals.Id) {
            if (self.first_reachability) |r|
                return r;
            const r = try (try self.getFirstGraph()).reachability(try self.getFirstTarjan(), self.allocator);
            self.first_reachability = r;
            return r;
        }

        pub fn getDefUse(self: *@This()) std.mem.Allocator.Error!DefUse {
            if (self.def_use) |du|
                return du;
            const du = try DefUse.fromCfg(self.symbol_spec, self.productions, self.allocator);
            self.def_use = du;
            return du;
        }

        pub fn getNullable(self: *@This()) std.mem.Allocator.Error!std.DynamicBitSetUnmanaged {
            if (self.nullable) |n|
                return n;
            const n = try nullableAnalysis(self.symbol_spec, self.productions, try self.getDefUse(), self.allocator);
            self.nullable = n;
            return n;
        }

        pub fn getFirstSet(self: *@This()) std.mem.Allocator.Error!DpBasedSets {
            if (self.first_set) |fs|
                return fs;
            const fs = try firstSet(self.symbol_spec, self.productions, try self.getNullable(), self.allocator);
            self.first_set = fs;
            return fs;
        }

        pub fn getFollowSet(self: *@This()) std.mem.Allocator.Error!DpBasedSets {
            if (self.follow_set) |fs|
                return fs;
            const fs = try followSet(self.symbol_spec, self.productions, try self.getNullable(), try self.getFirstSet(), self.allocator);
            self.follow_set = fs;
            return fs;
        }
    };
}
