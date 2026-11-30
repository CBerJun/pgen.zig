//! Tokenizes input grammar file.

const std = @import("std");
const diagnostic = @import("pgen_core").diagnostic;
const psr = @import("pgen_meta_parser");

pub const Tokenizer = struct {
    reader: *std.Io.Reader,
    payload_allocator: std.mem.Allocator,
    scrap_allocator: std.mem.Allocator,
    diagnostic_aggregator: *diagnostic.Aggregator,
    // Internal
    current_loc: psr.Token.Loc = .{ .ln = 0, .col = 0 },
    sent_eoi: bool = false,

    /// Check the `diagnostic_aggregator` for detailed error message for `InvalidSyntax`.
    pub const Error = error{ReadFailed} || std.mem.Allocator.Error || error{InvalidSyntax};

    /// Keep reading characters into `al` until a character that cannot be a
    /// continue character in an identifier appears. Allocates with
    /// `self.payload_allocator`. Does not modify `self.current_loc`.
    fn readIdContinue(self: *@This(), al: *std.ArrayList(u8)) (std.mem.Allocator.Error || error{ReadFailed})!void {
        while (true) {
            const ch = self.reader.peekByte() catch |err| switch (err) {
                error.ReadFailed => |e| return e,
                error.EndOfStream => break,
            };
            if (std.ascii.isAlphanumeric(ch) or ch == '_') {
                self.reader.toss(1);
                try al.append(self.payload_allocator, ch);
            } else {
                break;
            }
        }
    }

    /// Whether `ch` can be first character of an identifier.
    fn isIdStart(ch: u8) bool {
        return std.ascii.isAlphabetic(ch) or ch == '_';
    }

    /// Report a fatal error at given `Loc`.
    fn fatalAt(self: *@This(), loc: psr.Token.Loc, comptime fmt: []const u8, args: anytype) void {
        self.diagnostic_aggregator.add(.fatal, "at line {} column {}: " ++ fmt, .{
            // These are 0-indexed
            loc.ln + 1, loc.col + 1,
        } ++ args);
    }

    /// Report a fatal error at current location.
    fn fatal(self: *@This(), comptime fmt: []const u8, args: anytype) void {
        self.fatalAt(self.current_loc, fmt, args);
    }

    /// Read quoted string assuming the starting '"' is already consumed.
    /// Does not modify `self.current_loc`. Return the string content (escapes
    /// processed) and number of bytes consumed. The ending '"' is consumed.
    fn readQuotedStr(self: *@This()) Error!struct { usize, []const u8 } {
        var allocating_writer: std.Io.Writer.Allocating = .init(self.scrap_allocator);
        defer allocating_writer.deinit();
        const writer = &allocating_writer.writer;
        var string: std.ArrayList(u8) = .empty;
        errdefer string.deinit(self.payload_allocator);
        var has_more = true;
        var bytes_consumed: usize = 0;
        while (has_more) {
            bytes_consumed += self.reader.streamDelimiter(writer, '"') catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => |e| return e,
                error.EndOfStream => {
                    self.fatalAt(self.current_loc, "unclosed double quote (end of file reached)", .{});
                    return error.InvalidSyntax;
                },
            };
            bytes_consumed += 1;
            self.reader.toss(1); // Skip '"'
            const buf = allocating_writer.written();
            var i: usize = 0;
            try string.ensureUnusedCapacity(self.payload_allocator, buf.len); // Speculative allocation
            // Invariant: we've allocated enough memory. The literal is
            // always longer than the string value it describes.
            has_more = false;
            while (i < buf.len) {
                switch (buf[i]) {
                    '\\' => {
                        i += 1;
                        if (i == buf.len) {
                            has_more = true;
                            string.appendAssumeCapacity('"');
                            break;
                        }
                        switch (buf[i]) {
                            '\\' => {
                                string.appendAssumeCapacity('\\');
                                i += 1;
                            },
                            '"' => unreachable,
                            else => |ch| {
                                self.fatalAt(self.current_loc, "invalid escape \\{c} in string", .{ch});
                                return error.InvalidSyntax;
                            },
                        }
                    },
                    '"' => unreachable,
                    '\n' => {
                        self.fatalAt(self.current_loc, "unclosed double quote (newline reached)", .{});
                        return error.InvalidSyntax;
                    },
                    else => {
                        string.appendAssumeCapacity(buf[i]);
                        i += 1;
                    },
                }
            }
            allocating_writer.clearRetainingCapacity();
        }
        return .{ bytes_consumed, try string.toOwnedSlice(self.payload_allocator) };
    }

    /// Get the next token. Newly created token must be deinited with
    /// `self.payload_allocator`.
    pub fn nextToken(self: *@This()) Error!?psr.Token {
        while (true) {
            const first = self.reader.takeByte() catch |err| switch (err) {
                error.EndOfStream => return self.eoiToken(),
                error.ReadFailed => |e| return e,
            };
            if (isIdStart(first)) {
                var identifier: std.ArrayList(u8) = .empty;
                errdefer identifier.deinit(self.payload_allocator);
                try identifier.append(self.payload_allocator, first);
                try self.readIdContinue(&identifier);
                const bytes_consumed = identifier.items.len;
                // Newline character cannot appear in an identifier
                defer self.current_loc.col += bytes_consumed;
                if (psr.Token.literal_map.k.get(identifier.items)) |tag| {
                    identifier.deinit(self.payload_allocator);
                    return .{ .tag = tag, .payload = .{ .none = {} }, .loc = self.current_loc };
                } else {
                    const payload = try identifier.toOwnedSlice(self.payload_allocator);
                    return .{ .tag = .WORD, .payload = .{ .word = payload }, .loc = self.current_loc };
                }
            } else if (first == '"') {
                var bytes_consumed, const content = try self.readQuotedStr();
                bytes_consumed += 1; // Starting '"'
                // Suffix
                var suffix: []const u8 = &.{};
                if (self.reader.peekByte()) |after_quote| {
                    if (isIdStart(after_quote)) {
                        self.reader.toss(1);
                        var al: std.ArrayList(u8) = .empty;
                        errdefer al.deinit(self.payload_allocator);
                        try al.append(self.payload_allocator, after_quote);
                        try self.readIdContinue(&al);
                        suffix = try al.toOwnedSlice(self.payload_allocator);
                        bytes_consumed += suffix.len;
                    }
                } else |err| switch (err) {
                    error.ReadFailed => |e| return e,
                    error.EndOfStream => {},
                }
                // Newline character cannot appear in a string literal
                defer self.current_loc.col += bytes_consumed;
                return .{ .tag = .STRING, .payload = .{ .str = .{ .content = content, .suffix = suffix } }, .loc = self.current_loc };
            } else if (first == '#') {
                _ = self.reader.discardDelimiterInclusive('\n') catch |err| switch (err) {
                    error.ReadFailed => |e| return e,
                    error.EndOfStream => {},
                };
                self.current_loc.ln += 1;
                self.current_loc.col = 0;
            } else if (std.ascii.isWhitespace(first)) {
                self.current_loc.col += 1;
                if (first == '\n') {
                    self.current_loc.ln += 1;
                    self.current_loc.col = 0;
                }
            } else if (psr.Token.literal_map.@".".get((&first)[0..1])) |tag| {
                defer self.current_loc.col += 1;
                return .{ .tag = tag, .payload = .{ .none = {} }, .loc = self.current_loc };
            } else {
                self.fatal("invalid character {c}", .{first});
                return error.InvalidSyntax;
            }
        }
    }

    fn eoiToken(self: *@This()) ?psr.Token {
        defer self.sent_eoi = true;
        return if (self.sent_eoi) null else psr.Token{
            .tag = .@"$",
            .payload = .{ .none = {} },
            .loc = self.current_loc,
        };
    }
};

/// Display a `STRING` token.
pub fn formatStringToken(token: psr.Token, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    token.assertTag(.STRING);
    return formatString(token.payload.str.content, token.payload.str.suffix, writer);
}

/// Display a grammar `STRING` with content and suffix.
pub fn formatString(content: []const u8, suffix: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    for (content) |ch| {
        if (ch == '\\' or ch == '"') {
            try writer.writeByte('\\');
        }
        try writer.writeByte(ch);
    }
    try writer.writeByte('"');
    try writer.writeAll(suffix);
}

/// Display a `WORD` or `STRING` token.
pub fn formatWordOrString(token: psr.Token, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    return switch (token.tag) {
        .WORD => writer.writeAll(token.payload.word),
        .STRING => formatStringToken(token, writer),
        else => unreachable,
    };
}

/// Display any pgen.zig's meta token tag.
pub fn formatTokenTag(tag: psr.Token.Tag, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (tag) {
        .WORD => try writer.writeAll("word"),
        .STRING => try writer.writeAll("string"),
        .@"$" => try writer.writeAll("end of file"),
        else => {
            const literal = tag.info().literal;
            // For both keyword and punctuation: use single quotes to surround them.
            try writer.writeByte('\'');
            try writer.writeAll(literal.content);
            try writer.writeByte('\'');
        },
    }
}

/// Display any pgen.zig's meta token.
pub fn formatToken(token: psr.Token, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (token.tag) {
        .STRING => try formatStringToken(token, writer),
        .WORD => {
            try writer.writeByte('\'');
            try writer.writeAll(token.payload.word);
            try writer.writeByte('\'');
        },
        // For tokens without payload, only `tag` matters
        else => |tag| try formatTokenTag(tag, writer),
    }
}
