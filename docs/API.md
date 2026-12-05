# Public API Reference

All public declarations are exported from the root module `@import("mend")`.

## Functions

### `repair`
```zig
pub fn repair(allocator: std.mem.Allocator, input: []const u8) Error![]u8
```
Repairs `input` using default conservative `Options{}`. Caller owns the returned slice and must free it with `allocator`. Already-valid UTF-8 JSON returns an exact byte-for-byte duplicate of `input`.

### `repairWithOptions`
```zig
pub fn repairWithOptions(allocator: std.mem.Allocator, input: []const u8, opts: Options) Error!Result
```
Repairs `input` under `opts`, returning an owned `Result` containing `output`, `summary`, and `diagnostics`. Always call `result.deinit()`.

### `repairToWriter`
```zig
pub fn repairToWriter(
    allocator: std.mem.Allocator,
    input: []const u8,
    writer: *std.Io.Writer,
    opts: Options,
) Error!Summary
```
Repairs `input` and writes repaired bytes to `writer`. On the valid-JSON fast path, `repairToWriter` performs **zero heap allocations**.

### `isValidJson`
```zig
pub fn isValidJson(input: []const u8, max_depth: usize) bool
```
Allocation-free, iterative strict RFC 8259 UTF-8 JSON syntax validator bounded by `max_depth`.

## Streaming Interface

### `StreamRepairer`
```zig
pub const StreamRepairer = struct {
    pub fn init(allocator: std.mem.Allocator, writer: *std.Io.Writer, opts: Options) StreamRepairer;
    pub fn deinit(self: *StreamRepairer) void;
    pub fn feed(self: *StreamRepairer, chunk: []const u8) Error!void;
    pub fn finish(self: *StreamRepairer) Error!Summary;
    pub fn diagnostics(self: *const StreamRepairer) []const Diagnostic;
    pub fn currentSummary(self: *const StreamRepairer) Summary;
};
```
- `feed(chunk)` accepts arbitrary byte chunks without prematurely closing open strings or containers.
- `finish()` signals EOF, flushes pending lookahead tokens, and performs structural completion only when `opts.allow_truncation == true`.
- **Error & partial-output contract**: `StreamRepairer` writes repaired bytes eagerly to `writer` to keep memory bounded. If a later `feed()` or `finish()` call returns an error, partial bytes may already have been emitted to `writer`. Callers **must not** treat streamed output as a valid, complete JSON document until `finish()` succeeds.
- Independent `StreamRepairer` instances share no global state and are safe for concurrent use across threads.

## Types

- `Policy`: `.conservative` (default), `.permissive`.
- `NdjsonMode`: `.reject` (default), `.array`.
- `Limits`:
  - `max_input_bytes: usize = 16 * 1024 * 1024`
  - `max_output_bytes: usize = 32 * 1024 * 1024`
  - `max_depth: usize = 128`
  - `max_repairs: usize = 100_000`
  - `max_diagnostics: usize = 1024`
  - `max_stream_buffer: usize = 64 * 1024`
- `Options`: `.policy`, `.allow_truncation`, `.ndjson`, `.collect_diagnostics`, `.limits`.
- `Summary`: `.repaired`, `.truncated`, `.completed`, `.repair_count`, `.input_bytes`, `.output_bytes`, `.diagnostics_truncated`.
- `Diagnostic`: `.kind: RepairKind`, `.offset: usize`, `.span: Span` (never copies input payload bytes).
- `Result`: `.allocator`, `.output: []u8`, `.summary: Summary`, `.diagnostics: []Diagnostic`, `deinit()`.
- `Error`: `OutOfMemory`, `WriteFailed`, `EmptyInput`, `InvalidUtf8`, `UnexpectedToken`, `UnexpectedEndOfInput`, `ExpectedKey`, `ExpectedColon`, `ExpectedValue`, `InvalidNumber`, `InvalidEscape`, `InvalidLiteral`, `UnterminatedString`, `UnterminatedComment`, `TrailingTokens`, `InputTooLarge`, `OutputTooLarge`, `MaxDepthExceeded`, `MaxRepairsExceeded`, `StreamBufferExceeded`.
