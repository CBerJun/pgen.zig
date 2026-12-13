//! Shared implementations for converting GOTO tables to code.
//! Should be useful for either LR(0) or LR(1) family parsers.
const std = @import("std");

const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const packer_common = @import("./packer.zig");
const sym = @import("../sym.zig");
const GrowingBitset = @import("../growing_bitset.zig").GrowingBitset;

/// Handle GOTO using switch statements nested in a switch statement.
pub fn SwitchGotoHandler(comptime StateId: type) type {
    return struct {
        /// GOTO[state][nonterminal]
        goto_table: std.ArrayList(std.ArrayList(Entry)) = .empty,
        num_states: StateId = 0,

        /// A single cell in a GOTO table
        const Entry = struct {
            /// On seeing this nonterminal...
            nonterminal: sym.Nonterminals.Id,
            /// Transition to this new state.
            new_state: StateId,
        };

        pub fn free(self: *@This(), allocator: std.mem.Allocator) void {
            for (self.goto_table.items) |*row| {
                row.deinit(allocator);
            }
            self.goto_table.deinit(allocator);
        }
        pub fn newState(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            self.num_states += 1;
            try self.goto_table.append(allocator, .empty);
        }
        pub fn goto(self: *@This(), allocator: std.mem.Allocator, nt: sym.Nonterminals.Id, state: StateId) std.mem.Allocator.Error!void {
            const row = &self.goto_table.items[self.goto_table.items.len - 1];
            try row.append(allocator, .{ .nonterminal = nt, .new_state = state });
        }
        pub fn writeGotoMethod(self: *@This(), allocator: std.mem.Allocator, skeleton: *ParserSkeleton, symbol_spec: *const sym.SymbolSpec) std.Io.Writer.Error!void {
            _ = allocator;
            try skeleton.implementGotoTable();
            try skeleton.z.writeLine("return switch (state) {");
            skeleton.z.indent(); // outer switch
            var skipped_prong = false;
            for (self.goto_table.items, 0..) |table_row, state| {
                const goto_entries = table_row.items;
                if (goto_entries.len == 0) {
                    skipped_prong = true;
                    continue; // Unreachable state for GOTO table, no need to generate a branch
                }
                try skeleton.z.writeIndent();
                try skeleton.z.out.print("{} => switch (nt) {{", .{state});
                for (goto_entries) |entry| {
                    try skeleton.z.out.print("{} => {}, ", .{ entry.nonterminal, entry.new_state });
                }
                // Zig disallows extraneous else prong
                if (goto_entries.len < (@as(usize, 1) << @intCast(skeleton.ntBits(symbol_spec)))) {
                    try skeleton.z.out.writeAll("else => unreachable");
                }
                try skeleton.z.out.writeAll("},\n");
            }
            // Zig disallows extraneous else prong
            if (skipped_prong or self.goto_table.items.len < (@as(usize, 1) << @intCast(skeleton.stateBits(self.num_states)))) {
                try skeleton.z.writeLine("else => unreachable");
            }
            skeleton.z.dedent(); // end outer switch
            try skeleton.z.writeLine("};");
            try skeleton.endMethod();
        }
    };
}

/// Packed array GOTO table handler, similar to how ACTION tables get
/// compressed. Theoretically, we use GOTO[state][nonterminal], but in packing
/// it's better to index by the nonterminal first and use state as offset,
/// since states are more likely to be "distinct" (not every state will have
/// a nonempty GOTO row, but every nonterminal will be used to transition in
/// some row). The arrays involved are:
/// - packed: compressed array of state (nullable)
/// - base: offset in packed for each nonterminal (non-nullable)
pub fn PackerGotoHandler(comptime StateId: type) type {
    return struct {
        /// GOTO[nonterminal][state] (note the indices order), initialized upon
        /// `begin` call.
        table: []std.ArrayList(Entry) = undefined,
        new_state_count: StateId = 0,

        /// A single cell in GOTO
        const Entry = struct {
            /// On this state, when seeing the row's nonterminal...
            state: StateId,
            /// Transition to this new state.
            new_state: StateId,
        };

        pub fn begin(self: *@This(), allocator: std.mem.Allocator, symbol_spec: *const sym.SymbolSpec) std.mem.Allocator.Error!void {
            const num_nts = symbol_spec.nonterminals.count;
            const table = try allocator.alloc(std.ArrayList(Entry), num_nts);
            errdefer allocator.free(table);
            @memset(table, .empty);
            self.table = table;
        }
        pub fn free(self: *@This(), allocator: std.mem.Allocator) void {
            for (self.table) |*row| {
                row.deinit(allocator);
            }
            allocator.free(self.table);
        }
        pub fn newState(self: *@This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
            _ = allocator;
            self.new_state_count += 1;
        }
        fn currentState(self: @This()) StateId {
            return self.new_state_count - 1;
        }
        pub fn goto(self: *@This(), allocator: std.mem.Allocator, nt: sym.Nonterminals.Id, state: StateId) std.mem.Allocator.Error!void {
            try self.table[nt].append(allocator, .{ .state = self.currentState(), .new_state = state });
        }

        /// This is a bit different from ACTION packer's `MaterializedRow`, since
        /// we don't need to allocate additional memory: but we do need to sort
        /// the entries (so we sort them in place).
        const MaterializedRow = struct {
            /// Borrowed but sorted in place
            entries: []Entry,

            fn entryLessThan(_: void, a: Entry, b: Entry) bool {
                return a.state < b.state;
            }

            pub fn init(entries: []Entry) @This() {
                std.mem.sortUnstable(Entry, entries, {}, entryLessThan);
                return .{ .entries = entries };
            }

            pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                _ = allocator;
                self.* = undefined;
            }

            /// Linear scan, since we already sorted. This `mustEql` is always
            /// accurate (an `eql` implementation is also like this).
            pub fn mustEql(self: @This(), other: @This()) bool {
                if (self.entries.len != other.entries.len)
                    return false;
                if (self.entries.ptr == other.entries.ptr)
                    return true;
                for (self.entries, other.entries) |a, b|
                    if (!std.meta.eql(a, b))
                        return false;
                return true;
            }

            pub fn hash(self: @This()) u64 {
                // We can optimize a bit since `Entry` should occupy a power of 2 bytes
                comptime std.debug.assert(std.meta.hasUniqueRepresentation(Entry));
                return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(self.entries));
            }
        };

        /// Similar logic to `Packer`, but rejecting has undefined behavior, so
        /// more aggressive optimization can be done.
        pub fn writeGotoMethod(self: *@This(), allocator: std.mem.Allocator, skeleton: *ParserSkeleton, symbol_spec: *const sym.SymbolSpec) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
            const num_nts = symbol_spec.nonterminals.count;
            // Create temporary tables
            const Offset = isize;
            var t_base = try allocator.alloc(Offset, num_nts);
            defer allocator.free(t_base);
            var t_no_base = try std.DynamicBitSetUnmanaged.initEmpty(allocator, num_nts);
            defer t_no_base.deinit(allocator);
            // Unlike in `Packer`, we can always share a base since accessing a
            // GOTO entry that has no number in it has undefined behavior.
            var t_packed: std.ArrayList(StateId) = .empty;
            defer t_packed.deinit(allocator);
            // Ideally we'd use an `ArrayList` of `?StateId` but that'd waste
            // many bytes per entry due to padding. We also cannot use the bitset
            // from std since its resize does not guarantee amortized constant time.
            var t_packed_filled: GrowingBitset = .empty;
            defer t_packed_filled.deinit(allocator);
            // Pack the rows into tables
            // First sort rows
            const SortEntry = packer_common.PackerSortEntry(sym.Nonterminals.Id, StateId);
            var sort_entries = try allocator.alloc(SortEntry, num_nts);
            defer allocator.free(sort_entries);
            for (self.table, 0..) |row, i| {
                const nt: sym.Nonterminals.Id = @intCast(i);
                sort_entries[nt] = if (row.items.len == 0) .noException(nt) else blk: {
                    var min: StateId = std.math.maxInt(StateId);
                    var max: StateId = 0;
                    for (row.items) |entry| {
                        min = @min(min, entry.state);
                        max = @max(max, entry.state);
                    }
                    break :blk .{
                        .row = nt,
                        .min_column = min,
                        .max_column = max,
                        .num_columns = @intCast(row.items.len),
                    };
                };
            }
            std.mem.sortUnstable(SortEntry, sort_entries, {}, SortEntry.lessThan);
            // Now pack them in according to that order.
            var low_zero: usize = 0; // Lowest unoccupied index in packed, a nonnegative `Offset`
            var max_nonnegative_base: Offset = 0; // Nonnegative
            var row_map: std.HashMapUnmanaged(sym.Nonterminals.Id, void, packer_common.RowHashContext(MaterializedRow, StateId), std.hash_map.default_max_load_percentage) = .empty;
            defer row_map.deinit(allocator);
            var prev_sort_entry = sort_entries[0];
            var materialized_rows = try packer_common.MaterializedRows(MaterializedRow, StateId).init(allocator, num_nts);
            defer materialized_rows.deinit();
            const hash_context: packer_common.RowHashContext(MaterializedRow, StateId) = .{
                .materialized_rows = materialized_rows,
            };
            for (sort_entries) |sort_entry| {
                defer prev_sort_entry = sort_entry;
                const nt = sort_entry.row;
                if (sort_entry.isNoException()) {
                    // If row is empty (no exception), we assign undefined since no
                    // rejection handling is needed for GOTO.
                    t_no_base.set(nt);
                    // `t_base[nt]` is undefined
                    continue;
                }
                // Check for identical row to share an offset
                try materialized_rows.materializeAssert(nt, .init(self.table[nt].items));
                if (row_map.getKeyContext(nt, hash_context)) |identical_nt| {
                    t_base[nt] = t_base[identical_nt];
                    std.debug.assert(prev_sort_entry.possiblyIdenticalWith(sort_entry));
                    materialized_rows.dematerializeAssert(nt);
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
                try row_map.putContext(allocator, nt, {}, hash_context);
                // Find a spot in packed table to insert the row (greedy).
                const n = t_packed.items.len;
                // Base defaults to n, when no candidate below n works.
                var base: Offset = @intCast(n);
                // Any candidate before this must fail:
                const min_candidate = @as(Offset, @intCast(low_zero)) - @as(Offset, @intCast(sort_entry.min_column));
                var candidate: Offset = min_candidate;
                // Cannot use range since candidate can be negative.
                candidate_check: while (candidate < @as(Offset, @intCast(n))) : (candidate += 1) {
                    for (self.table[nt].items) |entry| {
                        // @intCast for 32-bit platforms:
                        const i = candidate + @as(Offset, @intCast(entry.state));
                        if (0 < i and i < n and t_packed_filled.isSet(@intCast(i))) {
                            continue :candidate_check;
                        }
                    }
                    // This candidate works!
                    base = candidate;
                    break;
                }
                // Once we've found a spot, or we've decided no existing offset works
                // as base, we can insert the row.
                t_base[nt] = base;
                max_nonnegative_base = @max(max_nonnegative_base, base);
                // The @intCast is necessary on 32-bit platforms:
                const size_to_ensure = base + @as(Offset, @intCast(sort_entry.max_column)) + 1;
                std.debug.assert(size_to_ensure > 0);
                const size_to_extend = @as(usize, @intCast(size_to_ensure)) -| n;
                try t_packed.appendNTimes(allocator, undefined, size_to_extend);
                try t_packed_filled.ensureCapacity(allocator, @intCast(size_to_ensure));
                // Now fill in the packed table.
                for (self.table[nt].items) |entry| {
                    const i = base + @as(Offset, @intCast(entry.state));
                    std.debug.assert(i >= 0);
                    std.debug.assert(!t_packed_filled.isSet(@intCast(i)));
                    t_packed.items[@intCast(i)] = entry.new_state;
                    t_packed_filled.set(@intCast(i));
                }
                // Update low_zero if some cells become occupied.
                while (low_zero < t_packed.items.len and t_packed_filled.isSet(low_zero)) {
                    low_zero += 1;
                }
            }
            // Now emit code.
            try skeleton.implementGotoTable();
            // Similar to `Packed`, the runtime `Offset` type must be able to hold:
            // - A minimum of minimum base (>= -(maximum state))
            // - A maximum of maximum nonnegative base + maximum terminal
            // state count - 1 is maximum state.
            const extreme_offset = @as(usize, @intCast(max_nonnegative_base)) + (self.new_state_count - 1);
            const offset_bits = 1 + std.math.log2_int_ceil(usize, extreme_offset + 1);
            try skeleton.z.printLine("const Offset = i{};", .{offset_bits});
            const packed_len = t_packed.items.len;
            const packed_bits = if (packed_len == 0) 0 else std.math.log2_int_ceil(usize, packed_len);
            try skeleton.z.printLine("const PackedIndex = u{};", .{packed_bits});
            try skeleton.z.writeIndent();
            try skeleton.z.out.writeAll("const base = [_]Offset{");
            for (0..num_nts) |i| {
                if (t_no_base.isSet(i)) {
                    try skeleton.z.out.writeAll("undefined,");
                } else {
                    try skeleton.z.out.print("{},", .{t_base[i]});
                }
            }
            try skeleton.z.out.writeAll("};\n");
            try skeleton.z.writeIndent();
            try skeleton.z.out.writeAll("const @\"packed\" = [_]StateSize{");
            for (0..packed_len) |i| {
                if (t_packed_filled.isSet(i)) {
                    try skeleton.z.out.print("{}", .{t_packed.items[i]});
                } else {
                    try skeleton.z.out.writeAll("undefined");
                }
                try skeleton.z.out.writeByte(',');
            }
            try skeleton.z.out.writeAll("};\n");
            try skeleton.z.writeLines(
                // No error checking / rejection makes it so much simpler!
                \\const I: PackedIndex = @intCast(base[nt] + state);
                \\return @"packed"[I];
            );
            try skeleton.endMethod(); // end gotoTable
        }
    };
}
