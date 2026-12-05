# Security Policy

## Scope

`mend` repairs malformed JSON syntax into RFC 8259 UTF-8 JSON. It does **not**:

- Authenticate or verify the trustworthiness of input data.
- Validate application-level schemas, types, or business invariants.
- Sanitize strings against SQL, HTML, shell, or prompt injection.

## Hardening & Resource Limits

When processing untrusted input, configure `Options.limits` explicitly:

- `max_input_bytes`: caps total accepted input bytes.
- `max_output_bytes`: prevents output amplification attacks.
- `max_depth`: bounds container nesting without recursion.
- `max_repairs`: caps transformation work on pathological inputs.
- `max_diagnostics`: caps diagnostic memory overhead.
- `max_stream_buffer`: caps streaming lookahead memory.

## Reporting a Vulnerability

Please report security issues privately via GitHub Security Advisories on `piperland/mend` rather than opening a public issue. Include a minimal reproducing input, `Options` configuration, Zig version, and target platform.
