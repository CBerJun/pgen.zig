//! Backends generate runnable parsers (code) from parse table (data).
//! The parse table is never explicitly provided to the backend however.
//! See `lr0.zig` for example.

const common = @import("./common.zig");
const emit = @import("./emit.zig");
const goto_handler = @import("./goto_handler.zig");
const lr0_cr = @import("./lr0_cr.zig");
const slr = @import("./slr.zig");
const skeleton = @import("./skeleton.zig");
const conflict_handler = @import("./conflict_handler.zig");
const lr1 = @import("./lr1.zig");

pub const PackingTag = common.PackingTag;
pub const ReportedAction = common.ReportedAction;
pub const Lr0ConflictReport = conflict_handler.Lr0ConflictReport;
pub const Lr1ConflictReport = conflict_handler.Lr1ConflictReport;
pub const ZigEmitter = emit.ZigEmitter;
pub const ParserSkeleton = skeleton.ParserSkeleton;

pub const PackerGotoHandler = goto_handler.PackerGotoHandler;
pub const SwitchGotoHandler = goto_handler.SwitchGotoHandler;
pub const Lr0Backend = lr0_cr.Lr0Backend;
pub const SlrBackend = slr.SlrBackend;
pub const CanonicalLr1Backend = lr1.CanonicalLr1Backend;
