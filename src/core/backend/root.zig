//! Backends generate runnable parsers (code) from parse table (data).
//! The parse table is never explicitly provided to the backend however.
//! See `lr0.zig` for example.

const common = @import("./common.zig");
const emit = @import("./emit.zig");
const goto_handler = @import("./goto_handler.zig");
const lr0 = @import("./lr0.zig");
const slr = @import("./slr.zig");
const skeleton = @import("./skeleton.zig");

pub const PackingTag = common.PackingTag;
pub const Action = common.Action;
pub const ReportedConflict = common.ReportedConflict;
pub const ZigEmitter = emit.ZigEmitter;
pub const ParserSkeleton = skeleton.ParserSkeleton;

pub const PackerGotoHandler = goto_handler.PackerGotoHandler;
pub const SwitchGotoHandler = goto_handler.SwitchGotoHandler;
pub const Lr0BackendNoConflict = lr0.Lr0BackendNoConflict;
pub const SlrBackend = slr.SlrBackend;
