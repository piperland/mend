# Release Notes — v0.1.0

Initial production release of `mend`, a zero-dependency, streaming-native JSON repair library for Zig 0.17.1.

## Highlights

- **Byte-Preserving Fast Path**: Valid UTF-8 JSON is validated in a single allocation-free iterative pass (~522 MiB/s at 1 MiB) and returned untouched.
- **Deterministic Repair Engine**: Supports conservative syntactic repairs by default, with explicit opt-in policies for LLM wrappers (Markdown fences, JSONP, Python literals, unquoted values, concatenated strings), NDJSON, and truncated-output completion.
- **True Bounded Streaming**: `StreamRepairer` handles arbitrary chunk boundaries at ~167 MiB/s with 6.25 KiB internal heap allocator peak on a 100 MiB stream (streamed output must only be treated as complete after `finish()` succeeds).
- **Hardened & Verified**: Validated across unit, integration, compatibility, property-based, OOM (`checkAllAllocationFailures`), and 1,500,000-input fuzzing runs with zero failures.
