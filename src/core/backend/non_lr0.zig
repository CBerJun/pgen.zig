//! Non-LR(0) common ACTION table stuffs. LR(0) with no conflict resolution has
//! the special property that if a row reduces it must reduce for the entire row;
//! others don't have it. Note that LR(0) *with conflict resolution* also uses
//! stuff here.
const std = @import("std");

const common = @import("./common.zig");
const ParserSkeleton = @import("./skeleton.zig").ParserSkeleton;
const packer_common = @import("./packer.zig");
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");
const lr0_core = @import("../lr0.zig");
const conflict_resolver = @import("../conflict_resolver.zig");

pub const ShiftCell = struct {
    terminal: u32,
    state: u32,
};

/// A group of reduce actions. This is a compact representation if the same
/// item has many lookahead tokens that it accepts. This also allows us to
/// generate more efficient code in the switch prongs.
pub const GroupedReduces = struct {
    /// Production ID used to reduce.
    production: u32,
    /// The lookahead must be one of these.
    lookaheads: []u32,

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        allocator.free(self.lookaheads);
        self.* = undefined;
    }
};

/// A (validated) row in an ACTION table. The action handlers are designed to
/// resolve conflicts with bitsets/arrays rather than hashmaps. Shifting an EOI
/// is considered to mean accept.
pub const ActionRow = struct {
    shifts: std.ArrayList(ShiftCell),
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
    pub fn searchForReduce(self: @This(), lookahead: u32) ?u32 {
        for (self.reduces.items) |reduce_group| {
            if (std.mem.findScalar(u32, reduce_group.lookaheads, lookahead)) |_| {
                return reduce_group.production;
            }
        }
        return null;
    }

    /// Inefficient linear scan.
    pub fn searchForShift(self: @This(), lookahead: u32) ?u32 {
        for (self.shifts.items) |entry| {
            if (entry.terminal == lookahead) {
                return entry.state;
            }
        }
        return null;
    }

    /// Inefficient linear scan.
    pub fn searchForAction(self: @This(), lookahead: u32) ?common.Action {
        if (self.searchForShift(lookahead)) |new_state| {
            return .{ .shift = new_state };
        }
        if (self.searchForReduce(lookahead)) |production| {
            return .{ .reduce = production };
        }
        return null;
    }
};

/// Convert action table (`std.ArrayList(ActionRow)`) into `Parser.action`
/// method in generated parser, using nested `switch` (naive).
pub fn actionTableToActionMethodSwitch(symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, action_table: std.ArrayList(ActionRow), skeleton: *ParserSkeleton) std.Io.Writer.Error!void {
    const num_states: u32 = @intCast(action_table.items.len);
    const state_bits = skeleton.stateBits(num_states);
    const tag_bits = skeleton.tagBackingIntBits(symbol_spec);
    try skeleton.implementAction();
    try skeleton.z.writeLine("return switch (state) {");
    skeleton.z.indent(); // outer switch
    for (action_table.items, 0..) |action_row, state| {
        try skeleton.z.writeIndent();
        try skeleton.z.out.print("{} => switch (lookahead) {{", .{state});
        var terminals_written: u32 = @intCast(action_row.shifts.items.len);
        for (action_row.shifts.items) |shift_entry| {
            try skeleton.z.out.print("{} => ", .{shift_entry.terminal});
            if (shift_entry.terminal == symbol_spec.terminals.eoi) { // Accept
                @branchHint(.unlikely);
                try skeleton.z.out.writeAll(".accept");
            } else {
                try skeleton.writeShiftAction(shift_entry.state);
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
            try skeleton.writeReduceAction(productions, reduce_group.production);
            try skeleton.z.out.writeAll(", ");
            terminals_written += @intCast(reduce_group.lookaheads.len);
        }
        // Zig disallows extraneous else prong
        if (terminals_written < (@as(u32, 1) << @intCast(tag_bits))) {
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
pub fn actionTableToActionMethodPacked(symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions, action_table: std.ArrayList(ActionRow), skeleton: *ParserSkeleton, scrap_allocator: std.mem.Allocator) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    var backend = try ActionTablePackerBackend.init(scrap_allocator, action_table.items, &symbol_spec.terminals);
    defer backend.deinit();
    var packer = try packer_common.Packer(ActionTablePackerBackend).init(symbol_spec, productions, &backend, scrap_allocator);
    defer packer.deinit();
    try packer.makePack();
    try packer.emit(skeleton);
}

/// `Packer` backend for `[]ActionRow` representation of ACTION table.
const ActionTablePackerBackend = struct {
    /// BORROWED slice
    action_rows: []ActionRow,
    terminals_spec: *const sym.Terminals,
    /// Allocator for scrap data structures
    allocator: std.mem.Allocator,
    /// For some rows a certain reduce group is a better default than a reject
    /// (if the number of lookaheads in that group is larger than the number of
    /// lookaheads leading to rejection).
    row_default_reduce: [*]u32,
    row_default_state: [*]DefaultState,
    /// Indices that are rejects for each row whose default is not reject.
    /// The entry is undefined iff `row_default_state[*]` is not `.use_reduce`.
    row_rejects: [*][]u32,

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
        action_row: *const ActionRow,
        /// EOI token ID from owner
        eoi: u32,
        /// The reduce rule to exclude, because it's the default
        exclude_reduce: ?u32,
        /// The rejects to return (borrowed), empty if default is reject
        rejects: []u32,
        /// In `shifts`, `reduces` or `row_rejects[*]`?
        stage: enum { shift, reduce, reject } = .shift,
        /// The next index to return
        i: u32 = 0,
        /// Next secondary index to return (for reduce only)
        j: u32 = 0,

        pub fn next(self: *@This()) ?packer_common.Packer(ActionTablePackerBackend).ActionEntry {
            if (self.stage == .shift) {
                if (self.i == self.action_row.shifts.items.len) {
                    self.stage = .reduce;
                    self.i = 0;
                } else {
                    defer self.i += 1;
                    const shift = self.action_row.shifts.items[self.i];
                    return .{
                        .action = if (shift.terminal == self.eoi) .accept else .{ .shift = shift.state },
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

    pub fn init(allocator: std.mem.Allocator, action_rows: []ActionRow, terminals_spec: *const sym.Terminals) std.mem.Allocator.Error!@This() {
        const n = action_rows.len;
        const row_default_reduce = try allocator.alloc(u32, n);
        errdefer allocator.free(row_default_reduce);
        const row_default_state = try allocator.alloc(DefaultState, n);
        errdefer allocator.free(row_default_state);
        @memset(row_default_state, .tbd);
        const row_rejects = try allocator.alloc([]u32, n);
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

    pub fn numStates(self: @This()) u32 {
        return @intCast(self.action_rows.len);
    }

    /// Settle a row if not yet settled: determine its best default.
    fn settleRow(self: *@This(), state: u32) std.mem.Allocator.Error!void {
        if (self.row_default_state[state] != .tbd)
            return;
        const row = self.action_rows[state];
        var max_reduce_len: u32 = 0;
        var optimal_reduce: u32 = undefined; // undefined is fine since `total_rejects >= 0` is always true
        var total_non_rejects: u32 = @intCast(row.shifts.items.len);
        for (row.reduces.items) |reduce_group| {
            const new_len: u32 = @intCast(reduce_group.lookaheads.len);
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
            var rejects: std.ArrayList(u32) = .empty;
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

    pub fn rowDefault(self: *@This(), state: u32) QueryError!packer_common.Packer(ActionTablePackerBackend).CompactAction {
        try self.settleRow(state);
        return switch (self.row_default_state[state]) {
            .tbd => unreachable,
            .use_reject => .reject,
            .use_reduce => .{ .reduce = self.row_default_reduce[state] },
        };
    }

    pub fn rowExceptions(self: *@This(), state: u32) QueryError!ExceptionIterator {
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

/// Common logic for backends to resolve/report conflicts. This does not
/// implement a backend: it is intended to be used by other backends as a wrapper
/// for the `ConflictResolver` interface. `ConflictResolver` may be void.
pub fn ConflictHandler(comptime ConflictResolver: type) type {
    return struct {
        /// Used to allocate the report
        allocator: std.mem.Allocator,
        conflict_resolver: ConflictResolver,
        // Internal:
        productions: *const cfg.CfgProductions = undefined,
        /// A `states` of `null` means `beginTableGen` has not been called.
        states: ?*const std.ArrayList([]lr0_core.Item) = null,
        /// If there is a conflict, it will be logged to here.
        conflict_report: ?common.ReportedConflict(lr0_core.Item) = null,
        /// How many times `beginState` has been called
        state_counter: u32 = 0,

        pub fn deinit(self: *@This()) void {
            if (self.conflict_report) |*cr|
                cr.free(self.allocator);
            self.* = undefined;
        }

        pub fn beginTableGen(self: *@This(), productions: *const cfg.CfgProductions, states: *const std.ArrayList([]lr0_core.Item)) void {
            self.productions = productions;
            self.states = states;
        }

        pub fn beginState(self: *@This()) void {
            self.state_counter += 1;
        }

        /// `LrConflict` means conflict resolver can't resolve it.
        pub const ResolutionError = error{LrConflict} || std.mem.Allocator.Error || (if (ConflictResolver == void) error{} else ConflictResolver.Error);

        /// Attempt to handle a *pending* reduce-reduce conflict *at current state*.
        pub fn onReduceReduce(self: *@This(), reduce0: u32, reduce1: u32, lookahead: ?u32) ResolutionError!u1 {
            if (ConflictResolver != void) {
                if (try self.conflict_resolver.resolveReduceReduce(.{ self.productions.lhs[reduce0], self.productions.lhs[reduce1] })) |which| {
                    return which;
                }
            }
            // Unresolved conflict
            try self.report(.{ .reduce = reduce0 }, .{ .reduce = reduce1 }, lookahead);
            return error.LrConflict;
        }

        pub fn onShiftReduce(self: *@This(), terminal: u32, new_state: u32, reduce: u32) ResolutionError!conflict_resolver.ShiftReduceDecision {
            if (ConflictResolver != void) {
                if (try self.conflict_resolver.resolveShiftReduce(terminal, self.productions.lhs[reduce])) |decision| {
                    return decision;
                }
            }
            // Unresolved conflict
            try self.report(.{ .shift = new_state }, .{ .reduce = reduce }, terminal);
            return error.LrConflict;
        }

        /// Report and store an *unresolved* conflict *at current state*.
        pub fn report(self: *@This(), action1: common.Action, action2: common.Action, lookahead: ?u32) std.mem.Allocator.Error!void {
            std.debug.assert(self.conflict_report == null);
            const copied_core_set = try self.allocator.dupe(lr0_core.Item, self.states.?.items[self.state_counter - 1]);
            errdefer self.allocator.free(copied_core_set);
            self.conflict_report = common.ReportedConflict(lr0_core.Item){
                .action1 = action1,
                .action2 = action2,
                .core_set = copied_core_set,
                .lookahead = lookahead,
            };
        }

        /// Transfer `conflict_report` to caller if possible; use `self.allocator`
        /// to deinit it.
        pub fn getOwnedReport(self: *@This()) ?common.ReportedConflict(lr0_core.Item) {
            defer self.conflict_report = null;
            return self.conflict_report;
        }
    };
}
