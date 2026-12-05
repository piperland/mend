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
