//! Directed graph and related algorithms

const std = @import("std");

/// Directed graph with integer nodes labelled from 0 to n-1
/// (n is number of vertices) stored using adjacency list.
/// V and E are unsigned integer types capping the max # of vertices and edges.
pub fn Digraph(comptime V: type, comptime E: type) type {
    return struct {
        /// Number of vertices
        n: V,
        /// Owned adjacency list. Length `n`.
        succ: [*][]V,

        pub fn free(self: @This(), allocator: std.mem.Allocator) void {
            const succ_slice = self.succ[0..self.n];
            for (succ_slice) |neighbors| {
                allocator.free(neighbors);
            }
            allocator.free(succ_slice);
        }

        /// Create a graph with given size, alloc adjacency list, but adjacency list
        /// slices are undefined
        pub fn withSize(size: V, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
            return @This(){
                .n = size,
                .succ = (try allocator.alloc([]V, size)).ptr,
            };
        }

        /// Create an empty graph with given size
        pub fn empty(size: V, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
            const ans = try withSize(size, allocator);
            for (ans.succ[0..size]) |*neighbors| {
                neighbors.* = &.{};
            }
            return ans;
        }

        /// Does there exist a path from `from` to `to` in `graph`? Linear time.
        pub fn pathExists(self: @This(), allocator: std.mem.Allocator, from: V, to: V) std.mem.Allocator.Error!bool {
            // Just a normal DFS
            var stack: std.ArrayList(V) = .empty;
            defer stack.deinit(allocator);
            var vis = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.n);
            defer vis.deinit(allocator);
            try stack.append(allocator, from);
            vis.set(from);
            while (stack.pop()) |at| {
                if (at == to) {
                    return true;
                }
                for (self.succ[at]) |neighbor| {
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
        pub fn topologicalSort(self: @This(), allocator: std.mem.Allocator, answer: [*]V, degree_array: ?[*]E) std.mem.Allocator.Error!V {
            var degree = if (degree_array) |da| da[0..self.n] else try allocator.alloc(E, self.n);
            defer if (degree_array == null) allocator.free(degree);
            var work: std.ArrayList(V) = .empty; // work list of nodes with degree=0
            defer work.deinit(allocator);
            // Initialize `degree` with in degrees
            @memset(degree, 0);
            for (self.succ[0..self.n]) |adj| {
                for (adj) |u| {
                    degree[u] += 1;
                }
            }
            // Initialize `work` with nodes without in-edge
            for (0..self.n) |u| {
                if (degree[u] == 0) {
                    try work.append(allocator, @intCast(u));
                }
            }
            // Main loop (keep visiting nodes until work list empty)
            var n_visited: V = 0;
            while (work.pop()) |u| {
                answer[n_visited] = u;
                n_visited += 1;
                for (self.succ[u]) |v| {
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
        pub fn exampleCycle(self: @This(), allocator: std.mem.Allocator, degree: [*]E) std.mem.Allocator.Error![]V {
            // We only search within nodes that have a non-0 `degree`.
            // To start we pick an arbitrary node since the cycle itself is also
            // arbitrary.
            var origin: V = undefined;
            for (degree[0..self.n], 0..) |deg, u| {
                if (deg > 0) {
                    origin = @intCast(u);
                    break;
                }
            }
            // Then do a standard path find until we search back to `origin`.
            var stack: std.ArrayList(V) = .empty;
            defer stack.deinit(allocator);
            var parent = try allocator.alloc(V, self.n);
            defer allocator.free(parent);
            var visited = try std.DynamicBitSetUnmanaged.initEmpty(allocator, self.n);
            defer visited.deinit(allocator);
            try stack.append(allocator, origin);
            // `visited.set(origin)` deliberately not done
            while (stack.pop()) |at| {
                if (at == origin and visited.isSet(origin)) {
                    // It's the second time we visit here, done
                    var path: std.ArrayList(V) = .empty;
                    defer path.deinit(allocator);
                    var u = at;
                    try path.append(allocator, at);
                    while (parent[u] != at) {
                        u = parent[u];
                        try path.append(allocator, u);
                    }
                    return path.toOwnedSlice(allocator);
                }
                for (self.succ[at]) |nb| {
                    if (visited.isSet(nb)) continue;
                    if (degree[nb] == 0) continue; // This node is not part of any cycle
                    visited.set(nb);
                    parent[nb] = at;
                    try stack.append(allocator, nb);
                }
            }
            unreachable;
        }

        /// Tarjan's SCC algorithm
        pub fn tarjanScc(self: @This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!TarjanSccResult(V) {
            // Temporary data structures
            var timer: V = 0; // DFS order timer
            var unclaimed_nodes: std.ArrayList(V) = .empty; // Stack of unclaimed nodes
            defer unclaimed_nodes.deinit(allocator);
            var dfn = try allocator.alloc(V, self.n); // DFS order for each node
            defer allocator.free(dfn);
            var low = try allocator.alloc(V, self.n); // Low link
            defer allocator.free(low);
            // Data structures to be returned
            var perm_len: V = 0; // Current filled length of `perm`
            const perm = try allocator.alloc(V, self.n);
            errdefer allocator.free(perm);
            var sccs: std.ArrayList(V) = .empty; // Keeps indices in `perm`, max index capped by V
            errdefer sccs.deinit(allocator);
            var owner = try allocator.alloc(V, self.n); // In which SCC is each node?
            errdefer allocator.free(owner);

            const sentinel = std.math.maxInt(V);
            @memset(dfn, sentinel);
            @memset(owner, sentinel);

            for (0..self.n) |u| {
                if (dfn[u] != sentinel) { // Already visited
                    continue;
                }

                const DfsFrame = struct {
                    /// Node visited
                    node: V,
                    /// Index of next neighbor to process; degree count capped by E.
                    neighbor: E,
                    /// Was edge between `node` and its previous neighbor a tree edge?
                    /// Doesn't matter if `neighbor` is 0
                    prev_tree: bool,
                };
                var dfs_stack: std.ArrayList(DfsFrame) = .empty;
                defer dfs_stack.deinit(allocator);

                try dfs_stack.append(allocator, .{
                    .node = @intCast(u),
                    .neighbor = 0,
                    .prev_tree = undefined,
                });

                while (dfs_stack.items.len > 0) {
                    var frame = &dfs_stack.items[dfs_stack.items.len - 1];
                    const succ = self.succ[frame.node];
                    if (frame.neighbor == 0) { // Just entered
                        dfn[frame.node] = timer;
                        low[frame.node] = timer;
                        timer += 1;
                        try unclaimed_nodes.append(allocator, frame.node);
                    } else { // Wrap up last neighbor's stuff, if needed
                        if (frame.prev_tree) {
                            low[frame.node] = @min(low[frame.node], low[succ[frame.neighbor - 1]]);
                        }
                    }
                    if (frame.neighbor == succ.len) { // Exiting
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
                            const scc_id: V = @intCast(sccs.items.len);
                            for (members) |v| {
                                owner[v] = scc_id;
                            }
                            try sccs.append(allocator, perm_len);
                            perm_len += @intCast(sz);
                        }
                        _ = dfs_stack.pop();
                    } else { // Process next neighbor
                        const v = succ[frame.neighbor];
                        frame.neighbor += 1;
                        if (dfn[v] == sentinel) { // Unvisited (tree edge)
                            frame.prev_tree = true;
                            try dfs_stack.append(allocator, .{
                                .node = v,
                                .neighbor = 0,
                                .prev_tree = undefined,
                            });
                        } else { // Visited (back edge / cross edge)
                            frame.prev_tree = false;
                            if (owner[v] == sentinel) { // Unclaimed node
                                low[frame.node] = @min(low[frame.node], dfn[v]);
                            }
                        }
                    }
                }
            }

            return .{
                .n = self.n,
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
        pub fn reachDp(self: @This(), T: [*]const std.DynamicBitSetUnmanaged, bit_length: usize, tarjan: TarjanSccResult(V), allocator: std.mem.Allocator) std.mem.Allocator.Error!ReachDpResult(V) {
            const num_sccs: V = @intCast(tarjan.sccs.len);
            const result: ReachDpResult(V) = try .init(num_sccs, bit_length, allocator);
            errdefer result.free(allocator);
            for (0..num_sccs) |scc_id| { // Reverse topological order
                var successor_sccs: std.AutoHashMapUnmanaged(V, void) = .empty; // SCC ID capped at V
                defer successor_sccs.deinit(allocator);
                const ans = &result.bitsets[scc_id]; // Answer for this SCC
                for (tarjan.membersOf(@intCast(scc_id))) |u| {
                    ans.setUnion(T[u]);
                    for (self.succ[u]) |v| {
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
        /// this is just `reachDp` but with `bit_length = self.n` and
        /// `T[i] = <bitset with i-th bit set>`.
        pub fn reachability(self: @This(), tarjan: TarjanSccResult(V), allocator: std.mem.Allocator) std.mem.Allocator.Error!ReachDpResult(V) {
            const num_sccs: V = @intCast(tarjan.sccs.len);
            const result: ReachDpResult(V) = try .init(num_sccs, self.n, allocator);
            errdefer result.free(allocator);
            for (0..num_sccs) |scc_id| { // Reverse topological order
                var successor_sccs: std.AutoHashMapUnmanaged(V, void) = .empty; // SCC ID capped at V
                defer successor_sccs.deinit(allocator);
                const ans = &result.bitsets[scc_id]; // Answer for this SCC
                for (tarjan.membersOf(@intCast(scc_id))) |u| {
                    ans.set(u);
                    for (self.succ[u]) |v| {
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

/// See `Digraph.reachDp`.
pub fn ReachDpResult(comptime V: type) type {
    return struct {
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
