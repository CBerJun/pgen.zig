//! Generates the meta CFG. Manual translation of meta_grammar.txt into
//! pgen.zig's representation of a parsed CFG, since otherwise we'd need a
//! parsed CFG to create the parser that does that (chicken-and-egg issue).
//!
//! Exports a module with the following public members:
//! ```zig
//! // Both have static lifetime.
//! pub const meta_symbol_spec: sym.SymbolSpec
//! pub const meta_productions: cfg.CfgProductions
//! ```

const std = @import("std");

/// Nonterminals. All of these are node-forming for our purpose.
const Nt = enum(u8) {
    grammar,
    token_decl,
    production,
    rhs_atom,
    rhs_term,
    rhs_factor,
    rhs,
    nonterminal_qualifier,
    precedence_decl,
    priority_decl,
    _,
};

/// Keywords. Correspond to "" (no suffix) in meta_grammar.txt.
const Sym = enum(u8) {
    @";",
    @"[",
    @"]",
    @"{",
    @"}",
    @"(",
    @")",
    @"*",
    @":",
    @"|",
    @"+",
    @">",
    @"<",
};
/// Keywords. Correspond to ""k suffix in meta_grammar.txt.
const Keyword = enum(u8) {
    epsilon,
    tokens,
    entry,
    nodeless,
    precedence,
    priority,
};
/// Named terminals.
const Terminal = enum(u8) {
    STRING,
    WORD,
};

const total_sym = enumSize(Sym);
const total_literal_tokens = total_sym + enumSize(Keyword);
const eoi = total_literal_tokens + enumSize(Terminal);
const total_tokens = eoi + 1;

fn enumSize(comptime T: anytype) usize {
    return std.meta.fields(T).len;
}

// A possible thing on the right hand side of a production.
const Atom = union(enum) {
    nt: Nt,
    sym: Sym,
    keyword: Keyword,
    terminal: Terminal,

    fn toStr(self: Atom, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try switch (self) {
            .nt => |nt| w.print(".{{.nonterminal = {}}}", .{@intFromEnum(nt)}),
            .sym => |sym| w.print(".{{.terminal = {}}}", .{@intFromEnum(sym)}),
            .keyword => |kw| w.print(".{{.terminal = {}}}", .{@intFromEnum(kw) + total_sym}),
            .terminal => |t| w.print(".{{.terminal = {}}}", .{@intFromEnum(t) + total_literal_tokens}),
        };
    }
};

/// Make production making easier. Instead of writing .{.nt = X}, just write X.
/// And similar for other values (`Sym`, `Keyword`, `Terminal`).
inline fn atomList(allocator: std.mem.Allocator, args: anytype) std.mem.Allocator.Error![]Atom {
    var ans = try allocator.alloc(Atom, args.len);
    inline for (0.., args) |i, arg| {
        ans[i] = switch (@TypeOf(arg)) {
            Nt => .{ .nt = arg },
            Sym => .{ .sym = arg },
            Keyword => .{ .keyword = arg },
            Terminal => .{ .terminal = arg },
            else => unreachable,
        };
    }
    return ans;
}

/// Determines max # of productions (~65535)
const ProdSize = u16;

const ProductionManager = struct {
    l: std.ArrayList(std.ArrayList([]Atom)),
    allocator: std.mem.Allocator,
    n_prods: ProdSize = 0,

    pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!@This() {
        var ans: @This() = .{
            .allocator = allocator,
            .l = .empty,
        };
        try ans.l.resize(allocator, enumSize(Nt));
        @memset(ans.l.items, .empty);
        return ans;
    }

    pub fn deinit(self: *@This()) void {
        for (self.l.items) |*inner| {
            for (inner.items) |rhs| {
                self.allocator.free(rhs);
            }
            inner.deinit(self.allocator);
        }
        self.l.deinit(self.allocator);
        self.* = undefined;
    }

    pub inline fn prod(self: *@This(), nt: Nt, rhs: anytype) std.mem.Allocator.Error!void {
        try self.l.items[@intFromEnum(nt)].append(self.allocator, try atomList(self.allocator, rhs));
        self.n_prods += 1;
    }
};

const AuxNtManager = struct {
    pm: *ProductionManager,
    cur: usize = enumSize(Nt),

    pub fn newAux(self: *@This()) std.mem.Allocator.Error!Nt {
        (try self.pm.l.addOne(self.pm.allocator)).* = .empty;
        defer self.cur += 1;
        return @enumFromInt(self.cur);
    }
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    const allocator = gpa.allocator();
    defer _ = gpa.deinit();

    var arg_it = try init.minimal.args.iterateAllocator(allocator);
    defer arg_it.deinit();
    std.debug.assert(arg_it.skip());
    const out_file_name = arg_it.next() orelse fatal("expected one argument (out file)", .{});
    const file = try std.Io.Dir.cwd().createFile(init.io, out_file_name, .{});
    defer file.close(init.io);

    var out_buffer: [512]u8 = undefined;
    var out_writer = file.writer(init.io, &out_buffer);
    const writer = &out_writer.interface;

    // --- Production list
    var pm: ProductionManager = try .init(allocator);
    defer pm.deinit();
    var aux_manager: AuxNtManager = .{ .pm = &pm };
    try buildProductions(&pm, &aux_manager);

    // --- Post processing of productions
    const total_nts = aux_manager.cur;

    // --- Write output
    try writer.writeAll(
        \\const pgen_core = @import("pgen_core");
        \\const cfg = pgen_core.cfg;
        \\const sym = pgen_core.sym;
        \\pub const meta_symbol_spec: sym.SymbolSpec = .{
        \\.terminals = .{
        \\.literal = &[_]sym.LiteralCollection{
    );
    try writeLiteralCollection(writer, "", Sym);
    try writeLiteralCollection(writer, "k", Keyword);
    try writer.writeAll(
        \\},
        \\.named = &[_][]const u8{
    );
    try writeEnumNames(writer, Terminal);
    try writer.print(
        \\}},
        \\.count = {},
        \\.eoi = {},
        \\}},
        \\.nonterminals = .{{
        \\.entry = {},
        \\.names = &[_][]const u8{{
    , .{ total_tokens, eoi, @intFromEnum(Nt.grammar) }); // End .terminals
    try writeEnumNames(writer, Nt);
    try writer.print(
        \\}},
        \\.node_forming_count = {},
        \\.count = {},
        \\}},
        \\}};
        \\pub const meta_productions: cfg.CfgProductions = .{{
        \\.count = {},
        \\.lhs = &[_]sym.Nonterminals.Id{{
    , .{ enumSize(Nt), total_nts, pm.n_prods }); // End .nonterminals
    for (pm.l.items, 0..) |all_rhs, i| {
        for (0..all_rhs.items.len) |_| {
            try writer.print("{},", .{i});
        }
    }
    try writer.writeAll(
        \\},
        \\.pact = &[_]cfg.CfgProductions.Id{
    );
    {
        var i: ProdSize = 0;
        for (pm.l.items) |all_rhs| {
            try writer.print("{},", .{i});
            i += @intCast(all_rhs.items.len);
        }
    }
    try writer.writeAll(
        \\},
        \\.rhs = &[_][]const cfg.Symbol{
    );
    for (pm.l.items) |all_rhs| {
        for (all_rhs.items) |rhs| {
            try writer.writeAll("&[_]cfg.Symbol{");
            for (rhs) |atom| {
                try atom.toStr(writer);
                try writer.writeByte(',');
            }
            try writer.writeAll("},");
        }
    }
    try writer.writeAll("}};"); // End .rhs, meta_productions

    try writer.flush();
}

/// All the productions of the meta grammar.
fn buildProductions(pm: *ProductionManager, aux_manager: *AuxNtManager) !void {
    const token_decl_list = try aux_manager.newAux();
    const production_list = try aux_manager.newAux();
    const opt_precedence_block = try aux_manager.newAux();
    const opt_priority_block = try aux_manager.newAux();
    try pm.prod(.grammar, .{
        Keyword.tokens,     Sym.@"{",        token_decl_list, Sym.@"}",
        Keyword.entry,      Terminal.WORD,   Sym.@";",        opt_precedence_block,
        opt_priority_block, production_list,
    });
    try pm.prod(token_decl_list, .{Nt.token_decl});
    try pm.prod(token_decl_list, .{ token_decl_list, Nt.token_decl });
    try pm.prod(production_list, .{Nt.production});
    try pm.prod(production_list, .{ production_list, Nt.production });
    const precedence_list = try aux_manager.newAux();
    try pm.prod(opt_precedence_block, .{});
    try pm.prod(opt_precedence_block, .{ Keyword.precedence, Sym.@"{", precedence_list, Sym.@"}" });
    try pm.prod(precedence_list, .{});
    try pm.prod(precedence_list, .{ precedence_list, Nt.precedence_decl });
    const priority_list = try aux_manager.newAux();
    try pm.prod(opt_priority_block, .{});
    try pm.prod(opt_priority_block, .{ Keyword.priority, Sym.@"{", priority_list, Sym.@"}" });
    try pm.prod(priority_list, .{});
    try pm.prod(priority_list, .{ priority_list, Nt.priority_decl });
    try pm.prod(.token_decl, .{ Terminal.WORD, Sym.@";" });
    try pm.prod(.token_decl, .{ Terminal.STRING, Sym.@";" });
    try pm.prod(.production, .{ Nt.nonterminal_qualifier, Terminal.WORD, Sym.@":", Nt.rhs, Sym.@";" });
    try pm.prod(.nonterminal_qualifier, .{});
    try pm.prod(.nonterminal_qualifier, .{Keyword.nodeless});

    const lt_or_gt = try aux_manager.newAux();
    const word_or_string = try aux_manager.newAux();
    try pm.prod(.precedence_decl, .{ Terminal.WORD, lt_or_gt, word_or_string, Sym.@";" });
    try pm.prod(lt_or_gt, .{Sym.@"<"});
    try pm.prod(lt_or_gt, .{Sym.@">"});
    try pm.prod(word_or_string, .{Terminal.WORD});
    try pm.prod(word_or_string, .{Terminal.STRING});

    {
        const lt_operand = try aux_manager.newAux();
        const lt_tail = try aux_manager.newAux();
        try pm.prod(lt_operand, .{ Sym.@"<", Terminal.WORD });
        try pm.prod(lt_tail, .{lt_operand});
        try pm.prod(lt_tail, .{ lt_tail, lt_operand });
        const gt_operand = try aux_manager.newAux();
        const gt_tail = try aux_manager.newAux();
        try pm.prod(gt_operand, .{ Sym.@">", Terminal.WORD });
        try pm.prod(gt_tail, .{gt_operand});
        try pm.prod(gt_tail, .{ gt_tail, gt_operand });
        const tail = try aux_manager.newAux();
        try pm.prod(tail, .{lt_tail});
        try pm.prod(tail, .{gt_tail});
        try pm.prod(.priority_decl, .{ Terminal.WORD, tail, Sym.@";" });
    }

    try pm.prod(.rhs_atom, .{Terminal.WORD});
    try pm.prod(.rhs_atom, .{Terminal.STRING});
    try pm.prod(.rhs_atom, .{ Sym.@"(", Nt.rhs, Sym.@")" });
    try pm.prod(.rhs_atom, .{ Sym.@"[", Nt.rhs, Sym.@"]" });
    try pm.prod(.rhs_term, .{Nt.rhs_atom});
    try pm.prod(.rhs_term, .{ Nt.rhs_atom, Sym.@"*" });
    try pm.prod(.rhs_term, .{ Nt.rhs_atom, Sym.@"+" });

    const rhs_term_list = try aux_manager.newAux();
    try pm.prod(rhs_term_list, .{Nt.rhs_term});
    try pm.prod(rhs_term_list, .{ rhs_term_list, Nt.rhs_term });
    try pm.prod(.rhs_factor, .{rhs_term_list});
    try pm.prod(.rhs_factor, .{Keyword.epsilon});

    const alternatives = try aux_manager.newAux();
    try pm.prod(alternatives, .{});
    try pm.prod(alternatives, .{ alternatives, Sym.@"|", Nt.rhs_factor });
    try pm.prod(.rhs, .{ Nt.rhs_factor, alternatives });
}

fn writeLiteralCollection(writer: *std.Io.Writer, comptime suffix: []const u8, comptime T: anytype) std.Io.Writer.Error!void {
    try writer.writeAll(".{.suffix = \"");
    try std.zig.stringEscape(suffix, writer);
    try writer.writeAll("\", .literals = &[_][]const u8{");
    try writeEnumNames(writer, T);
    try writer.writeAll("}},");
}

fn writeEnumNames(writer: *std.Io.Writer, comptime T: anytype) std.Io.Writer.Error!void {
    for (std.enums.values(T)) |t| {
        try writer.writeAll("\"");
        try std.zig.stringEscape(@tagName(t), writer);
        try writer.writeAll("\",");
    }
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}
