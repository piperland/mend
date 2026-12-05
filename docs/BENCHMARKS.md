# Benchmarks & Performance Qualification

## Environment

- **CPU**: Intel Xeon Platinum 8481C (x86_64, 2 vCPUs)
- **OS**: Linux 6.12.105+ x86_64
- **Zig**: 0.17.1 (`-Doptimize=ReleaseFast`)
- **Node.js**: v18.20.4 (`jsonrepair` 3.15.0)
- **Python**: 3.11.2 (`json-repair` 0.64.10)

All timings exclude process startup and measure in-process execution loops. Allocation counts and peak live bytes for Zig are measured via a custom `CountingAllocator` and represent **library-internal heap allocator consumption** (not total OS process RSS, which also includes the executable image, caller stack buffers such as the 4 KiB writer buffer, and runtime overhead).

### Cross-Language Comparability Notes

- **`mend` (`repairWithOptions`)**: Validates already-valid UTF-8 JSON in a single pass and returns a byte-preserved duplicate; on malformed JSON, performs direct byte-to-byte repair without constructing an AST.
- **Node.js `jsonrepair` 3.15.0**: Performs direct string-to-string repair without AST construction or a separate `JSON.parse` validation pass.
- **Python `json-repair` 0.64.10 (`repair_json`)**: Parses input into Python objects (via `json.loads()` on valid JSON or its repair parser on malformed JSON) and re-serializes via `json.dumps()`. Its timings therefore include full object materialization and serialization overhead absent from `mend` and Node.js `jsonrepair`.

## Reproduction Commands

```sh
# Native Zig benchmarks (128 B to 100 MiB)
zig build bench -Doptimize=ReleaseFast

# Cross-language comparisons (requires npm `jsonrepair` and pip `json-repair`)
node bench/compare.mjs
python3 bench/compare.py
```

## Native Zig Scaling (128 B – 100 MiB)

| Workload | 128 B | 1 KiB | 10 KiB | 100 KiB | 1 MiB | 10 MiB | 100 MiB | Allocs/op (100 MiB) | Internal Allocator Peak (100 MiB) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `mend` valid fast path | 534.2 MiB/s | 629.6 MiB/s | 656.9 MiB/s | 520.1 MiB/s | 522.4 MiB/s | 466.8 MiB/s | 470.1 MiB/s | 1 | 100.0 MiB |
| `std.json.Scanner.validate` | 406.8 MiB/s | 446.6 MiB/s | 458.1 MiB/s | 381.3 MiB/s | 440.5 MiB/s | 439.3 MiB/s | 443.0 MiB/s | 1 | 129 B |
| `mend` malformed repair | 127.5 MiB/s | 174.7 MiB/s | 179.0 MiB/s | 163.4 MiB/s | 157.1 MiB/s | 156.7 MiB/s | 158.4 MiB/s | 2 | 150.0 MiB |
| `mend` `StreamRepairer` (4 KiB) | 151.3 MiB/s | 163.1 MiB/s | 166.3 MiB/s | 166.0 MiB/s | 165.1 MiB/s | 166.7 MiB/s | 167.1 MiB/s | 2 | **6.25 KiB** |

Additional microbenchmarks:
- **Deep nesting (depth 100, malformed)**: `3.52 µs` (`109.9 MiB/s`, 2 allocs, 866 B peak).
- **Adversarial invalid input (10 KiB)**: `0.07 µs` fail-fast rejection.

## Cross-Language Comparison (Identical Fixtures)

### Valid JSON

| Size | SHA-256 Prefix | `mend` (Zig) | `std.json.validate` | `json-repair` (Python 0.64.10) | `jsonrepair` (JS 3.15.0) |
| --- | --- | --- | --- | --- | --- |
| 128 B | `e18146016ec5` | 0.19 µs (534.2 MiB/s) | 0.25 µs (406.8 MiB/s) | 4.54 µs (22.3 MiB/s) | 73.88 µs (1.4 MiB/s) |
| 1 KiB | `ee15bde79f80` | 1.43 µs (629.6 MiB/s) | 2.02 µs (446.6 MiB/s) | 19.48 µs (46.3 MiB/s) | 66.44 µs (13.6 MiB/s) |
| 10 KiB | `bb0d44384544` | 14.79 µs (656.9 MiB/s) | 21.20 µs (458.1 MiB/s) | 163.96 µs (59.2 MiB/s) | 633.13 µs (15.3 MiB/s) |
| 100 KiB | `65d5ae337c7d` | 187.71 µs (520.1 MiB/s) | 256.08 µs (381.3 MiB/s) | 1,925 µs (50.7 MiB/s) | 6,555 µs (14.9 MiB/s) |
| 1 MiB | `9422cf41723d` | 1,914 µs (522.4 MiB/s) | 2,270 µs (440.5 MiB/s) | 22,011 µs (45.4 MiB/s) | 105,530 µs (9.5 MiB/s) |

### Malformed JSON

| Size | SHA-256 Prefix | `mend` Whole-Input | `mend` Stream (4 KiB) | `json-repair` (Python 0.64.10) | `jsonrepair` (JS 3.15.0) |
| --- | --- | --- | --- | --- | --- |
| 128 B | `7aed97fe57b4` | 0.74 µs (127.5 MiB/s) | 0.62 µs (151.3 MiB/s) | 156.74 µs (0.6 MiB/s) | 76.31 µs (1.2 MiB/s) |
| 1 KiB | `80497d89626c` | 5.36 µs (174.7 MiB/s) | 5.74 µs (163.1 MiB/s) | 1,371 µs (0.7 MiB/s) | 105.85 µs (8.8 MiB/s) |
| 10 KiB | `e4708e65f12c` | 54.30 µs (179.0 MiB/s) | 58.44 µs (166.3 MiB/s) | 14,003 µs (0.7 MiB/s) | 847.73 µs (11.5 MiB/s) |
| 100 KiB | `d28eecf15fb0` | 597.10 µs (163.4 MiB/s) | 587.90 µs (166.0 MiB/s) | 145,632 µs (0.7 MiB/s) | 16,527 µs (5.9 MiB/s) |
| 1 MiB | `7f99adffc7de` | 6,364 µs (157.1 MiB/s) | 6,057 µs (165.1 MiB/s) | 1,522,334 µs (0.7 MiB/s) | 6,294,569 µs (0.2 MiB/s) |
