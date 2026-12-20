//! Zig's std.DynamicBitSetUnmanaged has a few issues that we've decided to
//! create our own (but reusing the std's logic). This bitset is also static
//! in length, which allows certain optimizations.
//!
//! This is probably not worth it, unless you are dealing with a LOT of bitsets.
//! You may want this if you want to use `[]std.DynamicBitSetUnmanaged`.

const std = @import("std");

/// A bitset of fixed length. Padding bits are 0, like the std bitset. The
/// struct does not track the size of the bitset or the allocator, for the
/// purpose of optimization.
pub const Bitset = struct {
    masks: [*]MaskInt,

    pub const MaskInt = std.DynamicBitSetUnmanaged.MaskInt;
    pub const mask_bits = @typeInfo(MaskInt).int.bits;

    /// Masks needed to store `n` bits
    pub fn masksNeeded(n: usize) usize {
        return std.math.divCeil(usize, n, mask_bits) catch unreachable;
    }

    /// Missing from the std bitset.
    pub fn init(length: usize, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        const slice = try allocator.alloc(MaskInt, masksNeeded(length));
        return .{ .masks = slice.ptr };
    }

    pub fn initEmpty(length: usize, allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        const self = try init(length, allocator);
        self.clear();
        return self;
    }

    /// Borrowed masks from `std_bitset`.
    pub fn fromStd(std_bitset: std.DynamicBitSetUnmanaged) @This() {
        return .{ .masks = std_bitset.masks };
    }

    /// Only call if you own `masks`, and that memory region is allocated on
    /// itself (so not a segment in a larger allocation).
    pub fn deinit(self: @This(), length: usize, allocator: std.mem.Allocator) void {
        allocator.free(self.getSlice(length));
    }

    /// Missing from the std bitset. Safe to call when `self` is uninitialized.
    pub fn assign(self: @This(), other: Bitset, length: usize) void {
        const k = masksNeeded(length);
        @memcpy(self.masks[0..k], other.masks[0..k]);
    }

    pub fn getSlice(self: @This(), length: usize) []MaskInt {
        return self.masks[0..masksNeeded(length)];
    }

    pub fn toStd(self: @This(), length: usize) std.DynamicBitSetUnmanaged {
        return .{ .bit_length = length, .masks = self.masks };
    }

    pub fn isSet(self: @This(), i: usize, length: usize) bool {
        return self.toStd(length).isSet(i);
    }

    pub fn set(self: @This(), i: usize, length: usize) void {
        var x = self.toStd(length);
        x.set(i);
    }

    pub fn unset(self: @This(), i: usize, length: usize) void {
        var x = self.toStd(length);
        x.unset(i);
    }

    /// Safe to call when `self` is uninitialized.
    pub fn clear(self: @This(), length: usize) void {
        @memset(self.getSlice(length), 0);
    }

    pub fn count(self: @This(), length: usize) usize {
        return self.toStd(length).count();
    }

    /// std's iterator declares self: *const @This(), so it may require a stable
    /// address of the instance bitset theoretically, thus we make a wrapper. In
    /// fact it doesn't in 0.16 source but it may change, so keeping the wrapper
    /// here unless Zig makes it self: @This().
    pub fn Iterator(comptime options: std.bit_set.IteratorOptions) type {
        return struct {
            bitset_instance: std.DynamicBitSetUnmanaged,
            it: std.DynamicBitSetUnmanaged.Iterator(options),

            pub fn make(std_bitset: std.DynamicBitSetUnmanaged) @This() {
                return .{ .bitset_instance = std_bitset, .it = undefined };
            }

            /// You must call this first. Starts/restarts iteration. `self`
            /// must have stable address.
            pub fn start(self: *@This()) void {
                self.it = self.bitset_instance.iterator(options);
            }

            pub fn next(self: *@This()) ?usize {
                return self.it.next();
            }
        };
    }

    pub fn iterator(self: @This(), length: usize, comptime options: std.bit_set.IteratorOptions) Iterator(options) {
        return .make(self.toStd(length));
    }

    /// Missing from the std bitset.
    pub fn isEmpty(self: @This(), length: usize) bool {
        return std.mem.allEqual(MaskInt, self.getSlice(length), 0);
    }

    pub fn findFirstSet(self: @This(), length: usize) ?usize {
        return self.toStd(length).findFirstSet();
    }

    /// Missing from the std bitset.
    pub fn hash(self: @This(), length: usize) u64 {
        // We can do this since padding bits are deterministically 0.
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(self.getSlice(length)));
    }

    pub fn setUnion(self: @This(), other: @This(), length: usize) void {
        var x = self.toStd(length);
        x.setUnion(other.toStd(length));
    }

    pub fn eql(self: @This(), other: @This(), length: usize) bool {
        return std.mem.eql(usize, self.getSlice(length), other.getSlice(length));
    }

    pub fn debugDump(self: @This(), length: usize) void {
        std.debug.print("Bitset(", .{});
        var it = self.iterator(length, .{});
        var first = true;
        it.start();
        while (it.next()) |i| {
            if (!first) std.debug.print(", ", .{});
            std.debug.print("{}", .{i});
            first = false;
        }
        std.debug.print(")", .{});
    }
};

/// Static slice of bitsets of the same length, packed together.
pub const BitsetArray = struct {
    /// Bits per bitset
    bit_length: usize,
    /// All masks, owned by this object
    all_masks: []Bitset.MaskInt,
    /// Number of bitsets in array
    len: usize,

    pub fn init(allocator: std.mem.Allocator, n: usize, bit_length: usize) std.mem.Allocator.Error!@This() {
        return .{ .bit_length = bit_length, .all_masks = try allocator.alloc(Bitset.MaskInt, n * Bitset.masksNeeded(bit_length)), .len = n };
    }

    /// Only call if all masks are owned and a single allocation.
    pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.all_masks);
    }

    pub fn initEmpty(allocator: std.mem.Allocator, n: usize, bit_length: usize) std.mem.Allocator.Error!@This() {
        const self = try init(allocator, n, bit_length);
        @memset(self.all_masks, 0);
        return self;
    }

    pub fn clone(self: @This(), allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        const masks = try allocator.dupe(Bitset.MaskInt, self.all_masks);
        errdefer allocator.free(masks);
        return .{ .bit_length = self.bit_length, .all_masks = masks, .len = self.len };
    }

    /// Array of length 1. Borrows `bitset`.
    pub fn ofOne(bitset: Bitset, bit_length: usize) @This() {
        return .{ .bit_length = bit_length, .all_masks = bitset.getSlice(bit_length), .len = 1 };
    }

    pub fn at(self: @This(), i: usize) Bitset {
        return .{ .masks = self.all_masks.ptr + (i * Bitset.masksNeeded(self.bit_length)) };
    }

    pub fn eql(self: @This(), other: @This()) bool {
        std.debug.assert(self.bit_length == other.bit_length and self.len == other.len); // Must have equal shape
        // We can do this since padding bits are deterministically 0.
        return std.mem.eql(Bitset.MaskInt, self.all_masks, other.all_masks);
    }

    pub fn hash(self: @This()) u64 {
        // We can do this since padding bits are deterministically 0.
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(self.all_masks));
    }

    /// If every single bitset in `self` is empty.
    pub fn allEmpty(self: @This()) bool {
        return std.mem.allEqual(Bitset.MaskInt, self.all_masks, 0);
    }

    pub fn debugDump(self: @This()) void {
        std.debug.print("BitsetArray[", .{});
        for (0..self.len) |i| {
            self.at(i).debugDump(self.bit_length);
            if (i < self.len - 1)
                std.debug.print(", ", .{});
        }
        std.debug.print("]", .{});
    }
};

/// An array list of bitsets. Amortized constant time append.
pub const BitsetArrayList = struct {
    /// Bits per bitset
    bit_length: usize,
    /// All masks, owned by this object
    all_masks: std.ArrayList(Bitset.MaskInt),
    /// Number of bitsets in list.
    len: usize,

    pub fn empty(bit_length: usize) @This() {
        return .{ .bit_length = bit_length, .all_masks = .empty, .len = 0 };
    }

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.all_masks.deinit(allocator);
        self.* = undefined;
    }

    /// Same invalidation rule as standard `std.ArrayList`.
    pub fn items(self: @This()) BitsetArray {
        return .{ .bit_length = self.bit_length, .all_masks = self.all_masks.items, .len = self.len };
    }

    fn appendMasks(self: *@This(), allocator: std.mem.Allocator, masks: []const Bitset.MaskInt) std.mem.Allocator.Error!void {
        return self.all_masks.appendSlice(allocator, masks);
    }

    pub fn append(self: *@This(), allocator: std.mem.Allocator, bitset: Bitset) std.mem.Allocator.Error!void {
        defer self.len += 1;
        return self.appendMasks(allocator, bitset.getSlice(self.bit_length));
    }

    pub fn appendSlice(self: *@This(), allocator: std.mem.Allocator, bitsets: BitsetArray) std.mem.Allocator.Error!void {
        std.debug.assert(bitsets.bit_length == self.bit_length);
        defer self.len += bitsets.len;
        return self.appendMasks(allocator, bitsets.all_masks);
    }

    pub fn at(self: @This(), i: usize) Bitset {
        return self.items().at(i);
    }

    /// Same invalidation rule as `items`.
    pub fn slice(self: @This(), lo: usize, hi: usize) BitsetArray {
        std.debug.assert(lo <= hi);
        const k = Bitset.masksNeeded(self.bit_length);
        const sub_masks = self.all_masks.items[lo * k .. hi * k];
        return .{ .bit_length = self.bit_length, .all_masks = sub_masks, .len = hi - lo };
    }

    /// Invoke the standard resizing mechanism if needed, so that the new space
    /// can fit an *additional* `n` bitsets. Amortized O(1).
    pub fn reserveSpeculatively(self: *@This(), allocator: std.mem.Allocator, n: usize) std.mem.Allocator.Error!void {
        const masks_needed = Bitset.masksNeeded(self.bit_length) * n;
        try self.all_masks.ensureTotalCapacity(allocator, self.all_masks.items.len + masks_needed);
    }
};
