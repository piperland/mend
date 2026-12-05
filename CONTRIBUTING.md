# Contributing to mend

Thank you for your interest in contributing to `mend`.

## Development Requirements

- Zig 0.17.1 (pinned in `build.zig.zon`)
- Zero external runtime dependencies for the core library

## Local Validation

Before opening a pull request, run:

```sh
zig fmt --check build.zig build.zig.zon src tests bench examples
zig build test
zig build test -Doptimize=ReleaseSafe
zig build test -Doptimize=ReleaseFast
zig build examples
zig build fuzz -Doptimize=ReleaseSafe -- --iterations 100000
```

## Guidelines

- Every bug fix must include a minimized regression test in `tests/regression.zig`.
- Every new repair transformation must have a documented policy classification in `docs/SPEC.md` and pass strict `std.json.Scanner.validate` and idempotency checks.
- Do not introduce silent semantic data fabrication or break byte-for-byte preservation of valid JSON.
