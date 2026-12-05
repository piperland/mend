const std = @import("std");

/// Repair strictness policy.
pub const Policy = enum {
    /// Deterministic syntactic repair only (default).
    /// Fixes BOM, JS comments, unquoted keys, single/typographic quotes,
    /// trailing/missing commas, unambiguous missing colons, invalid/missing
    /// string escapes, nonstandard whitespace, and deterministic numeric
    /// prefix/suffix normalization without changing values.
    conservative,

    /// Broader deterministic recovery for LLM outputs and messy pipelines.
    /// Includes all conservative repairs plus Markdown code fences, explicit
    /// JSON wrappers, Python literals (True/False/None), unquoted string
    /// values, and concatenated strings.
    permissive,
};

/// Handling for multiple top-level JSON values (e.g., NDJSON / JSONL).
pub const NdjsonMode = enum {
    /// Reject trailing top-level values after the first JSON value (default).
    reject,

    /// Wrap multiple top-level JSON values into a single JSON array.
    array,
};

/// Resource limits enforced across whole-input and streaming repair.
pub const Limits = struct {
    /// Maximum accepted input size in bytes.
    max_input_bytes: usize = 16 * 1024 * 1024,

    /// Maximum emitted output size in bytes (guards against amplification).
    max_output_bytes: usize = 32 * 1024 * 1024,

    /// Maximum container nesting depth (objects and arrays).
    max_depth: usize = 128,

    /// Maximum number of discrete repair transformations allowed.
    max_repairs: usize = 100_000,

    /// Maximum number of diagnostic records stored when collection is enabled.
    max_diagnostics: usize = 1024,

    /// Maximum internal lookahead/pending buffer size for `StreamRepairer`.
    max_stream_buffer: usize = 64 * 1024,
};

/// Configuration for JSON repair operations.
pub const Options = struct {
    /// Repair strictness policy. Defaults to `.conservative`.
    policy: Policy = .conservative,

    /// Allow structural completion of truncated inputs at EOF (unterminated
    /// strings, missing closing brackets/braces, trailing comma before EOF).
    /// When structural completion occurs, `truncated` and `completed` are set.
    allow_truncation: bool = false,

    /// Control handling of newline-delimited / multiple top-level JSON values.
    ndjson: NdjsonMode = .reject,

    /// Collect structured repair diagnostics up to `limits.max_diagnostics`.
    collect_diagnostics: bool = false,

    /// Hard resource bounds to protect against untrusted or adversarial input.
    limits: Limits = .{},
};

/// Byte range in the original input.
pub const Span = struct {
    start: usize,
    end: usize,
};

/// Category of repair performed.
pub const RepairKind = enum {
    strip_bom,
    strip_comment,
    strip_markdown_fence,
    strip_wrapper,
    normalize_whitespace,
    quote_key,
    quote_value,
    normalize_quote,
    escape_control_char,
    fix_escape,
    remove_trailing_comma,
    insert_missing_comma,
    insert_missing_colon,
    convert_python_literal,
    normalize_number,
    concatenate_string,
    wrap_ndjson,
    close_unterminated_string,
    close_unterminated_container,
};

/// Bounded diagnostic record describing a single repair without copying user data.
pub const Diagnostic = struct {
    kind: RepairKind,
    offset: usize,
    span: Span,
};

/// Metadata summarizing a repair operation.
pub const Summary = struct {
    /// True if any modification was applied to the input.
    repaired: bool = false,

    /// True if the input ended prematurely and required truncation handling.
    truncated: bool = false,

    /// True if missing closing delimiters (quotes, `]`, `}`) were synthesized.
    completed: bool = false,

    /// Total number of repair transformations applied.
    repair_count: usize = 0,

    /// Original input size in bytes.
    input_bytes: usize = 0,

    /// Repaired output size in bytes.
    output_bytes: usize = 0,

    /// True if more diagnostics occurred than `limits.max_diagnostics`.
    diagnostics_truncated: bool = false,
};

/// Owned result returned by `repairWithOptions`.
pub const Result = struct {
    allocator: std.mem.Allocator,
    output: []u8,
    summary: Summary,
    diagnostics: []Diagnostic,

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.output);
        if (self.diagnostics.len > 0) {
            self.allocator.free(self.diagnostics);
        }
        self.* = undefined;
    }
};

/// Complete error set for `mend`.
pub const Error = error{
    OutOfMemory,
    WriteFailed,
    EmptyInput,
    InvalidUtf8,
    UnexpectedToken,
    UnexpectedEndOfInput,
    ExpectedKey,
    ExpectedColon,
    ExpectedValue,
    InvalidNumber,
    InvalidEscape,
    InvalidLiteral,
    UnterminatedString,
    UnterminatedComment,
    TrailingTokens,
    InputTooLarge,
    OutputTooLarge,
    MaxDepthExceeded,
    MaxRepairsExceeded,
    StreamBufferExceeded,
};

test "default options are conservative and safe" {
    const opts: Options = .{};
    try std.testing.expectEqual(Policy.conservative, opts.policy);
    try std.testing.expect(!opts.allow_truncation);
    try std.testing.expectEqual(NdjsonMode.reject, opts.ndjson);
    try std.testing.expect(!opts.collect_diagnostics);
    try std.testing.expectEqual(@as(usize, 128), opts.limits.max_depth);
}
