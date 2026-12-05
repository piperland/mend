const std = @import("std");
const options = @import("options.zig");
const utf8 = @import("utf8.zig");
const validate = @import("validate.zig");

const Options = options.Options;
const Summary = options.Summary;
const Result = options.Result;
const Diagnostic = options.Diagnostic;
const RepairKind = options.RepairKind;
const Error = options.Error;

const Container = enum {
    object,
    array,
};

const State = enum {
    value,
    object_key_or_end,
    object_key,
    object_colon,
    object_comma_or_end,
    array_value_or_end,
    array_comma_or_end,
    eof,
};

const WrapperKind = enum {
    none,
    markdown_fence,
    jsonp,
    prose,
};

const QuoteDelimiter = union(enum) {
    double,
    single,
    typographic_double,
    typographic_single,
};

/// Repairs `input` using default conservative options and returns an owned slice.
pub fn repair(allocator: std.mem.Allocator, input: []const u8) Error![]u8 {
    const res = try repairWithOptions(allocator, input, .{});
    if (res.diagnostics.len > 0) {
        allocator.free(res.diagnostics);
    }
    return res.output;
}

/// Repairs `input` with configurable options and returns an owned `Result`
/// containing the repaired bytes, summary metadata, and optional diagnostics.
pub fn repairWithOptions(
    allocator: std.mem.Allocator,
    input: []const u8,
    opts: Options,
) Error!Result {
    if (input.len > opts.limits.max_input_bytes) return error.InputTooLarge;
    if (input.len == 0) return error.EmptyInput;

    // Byte-preserving fast path for already-valid UTF-8 JSON.
    switch (validate.validate(input, opts.limits.max_depth)) {
        .depth_exceeded => return error.MaxDepthExceeded,
        .valid => {
            if (input.len > opts.limits.max_output_bytes) return error.OutputTooLarge;
            const out = try allocator.dupe(u8, input);
            return .{
                .allocator = allocator,
                .output = out,
                .summary = .{
                    .repaired = false,
                    .truncated = false,
                    .completed = false,
                    .repair_count = 0,
                    .input_bytes = input.len,
                    .output_bytes = out.len,
                    .diagnostics_truncated = false,
                },
                .diagnostics = &.{},
            };
        },
        .invalid => {},
    }

    var out_buf: std.ArrayList(u8) = .empty;
    errdefer out_buf.deinit(allocator);
    try out_buf.ensureTotalCapacity(allocator, @min(input.len, opts.limits.max_output_bytes));

    var diags: std.ArrayList(Diagnostic) = .empty;
    errdefer diags.deinit(allocator);

    var engine = Engine.init(allocator, input, opts, &out_buf, &diags);
    defer engine.deinit();

    const summary = try engine.run();

    const output = try out_buf.toOwnedSlice(allocator);
    errdefer allocator.free(output);

    const diagnostics = try diags.toOwnedSlice(allocator);

    return .{
        .allocator = allocator,
        .output = output,
        .summary = summary,
        .diagnostics = diagnostics,
    };
}

/// Repairs `input` and writes the repaired JSON directly to `writer`.
pub fn repairToWriter(
    allocator: std.mem.Allocator,
    input: []const u8,
    writer: *std.Io.Writer,
    opts: Options,
) Error!Summary {
    if (input.len > opts.limits.max_input_bytes) return error.InputTooLarge;
    if (input.len == 0) return error.EmptyInput;

    // Zero-allocation byte-preserving fast path when writing directly to a writer.
    switch (validate.validate(input, opts.limits.max_depth)) {
        .depth_exceeded => return error.MaxDepthExceeded,
        .valid => {
            if (input.len > opts.limits.max_output_bytes) return error.OutputTooLarge;
            writer.writeAll(input) catch return error.WriteFailed;
            return .{
                .repaired = false,
                .truncated = false,
                .completed = false,
                .repair_count = 0,
                .input_bytes = input.len,
                .output_bytes = input.len,
                .diagnostics_truncated = false,
            };
        },
        .invalid => {},
    }

    var res = try repairWithOptions(allocator, input, opts);
    defer res.deinit();

    writer.writeAll(res.output) catch return error.WriteFailed;
    return res.summary;
}

const Engine = struct {
    allocator: std.mem.Allocator,
    input: []const u8,
    opts: Options,
    out: *std.ArrayList(u8),
    diags: *std.ArrayList(Diagnostic),
    frames: std.ArrayList(Container),
    pos: usize,
    state: State,
    summary: Summary,
    wrapper: WrapperKind,
    ndjson_wrapped: bool,
    pending_array_comma: bool,

    fn init(
        allocator: std.mem.Allocator,
        input: []const u8,
        opts: Options,
        out: *std.ArrayList(u8),
        diags: *std.ArrayList(Diagnostic),
    ) Engine {
        return .{
            .allocator = allocator,
            .input = input,
            .opts = opts,
            .out = out,
            .diags = diags,
            .frames = .empty,
            .pos = 0,
            .state = .value,
            .summary = .{
                .input_bytes = input.len,
            },
            .wrapper = .none,
            .ndjson_wrapped = false,
            .pending_array_comma = false,
        };
    }

    fn deinit(self: *Engine) void {
        self.frames.deinit(self.allocator);
    }

    fn recordRepair(self: *Engine, kind: RepairKind, start: usize, end: usize) Error!void {
        self.summary.repaired = true;
        self.summary.repair_count += 1;
        if (self.summary.repair_count > self.opts.limits.max_repairs) {
            return error.MaxRepairsExceeded;
        }
        if (self.opts.collect_diagnostics) {
            if (self.diags.items.len < self.opts.limits.max_diagnostics) {
                try self.diags.append(self.allocator, .{
                    .kind = kind,
                    .offset = start,
                    .span = .{ .start = start, .end = end },
                });
            } else {
                self.summary.diagnostics_truncated = true;
            }
        }
    }

    fn emitByte(self: *Engine, b: u8) Error!void {
        if (self.out.items.len + 1 > self.opts.limits.max_output_bytes) {
            return error.OutputTooLarge;
        }
        try self.out.append(self.allocator, b);
    }

    fn emitSlice(self: *Engine, s: []const u8) Error!void {
        if (s.len == 0) return;
        if (self.out.items.len > self.opts.limits.max_output_bytes or
            s.len > self.opts.limits.max_output_bytes - self.out.items.len)
        {
            return error.OutputTooLarge;
        }
        try self.out.appendSlice(self.allocator, s);
    }

    fn pushFrame(self: *Engine, frame: Container) Error!void {
        if (self.frames.items.len >= self.opts.limits.max_depth) {
            return error.MaxDepthExceeded;
        }
        try self.frames.append(self.allocator, frame);
    }

    fn afterValueState(self: *const Engine) State {
        if (self.frames.items.len == 0) return .eof;
        return switch (self.frames.items[self.frames.items.len - 1]) {
            .object => .object_comma_or_end,
            .array => .array_comma_or_end,
        };
    }

    /// Skips ASCII whitespace, nonstandard Unicode whitespace, and JS comments.
    /// Returns true if any whitespace was skipped.
    fn skipTrivia(self: *Engine, emit_ws: bool) Error!bool {
        var saw_ws = false;
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            if (utf8.isJsonWhitespace(b)) {
                if (emit_ws) try self.emitByte(b);
                self.pos += 1;
                saw_ws = true;
                continue;
            }
            if (b == '/' and self.pos + 1 < self.input.len) {
                const next = self.input[self.pos + 1];
                if (next == '/') {
                    const start = self.pos;
                    self.pos += 2;
                    while (self.pos < self.input.len and self.input[self.pos] != '\n' and self.input[self.pos] != '\r') {
                        const dec = utf8.decode(self.input[self.pos..]) catch return error.InvalidUtf8;
                        self.pos += dec.len;
                    }
                    try self.recordRepair(.strip_comment, start, self.pos);
                    saw_ws = true;
                    continue;
                } else if (next == '*') {
                    const start = self.pos;
                    self.pos += 2;
                    var closed = false;
                    while (self.pos < self.input.len) {
                        if (self.input[self.pos] == '*' and self.pos + 1 < self.input.len and self.input[self.pos + 1] == '/') {
                            self.pos += 2;
                            closed = true;
                            break;
                        }
                        const dec = utf8.decode(self.input[self.pos..]) catch return error.InvalidUtf8;
                        self.pos += dec.len;
                    }
                    if (!closed) {
                        if (!self.opts.allow_truncation) return error.UnterminatedComment;
                        self.summary.truncated = true;
                    }
                    try self.recordRepair(.strip_comment, start, self.pos);
                    saw_ws = true;
                    continue;
                }
            }
            if (b >= 0x80) {
                const dec = utf8.decode(self.input[self.pos..]) catch return error.InvalidUtf8;
                if (utf8.isNonstandardWhitespace(dec.cp)) {
                    const start = self.pos;
                    self.pos += dec.len;
                    try self.recordRepair(.normalize_whitespace, start, self.pos);
                    if (emit_ws) try self.emitByte(' ');
                    saw_ws = true;
                    continue;
                }
            }
            break;
        }
        return saw_ws;
    }

    fn stripLeadingWrappers(self: *Engine) Error!void {
        // 1. UTF-8 BOM
        if (utf8.hasBom(self.input[self.pos..])) {
            const start = self.pos;
            self.pos += 3;
            try self.recordRepair(.strip_bom, start, self.pos);
        }

        _ = try self.skipTrivia(false);
        if (self.pos >= self.input.len) return error.EmptyInput;

        if (self.opts.policy != .permissive) return;

        // 2. Direct Markdown code fence at start: ```[lang]\n
        if (self.matchFenceAt(self.pos)) |after_fence| {
            const start = self.pos;
            self.pos = after_fence;
            self.wrapper = .markdown_fence;
            try self.recordRepair(.strip_markdown_fence, start, self.pos);
            _ = try self.skipTrivia(false);
            return;
        }

        // 3. Prose preceding a Markdown code fence: e.g. "Here is the JSON:\n```json\n..."
        if (self.findMarkdownFenceStart(self.pos)) |after_fence| {
            const start = self.pos;
            self.pos = after_fence;
            self.wrapper = .markdown_fence;
            try self.recordRepair(.strip_markdown_fence, start, self.pos);
            _ = try self.skipTrivia(false);
            return;
        }

        // 4. Explicit JSONP wrapper: callback({...});
        if (self.matchJsonpWrapper(self.pos)) |after_paren| {
            const start = self.pos;
            self.pos = after_paren;
            self.wrapper = .jsonp;
            try self.recordRepair(.strip_wrapper, start, self.pos);
            _ = try self.skipTrivia(false);
            return;
        }

        // 5. Leading prose before a clear root container `{` or `[`
        if (self.findProsePrefixBeforeContainer(self.pos)) |container_pos| {
            const start = self.pos;
            self.pos = container_pos;
            self.wrapper = .prose;
            try self.recordRepair(.strip_wrapper, start, self.pos);
            return;
        }
    }

    fn matchFenceAt(self: *const Engine, idx: usize) ?usize {
        if (idx + 3 > self.input.len) return null;
        if (!std.mem.eql(u8, self.input[idx .. idx + 3], "```")) return null;
        var i = idx + 3;
        while (i < self.input.len and self.input[i] != '\n' and self.input[i] != '\r') : (i += 1) {
            // Fence info string should be short identifier/whitespace, not JSON braces
            if (self.input[i] == '{' or self.input[i] == '[') return i;
        }
        if (i < self.input.len and self.input[i] == '\r') i += 1;
        if (i < self.input.len and self.input[i] == '\n') i += 1;
        return i;
    }

    fn findMarkdownFenceStart(self: *const Engine, start: usize) ?usize {
        // Only search if current byte does not already look like a JSON container or string.
        const first = self.input[start];
        if (first == '{' or first == '[' or first == '"' or first == '\'') return null;
        const fence_rel = std.mem.indexOf(u8, self.input[start..], "```") orelse return null;
        const fence_idx = start + fence_rel;
        return self.matchFenceAt(fence_idx);
    }

    fn matchJsonpWrapper(self: *const Engine, start: usize) ?usize {
        var i = start;
        if (i >= self.input.len or !isIdentStart(self.input[i])) return null;
        while (i < self.input.len and (isIdentContinue(self.input[i]) or self.input[i] == '.')) : (i += 1) {}
        while (i < self.input.len and utf8.isJsonWhitespace(self.input[i])) : (i += 1) {}
        if (i >= self.input.len or self.input[i] != '(') return null;
        return i + 1;
    }

    fn findProsePrefixBeforeContainer(self: *const Engine, start: usize) ?usize {
        const first = self.input[start];
        if (first == '{' or first == '[' or first == '"' or first == '\'' or
            first == '-' or first == '+' or first == '.' or (first >= '0' and first <= '9'))
        {
            return null;
        }
        // Only treat as prose if there's whitespace (multiple words) or colon before `{` or `[`.
        var i = start;
        var saw_space_or_colon = false;
        while (i < self.input.len) : (i += 1) {
            const b = self.input[i];
            if (b == ' ' or b == '\t' or b == '\n' or b == '\r' or b == ':') {
                saw_space_or_colon = true;
            } else if ((b == '{' or b == '[') and saw_space_or_colon) {
                return i;
            }
        }
        return null;
    }

    fn run(self: *Engine) Error!Summary {
        try self.stripLeadingWrappers();
        if (self.pos >= self.input.len) return error.EmptyInput;

        while (true) {
            switch (self.state) {
                .value => {
                    _ = try self.skipTrivia(false);
                    if (self.pos >= self.input.len) {
                        if (self.frames.items.len > 0) {
                            // Inside an object after `:` with no value -> NEVER invent a value.
                            if (self.frames.items[self.frames.items.len - 1] == .object) {
                                return error.UnexpectedEndOfInput;
                            }
                            // Inside an array after trailing comma before EOF.
                            if (self.pending_array_comma and self.opts.allow_truncation) {
                                try self.recordRepair(.remove_trailing_comma, self.pos, self.pos);
                                self.pending_array_comma = false;
                                try self.closeOpenContainers();
                                break;
                            }
                            return error.UnexpectedEndOfInput;
                        }
                        return error.EmptyInput;
                    }

                    // Check for trailing comma before `]` inside array!
                    if (self.pending_array_comma) {
                        if (self.input[self.pos] == ']') {
                            try self.recordRepair(.remove_trailing_comma, self.pos, self.pos);
                            self.pending_array_comma = false;
                            try self.emitByte(']');
                            self.pos += 1;
                            _ = self.frames.pop();
                            self.state = self.afterValueState();
                            continue;
                        } else {
                            try self.emitSlice(", ");
                            self.pending_array_comma = false;
                        }
                    }

                    try self.parseValue();
                },
                .object_key_or_end => {
                    _ = try self.skipTrivia(false);
                    if (self.pos >= self.input.len) {
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        try self.closeOpenContainers();
                        break;
                    }
                    if (self.input[self.pos] == '}') {
                        try self.emitByte('}');
                        self.pos += 1;
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                        continue;
                    }
                    try self.parseObjectKey();
                    self.state = .object_colon;
                },
                .object_key => {
                    _ = try self.skipTrivia(false);
                    if (self.pos >= self.input.len) {
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        // Trailing comma before EOF in object: omit comma and close.
                        try self.recordRepair(.remove_trailing_comma, self.pos, self.pos);
                        try self.closeOpenContainers();
                        break;
                    }
                    if (self.input[self.pos] == '}') {
                        // Trailing comma before `}`: omit comma.
                        try self.recordRepair(.remove_trailing_comma, self.pos, self.pos);
                        try self.emitByte('}');
                        self.pos += 1;
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                        continue;
                    }
                    try self.emitSlice(", ");
                    try self.parseObjectKey();
                    self.state = .object_colon;
                },
                .object_colon => {
                    _ = try self.skipTrivia(false);
                    if (self.pos >= self.input.len) {
                        // Key with no colon/value at EOF -> never invent a value!
                        return error.UnexpectedEndOfInput;
                    }
                    if (self.input[self.pos] == ':') {
                        try self.emitSlice(": ");
                        self.pos += 1;
                        self.state = .value;
                    } else if (self.isUnambiguousValueStart(self.pos)) {
                        try self.recordRepair(.insert_missing_colon, self.pos, self.pos);
                        try self.emitSlice(": ");
                        self.state = .value;
                    } else {
                        return error.ExpectedColon;
                    }
                },
                .object_comma_or_end => {
                    _ = try self.skipTrivia(false);
                    if (self.pos >= self.input.len) {
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        try self.closeOpenContainers();
                        break;
                    }
                    const b = self.input[self.pos];
                    if (b == ',') {
                        self.pos += 1;
                        self.state = .object_key;
                    } else if (b == '}') {
                        try self.emitByte('}');
                        self.pos += 1;
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                    } else if (self.isObjectKeyStart(self.pos)) {
                        // Missing comma between object members.
                        try self.recordRepair(.insert_missing_comma, self.pos, self.pos);
                        try self.emitSlice(", ");
                        try self.parseObjectKey();
                        self.state = .object_colon;
                    } else {
                        return error.UnexpectedToken;
                    }
                },
                .array_value_or_end => {
                    _ = try self.skipTrivia(false);
                    if (self.pos >= self.input.len) {
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        try self.closeOpenContainers();
                        break;
                    }
                    if (self.input[self.pos] == ']') {
                        try self.emitByte(']');
                        self.pos += 1;
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                        continue;
                    }
                    self.state = .value;
                },
                .array_comma_or_end => {
                    _ = try self.skipTrivia(false);
                    if (self.pos >= self.input.len) {
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        try self.closeOpenContainers();
                        break;
                    }
                    const b = self.input[self.pos];
                    if (b == ',') {
                        self.pos += 1;
                        self.pending_array_comma = true;
                        self.state = .value;
                    } else if (b == ']') {
                        try self.emitByte(']');
                        self.pos += 1;
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                    } else if (self.isArrayValueStart(self.pos)) {
                        // Missing comma between array elements.
                        try self.recordRepair(.insert_missing_comma, self.pos, self.pos);
                        try self.emitSlice(", ");
                        self.state = .value;
                    } else {
                        return error.UnexpectedToken;
                    }
                },
                .eof => {
                    _ = try self.skipTrivia(false);
                    if (self.pos >= self.input.len) {
                        if (self.ndjson_wrapped) {
                            try self.emitByte(']');
                        }
                        break;
                    }

                    // Handle closing wrappers in permissive mode.
                    if (self.wrapper == .markdown_fence) {
                        if (self.pos + 3 <= self.input.len and std.mem.eql(u8, self.input[self.pos .. self.pos + 3], "```")) {
                            const start = self.pos;
                            const after_close = self.pos + 3;
                            // Reject ambiguous multi-block fenced outputs rather than silently discarding a second payload.
                            if (std.mem.indexOf(u8, self.input[after_close..], "```") != null) {
                                return error.TrailingTokens;
                            }
                            self.pos = self.input.len;
                            try self.recordRepair(.strip_markdown_fence, start, self.pos);
                            if (self.ndjson_wrapped) try self.emitByte(']');
                            break;
                        }
                    } else if (self.wrapper == .jsonp) {
                        if (self.input[self.pos] == ')') {
                            const start = self.pos;
                            self.pos += 1;
                            _ = try self.skipTrivia(false);
                            if (self.pos < self.input.len and self.input[self.pos] == ';') {
                                self.pos += 1;
                            }
                            _ = try self.skipTrivia(false);
                            if (self.pos == self.input.len) {
                                try self.recordRepair(.strip_wrapper, start, self.pos);
                                if (self.ndjson_wrapped) try self.emitByte(']');
                                break;
                            }
                            return error.TrailingTokens;
                        }
                    } else if (self.wrapper == .prose) {
                        const start = self.pos;
                        // Reject ambiguous trailing prose containing another JSON container or code fence.
                        if (containsContainerOrFence(self.input[start..])) {
                            return error.TrailingTokens;
                        }
                        self.pos = self.input.len;
                        try self.recordRepair(.strip_wrapper, start, self.pos);
                        if (self.ndjson_wrapped) try self.emitByte(']');
                        break;
                    }

                    // Handle NDJSON (.array mode): multiple top-level JSON values.
                    if (self.opts.ndjson == .array) {
                        if (!self.ndjson_wrapped) {
                            if (self.out.items.len + 1 > self.opts.limits.max_output_bytes) {
                                return error.OutputTooLarge;
                            }
                            try self.out.insert(self.allocator, 0, '[');
                            self.ndjson_wrapped = true;
                            try self.recordRepair(.wrap_ndjson, 0, self.pos);
                        }
                        try self.emitSlice(", ");
                        self.state = .value;
                        continue;
                    }

                    return error.TrailingTokens;
                },
            }
        }

        self.summary.output_bytes = self.out.items.len;
        return self.summary;
    }

    fn closeOpenContainers(self: *Engine) Error!void {
        self.summary.truncated = true;
        while (self.frames.items.len > 0) {
            const frame = self.frames.pop().?;
            const closing: u8 = switch (frame) {
                .object => '}',
                .array => ']',
            };
            try self.emitByte(closing);
            self.summary.completed = true;
            try self.recordRepair(.close_unterminated_container, self.pos, self.pos);
        }
    }

    fn parseValue(self: *Engine) Error!void {
        const b = self.input[self.pos];
        switch (b) {
            '{' => {
                try self.pushFrame(.object);
                try self.emitByte('{');
                self.pos += 1;
                self.state = .object_key_or_end;
            },
            '[' => {
                try self.pushFrame(.array);
                try self.emitByte('[');
                self.pos += 1;
                self.state = .array_value_or_end;
            },
            '"' => {
                try self.parseString(.double, true);
                self.state = self.afterValueState();
            },
            '\'' => {
                try self.parseString(.single, true);
                self.state = self.afterValueState();
            },
            '-', '+', '.', '0'...'9' => {
                try self.parseNumberOrUnquoted();
                self.state = self.afterValueState();
            },
            else => {
                if (b >= 0x80) {
                    const dec = utf8.decode(self.input[self.pos..]) catch return error.InvalidUtf8;
                    if (utf8.classifyTypographicQuote(dec.cp)) |tq| {
                        const delim: QuoteDelimiter = switch (tq) {
                            .double => .typographic_double,
                            .single => .typographic_single,
                        };
                        try self.parseString(delim, true);
                        self.state = self.afterValueState();
                        return;
                    }
                }
                try self.parseLiteralOrUnquotedValue();
                self.state = self.afterValueState();
            },
        }
    }

    fn parseObjectKey(self: *Engine) Error!void {
        const b = self.input[self.pos];
        if (b == '"') {
            try self.parseString(.double, false);
            return;
        }
        if (b == '\'') {
            try self.parseString(.single, false);
            return;
        }
        if (b >= 0x80) {
            const dec = utf8.decode(self.input[self.pos..]) catch return error.InvalidUtf8;
            if (utf8.classifyTypographicQuote(dec.cp)) |tq| {
                const delim: QuoteDelimiter = switch (tq) {
                    .double => .typographic_double,
                    .single => .typographic_single,
                };
                try self.parseString(delim, false);
                return;
            }
        }

        // Unquoted object key (supported in both conservative and permissive modes).
        if (!self.isUnquotedKeyStart(self.pos)) {
            return error.ExpectedKey;
        }
        const start = self.pos;
        try self.emitByte('"');
        while (self.pos < self.input.len) {
            const cur = self.input[self.pos];
            if (cur == ':' or cur == ',' or cur == '}' or cur == ']' or
                cur == '{' or cur == '[' or cur == '"' or cur == '\'' or
                cur == '/' or utf8.isJsonWhitespace(cur))
            {
                break;
            }
            if (cur < 0x20) return error.ExpectedKey;
            if (cur < 0x80) {
                if (cur == '\\') {
                    try self.emitSlice("\\\\");
                } else {
                    try self.emitByte(cur);
                }
                self.pos += 1;
            } else {
                const dec = utf8.decode(self.input[self.pos..]) catch return error.InvalidUtf8;
                if (utf8.isNonstandardWhitespace(dec.cp) or utf8.classifyTypographicQuote(dec.cp) != null) {
                    break;
                }
                try self.emitSlice(self.input[self.pos .. self.pos + dec.len]);
                self.pos += dec.len;
            }
        }
        if (self.pos == start) return error.ExpectedKey;
        try self.emitByte('"');
        try self.recordRepair(.quote_key, start, self.pos);
    }

    fn parseString(self: *Engine, initial_delim: QuoteDelimiter, allow_concat: bool) Error!void {
        var delim = initial_delim;
        const open_start = self.pos;
        const open_len = self.delimiterLen(delim, self.pos);
        self.pos += open_len;
        try self.emitByte('"');
        if (delim != .double) {
            try self.recordRepair(.normalize_quote, open_start, self.pos);
        }

        while (true) {
            while (self.pos < self.input.len) {
                const b = self.input[self.pos];

                // Check for closing delimiter.
                if (self.isClosingDelimiter(delim, self.pos)) |close_len| {
                    const close_start = self.pos;
                    self.pos += close_len;
                    if (delim != .double) {
                        try self.recordRepair(.normalize_quote, close_start, self.pos);
                    }

                    // Check for permissive string concatenation: "a" + "b"
                    if (allow_concat and self.opts.policy == .permissive) {
                        if (self.tryConsumeStringConcat()) |next_delim| {
                            delim = next_delim;
                            continue;
                        }
                    }

                    try self.emitByte('"');
                    return;
                }

                if (b == '\\') {
                    try self.parseEscape();
                } else if (b == '"') {
                    // Inside a single-quoted or typographic-quoted string, escape raw `"`.
                    try self.emitSlice("\\\"");
                    self.pos += 1;
                } else if (b < 0x20) {
                    try self.emitEscapedControlChar(b, self.pos);
                    self.pos += 1;
                } else if (b < 0x80) {
                    try self.emitByte(b);
                    self.pos += 1;
                } else {
                    const dec = utf8.decode(self.input[self.pos..]) catch return error.InvalidUtf8;
                    try self.emitSlice(self.input[self.pos .. self.pos + dec.len]);
                    self.pos += dec.len;
                }
            }

            // Reached EOF inside string.
            if (!self.opts.allow_truncation) return error.UnterminatedString;
            try self.emitByte('"');
            self.summary.truncated = true;
            self.summary.completed = true;
            try self.recordRepair(.close_unterminated_string, self.pos, self.pos);
            return;
        }
    }

    fn tryConsumeStringConcat(self: *Engine) ?QuoteDelimiter {
        const saved = self.pos;
        var i = self.pos;
        while (i < self.input.len and utf8.isJsonWhitespace(self.input[i])) : (i += 1) {}
        if (i >= self.input.len or self.input[i] != '+') return null;
        i += 1;
        while (i < self.input.len and utf8.isJsonWhitespace(self.input[i])) : (i += 1) {}
        if (i >= self.input.len) return null;

        const next_delim: QuoteDelimiter = switch (self.input[i]) {
            '"' => .double,
            '\'' => .single,
            else => blk: {
                if (self.input[i] >= 0x80) {
                    const dec = utf8.decode(self.input[i..]) catch return null;
                    if (utf8.classifyTypographicQuote(dec.cp)) |tq| {
                        break :blk switch (tq) {
                            .double => QuoteDelimiter.typographic_double,
                            .single => QuoteDelimiter.typographic_single,
                        };
                    }
                }
                return null;
            },
        };
        const len = self.delimiterLen(next_delim, i);
        self.pos = i + len;
        self.recordRepair(.concatenate_string, saved, self.pos) catch return null;
        return next_delim;
    }

    fn delimiterLen(self: *const Engine, delim: QuoteDelimiter, idx: usize) usize {
        return switch (delim) {
            .double, .single => 1,
            .typographic_double, .typographic_single => blk: {
                const dec = utf8.decode(self.input[idx..]) catch break :blk 1;
                break :blk dec.len;
            },
        };
    }

    fn isClosingDelimiter(self: *const Engine, delim: QuoteDelimiter, idx: usize) ?usize {
        const b = self.input[idx];
        return switch (delim) {
            .double => if (b == '"') 1 else null,
            .single => if (b == '\'') 1 else null,
            .typographic_double => blk: {
                if (b == '"') break :blk 1;
                if (b >= 0x80) {
                    const dec = utf8.decode(self.input[idx..]) catch break :blk null;
                    if (utf8.classifyTypographicQuote(dec.cp) == .double) break :blk dec.len;
                }
                break :blk null;
            },
            .typographic_single => blk: {
                if (b == '\'') break :blk 1;
                if (b >= 0x80) {
                    const dec = utf8.decode(self.input[idx..]) catch break :blk null;
                    if (utf8.classifyTypographicQuote(dec.cp) == .single) break :blk dec.len;
                }
                break :blk null;
            },
        };
    }

    fn parseEscape(self: *Engine) Error!void {
        const start = self.pos;
        self.pos += 1;
        if (self.pos >= self.input.len) return error.InvalidEscape;
        const esc = self.input[self.pos];
        switch (esc) {
            '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {
                try self.emitByte('\\');
                try self.emitByte(esc);
                self.pos += 1;
            },
            '\'' => {
                // `\'` is invalid in JSON strings; emit plain `'`.
                try self.emitByte('\'');
                self.pos += 1;
                try self.recordRepair(.fix_escape, start, self.pos);
            },
            'u' => {
                if (self.pos + 5 <= self.input.len) {
                    if (parseHex4(self.input[self.pos + 1 .. self.pos + 5])) |cu| {
                        if (cu >= 0xD800 and cu <= 0xDBFF) {
                            // High surrogate must pair with a low surrogate \uDC00..\uDFFF.
                            if (self.pos + 11 <= self.input.len and
                                self.input[self.pos + 5] == '\\' and
                                self.input[self.pos + 6] == 'u')
                            {
                                if (parseHex4(self.input[self.pos + 7 .. self.pos + 11])) |low| {
                                    if (low >= 0xDC00 and low <= 0xDFFF) {
                                        try self.emitByte('\\');
                                        try self.emitSlice(self.input[self.pos .. self.pos + 11]);
                                        self.pos += 11;
                                        return;
                                    }
                                }
                            }
                            return error.InvalidEscape;
                        } else if (cu >= 0xDC00 and cu <= 0xDFFF) {
                            return error.InvalidEscape;
                        }
                        try self.emitByte('\\');
                        try self.emitSlice(self.input[self.pos .. self.pos + 5]);
                        self.pos += 5;
                        return;
                    }
                }
                // Preserve non-hex \u data deterministically by escaping the backslash.
                try self.emitSlice("\\\\u");
                self.pos += 1;
                try self.recordRepair(.fix_escape, start, self.pos);
            },
            'x' => {
                if (self.pos + 3 <= self.input.len and
                    isHex(self.input[self.pos + 1]) and
                    isHex(self.input[self.pos + 2]))
                {
                    try self.emitSlice("\\u00");
                    try self.emitSlice(self.input[self.pos + 1 .. self.pos + 3]);
                    self.pos += 3;
                    try self.recordRepair(.fix_escape, start, self.pos);
                } else {
                    try self.emitSlice("\\\\x");
                    self.pos += 1;
                    try self.recordRepair(.fix_escape, start, self.pos);
                }
            },
            else => {
                // Escape the lone backslash and preserve the following valid UTF-8 character.
                if (esc < 0x20) {
                    try self.emitSlice("\\\\");
                    try self.recordRepair(.fix_escape, start, self.pos);
                } else {
                    const dec = utf8.decode(self.input[self.pos..]) catch return error.InvalidUtf8;
                    try self.emitSlice("\\\\");
                    try self.emitSlice(self.input[self.pos .. self.pos + dec.len]);
                    self.pos += dec.len;
                    try self.recordRepair(.fix_escape, start, self.pos);
                }
            },
        }
    }

    fn emitEscapedControlChar(self: *Engine, b: u8, idx: usize) Error!void {
        switch (b) {
            '\n' => try self.emitSlice("\\n"),
            '\r' => try self.emitSlice("\\r"),
            '\t' => try self.emitSlice("\\t"),
            0x08 => try self.emitSlice("\\b"),
            0x0C => try self.emitSlice("\\f"),
            else => {
                const hex = "0123456789abcdef";
                const buf = [6]u8{ '\\', 'u', '0', '0', hex[b >> 4], hex[b & 0x0F] };
                try self.emitSlice(&buf);
            },
        }
        try self.recordRepair(.escape_control_char, idx, idx + 1);
    }

    fn parseNumberOrUnquoted(self: *Engine) Error!void {
        const start = self.pos;
        var i = self.pos;
        var normalized = false;

        // Leading sign
        var negative = false;
        if (i < self.input.len and self.input[i] == '-') {
            negative = true;
            i += 1;
        } else if (i < self.input.len and self.input[i] == '+') {
            normalized = true;
            i += 1;
        }

        if (i >= self.input.len) return error.InvalidNumber;

        // Integer part
        var int_start = i;
        var leading_dot = false;
        if (self.input[i] == '.') {
            leading_dot = true;
            normalized = true;
        } else if (self.input[i] >= '0' and self.input[i] <= '9') {
            while (i < self.input.len and self.input[i] >= '0' and self.input[i] <= '9') : (i += 1) {}
            // Strip redundant leading zeros (e.g. 007 -> 7, 00.5 -> 0.5)
            while (int_start + 1 < i and self.input[int_start] == '0') {
                int_start += 1;
                normalized = true;
            }
        } else {
            return error.InvalidNumber;
        }
        const int_end = i;

        // Fractional part
        var has_frac = false;
        var frac_start: usize = i;
        var frac_end: usize = i;
        var trailing_dot = false;
        if (i < self.input.len and self.input[i] == '.') {
            has_frac = true;
            i += 1;
            frac_start = i;
            while (i < self.input.len and self.input[i] >= '0' and self.input[i] <= '9') : (i += 1) {}
            frac_end = i;
            if (frac_start == frac_end) {
                if (leading_dot) return error.InvalidNumber; // bare "." or "-."
                trailing_dot = true;
                normalized = true;
            }
        }

        // Exponent part
        var exp_start: usize = i;
        var exp_end: usize = i;
        if (i < self.input.len and (self.input[i] == 'e' or self.input[i] == 'E')) {
            exp_start = i;
            i += 1;
            if (i < self.input.len and (self.input[i] == '+' or self.input[i] == '-')) i += 1;
            const digits_start = i;
            while (i < self.input.len and self.input[i] >= '0' and self.input[i] <= '9') : (i += 1) {}
            if (i == digits_start) return error.InvalidNumber;
            exp_end = i;
        }

        // If followed immediately by identifier chars (e.g. 2026-12-05 or 123abc):
        if (i < self.input.len and isGluedValueChar(self.input[i])) {
            if (self.opts.policy == .permissive) {
                try self.parseUnquotedStringValue();
                return;
            }
            return error.InvalidNumber;
        }

        if (negative) try self.emitByte('-');
        if (leading_dot) {
            try self.emitByte('0');
        } else {
            try self.emitSlice(self.input[int_start..int_end]);
        }
        if (has_frac) {
            try self.emitByte('.');
            if (trailing_dot) {
                try self.emitByte('0');
            } else {
                try self.emitSlice(self.input[frac_start..frac_end]);
            }
        }
        if (exp_end > exp_start) {
            try self.emitSlice(self.input[exp_start..exp_end]);
        }

        self.pos = i;
        if (normalized) {
            try self.recordRepair(.normalize_number, start, self.pos);
        }
    }

    fn parseLiteralOrUnquotedValue(self: *Engine) Error!void {
        const start = self.pos;
        if (self.matchKeyword("true")) {
            try self.emitSlice("true");
            self.pos += 4;
            return;
        }
        if (self.matchKeyword("false")) {
            try self.emitSlice("false");
            self.pos += 5;
            return;
        }
        if (self.matchKeyword("null")) {
            try self.emitSlice("null");
            self.pos += 4;
            return;
        }

        if (self.opts.policy == .permissive) {
            if (self.matchKeyword("True")) {
                try self.emitSlice("true");
                self.pos += 4;
                try self.recordRepair(.convert_python_literal, start, self.pos);
                return;
            }
            if (self.matchKeyword("False")) {
                try self.emitSlice("false");
                self.pos += 5;
                try self.recordRepair(.convert_python_literal, start, self.pos);
                return;
            }
            if (self.matchKeyword("None")) {
                try self.emitSlice("null");
                self.pos += 4;
                try self.recordRepair(.convert_python_literal, start, self.pos);
                return;
            }
            if (self.isUnquotedValueStart(self.pos)) {
                try self.parseUnquotedStringValue();
                return;
            }
        }

        return error.InvalidLiteral;
    }

    fn parseUnquotedStringValue(self: *Engine) Error!void {
        const start = self.pos;
        var end = self.pos;
        while (end < self.input.len) {
            const b = self.input[end];
            if (b == ',' or b == '}' or b == ']' or b == '\n' or b == '\r') break;
            if (b == '/' and end + 1 < self.input.len and (self.input[end + 1] == '/' or self.input[end + 1] == '*')) break;
            if (b < 0x20 and b != '\t') break;
            if (b < 0x80) {
                end += 1;
            } else {
                const dec = utf8.decode(self.input[end..]) catch return error.InvalidUtf8;
                end += dec.len;
            }
        }
        // Trim trailing ASCII spaces/tabs.
        var trimmed_end = end;
        while (trimmed_end > start and (self.input[trimmed_end - 1] == ' ' or self.input[trimmed_end - 1] == '\t')) {
            trimmed_end -= 1;
        }
        if (trimmed_end == start) return error.ExpectedValue;

        try self.emitByte('"');
        var i = start;
        while (i < trimmed_end) {
            const b = self.input[i];
            if (b == '"') {
                try self.emitSlice("\\\"");
                i += 1;
            } else if (b == '\\') {
                try self.emitSlice("\\\\");
                i += 1;
            } else if (b < 0x20) {
                try self.emitEscapedControlChar(b, i);
                i += 1;
            } else {
                try self.emitByte(b);
                i += 1;
            }
        }
        try self.emitByte('"');
        self.pos = end;
        try self.recordRepair(.quote_value, start, trimmed_end);
    }

    fn matchKeyword(self: *const Engine, kw: []const u8) bool {
        if (self.pos + kw.len > self.input.len) return false;
        if (!std.mem.eql(u8, self.input[self.pos .. self.pos + kw.len], kw)) return false;
        if (self.pos + kw.len == self.input.len) return true;
        const next = self.input[self.pos + kw.len];
        return !isIdentContinue(next);
    }

    fn isUnquotedKeyStart(self: *const Engine, idx: usize) bool {
        const b = self.input[idx];
        if (isIdentStart(b)) return true;
        if (b >= 0x80) {
            const dec = utf8.decode(self.input[idx..]) catch return false;
            return !utf8.isNonstandardWhitespace(dec.cp) and utf8.classifyTypographicQuote(dec.cp) == null;
        }
        return false;
    }

    fn isUnquotedValueStart(self: *const Engine, idx: usize) bool {
        const b = self.input[idx];
        if (b == ',' or b == '}' or b == ']' or b == '{' or b == '[' or b == ':' or b < 0x20) {
            return false;
        }
        if (b >= 0x80) {
            const dec = utf8.decode(self.input[idx..]) catch return false;
            return !utf8.isNonstandardWhitespace(dec.cp);
        }
        return true;
    }

    fn isObjectKeyStart(self: *const Engine, idx: usize) bool {
        const b = self.input[idx];
        if (b == '"' or b == '\'') return true;
        if (b >= 0x80) {
            const dec = utf8.decode(self.input[idx..]) catch return false;
            if (utf8.classifyTypographicQuote(dec.cp) != null) return true;
            return !utf8.isNonstandardWhitespace(dec.cp);
        }
        return isIdentStart(b);
    }

    fn isArrayValueStart(self: *const Engine, idx: usize) bool {
        const b = self.input[idx];
        if (b == '{' or b == '[' or b == '"' or b == '\'' or
            b == '-' or b == '+' or b == '.' or (b >= '0' and b <= '9'))
        {
            return true;
        }
        if (b >= 0x80) {
            const dec = utf8.decode(self.input[idx..]) catch return false;
            if (utf8.classifyTypographicQuote(dec.cp) != null) return true;
        }
        const saved = self.pos;
        _ = saved;
        if (idx + 4 <= self.input.len and std.mem.eql(u8, self.input[idx .. idx + 4], "true")) return true;
        if (idx + 5 <= self.input.len and std.mem.eql(u8, self.input[idx .. idx + 5], "false")) return true;
        if (idx + 4 <= self.input.len and std.mem.eql(u8, self.input[idx .. idx + 4], "null")) return true;
        if (self.opts.policy == .permissive) {
            if (idx + 4 <= self.input.len and std.mem.eql(u8, self.input[idx .. idx + 4], "True")) return true;
            if (idx + 5 <= self.input.len and std.mem.eql(u8, self.input[idx .. idx + 5], "False")) return true;
            if (idx + 4 <= self.input.len and std.mem.eql(u8, self.input[idx .. idx + 4], "None")) return true;
        }
        return false;
    }

    fn isUnambiguousValueStart(self: *const Engine, idx: usize) bool {
        return self.isArrayValueStart(idx);
    }
};

inline fn hexVal(b: u8) ?u16 {
    if (b >= '0' and b <= '9') return b - '0';
    if (b >= 'a' and b <= 'f') return b - 'a' + 10;
    if (b >= 'A' and b <= 'F') return b - 'A' + 10;
    return null;
}

inline fn parseHex4(s: []const u8) ?u16 {
    const a = hexVal(s[0]) orelse return null;
    const b = hexVal(s[1]) orelse return null;
    const c = hexVal(s[2]) orelse return null;
    const d = hexVal(s[3]) orelse return null;
    return (a << 12) | (b << 8) | (c << 4) | d;
}

inline fn isHex(b: u8) bool {
    return hexVal(b) != null;
}

fn containsContainerOrFence(s: []const u8) bool {
    if (std.mem.indexOf(u8, s, "```") != null) return true;
    for (s) |b| {
        if (b == '{' or b == '[') return true;
    }
    return false;
}

inline fn isIdentStart(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_' or b == '$';
}

inline fn isIdentContinue(b: u8) bool {
    return isIdentStart(b) or (b >= '0' and b <= '9') or b == '-' or b == '.';
}

inline fn isGluedValueChar(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_' or b == '-' or b == '/' or b == ':' or b == '.';
}

test "byte-preserving fast path leaves valid JSON untouched" {
    const alloc = std.testing.allocator;
    const raw = "  { \"b\" : 1.00 , \"a\" : [ 0, -0, 1e+05 ], \"b\" : \"\\u0041\" }  \n";
    var res = try repairWithOptions(alloc, raw, .{ .collect_diagnostics = true });
    defer res.deinit();

    try std.testing.expectEqualStrings(raw, res.output);
    try std.testing.expect(!res.summary.repaired);
    try std.testing.expectEqual(@as(usize, 0), res.summary.repair_count);
    try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
}

test "conservative repairs cover core syntactic classes" {
    const alloc = std.testing.allocator;

    const Case = struct { in: []const u8, out: []const u8 };
    const cases = [_]Case{
        .{ .in = "{name: \"Alice\", age: 25}", .out = "{\"name\": \"Alice\", \"age\": 25}" },
        .{ .in = "{'name': 'Alice'}", .out = "{\"name\": \"Alice\"}" },
        .{ .in = "{\"items\": [1, 2, 3,],}", .out = "{\"items\": [1, 2, 3]}" },
        .{ .in = "{\"name\": \"Alice\" \"age\": 25}", .out = "{\"name\": \"Alice\", \"age\": 25}" },
        .{ .in = "[1 2 3]", .out = "[1, 2, 3]" },
        .{ .in = "{\"a\" \"b\"}", .out = "{\"a\": \"b\"}" },
        .{ .in = "\xEF\xBB\xBF{\"ok\": true}", .out = "{\"ok\": true}" },
        .{ .in = "// header\n{/* inline */ a: 1}", .out = "{\"a\": 1}" },
        .{ .in = "{\xC2\xA0\"a\":\xC2\xA01}", .out = "{\"a\": 1}" },
        .{ .in = "{\xE2\x80\x9Ca\xE2\x80\x9D: \xE2\x80\x98hello\xE2\x80\x99}", .out = "{\"a\": \"hello\"}" },
        .{ .in = "{\"n\": +42, \"f\": .5, \"t\": 5., \"z\": 007}", .out = "{\"n\": 42, \"f\": 0.5, \"t\": 5.0, \"z\": 7}" },
        .{ .in = "{\"s\": \"line1\nline2\\x20\\'ok\\'\"}", .out = "{\"s\": \"line1\\nline2\\u0020'ok'\"}" },
    };

    for (cases) |c| {
        const out = try repair(alloc, c.in);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(c.out, out);
        try std.testing.expect(try std.json.Scanner.validate(alloc, out));
    }
}

test "conservative mode rejects permissive-only constructs and truncation" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidLiteral, repair(alloc, "{\"ok\": True}"));
    try std.testing.expectError(error.InvalidLiteral, repair(alloc, "{\"v\": active}"));
    try std.testing.expectError(error.UnexpectedEndOfInput, repair(alloc, "{\"items\": [1, 2, 3"));
    try std.testing.expectError(error.UnterminatedString, repair(alloc, "{\"a\": \"hello"));
    try std.testing.expectError(error.TrailingTokens, repair(alloc, "{\"a\": 1}\n{\"b\": 2}"));
}

test "permissive policy handles markdown fences, python literals, unquoted values, jsonp, concat, ndjson" {
    const alloc = std.testing.allocator;

    const md = "Here is the output:\n```json\n{ok: True, empty: None, status: active}\n```\nHope that helps!";
    var r1 = try repairWithOptions(alloc, md, .{ .policy = .permissive, .collect_diagnostics = true });
    defer r1.deinit();
    try std.testing.expectEqualStrings("{\"ok\": true, \"empty\": null, \"status\": \"active\"}", r1.output);
    try std.testing.expect(r1.diagnostics.len >= 4);

    const jsonp = "cb({'a': 'hello ' + 'world'});";
    var r2 = try repairWithOptions(alloc, jsonp, .{ .policy = .permissive });
    defer r2.deinit();
    try std.testing.expectEqualStrings("{\"a\": \"hello world\"}", r2.output);

    const ndjson = "{\"id\": 1}\n{\"id\": 2}\n{\"id\": 3}";
    var r3 = try repairWithOptions(alloc, ndjson, .{ .ndjson = .array });
    defer r3.deinit();
    try std.testing.expectEqualStrings("[{\"id\": 1}, {\"id\": 2}, {\"id\": 3}]", r3.output);
}

test "truncation policy closes containers and strings without inventing values" {
    const alloc = std.testing.allocator;

    var r1 = try repairWithOptions(alloc, "{\"items\": [1, 2, 3", .{ .allow_truncation = true });
    defer r1.deinit();
    try std.testing.expectEqualStrings("{\"items\": [1, 2, 3]}", r1.output);
    try std.testing.expect(r1.summary.truncated);
    try std.testing.expect(r1.summary.completed);

    var r2 = try repairWithOptions(alloc, "{\"msg\": \"hello", .{ .allow_truncation = true });
    defer r2.deinit();
    try std.testing.expectEqualStrings("{\"msg\": \"hello\"}", r2.output);
    try std.testing.expect(r2.summary.truncated);
    try std.testing.expect(r2.summary.completed);

    // Must NOT invent missing object value!
    try std.testing.expectError(
        error.UnexpectedEndOfInput,
        repairWithOptions(alloc, "{\"a\": 1, \"b\":", .{ .allow_truncation = true }),
    );
    try std.testing.expectError(
        error.UnexpectedEndOfInput,
        repairWithOptions(alloc, "{\"a\": 1, \"b\"", .{ .allow_truncation = true }),
    );
}

test "resource limits are enforced without panicking" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InputTooLarge, repairWithOptions(alloc, "{\"a\":1}", .{
        .limits = .{ .max_input_bytes = 3 },
    }));
    try std.testing.expectError(error.OutputTooLarge, repairWithOptions(alloc, "{a: 1}", .{
        .limits = .{ .max_output_bytes = 4 },
    }));
    try std.testing.expectError(error.MaxDepthExceeded, repairWithOptions(alloc, "[[[1]]]", .{
        .limits = .{ .max_depth = 2 },
    }));
    try std.testing.expectError(error.MaxRepairsExceeded, repairWithOptions(alloc, "{a: 'b', c: 'd'}", .{
        .limits = .{ .max_repairs = 1 },
    }));
}

test "allocation failure safety" {
    const TestCtx = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var res = try repairWithOptions(allocator, "{a: 'hello\nworld', b: [1, 2,]}", .{
                .collect_diagnostics = true,
            });
            defer res.deinit();
            try std.testing.expectEqualStrings("{\"a\": \"hello\\nworld\", \"b\": [1, 2]}", res.output);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, TestCtx.run, .{});
}
