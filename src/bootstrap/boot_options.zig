//! Build time options when bootstrapping.
//! See build.zig

// The meta grammar is very small.
// Less than 63 terminals.
pub const terminal_bits = 6;
// Less than 127 nonterminals in converted CFG.
pub const nonterminal_bits = 7;
