//! Low-level routines to emit Zig code.
const std = @import("std");

/// Format a possibly empty grammar identifier (turned into @".") as a Zig
/// identifier
pub fn identifierToZig(str: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    // A pgen.zig grammar identifier is also a valid Zig identifier, except in
    // the case of keywords.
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
/// This should not include any business logic: it only owns the Zig generation.
pub const ZigGenerator = struct {
    out: *std.Io.Writer,
    /// Indentation preference (Zig only allows spaces :)
    indent_spaces: u8,
    /// Current indent space count
    current_indent: u16,

    pub fn init(out: *std.Io.Writer, indent_spaces: u8) @This() {
        return .{ .out = out, .indent_spaces = indent_spaces, .current_indent = 0 };
    }

    /// Can only support a limited levels of indentation. Max indent level is
    /// supposed to be *develop-time known*.
    pub fn indent(self: *@This()) void {
        self.current_indent += self.indent_spaces;
    }
    pub fn dedent(self: *@This()) void {
        std.debug.assert(self.current_indent > 0);
        self.current_indent -= self.indent_spaces;
    }
    pub fn writeNSpaces(self: @This(), n: u16) std.Io.Writer.Error!void {
        // `writeSplatAll` is overkill for this I think
        for (0..n) |_|
            try self.out.writeByte(' ');
    }
    pub fn writeIndent(self: @This()) std.Io.Writer.Error!void {
        try self.writeNSpaces(self.current_indent);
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
                try self.writeNSpaces(line.ws);
                try self.writeLine(line.str);
            } else {
                try self.writeNewline();
            }
        }
    }
};
