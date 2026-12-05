const std = @import("std");
const mend = @import("mend");

test "regression: malformed numbers and edge-case numerics" {
    const alloc = std.testing.allocator;

    const bad_numbers = [_][]const u8{
        "-",
        "+",
        ".",
        "-.",
        "+.",
        "1e",
        "1e+",
        "1e-",
        "1E",
        "123abc",
        "--1",
        "++1",
        "1.2.3",
    };
    for (bad_numbers) |bad| {
        try std.testing.expectError(error.InvalidNumber, mend.repair(alloc, bad));
    }

    const good_numbers = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "000", .out = "0" },
        .{ .in = "-000", .out = "-0" },
        .{ .in = "+0", .out = "0" },
        .{ .in = "00.5", .out = "0.5" },
        .{ .in = "-.5", .out = "-0.5" },
        .{ .in = "5.", .out = "5.0" },
        .{ .in = "-5.", .out = "-5.0" },
        .{ .in = "1.e2", .out = "1.0e2" },
    };
    for (good_numbers) |c| {
        const out = try mend.repair(alloc, c.in);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(c.out, out);
        try std.testing.expect(try std.json.Scanner.validate(alloc, out));
    }
}

test "regression: invalid escapes and invalid UTF-8" {
    const alloc = std.testing.allocator;

    // Invalid UTF-8 must be rejected
    try std.testing.expectError(error.InvalidUtf8, mend.repair(alloc, "\"\xFF\xFE\""));
    try std.testing.expectError(error.InvalidUtf8, mend.repair(alloc, "\"\xED\xA0\x80\"")); // UTF-8 surrogate
    try std.testing.expectError(error.InvalidUtf8, mend.repair(alloc, "\"\xC0\xAF\"")); // overlong

    // Trailing lone backslash at EOF must fail
    try std.testing.expectError(error.InvalidEscape, mend.repair(alloc, "\"abc\\"));
    try std.testing.expectError(
        error.InvalidEscape,
        mend.repairWithOptions(alloc, "\"abc\\", .{ .allow_truncation = true }),
    );

    // Invalid \u and \x escapes are deterministically escaped without losing data
    const r1 = try mend.repair(alloc, "\"\\u12z\\xGG\\a\"");
    defer alloc.free(r1);
    try std.testing.expectEqualStrings("\"\\\\u12z\\\\xGG\\\\a\"", r1);
    try std.testing.expect(try std.json.Scanner.validate(alloc, r1));
}

test "regression: deep nesting boundary at exact max_depth" {
    const alloc = std.testing.allocator;
    const depth = 64;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    for (0..depth) |_| try buf.append(alloc, '[');
    try buf.append(alloc, '1');
    for (0..depth) |_| try buf.append(alloc, ']');

    // Exact max_depth succeeds
    var ok = try mend.repairWithOptions(alloc, buf.items, .{ .limits = .{ .max_depth = depth } });
    defer ok.deinit();
    try std.testing.expectEqualStrings(buf.items, ok.output);

    // max_depth - 1 fails with MaxDepthExceeded
    try std.testing.expectError(
        error.MaxDepthExceeded,
        mend.repairWithOptions(alloc, buf.items, .{ .limits = .{ .max_depth = depth - 1 } }),
    );
}

test "regression: diagnostic cap sets diagnostics_truncated without failing" {
    const alloc = std.testing.allocator;
    var res = try mend.repairWithOptions(alloc, "{a: '1', b: '2', c: '3',}", .{
        .collect_diagnostics = true,
        .limits = .{ .max_diagnostics = 2 },
    });
    defer res.deinit();

    try std.testing.expectEqual(@as(usize, 2), res.diagnostics.len);
    try std.testing.expect(res.summary.diagnostics_truncated);
    try std.testing.expect(res.summary.repair_count > 2);
}

test "regression: StreamRepairer allocation failure safety" {
    const TestCtx = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var out_buf: [256]u8 = undefined;
            var fw = std.Io.Writer.fixed(&out_buf);

            var sr = mend.StreamRepairer.init(allocator, &fw, .{
                .policy = .permissive,
                .allow_truncation = true,
                .collect_diagnostics = true,
            });
            defer sr.deinit();

            const raw = "```json\n{a: True, b: [1, 2, 'hi";
            var i: usize = 0;
            while (i < raw.len) {
                const end = @min(raw.len, i + 3);
                try sr.feed(raw[i..end]);
                i = end;
            }
            _ = try sr.finish();
            try std.testing.expectEqualStrings("{\"a\": true, \"b\": [1, 2, \"hi\"]}", fw.buffered());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, TestCtx.run, .{});
}

test "regression: UTF-16 surrogate pair validation and rejection across all APIs" {
    const alloc = std.testing.allocator;

    // Valid surrogate pair (😀 = U+1F600) is accepted and preserved byte-for-byte
    const valid_pair = "\"\\uD83D\\uDE00\"";
    try std.testing.expect(mend.isValidJson(valid_pair, 128));
    const repaired_pair = try mend.repair(alloc, valid_pair);
    defer alloc.free(repaired_pair);
    try std.testing.expectEqualStrings(valid_pair, repaired_pair);
    try std.testing.expect(try std.json.Scanner.validate(alloc, repaired_pair));

    // Valid surrogate pair across 1-byte streaming chunks
    {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = mend.StreamRepairer.init(alloc, &aw.writer, .{});
        defer sr.deinit();
        for (valid_pair) |b| try sr.feed(&.{b});
        _ = try sr.finish();
        try std.testing.expectEqualStrings(valid_pair, aw.written());
    }

    // Unpaired or reversed surrogates must be rejected consistently
    const bad_surrogates = [_][]const u8{
        "\"\\uD800\"",
        "\"\\uDC00\"",
        "\"\\uD800\\u0041\"",
        "\"\\uDC00\\uD800\"",
    };
    for (bad_surrogates) |bad| {
        try std.testing.expect(!mend.isValidJson(bad, 128));
        try std.testing.expectError(error.InvalidEscape, mend.repair(alloc, bad));

        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = mend.StreamRepairer.init(alloc, &aw.writer, .{});
        defer sr.deinit();
        var err_hit = false;
        for (bad) |b| {
            sr.feed(&.{b}) catch |e| {
                try std.testing.expectEqual(error.InvalidEscape, e);
                err_hit = true;
                break;
            };
        }
        if (!err_hit) {
            try std.testing.expectError(error.InvalidEscape, sr.finish());
        }
    }
}

test "regression: ambiguous multi-payload prose and bracketed prose are rejected" {
    const alloc = std.testing.allocator;
    const opts: mend.Options = .{ .policy = .permissive };

    const ambiguous = [_][]const u8{
        "Option 1: {\"a\": 1} Option 2: {\"b\": 2}",
        "Note [1]: {\"a\": 1}",
        "```json\n{\"a\": 1}\n```\n```json\n{\"b\": 2}\n```",
    };

    for (ambiguous) |input| {
        try std.testing.expectError(error.TrailingTokens, mend.repairWithOptions(alloc, input, opts));

        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = mend.StreamRepairer.init(alloc, &aw.writer, opts);
        defer sr.deinit();
        var saw_err = false;
        var pos: usize = 0;
        while (pos < input.len) {
            const end = @min(input.len, pos + 3);
            sr.feed(input[pos..end]) catch |e| {
                try std.testing.expectEqual(error.TrailingTokens, e);
                saw_err = true;
                break;
            };
            pos = end;
        }
        if (!saw_err) {
            try std.testing.expectError(error.TrailingTokens, sr.finish());
        }
    }
}

test "regression: ambiguous missing separators are rejected" {
    const alloc = std.testing.allocator;
    // Number directly following object value is not a valid object key
    try std.testing.expectError(error.UnexpectedToken, mend.repair(alloc, "{\"a\": 1 2}"));
    // Unquoted non-literal after key without colon is ambiguous in conservative mode
    try std.testing.expectError(error.ExpectedColon, mend.repair(alloc, "{\"a\" b}"));
}

test "regression: streaming buffer limit, partial output before error, and diagnostic spans" {
    const alloc = std.testing.allocator;

    // 1. Large scalar token exceeding max_stream_buffer returns StreamBufferExceeded
    {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = mend.StreamRepairer.init(alloc, &aw.writer, .{
            .limits = .{ .max_stream_buffer = 32 },
        });
        defer sr.deinit();
        const long_num: [64]u8 = @splat('1');
        try std.testing.expectError(error.StreamBufferExceeded, sr.feed(&long_num));
    }

    // 2. Partial bytes may be emitted before a later error; finish/feed error invalidates stream
    {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = mend.StreamRepairer.init(alloc, &aw.writer, .{});
        defer sr.deinit();
        try sr.feed("{\"ok\": true, ");
        try std.testing.expect(aw.written().len > 0);
        try std.testing.expectError(error.InvalidUtf8, sr.feed("\"\xFF\"}"));
    }

    // 3. StreamRepairer records accurate non-zero byte span for unquoted object keys
    {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = mend.StreamRepairer.init(alloc, &aw.writer, .{ .collect_diagnostics = true });
        defer sr.deinit();
        try sr.feed("{name: 1}");
        _ = try sr.finish();
        try std.testing.expectEqual(@as(usize, 1), sr.diagnostics().len);
        try std.testing.expectEqual(mend.RepairKind.quote_key, sr.diagnostics()[0].kind);
        try std.testing.expectEqual(@as(usize, 1), sr.diagnostics()[0].span.start);
        try std.testing.expectEqual(@as(usize, 5), sr.diagnostics()[0].span.end);
    }

    // 4. Resource limits enforced on repairToWriter
    {
        var out_buf: [64]u8 = undefined;
        var fw = std.Io.Writer.fixed(&out_buf);
        try std.testing.expectError(
            error.MaxDepthExceeded,
            mend.repairToWriter(alloc, "[[[1]]]", &fw, .{ .limits = .{ .max_depth = 2 } }),
        );
        try std.testing.expectError(
            error.OutputTooLarge,
            mend.repairToWriter(alloc, "{\"a\":1}", &fw, .{ .limits = .{ .max_output_bytes = 3 } }),
        );
    }
}
