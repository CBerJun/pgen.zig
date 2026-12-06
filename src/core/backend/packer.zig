//! Common ACTION/GOTO table packer logic
const std = @import("std");

const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const cfg = @import("../cfg.zig");
const sym = @import("../sym.zig");
const GrowingBitset = @import("../growing_bitset.zig").GrowingBitset;

/// Shared packer sort key used by ACTION and GOTO table packers in heuristic
/// row sorting. The data precomputed in the sort pass is also reused later.
pub fn PackerSortEntry(comptime RowSize: type, comptime ColSize: type) type {
    return struct {
        /// Nonterminal for GOTO; state for ACTION
        row: RowSize,
        // A column is state for GOTO; lookahead terminal for ACTION.
        /// Minimum column that's an exception (see `noException` too)
        min_column: ColSize,
        /// Maximum column that's an exception (see `noException` too)
        max_column: ColSize,
        /// Number of exception columns
        num_columns: ColSize,

        /// A row that has no exception uses this special sort entry
        pub fn noException(row: RowSize) @This() {
            return .{
                .row = row,
                .min_column = std.math.maxInt(ColSize),
                .max_column = 0,
                .num_columns = 0,
            };
        }

        /// Whether this row has no exception at all
        pub fn isNoException(self: @This()) bool {
            return self.num_columns == 0;
        }

        pub fn width(self: @This()) ColSize {
            // The only overflow case is when `noException`
            return self.max_column -| self.min_column;
        }

        /// Wider rows come first. Only compare between rows in the same table.
        pub fn lessThan(_: void, a: @This(), b: @This()) bool {
            const aw = a.width();
            const bw = b.width();
            // Ensure a stable sort key: `row` is the unique tie-breaker.
            // Sort first by width (wider first), then by number of columns
            // (larger first).
            return aw > bw or (aw == bw and (a.num_columns > b.num_columns or (a.num_columns == b.num_columns and a.row < b.row)));
        }

        /// If this row *may* be identical with another row. true => perhaps,
        /// false => definitely not.
        pub fn possiblyIdenticalWith(self: @This(), other: @This()) bool {
            return self.min_column == other.min_column and self.max_column == other.max_column and self.num_columns == other.num_columns;
        }
    };
}

/// Used by packers. `MaterializedRow` must implement:
/// ```zig
/// fn mustEql(self: *@This(), other: *@This()) bool
/// fn hash(self: *@This()) u64
/// ```
/// You must pre-materialize all rows used.
pub fn RowHashContext(comptime MaterializedRow: type, comptime RowSize: type) type {
    return struct {
        /// Borrowed.
        materialized_rows: MaterializedRows(MaterializedRow, RowSize),

        pub fn eql(self: @This(), a: RowSize, b: RowSize) bool {
            const mr_a = self.materialized_rows.getAssert(a);
            const mr_b = self.materialized_rows.getAssert(b);
            // `mustEql` may return false for two rows that are actually identical, but:
            // 1. We must be consistent every time it's called
            // 2. This weakens the optimization of course
            // 3. Same hash for two equal rows
            return mr_a.mustEql(mr_b.*);
        }

        pub fn hash(self: @This(), x: RowSize) u64 {
            return self.materialized_rows.getAssert(x).hash();
        }
    };
}

/// List of `MaterializedRow`. Materialize on demand. Used by packers.
/// This object's data itself is immutable once created.
/// `MaterializedRow` must implement:
/// ```zig
/// fn deinit(self: *@This(), allocator: std.mem.Allocator) void
/// ```
pub fn MaterializedRows(comptime MaterializedRow: type, comptime RowSize: type) type {
    return struct {
        rows: []?*MaterializedRow,
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, num_rows: RowSize) std.mem.Allocator.Error!@This() {
            const rows = try allocator.alloc(?*MaterializedRow, num_rows);
            errdefer allocator.free(rows);
            @memset(rows, null);
            return .{ .rows = rows, .allocator = allocator };
        }

        pub fn deinit(self: *@This()) void {
            for (self.rows) |opt_ptr| {
                if (opt_ptr) |ptr| {
                    ptr.deinit(self.allocator);
                    self.allocator.destroy(ptr);
                }
            }
            self.allocator.free(self.rows);
            self.* = undefined;
        }

        /// Materialize `row_id` asserting it hasn't been materialized. Steals
        /// the ownership of `row` on success.
        pub fn materializeAssert(self: @This(), row_id: RowSize, row: MaterializedRow) std.mem.Allocator.Error!void {
            std.debug.assert(self.rows[row_id] == null);
            const mr = try self.allocator.create(MaterializedRow);
            errdefer self.allocator.destroy(mr);
            mr.* = row;
            self.rows[row_id] = mr;
        }

        /// `row_id` must have been materialized.
        pub fn getAssert(self: @This(), row_id: RowSize) *MaterializedRow {
            return self.rows[row_id].?;
        }

        /// Dematerialize an already-materialized `row_id`.
        pub fn dematerializeAssert(self: @This(), row_id: RowSize) void {
            const mr_ptr = self.rows[row_id].?;
            mr_ptr.deinit(self.allocator);
            self.allocator.destroy(mr_ptr);
            self.rows[row_id] = null;
        }
    };
}

/// Pack ACTION table into compact arrays. Intended to be useful to *all*
/// (traditional) LR-family algorithms. A consumer must implement a `PackerBackend`
/// supporting the following:
/// ```zig
/// const StateId = uNN; // type of unsigned int to store a state ID
/// const ExceptionIterator = struct {
///     fn next(self: *@This()) ?Packer(PackerBackend).ActionEntry
/// };
/// const QueryError = error {...};
/// fn numStates(self: @This()) StateId
/// /// Default action for this state
/// fn rowDefault(self: *@This(), state: StateId) QueryError!Packer(PackerBackend).CompactAction
/// /// Iterate through the exceptions (non-default columns)
/// fn rowExceptions(self: *@This(), state: StateId) QueryError!ExceptionIterator
/// ```
pub fn Packer(comptime Backend: type) type {
    return struct {
        symbol_spec: *const sym.SymbolSpec,
        backend: *Backend,
        num_states: Backend.StateId,
        /// `action` and `check` arrays combined.
        t_action: std.ArrayList(ActionEntry),
        /// Base of each row in compact `t_action`, or `no_row` if it's always
        /// the default action. The base can be negative, in which case if the
        /// state+terminal index is negative, the default action is invoked.
        t_base: []Offset,
        /// Default action in each state
        t_default: []CompactAction,
        /// Used base may not be reused unless two rows are exactly identical
        /// A bitset is indexed by nonnegative integers so to store negative
        /// offsets we preallocate the negative range (-largest_terminal..-1).
        used_base: OffsetSet,
        /// The lowest base that is unoccupied (lowest `i` such that
        /// `t_action[i].isEmpty()`, or length of `t_action` if no such `i`
        /// exists). This is always nonnegative.
        low_zero: Offset,
        /// The maximum base (synced to the maximum in `used_base`)
        max_base: Offset,
        /// Allocator for storing generated tables
        allocator: std.mem.Allocator,

        const Offset = isize;

        const OffsetSet = struct {
            bitset: GrowingBitset,
            /// Bounded by # of terminals.
            preallocate_n: sym.Terminals.Id,

            fn init(allocator: std.mem.Allocator, preallocate_n: sym.Terminals.Id) std.mem.Allocator.Error!@This() {
                const bitset = try GrowingBitset.initZeroes(allocator, preallocate_n);
                errdefer bitset.deinit(allocator);
                return .{ .bitset = bitset, .preallocate_n = preallocate_n };
            }

            fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                self.bitset.deinit(allocator);
                self.* = undefined;
            }

            fn toIndex(self: @This(), offset: Offset) usize {
                // @as(Offset, @intCast()) needed on 32-bit platform
                return @intCast(offset + @as(Offset, @intCast(self.preallocate_n)));
            }

            fn has(self: @This(), offset: Offset) bool {
                return self.bitset.isSet(self.toIndex(offset));
            }

            fn add(self: *@This(), offset: Offset) void {
                self.bitset.set(self.toIndex(offset));
            }

            fn ensurePositiveCapacity(self: *@This(), allocator: std.mem.Allocator, n: Offset) std.mem.Allocator.Error!void {
                std.debug.assert(n >= 0);
                return self.bitset.ensureCapacity(allocator, self.toIndex(n));
            }
        };

        pub fn init(symbol_spec: *const sym.SymbolSpec, backend: *Backend, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
            const num_states = backend.numStates();
            const t_base = try allocator.alloc(Offset, num_states);
            errdefer allocator.free(t_base);
            const t_default = try allocator.alloc(CompactAction, num_states);
            errdefer allocator.free(t_default);
            const used_base = try OffsetSet.init(allocator, symbol_spec.terminals.count - 1);
            errdefer used_base.deinit(allocator);
            return .{
                .symbol_spec = symbol_spec,
                .backend = backend,
                .num_states = num_states,
                .t_action = .empty,
                .t_base = t_base,
                .t_default = t_default,
                .used_base = used_base,
                .low_zero = 0,
                .max_base = std.math.minInt(Offset),
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *@This()) void {
            self.t_action.deinit(self.allocator);
            self.allocator.free(self.t_base);
            self.used_base.deinit(self.allocator);
            self.allocator.free(self.t_default);
        }

        /// An action in generated compact representation.
        pub const CompactAction = union(enum) {
            /// State number
            shift: Backend.StateId,
            /// Rule ID
            reduce: cfg.CfgProductions.Id,
            accept,
            reject,

            fn emit(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
                switch (self) {
                    .accept => {
                        @branchHint(.unlikely);
                        try writer.writeAll(".accept");
                    },
                    .reduce => |prod_id| try writer.print(".{{.reduce={}}}", .{prod_id}),
                    .shift => |new_state| try writer.print(".{{.shift={}}}", .{new_state}),
                    .reject => try writer.writeAll(".reject"),
                }
            }

            fn hash(self: @This()) u64 {
                return switch (self) {
                    .shift => |x| std.hash.int(x ^ 0x20261121),
                    .reduce => |x| std.hash.int(x),
                    .accept => 0x20261121,
                    .reject => 0x11212026,
                };
            }
        };

        /// An entry in the compact `action` array
        pub const ActionEntry = struct {
            action: CompactAction,
            /// The expected terminal/lookahead, or `empty_check` if the cell is
            /// unoccupied; `action` is undefined in that case.
            check: sym.Terminals.Id,

            const empty_check = std.math.maxInt(sym.Terminals.Id);
            const empty: @This() = .{
                .action = undefined,
                .check = empty_check,
            };

            fn isEmpty(self: @This()) bool {
                return self.check == empty_check;
            }

            fn eql(self: @This(), other: @This()) bool {
                return self.check == other.check and std.meta.eql(self.action, other.action);
            }
        };

        // base[i] = no_row => No base offset; always use default action.
        const no_row = std.math.minInt(Offset);

        const MaterializedRow = struct {
            default: CompactAction,
            /// Sorted exceptions
            exceptions: []ActionEntry,

            /// It is important that the ordering is total to get a stable
            /// sort key. `check` is guaranteed to be unique in a row.
            fn entryLessThan(_: void, a: ActionEntry, b: ActionEntry) bool {
                std.debug.assert(!a.isEmpty() and !b.isEmpty());
                return a.check < b.check;
            }

            /// `num_columns` must be equal to number of columns for this state.
            fn init(allocator: std.mem.Allocator, default: CompactAction, exc_it: *Backend.ExceptionIterator, num_columns: sym.Terminals.Id) std.mem.Allocator.Error!@This() {
                var exceptions = try allocator.alloc(ActionEntry, num_columns);
                errdefer allocator.free(exceptions);
                var i: sym.Terminals.Id = 0;
                while (exc_it.next()) |entry| {
                    exceptions[i] = entry;
                    i += 1;
                }
                std.debug.assert(i == num_columns);
                // Sort!
                std.mem.sortUnstable(ActionEntry, exceptions, {}, entryLessThan);
                return .{ .default = default, .exceptions = exceptions };
            }

            fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                allocator.free(self.exceptions);
                self.* = undefined;
            }

            /// Compare two rows by a linear scan (since we've sorted).
            /// This eql implementation returns false for actually equal rows in one
            /// case: two identical rows have distinct defaults.
            fn mustEql(self: @This(), other: @This()) bool {
                if (!std.meta.eql(self.default, other.default) or self.exceptions.len != other.exceptions.len)
                    return false;
                if (self.exceptions.ptr == other.exceptions.ptr)
                    return true;
                for (self.exceptions, other.exceptions) |a, b|
                    if (!a.eql(b))
                        return false;
                return true;
            }

            /// Hash implementation matching `mustEql`.
            fn hash(self: @This()) u64 {
                var hasher = std.hash.Wyhash.init(0);
                hasher.update(&std.mem.toBytes(self.default.hash()));
                for (self.exceptions) |entry| {
                    hasher.update(&std.mem.toBytes(std.hash.int(entry.check) ^ entry.action.hash()));
                }
                return hasher.final();
            }
        };

        const SortEntry = PackerSortEntry(Backend.StateId, sym.Terminals.Id);

        pub fn makePack(self: *@This()) (std.mem.Allocator.Error || Backend.QueryError)!void {
            // Collect basic info on each row (first pass)
            var sort_entries = try self.allocator.alloc(SortEntry, self.num_states);
            defer self.allocator.free(sort_entries);
            for (0..self.num_states) |state_usize| {
                const state: Backend.StateId = @intCast(state_usize);
                const entry = &sort_entries[state];
                entry.* = .noException(state);
                var it: Backend.ExceptionIterator = try self.backend.rowExceptions(state);
                while (it.next()) |action_entry| {
                    const t = action_entry.check;
                    entry.min_column = @min(entry.min_column, t);
                    entry.max_column = @max(entry.max_column, t);
                    entry.num_columns += 1;
                }
            }
            // Sort the rows (heuristic, widest row first inserted)
            std.mem.sortUnstable(SortEntry, sort_entries, {}, SortEntry.lessThan);
            // Now pack the rows into arrays.
            // Maintain a hashmap of already-inserted rows, keyed by their entire
            // row data. So that identical rows can share the same base offset.
            // As a constant optimization we can clear the hashmap every time
            // sort entry changes.
            var row_map: std.HashMapUnmanaged(Backend.StateId, void, RowHashContext(MaterializedRow, Backend.StateId), std.hash_map.default_max_load_percentage) = .empty;
            defer row_map.deinit(self.allocator);
            // This is fine since `row_map` starts out as empty anyway:
            var prev_sort_entry = sort_entries[0];
            // Because hash requires a sorted row comparable with another, we
            // need to also cache the materialized rows (default + exception table).
            var materialized_rows = try MaterializedRows(MaterializedRow, Backend.StateId).init(self.allocator, self.num_states);
            defer materialized_rows.deinit();
            const hash_context: RowHashContext(MaterializedRow, Backend.StateId) = .{
                .materialized_rows = materialized_rows,
            };
            for (sort_entries) |sort_entry| {
                defer prev_sort_entry = sort_entry;
                const state = sort_entry.row;
                // You always fill in the default action!
                self.t_default[state] = try self.backend.rowDefault(state);
                if (sort_entry.isNoException()) {
                    // If row is empty (no exception), assign `no_row`. This is currently
                    // only possible with LR(0) which reduces for the entire row, or when
                    // we have a nonproductive entry nt (i.e. when the grammar does not
                    // accept any string).
                    self.t_base[state] = no_row;
                    continue;
                }
                // Check for identical row to share an offset
                {
                    const default = try self.backend.rowDefault(state);
                    var it = try self.backend.rowExceptions(state);
                    var row = try MaterializedRow.init(
                        self.allocator,
                        default,
                        &it,
                        sort_entry.num_columns,
                    );
                    errdefer row.deinit(self.allocator);
                    try materialized_rows.materializeAssert(state, row);
                }
                if (row_map.getKeyContext(state, hash_context)) |identical_state| {
                    self.t_base[state] = self.t_base[identical_state];
                    std.debug.assert(prev_sort_entry.possiblyIdenticalWith(sort_entry));
                    // We shouldn't need this row materialized any more, since
                    // it's not added to map anyway
                    materialized_rows.dematerializeAssert(state);
                    continue;
                }
                // Clear the hashmap if sort entry changes (at the boundary)
                if (!prev_sort_entry.possiblyIdenticalWith(sort_entry)) {
                    // The materialized rows can also be cleared.
                    var it = row_map.keyIterator();
                    while (it.next()) |key| {
                        materialized_rows.dematerializeAssert(key.*);
                    }
                    row_map.clearRetainingCapacity();
                }
                // Record this row as this row is not already present
                try row_map.putContext(self.allocator, state, {}, hash_context);
                // Find a spot in action table to insert the row (greedy).
                const n = self.t_action.items.len;
                // Base defaults to n, when no candidate below n works.
                var base: Offset = @intCast(n);
                // Anything candidate before that must fail.
                // The @intCast is necessary on 32-bit platforms:
                const min_candidate = self.low_zero - @as(Offset, @intCast(sort_entry.min_column));
                var candidate: Offset = min_candidate;
                // Cannot use range since candidate can be negative.
                candidate_check: while (candidate < @as(Offset, @intCast(n))) : (candidate += 1) {
                    if (self.used_base.has(candidate)) {
                        continue;
                    }
                    var it: Backend.ExceptionIterator = try self.backend.rowExceptions(state);
                    while (it.next()) |action_entry| {
                        // The @intCast is necessary on 32-bit platforms:
                        const i = candidate + @as(Offset, @intCast(action_entry.check));
                        if (0 < i and i < n and !self.t_action.items[@intCast(i)].isEmpty()) {
                            continue :candidate_check;
                        }
                    }
                    // This candidate works!
                    base = candidate;
                    break;
                }
                // Once we've found a spot, or we've decided no existing offset works
                // as base, we can insert the row.
                self.t_base[state] = base;
                self.max_base = @max(self.max_base, base);
                // The @intCast is necessary on 32-bit platforms:
                const size_to_ensure = base + @as(Offset, @intCast(sort_entry.max_column)) + 1;
                std.debug.assert(size_to_ensure > 0);
                const size_to_extend = @as(usize, @intCast(size_to_ensure)) -| n;
                try self.t_action.appendNTimes(self.allocator, .empty, size_to_extend);
                try self.used_base.ensurePositiveCapacity(self.allocator, size_to_ensure);
                self.used_base.add(base);
                // Now fill in the action table.
                {
                    var it: Backend.ExceptionIterator = try self.backend.rowExceptions(state);
                    while (it.next()) |action_entry| {
                        const i = base + @as(Offset, @intCast(action_entry.check));
                        std.debug.assert(i >= 0);
                        std.debug.assert(self.t_action.items[@intCast(i)].isEmpty());
                        self.t_action.items[@intCast(i)] = action_entry;
                    }
                }
                // Update low_zero if some cells become occupied.
                while (@as(usize, @intCast(self.low_zero)) < self.t_action.items.len and !self.t_action.items[@intCast(self.low_zero)].isEmpty()) {
                    self.low_zero += 1;
                }
            }
        }

        pub fn emit(self: *@This(), skeleton: *ParserSkeleton) std.Io.Writer.Error!void {
            // Table calculated; proceed to table emission.
            try skeleton.z.writeLine("const Packed = struct {");
            skeleton.z.indent(); // struct Packed
            // The runtime `Offset` type must be able to hold:
            // - A minimum of minimum base
            // - A maximum of maximum base + maximum terminal
            // - For Offset to win in peer type resolution with Token.TagSize:
            //   a maximum of maximum terminal.
            const extreme_offset = @max(0, self.max_base) + (self.symbol_spec.terminals.count - 1);
            std.debug.assert(extreme_offset >= 0);
            // iN range is [-2**(i-1), 2**(i-1))
            // Note the two "+1":
            const offset_bits = 1 + std.math.log2_int_ceil(usize, @as(usize, @intCast(extreme_offset)) + 1);
            try skeleton.z.printLine("const Offset = i{};", .{offset_bits});

            const action_len = self.t_action.items.len;
            const action_bits = if (action_len == 0) 0 else std.math.log2_int_ceil(usize, action_len);
            try skeleton.z.printLine("const ActionIndex = u{};", .{action_bits});

            try skeleton.z.writeIndent();
            try skeleton.z.out.writeAll("const base = [_]?Offset{");
            for (self.t_base) |offset| {
                if (offset == no_row) {
                    try skeleton.z.out.writeAll("null,");
                } else {
                    // This is the idea, but will not compile since we used ceil, so left
                    // shift can overflow:
                    // std.debug.assert(offset < @shlExact(@as(usize, 1), action_bits));
                    try skeleton.z.out.print("{},", .{offset});
                }
            }
            try skeleton.z.out.writeAll("};\n");

            // To avoid collision with action() method:
            try skeleton.z.writeIndent();
            try skeleton.z.out.writeAll("const action_ = [_]Action{");
            for (self.t_action.items) |entry| {
                if (entry.isEmpty()) {
                    try skeleton.z.out.writeAll("undefined");
                } else {
                    try entry.action.emit(skeleton.z.out);
                }
                try skeleton.z.out.writeByte(',');
            }
            try skeleton.z.out.writeAll("};\n");

            // Optimization: if all defaults are equal, no table needed
            const identical_defaults = blk: {
                const x = self.t_default[0];
                for (self.t_default) |y|
                    if (!std.meta.eql(x, y))
                        break :blk false;
                break :blk true;
            };
            if (!identical_defaults) {
                try skeleton.z.writeIndent();
                try skeleton.z.out.writeAll("const default = [_]Action{");
                for (self.t_default) |action| {
                    try action.emit(skeleton.z.out);
                    try skeleton.z.out.writeByte(',');
                }
                try skeleton.z.out.writeAll("};\n");
            }

            try skeleton.z.writeIndent();
            try skeleton.z.out.writeAll("const check = [_]?Token.TagSize{");
            for (self.t_action.items) |entry| {
                if (entry.isEmpty()) {
                    try skeleton.z.out.writeAll("null,");
                } else {
                    try skeleton.z.out.print("{},", .{entry.check});
                }
            }
            try skeleton.z.out.writeAll("};\n");

            skeleton.z.dedent(); // end struct Packed
            try skeleton.z.writeLine("};");

            // Tables emitted, now comes lookup logic
            // Be very careful with integer overflow.
            try skeleton.implementAction();
            try skeleton.z.writeLines(
                \\if (Packed.base[state]) |B| {
                \\    const I_signed = B + lookahead;
                \\    if (I_signed >= 0 and I_signed < Packed.check.len) {
                \\        const I: Packed.ActionIndex = @intCast(I_signed);
                \\        if (Packed.check[I]) |expected_column| {
                \\            if (expected_column == lookahead) {
                \\                return Packed.action_[I];
                \\            }
                \\        }
                \\    }
                \\}
            );
            if (identical_defaults) {
                try skeleton.z.writeIndent();
                try skeleton.z.out.writeAll("return ");
                try self.t_default[0].emit(skeleton.z.out);
                try skeleton.z.out.writeAll(";\n");
            } else {
                try skeleton.z.writeLine("return Packed.default[state];");
            }
            try skeleton.endMethod();
        }
    };
}
