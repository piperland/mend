const std = @import("std");
const options = @import("options.zig");
const utf8 = @import("utf8.zig");

const Options = options.Options;
const Summary = options.Summary;
const Diagnostic = options.Diagnostic;
const RepairKind = options.RepairKind;
const Error = options.Error;

const Container = enum {
    object,
    array,
};

const ParseState = enum {
    start,
    value,
    object_key_or_end,
    object_key,
    object_colon,
    object_comma_or_end,
    array_value_or_end,
    array_comma_or_end,
    eof,
};

const QuoteDelimiter = enum {
    double,
    single,
    typographic_double,
    typographic_single,
};

const SubState = enum {
    none,
    in_string,
    in_line_comment,
    in_block_comment,
    in_number,
    in_unquoted_key,
    in_word_value,
    in_markdown_fence_header,
    in_trailing_markdown_fence,
    in_trailing_prose,
};

const WrapperKind = enum {
    none,
    markdown_fence,
    jsonp,
    prose,
};

/// True incremental streaming JSON repairer.
///
/// Emits repaired JSON bytes directly to the caller-provided `*std.Io.Writer`
/// as chunks arrive, retaining only a strictly bounded lookahead tail
/// (`options.limits.max_stream_buffer`, default 64 KiB) and container stack
/// (`options.limits.max_depth`, default 128).
///
/// Memory complexity: O(max_depth + max_token_lookahead), strictly bounded by
/// `limits.max_stream_buffer` + `limits.max_depth`. Never buffers complete
/// strings, arrays, or documents.
pub const StreamRepairer = struct {
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    opts: Options,
    frames: std.ArrayList(Container),
    pending: std.ArrayList(u8),
    pending_head: usize,
    diags: std.ArrayList(Diagnostic),
    state: ParseState,
    sub: SubState,
    str_delim: QuoteDelimiter,
    str_is_key: bool,
    wrapper: WrapperKind,
    summary: Summary,
    offset: usize,
    token_start_offset: usize,
    bom_checked: bool,
    prefix_checked: bool,
    pending_array_comma: bool,
    pending_object_comma: bool,
    finished: bool,
    ndjson_started_array: bool,
    ndjson_first_done: bool,
    first_value_buf: std.ArrayList(u8),
    buffering_first_ndjson: bool,

    pub fn init(
        allocator: std.mem.Allocator,
        writer: *std.Io.Writer,
        opts: Options,
    ) StreamRepairer {
        return .{
            .allocator = allocator,
            .writer = writer,
            .opts = opts,
            .frames = .empty,
            .pending = .empty,
            .pending_head = 0,
            .diags = .empty,
            .state = .start,
            .sub = .none,
            .str_delim = .double,
            .str_is_key = false,
            .wrapper = .none,
            .summary = .{},
            .offset = 0,
            .token_start_offset = 0,
            .bom_checked = false,
            .prefix_checked = false,
            .pending_array_comma = false,
            .pending_object_comma = false,
            .finished = false,
            .ndjson_started_array = false,
            .ndjson_first_done = false,
            .first_value_buf = .empty,
            .buffering_first_ndjson = (opts.ndjson == .array),
        };
    }

    pub fn deinit(self: *StreamRepairer) void {
        self.frames.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.diags.deinit(self.allocator);
        self.first_value_buf.deinit(self.allocator);
        self.* = undefined;
    }

    /// Returns collected diagnostics (valid until `deinit`).
    pub fn diagnostics(self: *const StreamRepairer) []const Diagnostic {
        return self.diags.items;
    }

    /// Returns current repair summary metadata.
    pub fn currentSummary(self: *const StreamRepairer) Summary {
        return self.summary;
    }

    /// Feeds an arbitrary chunk of input bytes into the repairer.
    /// Does not prematurely close open strings or containers on chunk boundaries.
    pub fn feed(self: *StreamRepairer, chunk: []const u8) Error!void {
        if (self.finished) return error.TrailingTokens;
        if (chunk.len == 0) return;

        if (self.summary.input_bytes > self.opts.limits.max_input_bytes or
            chunk.len > self.opts.limits.max_input_bytes - self.summary.input_bytes)
        {
            return error.InputTooLarge;
        }
        self.summary.input_bytes += chunk.len;

        self.compactPending();
        if (self.pending.items.len > self.opts.limits.max_stream_buffer or
            chunk.len > self.opts.limits.max_stream_buffer - self.pending.items.len)
        {
            // Process in bounded slices if a single fed chunk is larger than max_stream_buffer
            // so callers can pass large chunks (e.g. 1 MiB) without triggering StreamBufferExceeded!
            var off: usize = 0;
            while (off < chunk.len) {
                self.compactPending();
                const avail = self.opts.limits.max_stream_buffer - self.pending.items.len;
                if (avail == 0) return error.StreamBufferExceeded;
                const take = @min(avail, chunk.len - off);
                try self.pending.appendSlice(self.allocator, chunk[off .. off + take]);
                off += take;
                try self.pump(false);
            }
            return;
        }

        try self.pending.appendSlice(self.allocator, chunk);
        try self.pump(false);
    }

    /// Signals end-of-stream, flushes any pending tokens, and optionally performs
    /// structural completion when `options.allow_truncation` is enabled.
    pub fn finish(self: *StreamRepairer) Error!Summary {
        if (self.finished) return self.summary;
        self.finished = true;

        if (self.summary.input_bytes == 0) return error.EmptyInput;

        try self.pump(true);

        // Flush buffered first NDJSON value if only one value arrived.
        if (self.buffering_first_ndjson) {
            self.buffering_first_ndjson = false;
            if (self.first_value_buf.items.len > 0) {
                self.writer.writeAll(self.first_value_buf.items) catch return error.WriteFailed;
                self.first_value_buf.clearRetainingCapacity();
            }
        }

        if (self.ndjson_started_array) {
            try self.emitByte(']');
        }

        return self.summary;
    }

    fn recordRepair(self: *StreamRepairer, kind: RepairKind, start: usize, end: usize) Error!void {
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

    fn emitByte(self: *StreamRepairer, b: u8) Error!void {
        if (self.summary.output_bytes + 1 > self.opts.limits.max_output_bytes) {
            return error.OutputTooLarge;
        }
        if (self.buffering_first_ndjson) {
            if (self.first_value_buf.items.len + 1 > self.opts.limits.max_stream_buffer) {
                // First value exceeds stream buffer: flush directly as a single non-NDJSON value.
                self.buffering_first_ndjson = false;
                self.writer.writeAll(self.first_value_buf.items) catch return error.WriteFailed;
                self.first_value_buf.clearRetainingCapacity();
                self.writer.writeByte(b) catch return error.WriteFailed;
            } else {
                try self.first_value_buf.append(self.allocator, b);
            }
        } else {
            self.writer.writeByte(b) catch return error.WriteFailed;
        }
        self.summary.output_bytes += 1;
    }

    fn emitSlice(self: *StreamRepairer, s: []const u8) Error!void {
        if (s.len == 0) return;
        if (self.summary.output_bytes > self.opts.limits.max_output_bytes or
            s.len > self.opts.limits.max_output_bytes - self.summary.output_bytes)
        {
            return error.OutputTooLarge;
        }
        if (self.buffering_first_ndjson) {
            if (self.first_value_buf.items.len > self.opts.limits.max_stream_buffer or
                s.len > self.opts.limits.max_stream_buffer - self.first_value_buf.items.len)
            {
                self.buffering_first_ndjson = false;
                self.writer.writeAll(self.first_value_buf.items) catch return error.WriteFailed;
                self.first_value_buf.clearRetainingCapacity();
                self.writer.writeAll(s) catch return error.WriteFailed;
            } else {
                try self.first_value_buf.appendSlice(self.allocator, s);
            }
        } else {
            self.writer.writeAll(s) catch return error.WriteFailed;
        }
        self.summary.output_bytes += s.len;
    }

    fn pushFrame(self: *StreamRepairer, frame: Container) Error!void {
        if (self.frames.items.len >= self.opts.limits.max_depth) {
            return error.MaxDepthExceeded;
        }
        try self.frames.append(self.allocator, frame);
    }

    fn afterValueState(self: *const StreamRepairer) ParseState {
        if (self.frames.items.len == 0) return .eof;
        return switch (self.frames.items[self.frames.items.len - 1]) {
            .object => .object_comma_or_end,
            .array => .array_comma_or_end,
        };
    }

    inline fn pendingSlice(self: *const StreamRepairer) []const u8 {
        return self.pending.items[self.pending_head..];
    }

    fn compactPending(self: *StreamRepairer) void {
        if (self.pending_head == 0) return;
        const rem = self.pending.items.len - self.pending_head;
        if (rem > 0) {
            std.mem.copyForwards(u8, self.pending.items[0..rem], self.pending.items[self.pending_head..]);
        }
        self.pending.items.len = rem;
        self.pending_head = 0;
    }

    inline fn consume(self: *StreamRepairer, n: usize) void {
        if (n == 0) return;
        self.pending_head += n;
        if (self.pending_head == self.pending.items.len) {
            self.pending.items.len = 0;
            self.pending_head = 0;
        }
        self.offset += n;
    }

    fn pump(self: *StreamRepairer, is_eof: bool) Error!void {
        while (true) {
            // 1. Handle active sub-states that stream directly from `pending`.
            switch (self.sub) {
                .in_line_comment => {
                    if (try self.pumpLineComment(is_eof)) continue else return;
                },
                .in_block_comment => {
                    if (try self.pumpBlockComment(is_eof)) continue else return;
                },
                .in_string => {
                    if (try self.pumpString(is_eof)) continue else return;
                },
                .in_number => {
                    if (try self.pumpNumber(is_eof)) continue else return;
                },
                .in_unquoted_key => {
                    if (try self.pumpUnquotedKey(is_eof)) continue else return;
                },
                .in_word_value => {
                    if (try self.pumpWordValue(is_eof)) continue else return;
                },
                .in_markdown_fence_header => {
                    if (try self.pumpFenceHeader(is_eof)) continue else return;
                },
                .in_trailing_markdown_fence => {
                    const tail = self.pendingSlice();
                    if (std.mem.indexOf(u8, tail, "```") != null) {
                        return error.TrailingTokens;
                    }
                    // Keep up to 2 trailing backticks across chunk boundary to detect split ```.
                    if (!is_eof and tail.len > 0 and tail[tail.len - 1] == '`') {
                        const keep: usize = if (tail.len >= 2 and tail[tail.len - 2] == '`') 2 else 1;
                        self.consume(tail.len - keep);
                    } else {
                        self.consume(tail.len);
                    }
                    return;
                },
                .in_trailing_prose => {
                    const tail = self.pendingSlice();
                    for (tail) |b| {
                        if (b == '{' or b == '[') return error.TrailingTokens;
                    }
                    if (std.mem.indexOf(u8, tail, "```") != null) {
                        return error.TrailingTokens;
                    }
                    self.consume(tail.len);
                    return;
                },
                .none => {},
            }

            // 2. Skip trivia (whitespace, nonstandard whitespace, comments).
            const trivia_res = try self.pumpTrivia(is_eof);
            if (trivia_res == .need_more) return;
            if (trivia_res == .entered_sub) continue;

            // 3. Initial BOM & permissive wrapper check.
            if (self.state == .start) {
                if (!self.bom_checked) {
                    if (self.pendingSlice().len == 0) {
                        if (is_eof) return error.EmptyInput;
                        return;
                    }
                    if (self.pendingSlice()[0] == 0xEF) {
                        if (self.pendingSlice().len < 3 and !is_eof) return;
                        if (utf8.hasBom(self.pendingSlice())) {
                            const start = self.offset;
                            self.consume(3);
                            try self.recordRepair(.strip_bom, start, self.offset);
                            self.bom_checked = true;
                            continue;
                        }
                    }
                    self.bom_checked = true;
                }

                if (self.pendingSlice().len == 0) {
                    if (is_eof) return error.EmptyInput;
                    return;
                }

                if (!self.prefix_checked and self.opts.policy == .permissive) {
                    const step = try self.pumpLeadingWrapper(is_eof);
                    if (step == .need_more) return;
                    if (step == .progressed) continue;
                }
                self.prefix_checked = true;
                self.state = .value;
            }

            // 4. Main parser state machine.
            switch (self.state) {
                .start => unreachable,
                .value => {
                    if (self.pendingSlice().len == 0) {
                        if (!is_eof) return;
                        if (self.frames.items.len > 0) {
                            if (self.frames.items[self.frames.items.len - 1] == .object) {
                                return error.UnexpectedEndOfInput;
                            }
                            if (self.pending_array_comma and self.opts.allow_truncation) {
                                try self.recordRepair(.remove_trailing_comma, self.offset, self.offset);
                                self.pending_array_comma = false;
                                try self.closeOpenContainers();
                                self.state = .eof;
                                return;
                            }
                            return error.UnexpectedEndOfInput;
                        }
                        return error.EmptyInput;
                    }

                    if (self.pending_array_comma) {
                        if (self.pendingSlice()[0] == ']') {
                            try self.recordRepair(.remove_trailing_comma, self.offset, self.offset);
                            self.pending_array_comma = false;
                            try self.emitByte(']');
                            self.consume(1);
                            _ = self.frames.pop();
                            self.state = self.afterValueState();
                            continue;
                        } else {
                            try self.emitSlice(", ");
                            self.pending_array_comma = false;
                        }
                    }

                    const started = try self.startValue(is_eof);
                    if (!started) return;
                },
                .object_key_or_end => {
                    if (self.pendingSlice().len == 0) {
                        if (!is_eof) return;
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        try self.closeOpenContainers();
                        self.state = .eof;
                        return;
                    }
                    if (self.pendingSlice()[0] == '}') {
                        try self.emitByte('}');
                        self.consume(1);
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                        continue;
                    }
                    const started = try self.startObjectKey(is_eof);
                    if (!started) return;
                },
                .object_key => {
                    if (self.pendingSlice().len == 0) {
                        if (!is_eof) return;
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        try self.recordRepair(.remove_trailing_comma, self.offset, self.offset);
                        try self.closeOpenContainers();
                        self.state = .eof;
                        return;
                    }
                    if (self.pendingSlice()[0] == '}') {
                        try self.recordRepair(.remove_trailing_comma, self.offset, self.offset);
                        try self.emitByte('}');
                        self.consume(1);
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                        continue;
                    }
                    try self.emitSlice(", ");
                    const started = try self.startObjectKey(is_eof);
                    if (!started) return;
                },
                .object_colon => {
                    if (self.pendingSlice().len == 0) {
                        if (!is_eof) return;
                        return error.UnexpectedEndOfInput;
                    }
                    if (self.pendingSlice()[0] == ':') {
                        try self.emitSlice(": ");
                        self.consume(1);
                        self.state = .value;
                        continue;
                    }
                    const check = self.checkUnambiguousValueStart(is_eof);
                    if (check == .need_more) return;
                    if (check == .yes) {
                        try self.recordRepair(.insert_missing_colon, self.offset, self.offset);
                        try self.emitSlice(": ");
                        self.state = .value;
                        continue;
                    }
                    return error.ExpectedColon;
                },
                .object_comma_or_end => {
                    if (self.pendingSlice().len == 0) {
                        if (!is_eof) return;
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        try self.closeOpenContainers();
                        self.state = .eof;
                        return;
                    }
                    const b = self.pendingSlice()[0];
                    if (b == ',') {
                        self.consume(1);
                        self.state = .object_key;
                        continue;
                    }
                    if (b == '}') {
                        try self.emitByte('}');
                        self.consume(1);
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                        continue;
                    }
                    const is_key = self.checkObjectKeyStart(is_eof);
                    if (is_key == .need_more) return;
                    if (is_key == .yes) {
                        try self.recordRepair(.insert_missing_comma, self.offset, self.offset);
                        try self.emitSlice(", ");
                        const started = try self.startObjectKey(is_eof);
                        if (!started) return;
                        continue;
                    }
                    return error.UnexpectedToken;
                },
                .array_value_or_end => {
                    if (self.pendingSlice().len == 0) {
                        if (!is_eof) return;
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        try self.closeOpenContainers();
                        self.state = .eof;
                        return;
                    }
                    if (self.pendingSlice()[0] == ']') {
                        try self.emitByte(']');
                        self.consume(1);
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                        continue;
                    }
                    self.state = .value;
                    continue;
                },
                .array_comma_or_end => {
                    if (self.pendingSlice().len == 0) {
                        if (!is_eof) return;
                        if (!self.opts.allow_truncation) return error.UnexpectedEndOfInput;
                        try self.closeOpenContainers();
                        self.state = .eof;
                        return;
                    }
                    const b = self.pendingSlice()[0];
                    if (b == ',') {
                        self.consume(1);
                        self.pending_array_comma = true;
                        self.state = .value;
                        continue;
                    }
                    if (b == ']') {
                        try self.emitByte(']');
                        self.consume(1);
                        _ = self.frames.pop();
                        self.state = self.afterValueState();
                        continue;
                    }
                    const is_val = self.checkUnambiguousValueStart(is_eof);
                    if (is_val == .need_more) return;
                    if (is_val == .yes) {
                        try self.recordRepair(.insert_missing_comma, self.offset, self.offset);
                        try self.emitSlice(", ");
                        self.state = .value;
                        continue;
                    }
                    return error.UnexpectedToken;
                },
                .eof => {
                    if (self.pendingSlice().len == 0) return;

                    if (self.wrapper == .markdown_fence) {
                        if (self.pendingSlice()[0] == '`') {
                            if (self.pendingSlice().len < 3 and !is_eof) return;
                            if (self.pendingSlice().len >= 3 and std.mem.eql(u8, self.pendingSlice()[0..3], "```")) {
                                const start = self.offset;
                                self.consume(3);
                                try self.recordRepair(.strip_markdown_fence, start, self.offset);
                                self.sub = .in_trailing_markdown_fence;
                                continue;
                            }
                        }
                    } else if (self.wrapper == .jsonp) {
                        if (self.pendingSlice()[0] == ')') {
                            const start = self.offset;
                            self.consume(1);
                            if (self.pendingSlice().len > 0 and self.pendingSlice()[0] == ';') {
                                self.consume(1);
                            }
                            try self.recordRepair(.strip_wrapper, start, self.offset);
                            self.wrapper = .none;
                            continue;
                        }
                    } else if (self.wrapper == .prose) {
                        const start = self.offset;
                        try self.recordRepair(.strip_wrapper, start, self.offset);
                        self.sub = .in_trailing_prose;
                        continue;
                    }

                    if (self.opts.ndjson == .array) {
                        if (!self.ndjson_started_array) {
                            if (!self.buffering_first_ndjson) {
                                // First value exceeded stream buffer and was already flushed without `[`.
                                return error.StreamBufferExceeded;
                            }
                            self.buffering_first_ndjson = false;
                            if (self.summary.output_bytes + 1 > self.opts.limits.max_output_bytes) {
                                return error.OutputTooLarge;
                            }
                            self.writer.writeByte('[') catch return error.WriteFailed;
                            self.summary.output_bytes += 1;
                            self.writer.writeAll(self.first_value_buf.items) catch return error.WriteFailed;
                            self.first_value_buf.clearRetainingCapacity();
                            self.ndjson_started_array = true;
                            try self.recordRepair(.wrap_ndjson, 0, self.offset);
                        }
                        try self.emitSlice(", ");
                        self.state = .value;
                        continue;
                    }

                    return error.TrailingTokens;
                },
            }
        }
    }

    const TriviaResult = enum { done, need_more, entered_sub };

    fn pumpTrivia(self: *StreamRepairer, is_eof: bool) Error!TriviaResult {
        while (self.pendingSlice().len > 0) {
            const b = self.pendingSlice()[0];
            if (utf8.isJsonWhitespace(b)) {
                self.consume(1);
                continue;
            }
            if (b == '/') {
                if (self.pendingSlice().len < 2) {
                    if (!is_eof) return .need_more;
                    return .done;
                }
                const next = self.pendingSlice()[1];
                if (next == '/') {
                    const start = self.offset;
                    self.consume(2);
                    try self.recordRepair(.strip_comment, start, self.offset);
                    self.sub = .in_line_comment;
                    return .entered_sub;
                }
                if (next == '*') {
                    const start = self.offset;
                    self.consume(2);
                    try self.recordRepair(.strip_comment, start, self.offset);
                    self.sub = .in_block_comment;
                    return .entered_sub;
                }
                return .done;
            }
            if (b >= 0x80) {
                const need = utf8.sequenceLen(b) orelse return error.InvalidUtf8;
                if (self.pendingSlice().len < need) {
                    if (!is_eof) return .need_more;
                    return error.InvalidUtf8;
                }
                const dec = utf8.decode(self.pendingSlice()) catch return error.InvalidUtf8;
                if (utf8.isNonstandardWhitespace(dec.cp)) {
                    const start = self.offset;
                    self.consume(dec.len);
                    try self.recordRepair(.normalize_whitespace, start, self.offset);
                    continue;
                }
            }
            break;
        }
        return .done;
    }

    const WrapperStep = enum { none, need_more, progressed };

    fn pumpLeadingWrapper(self: *StreamRepairer, is_eof: bool) Error!WrapperStep {
        const buf = self.pendingSlice();
        const first = buf[0];
        if (first == '{' or first == '[' or first == '"' or first == '\'' or
            first == '-' or first == '+' or first == '.' or (first >= '0' and first <= '9'))
        {
            return .none;
        }

        // Direct markdown fence ```
        if (first == '`') {
            if (buf.len < 3) {
                if (!is_eof) return .need_more;
                return .none;
            }
            if (std.mem.eql(u8, buf[0..3], "```")) {
                const start = self.offset;
                self.consume(3);
                self.wrapper = .markdown_fence;
                self.prefix_checked = true;
                self.state = .value;
                self.sub = .in_markdown_fence_header;
                try self.recordRepair(.strip_markdown_fence, start, self.offset);
                return .progressed;
            }
            return .none;
        }

        // Check for markdown fence after prose in current buffer
        if (std.mem.indexOf(u8, buf, "```")) |fence_idx| {
            const start = self.offset;
            self.consume(fence_idx + 3);
            self.wrapper = .markdown_fence;
            self.prefix_checked = true;
            self.state = .value;
            self.sub = .in_markdown_fence_header;
            try self.recordRepair(.strip_markdown_fence, start, self.offset);
            return .progressed;
        }

        // Check for JSONP wrapper `ident(`
        if (isIdentStart(first)) {
            var i: usize = 0;
            while (i < buf.len and (isIdentContinue(buf[i]) or buf[i] == '.')) : (i += 1) {}
            while (i < buf.len and utf8.isJsonWhitespace(buf[i])) : (i += 1) {}
            if (i < buf.len and buf[i] == '(') {
                const start = self.offset;
                self.consume(i + 1);
                self.wrapper = .jsonp;
                self.prefix_checked = true;
                self.state = .value;
                try self.recordRepair(.strip_wrapper, start, self.offset);
                return .progressed;
            }
        }

        // Check for prose followed by space/colon and `{` or `[`
        var saw_space_or_colon = false;
        for (buf, 0..) |b, idx| {
            if (b == ' ' or b == '\t' or b == '\n' or b == '\r' or b == ':') {
                saw_space_or_colon = true;
            } else if ((b == '{' or b == '[') and saw_space_or_colon) {
                const start = self.offset;
                self.consume(idx);
                self.wrapper = .prose;
                self.prefix_checked = true;
                self.state = .value;
                try self.recordRepair(.strip_wrapper, start, self.offset);
                return .progressed;
            }
        }

        // If we haven't seen EOF yet and it's not a plain JSON literal yet, wait for more
        // bytes (up to max_stream_buffer) to see if a fence/JSONP/container arrives.
        if (!is_eof and buf.len < self.opts.limits.max_stream_buffer) {
            return .need_more;
        }
        return .none;
    }

    fn pumpFenceHeader(self: *StreamRepairer, is_eof: bool) Error!bool {
        var i: usize = 0;
        while (i < self.pendingSlice().len) : (i += 1) {
            const b = self.pendingSlice()[i];
            if (b == '\n') {
                self.consume(i + 1);
                self.sub = .none;
                return true;
            }
            if (b == '{' or b == '[') {
                self.consume(i);
                self.sub = .none;
                return true;
            }
        }
        self.consume(self.pendingSlice().len);
        if (is_eof) {
            self.sub = .none;
            return true;
        }
        return false;
    }

    fn pumpLineComment(self: *StreamRepairer, is_eof: bool) Error!bool {
        var i: usize = 0;
        while (i < self.pendingSlice().len) {
            const b = self.pendingSlice()[i];
            if (b == '\n' or b == '\r') {
                self.consume(i + 1);
                self.sub = .none;
                return true;
            }
            if (b < 0x80) {
                i += 1;
            } else {
                const need = utf8.sequenceLen(b) orelse return error.InvalidUtf8;
                if (i + need > self.pendingSlice().len) {
                    self.consume(i);
                    if (is_eof) return error.InvalidUtf8;
                    return false;
                }
                _ = utf8.decode(self.pendingSlice()[i..]) catch return error.InvalidUtf8;
                i += need;
            }
        }
        self.consume(self.pendingSlice().len);
        if (is_eof) {
            self.sub = .none;
            return true;
        }
        return false;
    }

    fn pumpBlockComment(self: *StreamRepairer, is_eof: bool) Error!bool {
        var i: usize = 0;
        while (i < self.pendingSlice().len) {
            const b = self.pendingSlice()[i];
            if (b == '*') {
                if (i + 1 >= self.pendingSlice().len) {
                    self.consume(i);
                    if (is_eof) {
                        if (!self.opts.allow_truncation) return error.UnterminatedComment;
                        self.summary.truncated = true;
                        self.consume(1);
                        self.sub = .none;
                        return true;
                    }
                    return false;
                }
                if (self.pendingSlice()[i + 1] == '/') {
                    self.consume(i + 2);
                    self.sub = .none;
                    return true;
                }
                i += 1;
            } else if (b < 0x80) {
                i += 1;
            } else {
                const need = utf8.sequenceLen(b) orelse return error.InvalidUtf8;
                if (i + need > self.pendingSlice().len) {
                    self.consume(i);
                    if (is_eof) return error.InvalidUtf8;
                    return false;
                }
                _ = utf8.decode(self.pendingSlice()[i..]) catch return error.InvalidUtf8;
                i += need;
            }
        }
        self.consume(self.pendingSlice().len);
        if (is_eof) {
            if (!self.opts.allow_truncation) return error.UnterminatedComment;
            self.summary.truncated = true;
            self.sub = .none;
            return true;
        }
        return false;
    }

    fn startValue(self: *StreamRepairer, is_eof: bool) Error!bool {
        const b = self.pendingSlice()[0];
        switch (b) {
            '{' => {
                try self.pushFrame(.object);
                try self.emitByte('{');
                self.consume(1);
                self.state = .object_key_or_end;
                return true;
            },
            '[' => {
                try self.pushFrame(.array);
                try self.emitByte('[');
                self.consume(1);
                self.state = .array_value_or_end;
                return true;
            },
            '"' => {
                self.consume(1);
                try self.emitByte('"');
                self.str_delim = .double;
                self.str_is_key = false;
                self.sub = .in_string;
                return true;
            },
            '\'' => {
                const start = self.offset;
                self.consume(1);
                try self.emitByte('"');
                try self.recordRepair(.normalize_quote, start, self.offset);
                self.str_delim = .single;
                self.str_is_key = false;
                self.sub = .in_string;
                return true;
            },
            '-', '+', '.', '0'...'9' => {
                self.sub = .in_number;
                return true;
            },
            else => {
                if (b >= 0x80) {
                    const need = utf8.sequenceLen(b) orelse return error.InvalidUtf8;
                    if (self.pendingSlice().len < need) {
                        if (!is_eof) return false;
                        return error.InvalidUtf8;
                    }
                    const dec = utf8.decode(self.pendingSlice()) catch return error.InvalidUtf8;
                    if (utf8.classifyTypographicQuote(dec.cp)) |tq| {
                        const start = self.offset;
                        self.consume(dec.len);
                        try self.emitByte('"');
                        try self.recordRepair(.normalize_quote, start, self.offset);
                        self.str_delim = switch (tq) {
                            .double => .typographic_double,
                            .single => .typographic_single,
                        };
                        self.str_is_key = false;
                        self.sub = .in_string;
                        return true;
                    }
                }
                if (b == ',' or b == '}' or b == ']' or b == ':' or b < 0x20) {
                    return error.InvalidLiteral;
                }
                self.sub = .in_word_value;
                return true;
            },
        }
    }

    fn startObjectKey(self: *StreamRepairer, is_eof: bool) Error!bool {
        const b = self.pendingSlice()[0];
        if (b == '"') {
            self.consume(1);
            try self.emitByte('"');
            self.str_delim = .double;
            self.str_is_key = true;
            self.sub = .in_string;
            return true;
        }
        if (b == '\'') {
            const start = self.offset;
            self.consume(1);
            try self.emitByte('"');
            try self.recordRepair(.normalize_quote, start, self.offset);
            self.str_delim = .single;
            self.str_is_key = true;
            self.sub = .in_string;
            return true;
        }
        if (b >= 0x80) {
            const need = utf8.sequenceLen(b) orelse return error.InvalidUtf8;
            if (self.pendingSlice().len < need) {
                if (!is_eof) return false;
                return error.InvalidUtf8;
            }
            const dec = utf8.decode(self.pendingSlice()) catch return error.InvalidUtf8;
            if (utf8.classifyTypographicQuote(dec.cp)) |tq| {
                const start = self.offset;
                self.consume(dec.len);
                try self.emitByte('"');
                try self.recordRepair(.normalize_quote, start, self.offset);
                self.str_delim = switch (tq) {
                    .double => .typographic_double,
                    .single => .typographic_single,
                };
                self.str_is_key = true;
                self.sub = .in_string;
                return true;
            }
        }
        if (b < 0x80 and !isIdentStart(b)) return error.ExpectedKey;
        self.token_start_offset = self.offset;
        try self.emitByte('"');
        self.sub = .in_unquoted_key;
        return true;
    }

    fn pumpString(self: *StreamRepairer, is_eof: bool) Error!bool {
        while (self.pendingSlice().len > 0) {
            const b = self.pendingSlice()[0];

            // Check closing delimiter
            if (self.str_delim == .double and b == '"') {
                self.consume(1);
                try self.emitByte('"');
                self.sub = .none;
                self.state = if (self.str_is_key) .object_colon else self.afterValueState();
                return true;
            }
            if (self.str_delim == .single and b == '\'') {
                const start = self.offset;
                self.consume(1);
                try self.recordRepair(.normalize_quote, start, self.offset);
                try self.emitByte('"');
                self.sub = .none;
                self.state = if (self.str_is_key) .object_colon else self.afterValueState();
                return true;
            }
            if (self.str_delim == .typographic_double and b == '"') {
                self.consume(1);
                try self.emitByte('"');
                self.sub = .none;
                self.state = if (self.str_is_key) .object_colon else self.afterValueState();
                return true;
            }
            if (self.str_delim == .typographic_single and b == '\'') {
                const start = self.offset;
                self.consume(1);
                try self.recordRepair(.normalize_quote, start, self.offset);
                try self.emitByte('"');
                self.sub = .none;
                self.state = if (self.str_is_key) .object_colon else self.afterValueState();
                return true;
            }

            if (b == '\\') {
                if (self.pendingSlice().len < 2) {
                    if (!is_eof) return false;
                    return error.InvalidEscape;
                }
                const esc = self.pendingSlice()[1];
                switch (esc) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {
                        try self.emitByte('\\');
                        try self.emitByte(esc);
                        self.consume(2);
                    },
                    '\'' => {
                        const start = self.offset;
                        try self.emitByte('\'');
                        self.consume(2);
                        try self.recordRepair(.fix_escape, start, self.offset);
                    },
                    'u' => {
                        if (self.pendingSlice().len < 6 and !is_eof) return false;
                        if (self.pendingSlice().len >= 6) {
                            if (parseHex4(self.pendingSlice()[2..6])) |cu| {
                                if (cu >= 0xD800 and cu <= 0xDBFF) {
                                    if (self.pendingSlice().len < 12 and !is_eof) return false;
                                    if (self.pendingSlice().len >= 12 and
                                        self.pendingSlice()[6] == '\\' and
                                        self.pendingSlice()[7] == 'u')
                                    {
                                        if (parseHex4(self.pendingSlice()[8..12])) |low| {
                                            if (low >= 0xDC00 and low <= 0xDFFF) {
                                                try self.emitSlice(self.pendingSlice()[0..12]);
                                                self.consume(12);
                                                continue;
                                            }
                                        }
                                    }
                                    return error.InvalidEscape;
                                } else if (cu >= 0xDC00 and cu <= 0xDFFF) {
                                    return error.InvalidEscape;
                                }
                                try self.emitSlice(self.pendingSlice()[0..6]);
                                self.consume(6);
                                continue;
                            }
                        }
                        const start = self.offset;
                        try self.emitSlice("\\\\u");
                        self.consume(2);
                        try self.recordRepair(.fix_escape, start, self.offset);
                    },
                    'x' => {
                        if (self.pendingSlice().len < 4 and !is_eof) return false;
                        if (self.pendingSlice().len >= 4 and
                            isHex(self.pendingSlice()[2]) and
                            isHex(self.pendingSlice()[3]))
                        {
                            const start = self.offset;
                            try self.emitSlice("\\u00");
                            try self.emitSlice(self.pendingSlice()[2..4]);
                            self.consume(4);
                            try self.recordRepair(.fix_escape, start, self.offset);
                        } else {
                            const start = self.offset;
                            try self.emitSlice("\\\\x");
                            self.consume(2);
                            try self.recordRepair(.fix_escape, start, self.offset);
                        }
                    },
                    else => {
                        const start = self.offset;
                        if (esc < 0x20) {
                            try self.emitSlice("\\\\");
                            self.consume(1);
                            try self.recordRepair(.fix_escape, start, self.offset);
                        } else if (esc < 0x80) {
                            try self.emitSlice("\\\\");
                            try self.emitByte(esc);
                            self.consume(2);
                            try self.recordRepair(.fix_escape, start, self.offset);
                        } else {
                            const need = utf8.sequenceLen(esc) orelse return error.InvalidUtf8;
                            if (self.pendingSlice().len < 1 + need) {
                                if (!is_eof) return false;
                                return error.InvalidUtf8;
                            }
                            _ = utf8.decode(self.pendingSlice()[1..]) catch return error.InvalidUtf8;
                            try self.emitSlice("\\\\");
                            try self.emitSlice(self.pendingSlice()[1 .. 1 + need]);
                            self.consume(1 + need);
                            try self.recordRepair(.fix_escape, start, self.offset);
                        }
                    },
                }
            } else if (b == '"') {
                // Inside single or typographic quoted string: escape inner `"`
                try self.emitSlice("\\\"");
                self.consume(1);
            } else if (b < 0x20) {
                try self.emitEscapedControlChar(b, self.offset);
                self.consume(1);
            } else if (b < 0x80) {
                // Fast ASCII run inside string
                var run: usize = 1;
                while (run < self.pendingSlice().len) : (run += 1) {
                    const c = self.pendingSlice()[run];
                    if (c < 0x20 or c >= 0x80 or c == '\\' or c == '"' or c == '\'') break;
                }
                try self.emitSlice(self.pendingSlice()[0..run]);
                self.consume(run);
            } else {
                const need = utf8.sequenceLen(b) orelse return error.InvalidUtf8;
                if (self.pendingSlice().len < need) {
                    if (!is_eof) return false;
                    return error.InvalidUtf8;
                }
                const dec = utf8.decode(self.pendingSlice()) catch return error.InvalidUtf8;
                if (self.str_delim == .typographic_double and utf8.classifyTypographicQuote(dec.cp) == .double) {
                    const start = self.offset;
                    self.consume(dec.len);
                    try self.recordRepair(.normalize_quote, start, self.offset);
                    try self.emitByte('"');
                    self.sub = .none;
                    self.state = if (self.str_is_key) .object_colon else self.afterValueState();
                    return true;
                }
                if (self.str_delim == .typographic_single and utf8.classifyTypographicQuote(dec.cp) == .single) {
                    const start = self.offset;
                    self.consume(dec.len);
                    try self.recordRepair(.normalize_quote, start, self.offset);
                    try self.emitByte('"');
                    self.sub = .none;
                    self.state = if (self.str_is_key) .object_colon else self.afterValueState();
                    return true;
                }
                try self.emitSlice(self.pendingSlice()[0..dec.len]);
                self.consume(dec.len);
            }
        }

        if (is_eof) {
            if (!self.opts.allow_truncation) return error.UnterminatedString;
            try self.emitByte('"');
            self.summary.truncated = true;
            self.summary.completed = true;
            try self.recordRepair(.close_unterminated_string, self.offset, self.offset);
            self.sub = .none;
            self.state = if (self.str_is_key) .object_colon else self.afterValueState();
            return true;
        }
        return false;
    }

    fn pumpUnquotedKey(self: *StreamRepairer, is_eof: bool) Error!bool {
        while (self.pendingSlice().len > 0) {
            const cur = self.pendingSlice()[0];
            if (cur == ':' or cur == ',' or cur == '}' or cur == ']' or
                cur == '{' or cur == '[' or cur == '"' or cur == '\'' or
                cur == '/' or utf8.isJsonWhitespace(cur))
            {
                try self.emitByte('"');
                try self.recordRepair(.quote_key, self.token_start_offset, self.offset);
                self.sub = .none;
                self.state = .object_colon;
                return true;
            }
            if (cur < 0x20) return error.ExpectedKey;
            if (cur < 0x80) {
                if (cur == '\\') {
                    try self.emitSlice("\\\\");
                } else {
                    try self.emitByte(cur);
                }
                self.consume(1);
            } else {
                const need = utf8.sequenceLen(cur) orelse return error.InvalidUtf8;
                if (self.pendingSlice().len < need) {
                    if (!is_eof) return false;
                    return error.InvalidUtf8;
                }
                const dec = utf8.decode(self.pendingSlice()) catch return error.InvalidUtf8;
                if (utf8.isNonstandardWhitespace(dec.cp) or utf8.classifyTypographicQuote(dec.cp) != null) {
                    try self.emitByte('"');
                    try self.recordRepair(.quote_key, self.token_start_offset, self.offset);
                    self.sub = .none;
                    self.state = .object_colon;
                    return true;
                }
                try self.emitSlice(self.pendingSlice()[0..dec.len]);
                self.consume(dec.len);
            }
        }
        if (is_eof) {
            try self.emitByte('"');
            try self.recordRepair(.quote_key, self.token_start_offset, self.offset);
            self.sub = .none;
            self.state = .object_colon;
            return true;
        }
        return false;
    }

    fn pumpNumber(self: *StreamRepairer, is_eof: bool) Error!bool {
        // Scan until we hit a delimiter byte or EOF.
        var end: usize = 0;
        var found_delim = false;
        while (end < self.pendingSlice().len) : (end += 1) {
            const b = self.pendingSlice()[end];
            if (utf8.isJsonWhitespace(b) or b == ',' or b == ']' or b == '}' or
                b == '/' or b == '"' or b == '\'' or b == '{' or b == '[')
            {
                found_delim = true;
                break;
            }
            if (b >= 0x80) {
                found_delim = true;
                break;
            }
        }
        if (!found_delim and !is_eof) {
            if (self.pendingSlice().len >= self.opts.limits.max_stream_buffer) {
                return error.StreamBufferExceeded;
            }
            return false;
        }

        const tok = self.pendingSlice()[0..end];
        try self.emitNormalizedNumberOrUnquoted(tok);
        self.consume(end);
        self.sub = .none;
        self.state = self.afterValueState();
        return true;
    }

    fn emitNormalizedNumberOrUnquoted(self: *StreamRepairer, tok: []const u8) Error!void {
        const start_off = self.offset;
        var i: usize = 0;
        var normalized = false;
        var negative = false;

        if (i < tok.len and tok[i] == '-') {
            negative = true;
            i += 1;
        } else if (i < tok.len and tok[i] == '+') {
            normalized = true;
            i += 1;
        }
        if (i >= tok.len) return error.InvalidNumber;

        var int_start = i;
        var leading_dot = false;
        if (tok[i] == '.') {
            leading_dot = true;
            normalized = true;
        } else if (tok[i] >= '0' and tok[i] <= '9') {
            while (i < tok.len and tok[i] >= '0' and tok[i] <= '9') : (i += 1) {}
            while (int_start + 1 < i and tok[int_start] == '0') {
                int_start += 1;
                normalized = true;
            }
        } else {
            return error.InvalidNumber;
        }
        const int_end = i;

        var has_frac = false;
        var frac_start: usize = i;
        var frac_end: usize = i;
        var trailing_dot = false;
        if (i < tok.len and tok[i] == '.') {
            has_frac = true;
            i += 1;
            frac_start = i;
            while (i < tok.len and tok[i] >= '0' and tok[i] <= '9') : (i += 1) {}
            frac_end = i;
            if (frac_start == frac_end) {
                if (leading_dot) return error.InvalidNumber;
                trailing_dot = true;
                normalized = true;
            }
        }

        var exp_start: usize = i;
        var exp_end: usize = i;
        if (i < tok.len and (tok[i] == 'e' or tok[i] == 'E')) {
            exp_start = i;
            i += 1;
            if (i < tok.len and (tok[i] == '+' or tok[i] == '-')) i += 1;
            const digits_start = i;
            while (i < tok.len and tok[i] >= '0' and tok[i] <= '9') : (i += 1) {}
            if (i == digits_start) return error.InvalidNumber;
            exp_end = i;
        }

        if (i < tok.len) {
            if (self.opts.policy == .permissive) {
                try self.emitQuotedUnquotedSlice(tok, start_off);
                return;
            }
            return error.InvalidNumber;
        }

        if (negative) try self.emitByte('-');
        if (leading_dot) {
            try self.emitByte('0');
        } else {
            try self.emitSlice(tok[int_start..int_end]);
        }
        if (has_frac) {
            try self.emitByte('.');
            if (trailing_dot) {
                try self.emitByte('0');
            } else {
                try self.emitSlice(tok[frac_start..frac_end]);
            }
        }
        if (exp_end > exp_start) {
            try self.emitSlice(tok[exp_start..exp_end]);
        }

        if (normalized) {
            try self.recordRepair(.normalize_number, start_off, start_off + tok.len);
        }
    }

    fn pumpWordValue(self: *StreamRepairer, is_eof: bool) Error!bool {
        // Match exact JSON / Python keywords at identifier boundaries first,
        // matching whole-input Engine.parseLiteralOrUnquotedValue.
        const buf = self.pendingSlice();
        const Kw = struct { kw: []const u8, out: []const u8, py: bool };
        const all_kw = [_]Kw{
            .{ .kw = "true", .out = "true", .py = false },
            .{ .kw = "false", .out = "false", .py = false },
            .{ .kw = "null", .out = "null", .py = false },
            .{ .kw = "True", .out = "true", .py = true },
            .{ .kw = "False", .out = "false", .py = true },
            .{ .kw = "None", .out = "null", .py = true },
        };
        const kw_candidates: []const Kw = if (self.opts.policy == .permissive) &all_kw else all_kw[0..3];

        for (kw_candidates) |c| {
            if (buf.len <= c.kw.len and std.mem.startsWith(u8, c.kw, buf)) {
                if (!is_eof) return false;
            }
            if (buf.len >= c.kw.len and std.mem.eql(u8, buf[0..c.kw.len], c.kw)) {
                if (buf.len == c.kw.len and !is_eof) return false;
                if (buf.len == c.kw.len or !isIdentContinue(buf[c.kw.len])) {
                    const start_off = self.offset;
                    try self.emitSlice(c.out);
                    self.consume(c.kw.len);
                    if (c.py) {
                        try self.recordRepair(.convert_python_literal, start_off, self.offset);
                    }
                    self.sub = .none;
                    self.state = self.afterValueState();
                    return true;
                }
            }
        }

        var end: usize = 0;
        var found_delim = false;
        while (end < self.pendingSlice().len) {
            const b = self.pendingSlice()[end];
            if (b == ',' or b == '}' or b == ']' or b == '\n' or b == '\r') {
                found_delim = true;
                break;
            }
            if (b == '/' and end + 1 < self.pendingSlice().len and
                (self.pendingSlice()[end + 1] == '/' or self.pendingSlice()[end + 1] == '*'))
            {
                found_delim = true;
                break;
            }
            if (self.opts.policy == .conservative and (utf8.isJsonWhitespace(b) or b == '{' or b == '[' or b == '"' or b == '\'')) {
                found_delim = true;
                break;
            }
            if (b < 0x20 and b != '\t') {
                found_delim = true;
                break;
            }
            if (b < 0x80) {
                end += 1;
            } else {
                const need = utf8.sequenceLen(b) orelse return error.InvalidUtf8;
                if (end + need > self.pendingSlice().len) {
                    if (!is_eof) return false;
                    return error.InvalidUtf8;
                }
                _ = utf8.decode(self.pendingSlice()[end..]) catch return error.InvalidUtf8;
                end += need;
            }
        }
        if (!found_delim and !is_eof) {
            if (self.pendingSlice().len >= self.opts.limits.max_stream_buffer) {
                return error.StreamBufferExceeded;
            }
            return false;
        }

        var trimmed = end;
        while (trimmed > 0 and (self.pendingSlice()[trimmed - 1] == ' ' or self.pendingSlice()[trimmed - 1] == '\t')) {
            trimmed -= 1;
        }
        const tok = self.pendingSlice()[0..trimmed];
        const start_off = self.offset;

        if (std.mem.eql(u8, tok, "true")) {
            try self.emitSlice("true");
        } else if (std.mem.eql(u8, tok, "false")) {
            try self.emitSlice("false");
        } else if (std.mem.eql(u8, tok, "null")) {
            try self.emitSlice("null");
        } else if (self.opts.policy == .permissive) {
            if (std.mem.eql(u8, tok, "True")) {
                try self.emitSlice("true");
                try self.recordRepair(.convert_python_literal, start_off, start_off + tok.len);
            } else if (std.mem.eql(u8, tok, "False")) {
                try self.emitSlice("false");
                try self.recordRepair(.convert_python_literal, start_off, start_off + tok.len);
            } else if (std.mem.eql(u8, tok, "None")) {
                try self.emitSlice("null");
                try self.recordRepair(.convert_python_literal, start_off, start_off + tok.len);
            } else if (tok.len > 0) {
                try self.emitQuotedUnquotedSlice(tok, start_off);
            } else {
                return error.InvalidLiteral;
            }
        } else {
            return error.InvalidLiteral;
        }

        self.consume(end);
        self.sub = .none;
        self.state = self.afterValueState();
        return true;
    }

    fn emitQuotedUnquotedSlice(self: *StreamRepairer, tok: []const u8, start_off: usize) Error!void {
        try self.emitByte('"');
        for (tok, 0..) |b, idx| {
            if (b == '"') {
                try self.emitSlice("\\\"");
            } else if (b == '\\') {
                try self.emitSlice("\\\\");
            } else if (b < 0x20) {
                try self.emitEscapedControlChar(b, start_off + idx);
            } else {
                try self.emitByte(b);
            }
        }
        try self.emitByte('"');
        try self.recordRepair(.quote_value, start_off, start_off + tok.len);
    }

    fn emitEscapedControlChar(self: *StreamRepairer, b: u8, idx: usize) Error!void {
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

    fn closeOpenContainers(self: *StreamRepairer) Error!void {
        self.summary.truncated = true;
        while (self.frames.items.len > 0) {
            const frame = self.frames.pop().?;
            const closing: u8 = switch (frame) {
                .object => '}',
                .array => ']',
            };
            try self.emitByte(closing);
            self.summary.completed = true;
            try self.recordRepair(.close_unterminated_container, self.offset, self.offset);
        }
    }

    const TriCheck = enum { yes, no, need_more };

    fn checkObjectKeyStart(self: *const StreamRepairer, is_eof: bool) TriCheck {
        const b = self.pendingSlice()[0];
        if (b == '"' or b == '\'' or isIdentStart(b)) return .yes;
        if (b >= 0x80) {
            const need = utf8.sequenceLen(b) orelse return .no;
            if (self.pendingSlice().len < need) return if (is_eof) .no else .need_more;
            const dec = utf8.decode(self.pendingSlice()) catch return .no;
            if (utf8.classifyTypographicQuote(dec.cp) != null) return .yes;
            return if (!utf8.isNonstandardWhitespace(dec.cp)) .yes else .no;
        }
        return .no;
    }

    fn checkUnambiguousValueStart(self: *const StreamRepairer, is_eof: bool) TriCheck {
        const buf = self.pendingSlice();
        const b = buf[0];
        if (b == '{' or b == '[' or b == '"' or b == '\'' or
            b == '-' or b == '+' or b == '.' or (b >= '0' and b <= '9'))
        {
            return .yes;
        }
        if (b >= 0x80) {
            const need = utf8.sequenceLen(b) orelse return .no;
            if (buf.len < need) return if (is_eof) .no else .need_more;
            const dec = utf8.decode(buf) catch return .no;
            return if (utf8.classifyTypographicQuote(dec.cp) != null) .yes else .no;
        }
        if (b == 't' or b == 'f' or b == 'n' or
            (self.opts.policy == .permissive and (b == 'T' or b == 'F' or b == 'N')))
        {
            if (buf.len < 5 and !is_eof) return .need_more;
            if (buf.len >= 4 and std.mem.eql(u8, buf[0..4], "true")) return .yes;
            if (buf.len >= 5 and std.mem.eql(u8, buf[0..5], "false")) return .yes;
            if (buf.len >= 4 and std.mem.eql(u8, buf[0..4], "null")) return .yes;
            if (self.opts.policy == .permissive) {
                if (buf.len >= 4 and std.mem.eql(u8, buf[0..4], "True")) return .yes;
                if (buf.len >= 5 and std.mem.eql(u8, buf[0..5], "False")) return .yes;
                if (buf.len >= 4 and std.mem.eql(u8, buf[0..4], "None")) return .yes;
            }
        }
        return .no;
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

inline fn isIdentStart(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_' or b == '$';
}

inline fn isIdentContinue(b: u8) bool {
    return isIdentStart(b) or (b >= '0' and b <= '9') or b == '-' or b == '.';
}

test "streaming repairer produces identical output across 1-byte and varied chunk sizes" {
    const alloc = std.testing.allocator;
    const repair_mod = @import("repair.zig");

    const inputs = [_][]const u8{
        "{name: 'Alice', age: +25, items: [1, 2, 3,],}",
        "\xEF\xBB\xBF// leading comment\n{\"utf8\": \"café 😀\\u0041\", /* block */ key: \"line1\nline2\"}",
        "{\"a\" \"b\" \"c\": .5}",
    };

    for (inputs) |input| {
        const expected = try repair_mod.repair(alloc, input);
        defer alloc.free(expected);

        const chunk_sizes = [_]usize{ 1, 2, 3, 5, 7, 16, 64 };
        for (chunk_sizes) |cs| {
            var aw: std.Io.Writer.Allocating = .init(alloc);
            defer aw.deinit();

            var sr = StreamRepairer.init(alloc, &aw.writer, .{});
            defer sr.deinit();

            var pos: usize = 0;
            while (pos < input.len) {
                const end = @min(input.len, pos + cs);
                try sr.feed(input[pos..end]);
                pos = end;
            }
            _ = try sr.finish();

            try std.testing.expectEqualStrings(expected, aw.written());
            try std.testing.expect(try std.json.Scanner.validate(alloc, aw.written()));
        }
    }
}

test "streaming repairer handles chunked truncation, markdown fences, and ndjson" {
    const alloc = std.testing.allocator;

    // 1. Truncated stream in 2-byte chunks
    {
        const input = "{\"items\": [1, 2, \"hello";
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = StreamRepairer.init(alloc, &aw.writer, .{ .allow_truncation = true });
        defer sr.deinit();

        var pos: usize = 0;
        while (pos < input.len) {
            const end = @min(input.len, pos + 2);
            try sr.feed(input[pos..end]);
            pos = end;
        }
        const sum = try sr.finish();
        try std.testing.expect(sum.truncated);
        try std.testing.expect(sum.completed);
        try std.testing.expectEqualStrings("{\"items\": [1, 2, \"hello\"]}", aw.written());
    }

    // 2. Markdown fence + Python literals in 3-byte chunks
    {
        const input = "Result:\n```json\n{ok: True, empty: None}\n```";
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = StreamRepairer.init(alloc, &aw.writer, .{ .policy = .permissive });
        defer sr.deinit();

        var pos: usize = 0;
        while (pos < input.len) {
            const end = @min(input.len, pos + 3);
            try sr.feed(input[pos..end]);
            pos = end;
        }
        _ = try sr.finish();
        try std.testing.expectEqualStrings("{\"ok\": true, \"empty\": null}", aw.written());
    }

    // 3. NDJSON in 4-byte chunks
    {
        const input = "{\"a\": 1}\n{\"b\": 2}";
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = StreamRepairer.init(alloc, &aw.writer, .{ .ndjson = .array });
        defer sr.deinit();

        var pos: usize = 0;
        while (pos < input.len) {
            const end = @min(input.len, pos + 4);
            try sr.feed(input[pos..end]);
            pos = end;
        }
        _ = try sr.finish();
        try std.testing.expectEqualStrings("[{\"a\": 1}, {\"b\": 2}]", aw.written());
    }
}

test "streaming repairer streams large strings without buffering entire document" {
    const alloc = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    // Very small stream buffer (128 bytes), yet a 4096-byte string streams cleanly!
    var sr = StreamRepairer.init(alloc, &aw.writer, .{
        .limits = .{ .max_stream_buffer = 128 },
    });
    defer sr.deinit();

    try sr.feed("{msg: '");
    const block: [64]u8 = @splat('a');
    for (0..64) |_| {
        try sr.feed(&block);
    }
    try sr.feed("'}");
    const sum = try sr.finish();
    try std.testing.expectEqual(@as(usize, 4096 + 11), sum.output_bytes);
    try std.testing.expect(try std.json.Scanner.validate(alloc, aw.written()));
}
