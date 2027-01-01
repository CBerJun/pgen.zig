//! The driver of the generated parser in the web demo (main.zig at runtime),
//! backend to the play-inputs demo at runtime.

const std = @import("std");
/// It must import the generated parser this way (see pgen-demo.js)
const psr = @import("./parser.zig");
const gpa = std.heap.wasm_allocator;

const tokenTagFacts = @typeInfo(psr.Token.Tag).@"enum";

const String = struct {
    s: []const u8,
    /// Whether buffer `s` is owned by this handle.
    owned: bool,

    const empty: @This() = .{ .s = &.{}, .owned = false };

    fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        if (self.owned) {
            allocator.free(self.s);
        }
        self.* = undefined;
    }
};
export fn stringLen(handle: *String) u32 {
    return handle.s.len;
}
export fn stringOffset(handle: *String) [*]const u8 {
    return handle.s.ptr;
}
export fn stringFree(handle: *String) void {
    handle.deinit(gpa);
    gpa.destroy(handle);
}

/// Total number of token tags n, EXCLUDING the EOI token; the tokens are
/// labelled from 0 to n-1.
export fn numTokenTags() u32 {
    return @intCast(tokenTagFacts.field_names.len - 1);
}

/// Get display name of the token tag with that ID; must not be the EOI token;
/// caller must free returned handle, unless it's `invalidPtr()`.
export fn tokenTagName(id: u32) *String {
    return tokenTagNameInner(id) catch @ptrCast(@alignCast(invalidPtr()));
}
fn tokenTagNameInner(id: u32) std.mem.Allocator.Error!*String {
    const handle = try gpa.create(String);
    handle.* = .empty; // for error cleanup
    errdefer {
        handle.deinit(gpa);
        gpa.destroy(handle);
    }
    const tag: psr.Token.Tag = @fromBackingInt(@intCast(id));
    // Make display name appear the same as in user source code, using reflection
    switch (tag.info()) {
        .literal => |l| {
            // Displayed as: " + content + " + suffix
            var suffix: []const u8 = @tagName(l.suffix);
            if (std.mem.eql(u8, suffix, ".")) { // empty suffix converted to @"."
                suffix = &.{};
            }
            var buffer = try gpa.alloc(u8, 2 + l.content.len + suffix.len);
            errdefer gpa.free(buffer);
            buffer[0] = '"';
            @memcpy(buffer[1..][0..l.content.len], l.content);
            buffer[l.content.len + 1] = '"';
            @memcpy(buffer[2 + l.content.len ..], suffix);
            handle.s = buffer;
            handle.owned = true;
        },
        .named => {
            handle.s = @tagName(tag);
            handle.owned = false;
        },
        .eoi => unreachable,
    }
    return handle;
}

const TokenList = struct {
    arr: []u32,
};

export fn tokenListNew(num_tokens: u32) *TokenList {
    const handle = gpa.create(TokenList) catch return @ptrCast(@alignCast(invalidPtr()));
    handle.arr = gpa.alloc(u32, num_tokens) catch {
        gpa.destroy(handle);
        return @ptrCast(@alignCast(invalidPtr()));
    };
    return handle;
}
export fn tokenListFree(handle: *TokenList) void {
    gpa.free(handle.arr);
    gpa.destroy(handle);
}
export fn tokenListSet(handle: *TokenList, i: u32, token_id: u32) void {
    handle.arr[i] = token_id;
}

const ParseResult = union(enum) {
    success,
    /// Failed at which token
    failed: u32,
};
export fn parseResultFree(handle: *ParseResult) void {
    gpa.destroy(handle);
}
export fn parseResultSuccessful(handle: *ParseResult) bool {
    return handle.* == .success;
}
export fn parseResultGetFailPos(handle: *ParseResult) u32 {
    return handle.failed;
}

/// The main parser entry! Currently just returns if the parse was successful.
export fn parse(tokens: *TokenList) *ParseResult {
    return parseInner(tokens) catch @ptrCast(@alignCast(invalidPtr()));
}
fn parseInner(tokens: *TokenList) std.mem.Allocator.Error!*ParseResult {
    const handle = try gpa.create(ParseResult);
    var parser = try psr.Parser.init(gpa);
    defer parser.deinit(gpa);
    for (tokens.arr, 0..) |token_id, i| {
        parser.feed(gpa, .{ .tag = @fromBackingInt(@intCast(token_id)) }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.PgenParseError => {
                handle.* = .{ .failed = @intCast(i) };
                return handle;
            },
        };
    }
    parser.feed(gpa, .{ .tag = .@"$" }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.PgenParseError => {
            handle.* = .{ .failed = @intCast(tokens.arr.len) };
            return handle;
        },
    };
    handle.* = .success;
    return handle;
}

export fn invalidPtr() *anyopaque {
    return @constCast(&gpa);
}
