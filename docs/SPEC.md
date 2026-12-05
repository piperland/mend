# Repair Behavior Specification

Every transformation performed by `mend` is deterministic, strictly outputs RFC 8259 UTF-8 JSON, and is categorized by `RepairKind`.

## Policy Levels

### 1. Conservative Policy (`.conservative`, default)
Deterministic syntactic fixes that do not guess intent or strip surrounding prose:

- **UTF-8 BOM** (`strip_bom`): Strips leading `EF BB BF`.
- **JavaScript Comments** (`strip_comment`): Strips `// ...` line comments and `/* ... */` block comments. Unterminated `/*` returns `error.UnterminatedComment` unless `allow_truncation = true`.
- **Nonstandard Whitespace** (`normalize_whitespace`): Recognizes `U+00A0`, `U+1680`, `U+2000..U+200A`, `U+2028`, `U+2029`, `U+202F`, `U+205F`, `U+3000`, `U+FEFF` outside strings.
- **Unquoted Object Keys** (`quote_key`): Wraps bare identifier/Unicode object keys in `"..."`.
- **Single & Typographic Quotes** (`normalize_quote`): Converts `'...'`, `“...”`, `‘...’`, `«...»`, `„...‟`, `‚...‛` delimiters to `"..."` and escapes literal inner `"`.
- **Control Characters in Strings** (`escape_control_char`): Escapes raw `0x00..0x1F` inside strings (`\n`, `\r`, `\t`, `\b`, `\f`, `\u00XX`).
- **Escape Recovery** (`fix_escape`): Converts `\'` to `'`, `\xHH` to `\u00HH`, validates UTF-16 surrogate pairs (`\uD800..DBFF` paired with `\uDC00..DFFF`, rejecting unpaired surrogates with `error.InvalidEscape`), and deterministically escapes non-hex `\u` / unknown `\c` sequences as `\\u` / `\\c` so no data is silently dropped.
- **Trailing & Missing Commas** (`remove_trailing_comma`, `insert_missing_comma`): Drops trailing commas before `}` or `]`, and inserts missing commas between consecutive object members or array elements.
- **Missing Colons** (`insert_missing_colon`): Inserts `:` after an object key only when the immediately following token unambiguously begins a JSON value.
- **Numeric Normalization** (`normalize_number`): Preserves exact numeric values while normalizing `+42` -> `42`, `.5` -> `0.5`, `5.` -> `5.0`, and redundant leading zeros (`007` -> `7`, `-00.5` -> `-0.5`).

### 2. Permissive Policy (`.permissive`, opt-in)
Enables all conservative rules plus:

- **Markdown Code Fences** (`strip_markdown_fence`): Extracts JSON from ` ```json ... ``` ` or ` ``` ... ``` `, stripping surrounding LLM prose.
- **Explicit Wrappers** (`strip_wrapper`): Strips JSONP wrappers (`callback({...});`) and leading/trailing prose surrounding a single unambiguous root `{...}` or `[...]`. If trailing prose or Markdown contains another `{`, `[`, or ` ``` ` block, `mend` returns `error.TrailingTokens` instead of silently discarding a second payload.
- **Python Literals** (`convert_python_literal`): Converts `True` -> `true`, `False` -> `false`, `None` -> `null`.
- **Unquoted String Values** (`quote_value`): Wraps bare unquoted values (bounded by `,`, `}`, `]`, newline, or comment) in `"..."`.
- **String Concatenation** (`concatenate_string`): Merges adjacent strings joined by `+` (`"a" + "b"` -> `"ab"`).

### 3. Truncation / Structural Completion (`allow_truncation = true`, opt-in)
- Closes unterminated strings at EOF (`close_unterminated_string`).
- Drops trailing commas immediately preceding EOF (`remove_trailing_comma`).
- Closes unclosed `[` and `{` containers in LIFO order (`close_unterminated_container`).
- Always sets `summary.truncated = true` and `summary.completed = true` so callers never mistake partial payloads for complete data.

### 4. NDJSON (`ndjson = .array`, opt-in)
- Wraps multiple top-level JSON values into a single JSON array (`wrap_ndjson`).

## Reference Compatibility Classification

Compared against `josdejong/jsonrepair` (ISC) and `mangiucugna/json_repair` (MIT):

- **Intentional conservative defaults**: Python literals, Markdown fences, unquoted string values, string concatenation, and truncation completion are disabled by default and require explicit opt-in.
- **Documented policy differences**:
  - Unlike Python `json_repair`, `mend` **never fabricates** `null` or `""` for missing object values (`{"a": 1, "b":}` returns `error.UnexpectedEndOfInput`), and never invents digits for truncated exponents (`1e` returns `error.InvalidNumber`).
  - Unlike Python's `json.loads()` fallback, `mend` preserves duplicate object keys and key ordering verbatim.
  - Unlike JS `jsonrepair` 3.15.0, `mend` deterministically normalizes leading `+` numeric prefixes (`+98.5` -> `98.5`) and enforces strict UTF-8 validation.
