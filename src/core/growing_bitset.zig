/// A growing bitset, or a dynamic array of bits. Each allocation doubles to
/// achieve amortized linear time/space.
const std = @import("std");

/// Minimum allocation unit in a bitset
const Chunk = usize;
const chunk_bits = @typeInfo(Chunk).int.bits;
comptime {
    std.debug.assert(@typeInfo(Chunk).int.signedness == .unsigned);
}

pub const GrowingBitset = struct {
    /// n-th bit is at (n % chunk_bits)-th (0-indexed) lowest bit in
    /// (n / chunk_bits)-th chunk. Padding bits are 0.
    chunks: []Chunk,

    /// Chunks needed to store `n` bits
    fn chunksNeeded(n: usize) usize {
        std.debug.assert(n > 0);
        return (n - 1) / chunk_bits + 1;
    }

    pub fn initEmpty(allocator: std.mem.Allocator, n: usize) std.mem.Allocator.Error!@This() {
        if (n == 0) {
            return .{ .chunks = &.{} };
        }
        const chunks = try allocator.alloc(Chunk, chunksNeeded(n));
        errdefer allocator.free(chunks);
        @memset(chunks, 0);
        return .{ .chunks = chunks };
    }

    /// Append 0-bits to ensure total capacity of `n`.
    pub fn ensureCapacity(self: *@This(), allocator: std.mem.Allocator, n: usize) std.mem.Allocator.Error!void {
        const original = self.chunks.len;
        if (chunksNeeded(n) <= original) // Already satisfied
            return;
        const new_chunks = try allocator.realloc(self.chunks, original << 1);
        self.chunks = new_chunks;
        @memset(new_chunks[original..], 0);
    }

    pub fn isSet(self: @This(), i: usize) bool {
        std.debug.assert(i < chunk_bits * self.chunks.len); // overflow check
        return (self.chunks[i / chunk_bits] & (@as(Chunk, 1) << (i % chunk_bits))) > 0;
    }
};
