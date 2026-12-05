# Architecture Overview

`mend` is structured as a small, zero-dependency, iterative byte-oriented parser and emitter. It intentionally avoids AST construction, regular-expression engines, recursion, and hidden global state.

## Modules

- `src/options.zig`: Public configuration, resource limits, summary metadata, diagnostics, and error set.
- `src/utf8.zig`: Strict RFC 3629 UTF-8 decoding and classification of nonstandard Unicode whitespace and typographic quotation marks.
- `src/validate.zig`: Allocation-free iterative RFC 8259 validator using a 512-byte stack bitset (up to 4096 nesting levels with zero heap allocations).
- `src/repair.zig`: Whole-input iterative state-machine repair engine with byte-preserving fast path.
- `src/stream.zig`: True incremental streaming repairer (`StreamRepairer`) with bounded lookahead and `O(1)` read-cursor consumption.
- `src/main.zig`: Optional thin CLI wrapper around the library module.

## Fast Path for Valid JSON

Before allocating a repair buffer, `repair`, `repairWithOptions`, and `repairToWriter` execute `validate.validate(input, opts.limits.max_depth)`. If the input is already strictly valid RFC 8259 UTF-8 JSON:

1. `repairToWriter` writes the original slice directly to the caller's writer with **0 heap allocations**.
2. `repair` / `repairWithOptions` return an exact `allocator.dupe(u8, input)` with `repaired = false`, preserving whitespace, key ordering, numeric formatting, escapes, and duplicate keys byte-for-byte.

## Streaming Buffering & Complexity Guarantees

`StreamRepairer` emits repaired bytes directly to `*std.Io.Writer` as chunks arrive:

- **Strings**: Streamed directly byte-by-byte / ASCII-run-by-run. Only an incomplete multi-byte UTF-8 sequence (at most 3 bytes) or incomplete escape (`\`, `\uXXXX`, `\xHH` — at most 5 bytes) is held across chunk boundaries. Multi-megabyte strings never accumulate in RAM.
- **Comments**: Discarded on the fly; at most 1 byte (`/` or `*`) is retained across chunk boundaries.
- **Trailing commas**: Tracked via a single boolean flag (`pending_array_comma` / `.object_key` state) with zero buffered bytes.
- **Numbers, unquoted keys, and unquoted values**: Buffered only for the duration of the current scalar token, strictly bounded by `limits.max_stream_buffer` (default 64 KiB). Exceeding this limit returns `error.StreamBufferExceeded`.
- **NDJSON (`.ndjson = .array`)**: The first top-level value is buffered up to `max_stream_buffer` to decide whether to emit a wrapping `[` (when a second value arrives) or emit a single value unmodified. If the first value exceeds `max_stream_buffer`, it is flushed directly as a single value; a subsequent second top-level value then returns `error.StreamBufferExceeded`.
- **Memory complexity**: `O(max_depth + max_stream_buffer)`, independent of total document size. Benchmarked at **6,401 bytes internal heap allocator peak** (measured via `CountingAllocator`, excluding caller stack buffers and OS process RSS) while streaming a **100 MiB** malformed JSON payload.
- **Eager emission & failure contract**: Because `StreamRepairer` flushes bytes incrementally without buffering the whole document, partial output may already be written to `writer` prior to a subsequent syntax, UTF-8, or resource-limit error. Downstream consumers must stage or discard streamed output if `feed()` or `finish()` fails and only treat the stream as a valid complete JSON document after `finish()` returns `Summary`.
- **Time complexity**: `O(N)` linear in input bytes, using an `O(1)` read cursor (`pending_head`) that avoids per-token buffer shifting.
