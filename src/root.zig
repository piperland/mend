const std = @import("std");
pub const options = @import("options.zig");
pub const utf8 = @import("utf8.zig");
pub const validate = @import("validate.zig");
pub const repair_mod = @import("repair.zig");
pub const stream = @import("stream.zig");

pub const Policy = options.Policy;
pub const NdjsonMode = options.NdjsonMode;
pub const Limits = options.Limits;
pub const Options = options.Options;
pub const Span = options.Span;
pub const RepairKind = options.RepairKind;
pub const Diagnostic = options.Diagnostic;
pub const Summary = options.Summary;
pub const Result = options.Result;
pub const Error = options.Error;

/// Incremental streaming JSON repairer with bounded lookahead memory.
pub const StreamRepairer = stream.StreamRepairer;

/// Repairs `input` using default conservative options.
/// Caller owns the returned slice and must free it with `allocator`.
pub const repair = repair_mod.repair;

/// Repairs `input` with configurable options and optional diagnostics.
/// Caller must call `result.deinit()` to release owned memory.
pub const repairWithOptions = repair_mod.repairWithOptions;

/// Repairs `input` and writes repaired JSON bytes directly to `writer`.
pub const repairToWriter = repair_mod.repairToWriter;

/// Returns true if `input` is already strictly valid RFC 8259 UTF-8 JSON
/// within `max_depth` nesting levels.
pub fn isValidJson(input: []const u8, max_depth: usize) bool {
    return validate.isValidJson(input, max_depth);
}

test {
    std.testing.refAllDecls(@This());
}
