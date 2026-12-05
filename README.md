# mend

A zero-dependency, streaming-native JSON repair library for Zig.

`mend` converts deterministically repairable malformed or truncated JSON into strictly valid RFC 8259 UTF-8 JSON while preserving already-valid JSON byte-for-byte.

## Why mend

Applications consuming LLM structured outputs, tool-call payloads, streaming AI responses, JSONC configurations, or unreliable external pipelines routinely encounter trailing commas, unquoted keys, single quotes, comments, Markdown fences, or cut-off streams. `mend` provides a small, hardened, Zig-native repair engine with:

- **Zero external runtime dependencies** and zero hidden global state.
- **Byte-preserving fast path**: valid UTF-8 JSON passes an allocation-free iterative validator and is returned untouched (preserving whitespace, key order, numeric formatting, string escapes, and duplicate keys).
- **Explicit repair policies**: conservative syntactic repair by default; permissive LLM wrapper recovery and truncation completion are opt-in and observable.
- **No silent data fabrication**: `mend` never invents missing object values, array elements, or numeric exponents.
- **True incremental streaming**: `StreamRepairer` processes arbitrary chunk boundaries (mid-UTF-8, mid-escape, mid-comment, mid-number) with strictly bounded lookahead memory (`O(max_depth + max_stream_buffer)`).
- **Hardened resource limits**: configurable bounds on input size, output size, nesting depth, repair count, diagnostics count, and streaming buffer size.

## Installation

Requires **Zig 0.17.1** or newer.

Fetch the package into `build.zig.zon`:

```sh
zig fetch --save https://github.com/piperland/mend/archive/refs/tags/v0.1.0.tar.gz
```

Wire the module in `build.zig`:

```zig
const mend_dep = b.dependency("mend", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("mend", mend_dep.module("mend"));
```

## Quickstart

```zig
const std = @import("std");
const mend = @import("mend");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // Conservative defaults: fixes deterministic syntax errors only.
    const repaired = try mend.repair(allocator, "{name: 'Alice', items: [1, 2, 3,],}");
    defer allocator.free(repaired);
    // -> {"name": "Alice", "items": [1, 2, 3]}
}
```

### Repair Policies & Diagnostics

```zig
var res = try mend.repairWithOptions(allocator, llm_output, .{
    .policy = .permissive,
    .allow_truncation = true,
    .collect_diagnostics = true,
    .limits = .{ .max_depth = 128 },
});
defer res.deinit();

if (res.summary.truncated) {
    // Caller explicitly knows structural completion closed cut-off delimiters.
}
for (res.diagnostics) |diag| {
    // diag.kind, diag.offset, diag.span (no copies of sensitive payload bytes)
}
```

### Streaming Repair

```zig
var out: std.Io.Writer.Allocating = .init(allocator);
defer out.deinit();

var stream = mend.StreamRepairer.init(allocator, &out.writer, .{
    .policy = .permissive,
    .allow_truncation = true,
});
defer stream.deinit();

try stream.feed("```json\n{tool: 'sear");
try stream.feed("ch', args: {q: 'zig', limit: 5, active: Tr");
try stream.feed("ue, items: [1, 2");
const summary = try stream.finish();
// out.written() -> {"tool": "search", "args": {"q": "zig", "limit": 5, "active": true, "items": [1, 2]}}
// summary.truncated == true, summary.completed == true
```

## Allocator Ownership & Errors

- `mend.repair(allocator, input)` returns a caller-owned `[]u8` allocated with `allocator`.
- `mend.repairWithOptions(allocator, input, options)` returns a `mend.Result`; call `res.deinit()` to free both `output` and `diagnostics`.
- `mend.repairToWriter(allocator, input, writer, options)` writes directly to `*std.Io.Writer` and uses **zero heap allocations** on the valid-JSON fast path.
- `mend.StreamRepairer` owns only its bounded internal stack, lookahead buffer, and optional diagnostics; call `stream.deinit()` to release them. Because bytes are streamed eagerly to `writer`, partial bytes may already be written before a later `feed()` or `finish()` error—never treat streamed output as a valid complete JSON document until `finish()` returns successfully.
- All resource-limit violations and unrepairable inputs return typed errors in `mend.Error` (`MaxDepthExceeded`, `InputTooLarge`, `OutputTooLarge`, `MaxRepairsExceeded`, `StreamBufferExceeded`, `InvalidUtf8`, `UnexpectedEndOfInput`, etc.) rather than panicking.

## Supported Repair Classes

| Repair Class | Conservative (default) | Permissive | Truncation (`allow_truncation`) |
| --- | --- | --- | --- |
| Valid UTF-8 JSON (byte-preserved) | Yes | Yes | Yes |
| UTF-8 BOM stripping | Yes | Yes | Yes |
| JS `//` and `/* */` comments | Yes | Yes | Yes |
| Unquoted object keys | Yes | Yes | Yes |
| Single & typographic quotes | Yes | Yes | Yes |
| Trailing & missing commas | Yes | Yes | Yes |
| Unambiguous missing colons | Yes | Yes | Yes |
| Unescaped control chars & deterministic escapes | Yes | Yes | Yes |
| Nonstandard Unicode whitespace | Yes | Yes | Yes |
| Numeric prefix/suffix normalization (`+1`, `.5`, `5.`, `007`) | Yes | Yes | Yes |
| Markdown code fences (` ```json ... ``` `) | No | Yes | Yes (with permissive) |
| Explicit JSONP / prose wrappers | No | Yes | Yes (with permissive) |
| Python literals (`True`, `False`, `None`) | No | Yes | Yes (with permissive) |
| Unquoted string values & string concatenation | No | Yes | Yes (with permissive) |
| Newline-delimited JSON (`ndjson = .array`) | Opt-in | Opt-in | Opt-in |
| Unterminated strings & missing `]`/`}` at EOF | No | No | Yes |

### Unsupported & Ambiguous Cases

`mend` deliberately returns an error instead of guessing or fabricating data for:

- Missing object values (e.g. `{"a": 1, "b":}` or `{"a": 1, "b"` at EOF).
- Truncated numeric exponents (`1e`, `1e+`) or bare signs/dots (`-`, `.`, `1.2.3`).
- Invalid UTF-8 byte sequences (overlong encodings, UTF-8 surrogates, invalid lead/continuation bytes).
- Truncated backslash escape at EOF (`"abc\`) or unpaired UTF-16 surrogate escapes (`\uD800`, `\uDC00`).
- Ambiguous multi-payload prose or multiple fenced JSON blocks (e.g. `Option 1: {"a": 1} Option 2: {"b": 2}` or `Note [1]: {"a": 1}`).
- JavaScript non-JSON identifiers (`undefined`, `NaN`, `Infinity`) in conservative mode.

See [docs/SPEC.md](docs/SPEC.md) for the complete repair policy specification.

## Security Considerations

`mend` repairs **JSON syntax only**. It does not authenticate inputs, validate application schemas, make repaired payloads trustworthy, or eliminate downstream injection vulnerabilities. Always validate repaired JSON against an application schema and configure `Options.limits` appropriately when processing untrusted inputs. See [SECURITY.md](SECURITY.md).

## Performance

Measured on Linux x86_64 (Intel Xeon Platinum 8481C, Zig 0.17.1 `-Doptimize=ReleaseFast`) on a 1 MiB fixture:

| Implementation | Valid JSON (1 MiB) | Malformed JSON (1 MiB) | Internal Allocator Peak (100 MiB Stream) |
| --- | --- | --- | --- |
| `mend` (fast path / whole-input) | 522.4 MiB/s (1.91 ms) | 157.1 MiB/s (6.36 ms) | — |
| `mend` (`StreamRepairer`, 4 KiB chunks) | — | 165.1 MiB/s (6.06 ms) | 6.25 KiB |
| Zig `std.json.Scanner.validate` | 440.5 MiB/s (2.27 ms) | — | — |
| Python `json-repair` 0.64.10 | 45.4 MiB/s (22.01 ms) | 0.7 MiB/s (1,522 ms) | — |
| Node.js `jsonrepair` 3.15.0 | 9.5 MiB/s (105.53 ms) | 0.2 MiB/s (6,295 ms) | — |

Note: `StreamRepairer`'s 6.25 KiB figure measures its internal heap allocator peak via `CountingAllocator` (excluding caller stack buffers and OS process RSS). Python `json-repair` parses into Python objects and re-serializes via `json.dumps()`, whereas `mend` and Node.js `jsonrepair` perform direct byte/string repair without AST materialization. See [docs/BENCHMARKS.md](docs/BENCHMARKS.md) for full 128 B – 100 MiB tables, methodology, fixture hashes, and reproduction commands.

## Platform Compatibility

- **Executed & tested natively in CI**: Linux (`ubuntu-latest`), macOS (`macos-latest`), and Windows (`windows-latest`) across `Debug`, `ReleaseSafe`, `ReleaseFast`, and runnable examples.
- **Cross-compilation verified**: `x86_64-linux`, `aarch64-linux`, `x86_64-windows`, `aarch64-macos`, `x86_64-macos`, and `wasm32-freestanding` (library module).

## Documentation

- [API Reference](docs/API.md)
- [Architecture Overview](docs/ARCHITECTURE.md)
- [Repair Behavior Specification](docs/SPEC.md)
- [Benchmarks & Reproduction](docs/BENCHMARKS.md)
- [Contributing](CONTRIBUTING.md)
- [Security Policy](SECURITY.md)
- [Changelog](CHANGELOG.md)

## License

MIT License — see [LICENSE](LICENSE).
