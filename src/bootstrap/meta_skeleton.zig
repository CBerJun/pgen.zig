//! pgen.zig's meta parser's skeleton config, changing this has impact on
//! non-core code (Zig source outside src/core/).

pub const token_extra: []const []const u8 = &.{
    "payload: union {",
    "    word: []const u8,",
    "    str: struct {",
    "        content: []const u8,",
    "        suffix: []const u8,",
    "    },",
    "    none: void,",
    "},",
    "loc: Loc,",
    "",
    "/// `ln` and `col` are 0-indexed.",
    "pub const Loc = struct {",
    "    ln: usize,",
    "    col: usize,",
    "",
    "    pub const start: @This() = .{.ln = 0, .col = 0};",
    "};",
    "",
    "pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {",
    "    switch (self.tag) {",
    "        .WORD => allocator.free(self.payload.word),",
    "        .STRING => {",
    "            allocator.free(self.payload.str.content);",
    "            allocator.free(self.payload.str.suffix);",
    "        },",
    "        else => {},",
    "    }",
    "}",
};
pub const cst_owns_token = true;
// pgen.zig will not work if anything exceeds u32 range since we
// extensively use u32 type in source code (e.g. terminal count).
pub const node_count_bits = 32;
// We need `Parser.listAccepted` for fancy parse error diagnostic.
pub const list_accepted = true;
