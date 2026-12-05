const std = @import("std");
const mend = @import("mend");

test "integration: LLM markdown-fenced tool call with Python literals and trailing commas" {
    const alloc = std.testing.allocator;
    const raw =
        \\Sure! Here is the tool call payload:
        \\```json
        \\{
        \\  tool: 'search_docs',
        \\  arguments: {
        \\    query: "zig 0.17 std.Io.Writer",
        \\    include_examples: True,
        \\    limit: 10,
        \\    filter: None,
        \\  },
        \\}
        \\```
        \\Let me know if you need anything else.
    ;

    var res = try mend.repairWithOptions(alloc, raw, .{
        .policy = .permissive,
        .collect_diagnostics = true,
    });
    defer res.deinit();

    try std.testing.expect(res.summary.repaired);
    try std.testing.expect(!res.summary.truncated);
    try std.testing.expect(!res.summary.completed);
    try std.testing.expect(res.diagnostics.len > 0);
    try std.testing.expect(try std.json.Scanner.validate(alloc, res.output));

    // Verify semantic content via std.json.parseFromSlice
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, res.output, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("search_docs", obj.get("tool").?.string);
    const args = obj.get("arguments").?.object;
    try std.testing.expect(args.get("include_examples").?.bool);
    try std.testing.expectEqual(@as(i64, 10), args.get("limit").?.integer);
    try std.testing.expect(args.get("filter").? == .null);
}

test "integration: LLM tool call with unescaped newlines and tabs in code string" {
    const alloc = std.testing.allocator;
    const raw = "{\"name\": \"write_file\", \"content\": \"const x = 1;\n\tconst y = 2;\"}";
    const repaired = try mend.repair(alloc, raw);
    defer alloc.free(repaired);

    try std.testing.expectEqualStrings(
        "{\"name\": \"write_file\", \"content\": \"const x = 1;\\n\\tconst y = 2;\"}",
        repaired,
    );
    try std.testing.expect(try std.json.Scanner.validate(alloc, repaired));
}

test "integration: JSONC configuration recovery" {
    const alloc = std.testing.allocator;
    const raw =
        \\\xEF\xBB\xBF// Application config
        \\{
        \\  /* server settings */
        \\  host: "127.0.0.1",
        \\  port: 8080,
        \\  tls: {
        \\    enabled: false,
        \\  },
        \\}
    ;
    // Strip the literal \xEF in the multiline string? No, test real BOM bytes explicitly:
    const bom_raw = "\xEF\xBB\xBF" ++ raw[12..];
    var res = try mend.repairWithOptions(alloc, bom_raw, .{ .collect_diagnostics = true });
    defer res.deinit();

    try std.testing.expect(try std.json.Scanner.validate(alloc, res.output));
    try std.testing.expect(res.summary.repaired);
    try std.testing.expectEqual(mend.RepairKind.strip_bom, res.diagnostics[0].kind);
}

test "integration: API JSONP response" {
    const alloc = std.testing.allocator;
    const raw = "jsonpCallback({status: 'ok', count: 42, items: [1, 2, 3,]});";
    var res = try mend.repairWithOptions(alloc, raw, .{ .policy = .permissive });
    defer res.deinit();

    try std.testing.expectEqualStrings(
        "{\"status\": \"ok\", \"count\": 42, \"items\": [1, 2, 3]}",
        res.output,
    );
    try std.testing.expect(try std.json.Scanner.validate(alloc, res.output));
}

test "integration: NDJSON ingestion log stream" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"ts": 1001, "level": "info", "msg": "boot"}
        \\{"ts": 1002, "level": "warn", "msg": "retry",}
        \\{ts: 1003, level: 'error', msg: 'timeout'}
    ;
    var res = try mend.repairWithOptions(alloc, raw, .{ .ndjson = .array });
    defer res.deinit();
    try std.testing.expect(try std.json.Scanner.validate(alloc, res.output));

    // Verify streaming produces identical output
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var sr = mend.StreamRepairer.init(alloc, &aw.writer, .{ .ndjson = .array });
    defer sr.deinit();
    var i: usize = 0;
    while (i < raw.len) {
        const end = @min(raw.len, i + 7);
        try sr.feed(raw[i..end]);
        i = end;
    }
    _ = try sr.finish();
    try std.testing.expectEqualStrings(res.output, aw.written());
}

test "integration: repairToWriter fast path uses zero heap allocations for valid JSON" {
    const valid = "{\"id\": 123, \"tags\": [\"a\", \"b\"], \"ok\": true}";
    var buf: [256]u8 = undefined;
    var fw = std.Io.Writer.fixed(&buf);

    // std.testing.failing_allocator fails on ANY allocation!
    const summary = try mend.repairToWriter(std.testing.failing_allocator, valid, &fw, .{});
    try std.testing.expect(!summary.repaired);
    try std.testing.expectEqual(@as(usize, 0), summary.repair_count);
    try std.testing.expectEqualStrings(valid, fw.buffered());
}

test "integration: independent streaming instances do not interfere" {
    const alloc = std.testing.allocator;
    var aw1: std.Io.Writer.Allocating = .init(alloc);
    defer aw1.deinit();
    var aw2: std.Io.Writer.Allocating = .init(alloc);
    defer aw2.deinit();

    var s1 = mend.StreamRepairer.init(alloc, &aw1.writer, .{ .policy = .conservative });
    defer s1.deinit();
    var s2 = mend.StreamRepairer.init(alloc, &aw2.writer, .{ .policy = .permissive, .allow_truncation = true });
    defer s2.deinit();

    try s1.feed("{a: 'one', ");
    try s2.feed("```json\n{x: True, ");
    try s1.feed("b: [1, 2,]}");
    try s2.feed("y: [10, 20");

    const sum1 = try s1.finish();
    const sum2 = try s2.finish();

    try std.testing.expect(!sum1.truncated);
    try std.testing.expect(sum2.truncated);
    try std.testing.expect(sum2.completed);
    try std.testing.expectEqualStrings("{\"a\": \"one\", \"b\": [1, 2]}", aw1.written());
    try std.testing.expectEqualStrings("{\"x\": true, \"y\": [10, 20]}", aw2.written());
}
