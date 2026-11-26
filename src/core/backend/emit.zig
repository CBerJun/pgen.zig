//! Low-level routines to emit Zig code.
const std = @import("std");

// TODO: Currently also includes business logic: to be decoupled.
const sym = @import("../sym.zig");
const cfg = @import("../cfg.zig");

/// Format a possibly empty grammar identifier (turned into @".") as a Zig
/// identifier
fn identifierToZig(str: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    if (str.len == 0) {
        try out.writeAll("@\".\"");
    } else if (std.zig.Token.keywords.has(str)) {
        try out.print("@\"{s}\"", .{str});
    } else {
        try out.writeAll(str);
    }
}

/// Format any nonempty ASCII string as a Zig identifier.
fn stringToZigIdentifier(str: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    if (blk: {
        if (!std.ascii.isAlphabetic(str[0]) and str[0] != '_')
            break :blk true;
        for (str[1..]) |char|
            if (!std.ascii.isAlphanumeric(char) and char != '_')
                break :blk true;
        break :blk false;
    }) {
        // Need @""
        try out.writeAll("@\"");
        try std.zig.stringEscape(str, out);
        try out.writeByte('"');
    } else {
        try out.writeAll(str);
    }
}

/// Struct responsible for emitting the final Zig source code.
/// Includes skeleton code shared by all LR style parsers.
///
/// A user (backend) must implement `Parser.gotoTable` and `Parser.action`
/// (the two table lookup methods), and the engine code (LR runtime) and data
/// model (token, CST nodes, integer types representing states etc.) are
/// supplied by this class.
pub const ZigEmitter = struct {
    out: *std.Io.Writer,
    /// Extra fields/methods in `Token` struct. Can be used to add extra info
    /// to tokens like source location or string literal contents. A list of
    /// lines to add to the `Token` struct (no need to add trailing `"\n"`).
    token_extra: []const []const u8 = &.{},
    /// A leaf `CSTNode`'s `deinit` will call `token.deinit(allocator)` if this
    /// is true. You can supply the `pub fn deinit()` through `token_extra`.
    cst_owns_token: bool = false,
    /// Bits of unsigned int type for holding number of children in a CST node.
    /// Should not be wider than target machine's usize. If 0, then usize is
    /// used.
    node_count_bits: u16 = 0,
    /// Indentation preference (Zig recommends 4 spaces)
    indent_string: []const u8 = "    ",

    // --- Utility writer routines
    /// Current indent level
    indent_count: u8 = 0,

    /// Can only support 255 levels of indentation. Max indent level is supposed
    /// to be develop-time known.
    pub fn indent(self: *@This()) void {
        self.indent_count += 1;
    }
    pub fn dedent(self: *@This()) void {
        std.debug.assert(self.indent_count > 0);
        self.indent_count -= 1;
    }
    pub fn writeNIndent(self: @This(), n: u8) std.Io.Writer.Error!void {
        for (0..n) |_|
            try self.out.writeAll(self.indent_string);
    }
    pub fn writeIndent(self: @This()) std.Io.Writer.Error!void {
        try self.writeNIndent(self.indent_count);
    }
    pub fn writeNewline(self: @This()) std.Io.Writer.Error!void {
        try self.out.writeByte('\n');
    }
    pub fn writeLine(self: @This(), line: []const u8) std.Io.Writer.Error!void {
        if (line.len > 0) {
            try self.writeIndent();
            try self.out.writeAll(line);
        }
        try self.writeNewline();
    }
    pub fn printLine(self: @This(), comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
        try self.writeIndent();
        try self.out.print(fmt, args);
        try self.writeNewline();
    }
    /// `lines` is split by '\n', with prefixing "    " in each line replaced by
    /// the user's preferred indent string. A '\n' is added after the final line,
    /// so no trailing '\n' is needed in `lines` normally.
    pub fn writeLines(self: @This(), comptime lines: []const u8) std.Io.Writer.Error!void {
        const Line = struct {
            str: []const u8,
            /// Prefixing whitespace count
            ws: u8,
            const empty: @This() = .{ .str = "", .ws = 0 };
        };
        // Slice element must be immutable at comptime (without e.g. a backing array)
        comptime var translated: []const Line = &.{};
        translated = translated ++ &[_]Line{.empty};
        comptime var finished_indent = false;
        // To allow Zig to handle very long `lines`:
        @setEvalBranchQuota(@intCast(lines.len));
        inline for (lines) |char| {
            comptime var current_line = translated[translated.len - 1];
            if (!finished_indent and char == ' ') {
                current_line.ws += 1;
                translated = translated[0 .. translated.len - 1] ++ &[_]Line{current_line};
            } else if (char == '\n') {
                translated = translated ++ &[_]Line{.empty};
                finished_indent = false;
            } else {
                current_line.str = current_line.str ++ &[_]u8{char};
                finished_indent = true;
                translated = translated[0 .. translated.len - 1] ++ &[_]Line{current_line};
            }
        }
        for (translated) |line| {
            if (line.str.len > 0) {
                try self.writeNIndent(@divExact(line.ws, 4)); // prefixing space must come in multiple of 4
                try self.writeLine(line.str);
            } else {
                try self.writeNewline();
            }
        }
    }

    // --- Business logic

    // Token.Tag representation
    // We want user to be able to use ".xxx" when Zig can infer that the
    // expression is of `Token.Tag` type.
    // Rejected ideas:
    // - .named.name1, .literal.suffix.name2: Zig does not support attribute
    //   access on enum literal.
    // - .named(.name1), .literal_suffix(.name2): Zig does not support calling
    //   enum literal in switch prong.
    // In the end, we choose to use a normal Zig enum with special names
    // assigned to each token.
    // - Named tokens use their name in grammar source
    // - Literal tokens use the name suffix.content
    // - EOI uses @"$"

    pub fn writeProlog(self: *@This(), symbol_spec: *const sym.SymbolSpec, productions: *const cfg.CfgProductions) std.Io.Writer.Error!void {
        // Definitions
        try self.writeLines(
            \\//! Do not edit - auto generated by pgen Zig library
            \\const std = @import("std");
            \\
            \\pub const Token = struct {
        );
        self.indent(); // struct Token
        try self.writeLine("tag: Tag,");
        for (self.token_extra) |line| {
            try self.writeLine(line);
        }
        try self.writeNewline();

        try self.writeLines(
            \\pub fn assertTag(self: @This(), tag: Tag) void {
            \\    std.debug.assert(self.tag == tag);
            \\}
        );
        try self.printLine("const TagSize = u{};", .{self.tagBackingIntBits(symbol_spec)});
        try self.writeLine("pub const Tag = enum(TagSize) {");
        self.indent(); // enum Tag
        for (symbol_spec.terminals.literal) |collection| {
            for (collection.literals) |content| {
                try self.writeIndent();
                try self.out.print("@\"{s}.", .{collection.suffix});
                try std.zig.stringEscape(content, self.out);
                try self.out.writeAll("\",\n");
            }
        }
        for (symbol_spec.terminals.named) |name| {
            try self.writeIndent();
            try identifierToZig(name, self.out);
            try self.out.writeAll(",\n");
        }
        try self.writeLine("@\"$\",");
        self.dedent(); // end enum Tag
        try self.writeLine("};");
        try self.writeNewline();

        try self.writeLine("pub const literal_map = struct {");
        self.indent(); // struct literal_map
        var terminal_id: u32 = 0;
        for (symbol_spec.terminals.literal) |collection| {
            try self.writeIndent();
            try self.out.writeAll("pub const ");
            try identifierToZig(collection.suffix, self.out);
            try self.out.writeAll(" = std.StaticStringMap(Tag).initComptime(.{\n");
            self.indent(); // StaticStringMap(Tag).initComptime
            for (collection.literals) |literal| {
                try self.writeIndent();
                try self.out.writeAll(".{ \"");
                try std.zig.stringEscape(literal, self.out);
                try self.out.print("\", @as(Tag, @enumFromInt({})) }},\n", .{terminal_id});
                terminal_id += 1;
            }
            self.dedent(); // end StaticStringMap(Tag).initComptime
            try self.writeLine("});");
        }
        self.dedent(); // end struct literal_map
        try self.writeLine("};");
        self.dedent(); // end struct Token
        try self.writeLine("};");
        try self.writeNewline();

        // There is at least 1 node forming nt: the entry
        try self.printLine(
            "pub const Nonterminal = enum(u{}) {{",
            .{std.math.log2_int_ceil(u32, symbol_spec.nonterminals.node_forming_count)},
        );
        self.indent(); // enum Nonterminal
        for (symbol_spec.nonterminals.names[0..symbol_spec.nonterminals.node_forming_count]) |name| {
            try self.writeIndent();
            try identifierToZig(name, self.out);
            try self.out.writeAll(",\n");
        }
        self.dedent(); // end enum Nonterminal
        try self.writeLine("};");
        try self.writeNewline();

        try self.writeLines(
            \\pub const NonterminalExpansion = struct {
            \\    nonterminal: Nonterminal,
            \\    children: []CstNode,
            \\
            \\    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            \\        defer self.* = undefined;
            \\        for (self.children) |*node| node.deinit(allocator);
            \\        allocator.free(self.children);
            \\    }
            \\
            \\    pub fn iterator(self: @This()) NtChildrenIterator {
            \\        const slice = self.children;
            \\        return .{ .at = slice.ptr, .end = slice.ptr + slice.len };
            \\    }
            \\
            \\    pub fn iteratorOf(self: @This(), nt: Nonterminal) NtChildrenIterator {
            \\        std.debug.assert(self.nonterminal == nt);
            \\        return self.iterator();
            \\    }
            \\};
        );
        try self.writeNewline();

        try self.writeLine("pub const CstNode = union(enum) {");
        self.indent(); // union CstNode
        try self.writeLines(
            \\leaf: Token,
            \\internal: NonterminalExpansion,
            \\
            \\/// Recursively deinit this subtree.
        );
        if (self.cst_owns_token) {
            try self.writeLine("/// Tokens owned by the subtree are also deinited.");
        }
        try self.writeLine("pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {");
        self.indent(); // fn deinit
        try self.writeLines(
            \\defer self.* = undefined;
            \\switch (self.*) {
        );
        self.indent(); // switch
        try self.writeLine(".internal => |*expansion| expansion.deinit(allocator),");

        try self.writeIndent();
        try self.out.writeAll(".leaf => ");
        if (self.cst_owns_token) {
            try self.out.writeAll("|*token| token.deinit(allocator)");
        } else {
            try self.out.writeAll("{}");
        }
        try self.out.writeAll(",\n");

        self.dedent(); // end switch
        try self.writeLine("}");
        self.dedent(); // end fn deinit
        try self.writeLine("}");
        try self.writeNewline();

        try self.writeLines(
            \\pub fn isToken(self: @This(), tag: Token.Tag) bool {
            \\    return self == .leaf and self.leaf.tag == tag;
            \\}
            \\
            \\pub fn isNt(self: @This(), nt: Nonterminal) bool {
            \\    return self == .internal and self.internal.nonterminal == nt;
            \\}
        );
        self.dedent(); // end union CstNode
        try self.writeLine("};");
        try self.writeNewline();
        try self.writeLines(
            \\pub const NtChildrenIterator = struct {
            \\    at: [*]CstNode,
            \\    end: [*]CstNode,
            \\
            \\    pub fn eatToken(self: *@This()) *Token {
            \\        return &self.eat().leaf;
            \\    }
            \\
            \\    pub fn eatNt(self: *@This()) *NonterminalExpansion {
            \\        return &self.eat().internal;
            \\    }
            \\
            \\    pub fn eat(self: *@This()) *CstNode {
            \\        return self.next().?;
            \\    }
            \\
            \\    pub fn next(self: *@This()) ?*CstNode {
            \\        if (self.done())
            \\            return null;
            \\        defer self.at += 1;
            \\        return &self.at[0];
            \\    }
            \\
            \\    pub fn peek(self: @This()) ?*CstNode {
            \\        return if (self.done()) null else &self.at[0];
            \\    }
            \\
            \\    pub fn toss(self: *@This()) void {
            \\        std.debug.assert(!self.done());
            \\        self.at += 1;
            \\    }
            \\
            \\    pub fn done(self: @This()) bool {
            \\        return self.at == self.end;
            \\    }
            \\
            \\    pub const State = [*]CstNode;
            \\    pub fn saveState(self: @This()) State {
            \\        return self.at;
            \\    }
            \\    pub fn loadState(self: *@This(), state: State) void {
            \\        self.at = state;
            \\    }
            \\};
            \\
        );
        // Parser skeleton
        try self.writeLine("pub const Parser = struct {");
        self.indent(); // struct Parser
        try self.writeLines(
            \\state_stack: std.ArrayList(StateSize),
            \\node_count_stack: std.ArrayList(NodeCountSize),
            \\node_stack: std.ArrayList(CstNode),
            \\
            \\pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
            \\    var x = @This() {.state_stack = .empty, .node_count_stack = .empty, .node_stack = .empty};
            \\    try x.state_stack.append(allocator, 0);
            \\    return x;
            \\}
            \\
            \\pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            \\    defer self.* = undefined;
            \\    self.state_stack.deinit(allocator);
            \\    self.node_count_stack.deinit(allocator);
            \\    // May have partial results on error
            \\    for (self.node_stack.items) |*node| node.deinit(allocator);
            \\    self.node_stack.deinit(allocator);
            \\}
            \\
            \\pub const Error = error{PgenParseError};
            \\
            \\/// Call after sending the last token (which must be EOI) to get the parse tree.
            \\/// Caller owns the result.
            \\pub fn retrieve(self: *@This()) CstNode {
            \\    return self.node_stack.pop().?;
            \\}
            \\
            \\fn shift(self: *@This(), allocator: std.mem.Allocator, token: Token, new_state: StateSize) std.mem.Allocator.Error!void {
            \\    // This must atomic so that on error we don't keep `token`'s ownership.
            \\    try self.state_stack.append(allocator, new_state);
            \\    errdefer _ = self.state_stack.pop();
            \\    try self.node_stack.append(allocator, .{.leaf = token});
            \\    errdefer _ = self.node_stack.pop();
            \\    try self.node_count_stack.append(allocator, 1);
            \\}
            \\
            \\fn reduce(self: *@This(), allocator: std.mem.Allocator, rhs_len: RhsLenSize, lhs: NtSize) std.mem.Allocator.Error!void {
            \\    const form_node = isNodeForming(lhs);
            \\    const hi = self.node_count_stack.items.len;
            \\    const lo = hi - rhs_len;
            \\    var x: NodeCountSize = 0;
            \\    for (lo..hi) |i| {
            \\        x += self.node_count_stack.items[i];
            \\    }
            \\    try self.node_count_stack.resize(allocator, lo);
            \\    try self.node_count_stack.append(allocator, if (form_node) 1 else x);
            \\    if (form_node) {
            \\        const node_lo = self.node_stack.items.len - x;
            \\        const children = try allocator.dupe(CstNode, self.node_stack.items[node_lo..]);
            \\        errdefer allocator.free(children);
            \\        try self.node_stack.resize(allocator, node_lo);
            \\        try self.node_stack.append(allocator, .{.internal = .{
            \\            .nonterminal = @enumFromInt(lhs),
            \\            .children = children,
            \\        }});
            \\    }
            \\    try self.state_stack.resize(allocator, self.state_stack.items.len - rhs_len);
            \\    try self.goto(allocator, lhs);
            \\}
            \\
            \\const Action = union(enum) {
            \\    shift: StateSize,
            \\    reduce: struct {
            \\        rhs_len: RhsLenSize,
            \\        lhs: NtSize,
            \\    },
            \\    accept,
            \\    reject,
            \\};
            \\
        );
        try self.printLine("const NtSize = u{};", .{self.ntBits(symbol_spec)});
        {
            var max_len: u32 = 0;
            for (productions.rhs[0..productions.count]) |rhs| {
                max_len = @max(max_len, @as(u32, @intCast(rhs.len)));
            }
            // Note the +1:
            const rhs_len_size = if (max_len == 0) 0 else std.math.log2_int_ceil(u32, max_len + 1);
            try self.printLine("const RhsLenSize = u{};", .{rhs_len_size});
        }
        try self.writeNewline();

        try self.writeLine("/// Feed a token to the parser.");
        if (self.cst_owns_token) {
            try self.writeLines(
                \\/// `token`'s ownership is transferred to the temporary CST nodes owned
                \\/// by this parser, unless an error occurs, *or* it's the terminating
                \\/// token (of tag `.@"$"`) (which does not end up in the CST at all).
            );
        }
        try self.writeLines(
            \\pub fn feed(self: *@This(), allocator: std.mem.Allocator, token: Token) (Error || std.mem.Allocator.Error)!void {
            \\    const T = @intFromEnum(token.tag);
            \\    while (true) {
            \\        const state = self.state_stack.getLast();
            \\        switch (action(state, T)) {
            \\            .shift => |new_state| return self.shift(allocator, token, new_state),
            \\            .reduce => |r| try self.reduce(allocator, r.rhs_len, r.lhs),
            \\            .reject => return error.PgenParseError,
            \\            .accept => return,
            \\        }
            \\    }
            \\}
            \\
            \\fn goto(self: *@This(), allocator: std.mem.Allocator, nt: NtSize) std.mem.Allocator.Error!void {
            \\    const state = self.state_stack.getLast();
            \\    try self.state_stack.append(allocator, gotoTable(state, nt));
            \\}
            \\
        );
        try self.writeLine("fn isNodeForming(nt: NtSize) bool {");
        self.indent(); // fn isNodeForming
        try self.printLine("return nt < {};", .{symbol_spec.nonterminals.node_forming_count});
        self.dedent(); // end fn isNodeForming
        try self.writeLine("}");
        // We are still inside struct Parser.
    }

    pub fn tagBackingIntBits(_: @This(), symbol_spec: *const sym.SymbolSpec) u16 {
        // There is at least 1 terminal: the end-of-input
        return std.math.log2_int_ceil(u32, symbol_spec.terminals.count);
    }

    pub fn ntBits(_: @This(), symbol_spec: *const sym.SymbolSpec) u16 {
        // There is at least 1 nonterminal: the entry
        return std.math.log2_int_ceil(u32, symbol_spec.nonterminals.count);
    }

    pub fn stateBits(_: @This(), num_states: u32) std.math.Log2IntCeil(u32) {
        // There is at least 1 state: the starting state 0.
        return std.math.log2_int_ceil(u32, num_states);
    }

    pub fn writeReduceAction(self: @This(), productions: *const cfg.CfgProductions, prod_id: u32) std.Io.Writer.Error!void {
        try self.out.print(".{{.reduce = .{{.rhs_len = {}, .lhs = {}}}}}", .{
            productions.rhs[prod_id].len,
            productions.lhs[prod_id],
        });
    }

    pub fn writeShiftAction(self: @This(), new_state: u32) std.Io.Writer.Error!void {
        try self.out.print(".{{.shift = {}}}", .{new_state});
    }

    /// Writes information that can only be written *after* the table gen process
    /// is done.
    pub fn writeEpilog(self: *@This(), num_states: u32) std.Io.Writer.Error!void {
        try self.writeNewline();
        try self.printLine("const StateSize = u{};", .{self.stateBits(num_states)});
        if (self.node_count_bits > 0) {
            try self.printLine("const NodeCountSize = u{};", .{self.node_count_bits});
            try self.writeLines(
                \\comptime {
                \\    if (@typeInfo(NodeCountSize).int.bits > @typeInfo(usize).int.bits)
                \\        @compileError("node_count_bits is wider than usize");
                \\}
            );
        } else {
            try self.writeLine("const NodeCountSize = usize;");
        }
        self.dedent(); // end struct Parser
        try self.writeLine("};");
    }

    pub fn implementGotoTable(self: *@This()) std.Io.Writer.Error!void {
        try self.writeNewline();
        try self.writeLine("fn gotoTable(state: StateSize, nt: NtSize) StateSize {");
        self.indent();
    }

    pub fn implementAction(self: *@This()) std.Io.Writer.Error!void {
        try self.writeNewline();
        try self.writeLine("fn action(state: StateSize, lookahead: Token.TagSize) Action {");
        self.indent();
    }

    pub fn endMethod(self: *@This()) std.Io.Writer.Error!void {
        self.dedent();
        try self.writeLine("}");
    }
};
