//! Non-LR(0) common ACTION table stuffs. LR(0) has the special property that
//! if a row reduces it must reduce for the entire row; others don't have it.
const std = @import("std");

const common = @import("./common.zig");
const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const packer_common = @import("./packer.zig");
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");

/// A group of reduce actions. This is a compact representation if the same
/// item has many lookahead tokens that it accepts. This also allows us to
/// generate more efficient code in the switch prongs.
pub const GroupedReduces = struct {
    /// Production ID used to reduce.
    production: cfg.CfgProductions.Id,
    /// The lookahead must be one of these.
    lookaheads: []sym.Terminals.Id,

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        allocator.free(self.lookaheads);
        self.* = undefined;
    }
};

/// A (validated) row in an ACTION table. The action handlers are designed to
/// resolve conflicts with bitsets/arrays rather than hashmaps. Shifting an EOI
/// is considered to mean accept.
pub fn ActionRow(comptime StateId: type) type {
    return struct {
        shifts: std.ArrayList(common.ShiftCell(StateId)),
        reduces: std.ArrayList(GroupedReduces),

        pub const empty: @This() = .{
            .shifts = .empty,
            .reduces = .empty,
        };

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            self.shifts.deinit(allocator);
            for (self.reduces.items) |*reduce_group| {
                reduce_group.deinit(allocator);
            }
            self.reduces.deinit(allocator);
            self.* = undefined;
        }

        /// Inefficient linear scan.
        pub fn searchForReduce(self: @This(), lookahead: sym.Terminals.Id) ?cfg.CfgProductions.Id {
            for (self.reduces.items) |reduce_group| {
                if (std.mem.findScalar(sym.Terminals.Id, reduce_group.lookaheads, lookahead)) |_| {
                    return reduce_group.production;
                }
            }
            return null;
        }
    };
}

/// Convert action table (`std.ArrayList(ActionRow)`) into `Parser.action`
/// method in generated parser, using nested `switch` (naive).
pub fn actionTableToActionMethodSwitch(comptime StateId: type, symbol_spec: *const sym.SymbolSpec, action_table: []ActionRow(StateId), skeleton: *ParserSkeleton) std.Io.Writer.Error!void {
    const num_states = action_table.len;
    const state_bits = skeleton.stateBits(num_states);
    const tag_bits = skeleton.tagBackingIntBits(symbol_spec);
    try skeleton.implementAction();
    try skeleton.z.writeLine("return switch (state) {");
    skeleton.z.indent(); // outer switch
    for (action_table, 0..) |action_row, state| {
        try skeleton.z.writeIndent();
        try skeleton.z.out.print("{} => switch (lookahead) {{", .{state});
        var terminals_written = action_row.shifts.items.len;
        for (action_row.shifts.items) |shift_entry| {
            try skeleton.z.out.print("{} => ", .{shift_entry.terminal});
            if (shift_entry.terminal == symbol_spec.terminals.eoi) { // Accept
                @branchHint(.unlikely);
                try skeleton.z.out.writeAll(".accept");
            } else {
                try skeleton.writeShiftAction(shift_entry.new_state);
            }
            try skeleton.z.out.writeAll(", ");
        }
        for (action_row.reduces.items) |reduce_group| {
            // Lookahead set may become empty due to conflict resolution
            // Cannot write empty list as switch case.
            if (reduce_group.lookaheads.len == 0) {
                continue;
            }
            // The benefit of grouping reduce actions :)
            for (reduce_group.lookaheads) |terminal| {
                try skeleton.z.out.print("{},", .{terminal});
            }
            try skeleton.z.out.writeAll(" => ");
            try skeleton.writeReduceAction(reduce_group.production);
            try skeleton.z.out.writeAll(", ");
            terminals_written += reduce_group.lookaheads.len;
        }
        // Zig disallows extraneous else prong
        if (terminals_written < (@as(usize, 1) << @intCast(tag_bits))) {
            try skeleton.z.out.writeAll("else => .reject");
        }
        try skeleton.z.out.writeAll("},\n");
    }
    // Zig disallows extraneous else prong
    if (num_states < (@as(usize, 1) << @intCast(state_bits))) {
        try skeleton.z.writeLine("else => unreachable");
    }
    skeleton.z.dedent(); // end outer switch
    try skeleton.z.writeLine("};");
    try skeleton.endMethod();
}

/// Similar to `actionTableToActionMethodSwitch` but generate more efficient
/// parser using constant arrays packed with data.
pub fn actionTableToActionMethodPacked(comptime StateId: type, symbol_spec: *const sym.SymbolSpec, action_table: []ActionRow(StateId), skeleton: *ParserSkeleton, scrap_allocator: std.mem.Allocator) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    var backend = try ActionTablePackerBackend(StateId).init(scrap_allocator, action_table, &symbol_spec.terminals);
    defer backend.deinit();
    var packer = try packer_common.Packer(ActionTablePackerBackend(StateId)).init(symbol_spec, &backend, scrap_allocator);
    defer packer.deinit();
    try packer.makePack();
    try packer.emit(skeleton);
}

/// `Packer` backend for `[]ActionRow` representation of ACTION table.
fn ActionTablePackerBackend(comptime StateId_: type) type {
    return struct {
        /// BORROWED slice
        action_rows: []ActionRow(StateId),
        terminals_spec: *const sym.Terminals,
        /// Allocator for scrap data structures
        allocator: std.mem.Allocator,
        /// For some rows a certain reduce group is a better default than a reject
        /// (if the number of lookaheads in that group is larger than the number of
        /// lookaheads leading to rejection).
        row_default_reduce: [*]cfg.CfgProductions.Id,
        row_default_state: [*]DefaultState,
        /// Indices that are rejects for each row whose default is not reject.
        /// The entry is defined iff `row_default_state[*]` is `.use_reduce`.
        row_rejects: [*][]sym.Terminals.Id,

        pub const StateId = StateId_;

        const DefaultState = enum {
            /// To be determined
            tbd,
            /// Use `.reject` as default
            use_reject,
            /// Use `.{.reduce = row_default_reduce[*]}` as default
            use_reduce,
        };

        pub const ExceptionIterator = struct {
            /// Corresponding row (borrowed)
            action_row: *const ActionRow(StateId),
            /// EOI token ID from owner
            eoi: sym.Terminals.Id,
            /// The reduce rule to exclude, because it's the default
            exclude_reduce: ?cfg.CfgProductions.Id,
            /// The rejects to return (borrowed), empty if default is reject
            rejects: []sym.Terminals.Id,
            /// In `shifts`, `reduces` or `row_rejects[*]`?
            stage: enum { shift, reduce, reject } = .shift,
            /// The next index to return. Value is bounded by number of columns
            /// i.e. number of terminals.
            i: sym.Terminals.Id = 0,
            /// Next secondary index to return (for reduce only). Similarly
            /// bounded by number of terminals.
            j: sym.Terminals.Id = 0,

            pub fn next(self: *@This()) ?packer_common.Packer(ActionTablePackerBackend(StateId)).ActionEntry {
                if (self.stage == .shift) {
                    if (self.i == self.action_row.shifts.items.len) {
                        self.stage = .reduce;
                        self.i = 0;
                    } else {
                        defer self.i += 1;
                        const shift = self.action_row.shifts.items[self.i];
                        return .{
                            .action = if (shift.terminal == self.eoi) .accept else .{ .shift = shift.new_state },
                            .check = shift.terminal,
                        };
                    }
                }
                if (self.stage == .reduce) {
                    while (self.i < self.action_row.reduces.items.len) {
                        const group = self.action_row.reduces.items[self.i];
                        if (self.exclude_reduce) |er| {
                            if (er == group.production) {
                                self.i += 1;
                                continue;
                            }
                        }
                        if (self.j == group.lookaheads.len) {
                            self.j = 0;
                            self.i += 1;
                        } else {
                            defer self.j += 1;
                            return .{
                                .action = .{ .reduce = group.production },
                                .check = group.lookaheads[self.j],
                            };
                        }
                    }
                    self.stage = .reject;
                    self.i = 0;
                }
                if (self.stage == .reject) {
                    if (self.i < self.rejects.len) {
                        defer self.i += 1;
                        return .{ .action = .reject, .check = self.rejects[self.i] };
                    }
                }
                return null;
            }
        };

        pub fn init(allocator: std.mem.Allocator, action_rows: []ActionRow(StateId), terminals_spec: *const sym.Terminals) std.mem.Allocator.Error!@This() {
            const n = action_rows.len;
            const row_default_reduce = try allocator.alloc(cfg.CfgProductions.Id, n);
            errdefer allocator.free(row_default_reduce);
            const row_default_state = try allocator.alloc(DefaultState, n);
            errdefer allocator.free(row_default_state);
            @memset(row_default_state, .tbd);
            const row_rejects = try allocator.alloc([]sym.Terminals.Id, n);
            errdefer allocator.free(row_rejects);
            @memset(row_rejects, &.{});
            return .{
                .action_rows = action_rows,
                .terminals_spec = terminals_spec,
                .row_default_reduce = row_default_reduce.ptr,
                .row_default_state = row_default_state.ptr,
                .row_rejects = row_rejects.ptr,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *@This()) void {
            const n = self.action_rows.len;
            self.allocator.free(self.row_default_reduce[0..n]);
            self.allocator.free(self.row_default_state[0..n]);
            const row_rejects = self.row_rejects[0..n];
            for (row_rejects) |slice| {
                self.allocator.free(slice);
            }
            self.allocator.free(row_rejects);
            self.* = undefined;
        }

        pub fn numStates(self: @This()) StateId {
            return @intCast(self.action_rows.len);
        }

        /// Settle a row if not yet settled: determine its best default.
        fn settleRow(self: *@This(), state: StateId) std.mem.Allocator.Error!void {
            if (self.row_default_state[state] != .tbd)
                return;
            const row = self.action_rows[state];
            var max_reduce_len: sym.Terminals.Id = 0; // bounded by number of columns
            var optimal_reduce: cfg.CfgProductions.Id = undefined; // undefined is fine since `total_rejects >= 0` is always true
            var total_non_rejects: sym.Terminals.Id = @intCast(row.shifts.items.len); // bounded by number of columns
            for (row.reduces.items) |reduce_group| {
                const new_len: sym.Terminals.Id = @intCast(reduce_group.lookaheads.len); // bounded by number of columns
                total_non_rejects += new_len;
                if (new_len > max_reduce_len) {
                    max_reduce_len = new_len;
                    optimal_reduce = reduce_group.production;
                }
            }
            const total_rejects = self.terminals_spec.count - total_non_rejects;
            if (total_rejects >= max_reduce_len) {
                // Reject has more entries, reject wins
                self.row_default_state[state] = .use_reject;
            } else {
                var non_rejects = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.terminals_spec.count);
                defer non_rejects.deinit(self.allocator);
                for (row.shifts.items) |shift|
                    non_rejects.set(shift.terminal);
                for (row.reduces.items) |reduce_group|
                    for (reduce_group.lookaheads) |lookahead|
                        non_rejects.set(lookahead);
                var rejects: std.ArrayList(sym.Terminals.Id) = .empty;
                errdefer rejects.deinit(self.allocator);
                var it = non_rejects.iterator(.{ .kind = .unset });
                while (it.next()) |tid| {
                    try rejects.append(self.allocator, @intCast(tid));
                }
                self.row_default_state[state] = .use_reduce;
                self.row_default_reduce[state] = optimal_reduce;
                self.row_rejects[state] = try rejects.toOwnedSlice(self.allocator);
            }
        }

        pub const QueryError = std.mem.Allocator.Error;

        pub fn rowDefault(self: *@This(), state: StateId) QueryError!packer_common.Packer(ActionTablePackerBackend(StateId)).CompactAction {
            try self.settleRow(state);
            return switch (self.row_default_state[state]) {
                .tbd => unreachable,
                .use_reject => .reject,
                .use_reduce => .{ .reduce = self.row_default_reduce[state] },
            };
        }

        pub fn rowExceptions(self: *@This(), state: StateId) QueryError!ExceptionIterator {
            try self.settleRow(state);
            const default_state = self.row_default_state[state];
            return .{
                .action_row = &self.action_rows[state],
                .eoi = self.terminals_spec.eoi,
                .exclude_reduce = if (default_state == .use_reduce) self.row_default_reduce[state] else null,
                .rejects = if (default_state == .use_reduce) self.row_rejects[state] else &.{},
            };
        }
    };
}

pub fn actionTableToListNonRejectTerminals(comptime StateId: type, skeleton: *ParserSkeleton, actions: []ActionRow(StateId)) std.Io.Writer.Error!void {
    try skeleton.z.writeIndent();
    try skeleton.z.out.writeAll("const lookup = [_][]const Token.TagSize{");
    for (actions) |row| {
        try skeleton.z.out.writeAll("&[_]Token.TagSize{");
        for (row.shifts.items) |shift| {
            try skeleton.z.out.print("{},", .{shift.terminal});
        }
        for (row.reduces.items) |group| {
            for (group.lookaheads) |lookahead| {
                try skeleton.z.out.print("{},", .{lookahead});
            }
        }
        try skeleton.z.out.writeAll("},");
    }
    try skeleton.z.out.writeAll("};\n");
    try skeleton.listNonRejectTerminalsByLookup(false);
}
