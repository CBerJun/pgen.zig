//! Directed graph and related algorithms.
//!
//! We aim for a graph representation both convenient for consumers and for
//! algorithms. That is why graph algorithms work on an abstract graph interface
//! instead of being implemented on a concrete struct directly.

const std = @import("std");

/// A convenient immutable directed graph interface contract with graph algorithms.
/// Template for `Impl`:
/// ```zig
/// const Impl = struct {
///     pub const V: type; // unsigned integer type capping max # of vertices
///     pub const E: type; // unsigned integer type capping max # of edges
///     pub fn numVertices(self: @This()) V
///     pub const OutEdgeIterator = struct {
///         /// Return next neighbor's vertex ID. `owner` and `node` are always
///         /// the ones used when calling `outEdgesOf`.
///         pub fn next(self: *@This(), owner: Impl, node: V) ?V
///     };
///     pub fn outEdgesOf(self: @This(), v: V) OutEdgeIterator
/// };
/// ```
pub fn AbstractDigraph(comptime Impl_: type) type {
    return struct {
        impl: Impl,

        pub const Impl = Impl_;

        /// Does there exist a path from `from` to `to` in `graph`? Linear time.
        pub fn pathExists(self: @This(), allocator: std.mem.Allocator, from: Impl.V, to: Impl.V) std.mem.Allocator.Error!bool {
            // Just a normal DFS
            var stack: std.ArrayList(Impl.V) = .empty;
            defer stack.deinit(allocator);
            var vis = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.impl.numVertices());
            defer vis.deinit(allocator);
            try stack.append(allocator, from);
            vis.set(from);
            while (stack.pop()) |at| {
                if (at == to) {
                    return true;
                }
                var it = self.impl.outEdgesOf(at);
                while (it.next(self.impl, at)) |neighbor| {
                    if (vis.isSet(neighbor)) continue;
                    try stack.append(allocator, neighbor);
                    vis.set(neighbor);
                }
            }
            return false;
        }

        /// Kahn's algorithm (in-degree counting) for topological sort; result
        /// stored into `answer`. Return the length of the resulting sequence
        /// produced (may be less than `n` if there is cycle).
        /// If `degree_array` is provided, it will be borrowed (otherwise one is
        /// allocated and freed) and it will include in-degrees for nodes after
        /// their removable in-edges are deleted according to Kahn's algorithm.
        pub fn topologicalSort(self: @This(), allocator: std.mem.Allocator, answer: [*]Impl.V, degree_array: ?[*]Impl.E) std.mem.Allocator.Error!Impl.V {
            const n = self.impl.numVertices();
            var degree = if (degree_array) |da| da[0..n] else try allocator.alloc(Impl.E, n);
            defer if (degree_array == null) allocator.free(degree);
            var work: std.ArrayList(Impl.V) = .empty; // work list of nodes with degree=0
            defer work.deinit(allocator);
            // Initialize `degree` with in degrees
            @memset(degree, 0);
            for (0..n) |u_usize| {
                const u: Impl.V = @intCast(u_usize);
                var it = self.impl.outEdgesOf(u);
                while (it.next(self.impl, u)) |v| {
                    degree[v] += 1;
                }
            }
            // Initialize `work` with nodes without in-edge
            for (0..n) |u| {
                if (degree[u] == 0) {
                    try work.append(allocator, @intCast(u));
                }
            }
            // Main loop (keep visiting nodes until work list empty)
            var n_visited: Impl.V = 0;
            while (work.pop()) |u| {
                answer[n_visited] = u;
                n_visited += 1;
                var it = self.impl.outEdgesOf(u);
                while (it.next(self.impl, u)) |v| {
                    degree[v] -= 1;
                    if (degree[v] == 0) {
                        try work.append(allocator, v);
                    }
                }
            }
            return n_visited;
        }

        /// Find an example cycle after a `topologicalSort` call. You must pass in
        /// the resulting `degree` array. Result is a list of unique nodes in a cycle,
        /// such that each a[i+1] has an edge to previous a[i], and a[0] has also
        /// an edge to a[last]. It's allocated and owned by caller.
        pub fn exampleCycle(self: @This(), allocator: std.mem.Allocator, degree: [*]Impl.E) std.mem.Allocator.Error![]Impl.V {
            const n = self.impl.numVertices();
            // We only search within nodes that have a non-0 `degree`.
            // To start we pick an arbitrary node since the cycle itself is also
            // arbitrary.
            var origin: Impl.V = undefined;
            for (degree[0..n], 0..) |deg, u| {
                if (deg > 0) {
                    origin = @intCast(u);
                    break;
                }
            }
            // Then do a standard path find until we search back to `origin`.
            var stack: std.ArrayList(Impl.V) = .empty;
            defer stack.deinit(allocator);
            var parent = try allocator.alloc(Impl.V, n);
            defer allocator.free(parent);
            var visited = try std.DynamicBitSetUnmanaged.initEmpty(allocator, n);
            defer visited.deinit(allocator);
            try stack.append(allocator, origin);
            // `visited.set(origin)` deliberately not done
            while (stack.pop()) |at| {
                if (at == origin and visited.isSet(origin)) {
                    // It's the second time we visit here, done
                    var path: std.ArrayList(Impl.V) = .empty;
                    defer path.deinit(allocator);
                    var u = at;
                    try path.append(allocator, at);
                    while (parent[u] != at) {
                        u = parent[u];
                        try path.append(allocator, u);
                    }
                    return path.toOwnedSlice(allocator);
                }
                var it = self.impl.outEdgesOf(at);
                while (it.next(self.impl, at)) |nb| {
                    if (visited.isSet(nb)) continue;
                    if (degree[nb] == 0) continue; // This node is not part of any cycle
                    visited.set(nb);
                    parent[nb] = at;
                    try stack.append(allocator, nb);
                }
            }
            unreachable;
        }

        /// Tarjan's strongly connected component (SCC) algorithm
        pub fn tarjanScc(self: @This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!TarjanSccResult(Impl.V) {
            const n = self.impl.numVertices();
            // Temporary data structures
            var timer: Impl.V = 0; // DFS order timer
            var unclaimed_nodes: std.ArrayList(Impl.V) = .empty; // Stack of unclaimed nodes
            defer unclaimed_nodes.deinit(allocator);
            var dfn = try allocator.alloc(Impl.V, n); // DFS order for each node
            defer allocator.free(dfn);
            var low = try allocator.alloc(Impl.V, n); // Low link
            defer allocator.free(low);
            // Data structures to be returned
            var perm_len: Impl.V = 0; // Current filled length of `perm`
            const perm = try allocator.alloc(Impl.V, n);
            errdefer allocator.free(perm);
            var sccs: std.ArrayList(Impl.V) = .empty; // Keeps indices in `perm`, max index capped by V
            errdefer sccs.deinit(allocator);
            var owner = try allocator.alloc(Impl.V, n); // In which SCC is each node?
            errdefer allocator.free(owner);

            const sentinel = std.math.maxInt(Impl.V);
            @memset(dfn, sentinel);
            @memset(owner, sentinel);

            for (0..n) |u_usize| {
                const u: Impl.V = @intCast(u_usize);
                if (dfn[u] != sentinel) { // Already visited
                    continue;
                }

                const DfsFrame = struct {
                    /// Node visited
                    node: Impl.V,
                    /// Iterator of `node`'s out-edges; its `next()` is next to be processed
                    edge_it: Impl.OutEdgeIterator,
                    /// Was edge between `node` and its previous neighbor a tree edge?
                    prev_tree: union(enum) {
                        /// Yes, and value is the previous neighbor
                        yes: Impl.V,
                        no,
                        /// There is no previous edge: `edge_it` has just started.
                        no_previous_edge,
                    },

                    /// Frame for just entering `node`.
                    fn entry(node: Impl.V, impl: Impl) @This() {
                        return .{
                            .node = node,
                            .edge_it = impl.outEdgesOf(node),
                            .prev_tree = .no_previous_edge,
                        };
                    }
                };
                var dfs_stack: std.ArrayList(DfsFrame) = .empty;
                defer dfs_stack.deinit(allocator);

                try dfs_stack.append(allocator, .entry(u, self.impl));

                while (dfs_stack.items.len > 0) {
                    // `frame` is invalidated if `dfs_stack` changes.
                    var frame = &dfs_stack.items[dfs_stack.items.len - 1];
                    switch (frame.prev_tree) {
                        .no_previous_edge => { // Just entered
                            dfn[frame.node] = timer;
                            low[frame.node] = timer;
                            timer += 1;
                            try unclaimed_nodes.append(allocator, frame.node);
                        },
                        .yes => |prev_neighbor| { // Wrap up last neighbor's stuff, if needed
                            low[frame.node] = @min(low[frame.node], low[prev_neighbor]);
                        },
                        .no => {},
                    }
                    if (frame.edge_it.next(self.impl, frame.node)) |v| { // Process next neighbor
                        if (dfn[v] == sentinel) { // Unvisited (tree edge)
                            frame.prev_tree = .{ .yes = v };
                            try dfs_stack.append(allocator, .entry(v, self.impl));
                        } else { // Visited (back edge / cross edge)
                            frame.prev_tree = .no;
                            if (owner[v] == sentinel) { // Unclaimed node
                                low[frame.node] = @min(low[frame.node], dfn[v]);
                            }
                        }
                    } else { // Exiting
                        if (low[frame.node] == dfn[frame.node]) {
                            // We are at root of an SCC
                            var i = unclaimed_nodes.items.len - 1;
                            while (unclaimed_nodes.items[i] != frame.node) {
                                i -= 1;
                            }
                            const sz = unclaimed_nodes.items.len - i; // Size of SCC
                            const members = perm[perm_len .. perm_len + sz];
                            @memcpy(members, unclaimed_nodes.items[i..]);
                            unclaimed_nodes.items.len = i;
                            const scc_id: Impl.V = @intCast(sccs.items.len);
                            for (members) |v| {
                                owner[v] = scc_id;
                            }
                            try sccs.append(allocator, perm_len);
                            perm_len += @intCast(sz);
                        }
                        _ = dfs_stack.pop();
                    }
                }
            }

            return .{
                .n = n,
                .perm = perm.ptr,
                .sccs = try sccs.toOwnedSlice(allocator),
                .owner = owner.ptr,
            };
        }

        /// Given a digraph G and a set T[i] for each node i, this precomputes
        /// for each i, the set R[i] defined as
        ///     R[i] := union(T[j] for all nodes j reachable from i in G)
        /// `tarjan` must be returned by `self.tarjanScc()`. T[i] and R[i] are
        /// bitsets limited to `bit_length` bits.
        /// TODO: adopt `BitsetArray`
        pub fn reachDp(self: @This(), T: [*]const std.DynamicBitSetUnmanaged, bit_length: usize, tarjan: TarjanSccResult(Impl.V), allocator: std.mem.Allocator) std.mem.Allocator.Error!ReachDpResult(Impl.V) {
            const num_sccs: Impl.V = @intCast(tarjan.sccs.len);
            const result: ReachDpResult(Impl.V) = try .init(num_sccs, bit_length, allocator);
            errdefer result.free(allocator);
            for (0..num_sccs) |scc_id| { // Reverse topological order
                // TODO: consider using a bitset for `successor_sccs`?
                var successor_sccs: std.AutoHashMapUnmanaged(Impl.V, void) = .empty; // SCC ID capped at V
                defer successor_sccs.deinit(allocator);
                const ans = &result.bitsets[scc_id]; // Answer for this SCC
                for (tarjan.membersOf(@intCast(scc_id))) |u| {
                    ans.setUnion(T[u]);
                    var it = self.impl.outEdgesOf(u);
                    while (it.next(self.impl, u)) |v| {
                        try successor_sccs.put(allocator, tarjan.owner[v], {});
                    }
                }
                var it = successor_sccs.keyIterator();
                while (it.next()) |succ_scc| {
                    ans.setUnion(result.bitsets[succ_scc.*]);
                }
            }
            return result;
        }

        /// Precompute the set of nodes reachable from each node. In fact,
        /// this is just `reachDp` but with `bit_length = numVertices()` and
        /// `T[i] = <bitset with i-th bit set>`.
        pub fn reachability(self: @This(), tarjan: TarjanSccResult(Impl.V), allocator: std.mem.Allocator) std.mem.Allocator.Error!ReachDpResult(Impl.V) {
            const num_sccs: Impl.V = @intCast(tarjan.sccs.len);
            const result: ReachDpResult(Impl.V) = try .init(num_sccs, self.impl.numVertices(), allocator);
            errdefer result.free(allocator);
            for (0..num_sccs) |scc_id| { // Reverse topological order
                // TODO: consider using a bitset for `successor_sccs`?
                var successor_sccs: std.AutoHashMapUnmanaged(Impl.V, void) = .empty; // SCC ID capped at V
                defer successor_sccs.deinit(allocator);
                const ans = &result.bitsets[scc_id]; // Answer for this SCC
                for (tarjan.membersOf(@intCast(scc_id))) |u| {
                    ans.set(u);
                    var it = self.impl.outEdgesOf(u);
                    while (it.next(self.impl, u)) |v| {
                        try successor_sccs.put(allocator, tarjan.owner[v], {});
                    }
                }
                var it = successor_sccs.keyIterator();
                while (it.next()) |succ_scc| {
                    ans.setUnion(result.bitsets[succ_scc.*]);
                }
            }
            return result;
        }
    };
}

/// Directed graph with integer nodes labelled from 0 to n-1 (n is number of
/// vertices) stored using adjacency list. `V_` and `E_` are unsigned integer
/// types capping the max # of vertices and edges. `EdgeData` carries arbitrary
/// metadata on edges. Mutable so that consumers can easily build the graph.
pub fn Digraph(comptime V_: type, comptime E_: type, comptime EdgeData: type) type {
    return struct {
        /// Owned adjacency list. Length is number of vertices.
        succ: []std.MultiArrayList(Edge),

        pub const Edge = struct {
            to: V,
            data: EdgeData,
        };

        pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {
            for (self.succ) |*neighbors| {
                neighbors.deinit(allocator);
            }
            allocator.free(self.succ);
        }

        /// Create an empty graph with given size.
        pub fn empty(size: V, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
            const self: @This() = .{ .succ = try allocator.alloc(std.MultiArrayList(Edge), size) };
            @memset(self.succ, .empty);
            return self;
        }

        pub fn addEdge(self: *@This(), allocator: std.mem.Allocator, from: V, to: V) std.mem.Allocator.Error!void {
            if (@sizeOf(EdgeData) != 0)
                @compileError("use addEdgeData() instead");
            return self.addEdgeData(allocator, from, to, undefined);
        }

        pub fn addEdgeData(self: *@This(), allocator: std.mem.Allocator, from: V, to: V, data: EdgeData) std.mem.Allocator.Error!void {
            return self.succ[from].append(allocator, .{ .data = data, .to = to });
        }

        // --- Implementation of the abstract interface
        pub const V: type = V_; // unsigned integer type capping max # of vertices
        pub const E: type = E_; // unsigned integer type capping max # of edges
        pub fn numVertices(self: @This()) V {
            return @intCast(self.succ.len);
        }
        pub const OutEdgeIterator = struct {
            /// Index into adjacency list, bounded by `E`.
            index: E,

            pub fn next(self: *@This(), owner: Digraph(V, E, EdgeData), node: V) ?V {
                const succ = owner.succ[node];
                if (self.index == succ.len) return null;
                defer self.index += 1;
                return succ.items(.to)[self.index];
            }
        };
        pub fn outEdgesOf(_: @This(), _: V) OutEdgeIterator {
            return .{ .index = 0 };
        }
    };
}

/// See `Digraph.reachDp`.
pub fn ReachDpResult(comptime V: type) type {
    return struct {
        // TODO: adopt `BitsetArray`
        bitsets: []std.DynamicBitSetUnmanaged,

        /// Initialize to all empty sets
        pub fn init(num_sccs: V, bit_length: usize, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
            const bitsets = try allocator.alloc(std.DynamicBitSetUnmanaged, num_sccs);
            errdefer allocator.free(bitsets);
            var i: V = 0;
            errdefer {
                while (i > 0) : (i -= 1) {
                    bitsets[i - 1].deinit(allocator);
                }
            }
            while (i < num_sccs) : (i += 1) {
                bitsets[i] = try std.DynamicBitSetUnmanaged.initEmpty(allocator, bit_length);
            }
            return @This(){ .bitsets = bitsets };
        }

        pub fn free(self: @This(), allocator: std.mem.Allocator) void {
            for (self.bitsets) |*bitset| {
                bitset.deinit(allocator);
            }
            allocator.free(self.bitsets);
        }

        /// Get result set for a node; the correct `tarjan` must be passed in
        pub fn get(self: @This(), u: V, tarjan: TarjanSccResult(V)) std.DynamicBitSetUnmanaged {
            return self.bitsets[tarjan.owner[u]];
        }
    };
}

pub fn TarjanSccResult(comptime V: type) type {
    return struct {
        /// Number of nodes in original graph
        n: V,
        /// A permutation of vertices. Length `n`.
        perm: [*]V,
        /// All SCCs; each element stores the starting index in `perm`
        /// of this SCC's nodes. The SCCs are in reverse topological order
        /// (of the condensation graph).
        sccs: []V,
        /// In which SCC is each node in? Each element is an index corresponding
        /// to `sccs`. Length `n`.
        owner: [*]V,

        pub fn free(self: @This(), allocator: std.mem.Allocator) void {
            allocator.free(self.perm[0..self.n]);
            allocator.free(self.owner[0..self.n]);
            allocator.free(self.sccs);
        }

        /// Get member nodes of the SCC indexed at `scc_id`
        pub fn membersOf(self: @This(), scc_id: V) []const V {
            const end = if (scc_id + 1 == self.sccs.len) self.n else self.sccs[scc_id + 1];
            return self.perm[self.sccs[scc_id]..end];
        }
    };
}
