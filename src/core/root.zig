//! The core module of pgen.zig. Any code that relies on the meta parser
//! belongs outside the core. This design is to facilitate the bootstrap
//! process (see build.zig).

pub const ast = @import("./ast.zig");
pub const backend = @import("./backend/root.zig");
pub const cfg = @import("./cfg.zig");
pub const sym = @import("./sym.zig");
pub const digraph = @import("./digraph.zig");
pub const lr0 = @import("./lr0.zig");
pub const diagnostic = @import("./diagnostic.zig");
pub const ast2cfg = @import("./ast2cfg.zig");
pub const conflict_resolver = @import("./conflict_resolver.zig");
pub const lr1 = @import("./lr1.zig");
