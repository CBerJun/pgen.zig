//! The driver of the generated parser in the web demo, backend to the
//! play-inputs demo at runtime.

const std = @import("std");
/// It must import the generated parser this way (see pgen-demo.js)
const psr = @import("./parser.zig");
const gpa = std.heap.wasm_allocator;

const tokenTagFacts = @typeInfo(psr.Token.Tag).@"enum";

const String = struct {
    s: []const u8,
};
export fn stringLen(handle: *String) u32 {
    return handle.s.len;
}
export fn stringOffset(handle: *String) [*]const u8 {
    return handle.s.ptr;
}
export fn stringFree(handle: *String) void {
    gpa.destroy(handle);
}

/// Total number of token tags n; the tokens are labelled from 0 to n-1
export fn numTokenTags() u32 {
    return @intCast(tokenTagFacts.field_names.len);
}

/// Get display name of the token tag with that ID; must be freed
export fn tokenTagName(id: u32) *String {
    const handle = gpa.create(String) catch return @ptrCast(@alignCast(invalidPtr()));
    // TODO: Currently just use the enum tag name as display name.
    handle.* = .{ .s = @tagName(@as(psr.Token.Tag, @fromBackingInt(@intCast(id)))) };
    return handle;
}

export fn invalidPtr() *anyopaque {
    return @constCast(&gpa);
}
