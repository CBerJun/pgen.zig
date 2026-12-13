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

    fn getSlice(self: @This(), length: usize) []MaskInt {
        return self.masks[0..masksNeeded(length)];
    }

    fn toStd(self: @This(), length: usize) std.DynamicBitSetUnmanaged {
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
};

/// Static array of bitsets of the same length, packed together. Owned masks.
pub const BitsetArray = struct {
    /// Bits per bitset
    bit_length: usize,
    /// All masks, owned by this object
    all_masks: []Bitset.MaskInt,

    pub fn init(allocator: std.mem.Allocator, n: usize, bit_length: usize) std.mem.Allocator.Error!@This() {
        return .{ .bit_length = bit_length, .all_masks = try allocator.alloc(Bitset.MaskInt, n * Bitset.masksNeeded(bit_length)) };
    }

    pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.all_masks);
    }

    pub fn initEmpty(allocator: std.mem.Allocator, n: usize, bit_length: usize) std.mem.Allocator.Error!@This() {
        const self = try init(allocator, n, bit_length);
        @memset(self.all_masks, 0);
        return self;
    }

    pub fn at(self: @This(), i: usize) Bitset {
        return .{ .masks = self.all_masks.ptr + (i * Bitset.masksNeeded(self.bit_length)) };
    }
};
