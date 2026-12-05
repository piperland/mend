# Changelog

All notable changes to `mend` are documented in this file.

## [0.1.0] - 2026-12-05

### Added
- Zero-dependency Zig 0.17.1 JSON repair library (`mend`).
- Allocation-free iterative RFC 8259 validator (`isValidJson`) and byte-preserving fast path for valid JSON.
- Iterative whole-input repair engine (`repair`, `repairWithOptions`, `repairToWriter`) with explicit `.conservative` (default) and `.permissive` policies, opt-in truncation completion (`allow_truncation`), and NDJSON array wrapping (`ndjson = .array`).
- Bounded, opt-in repair diagnostics (`Diagnostic`, `RepairKind`, `Summary`) without copying user payload data.
- True incremental streaming repairer (`StreamRepairer`) with `O(1)` read cursor and strictly bounded lookahead memory.
- Configurable resource limits (`Limits`) guarding input size, output size, nesting depth, repair count, diagnostics count, and streaming buffer size.
- Minimal `mend` CLI for repair, streaming, validation, and diagnostic inspection.
- Unit, integration, compatibility, property-based, allocation-failure, regression, and 1.5M-input fuzzing suites.
- Reproducible native and cross-language benchmark suites.
