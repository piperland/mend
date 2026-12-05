const std = @import("std");
const mend = @import("mend");

// Reference compatibility corpus comparing mend against established behavior in
// josdejong/jsonrepair (ISC) and mangiucugna/json_repair (MIT).
// Differences are explicitly classified as:
// - intentional_conservative: rejected by default conservative policy, supported via opt-in
// - documented_policy_difference: deliberately rejected to avoid silent semantic fabrication

test "compatibility: shared conservative syntactic repairs" {
    const alloc = std.testing.allocator;
    const Case = struct { in: []const u8, out: []const u8 };
    const cases = [_]Case{
        // Unquoted keys
        .{ .in = "{a: 1, b_2: 2, $c: 3}", .out = "{\"a\": 1, \"b_2\": 2, \"$c\": 3}" },
        // Single-quoted strings with embedded double quotes and escaped single quotes
        .{ .in = "{'msg': 'say \"hi\" and it\\'s ok'}", .out = "{\"msg\": \"say \\\"hi\\\" and it's ok\"}" },
        // Typographic / smart quotes
        .{ .in = "{\xE2\x80\x9Ckey\xE2\x80\x9D: \xE2\x80\x98val\xE2\x80\x99}", .out = "{\"key\": \"val\"}" },
        // Trailing commas in nested objects & arrays
        .{ .in = "{\"a\": [1, 2,], \"b\": {\"c\": 3,},}", .out = "{\"a\": [1, 2], \"b\": {\"c\": 3}}" },
        // Missing commas
        .{ .in = "{\"a\": 1 \"b\": 2 \"c\": [3 4 5]}", .out = "{\"a\": 1, \"b\": 2, \"c\": [3, 4, 5]}" },
        // Unambiguous missing colons
        .{ .in = "{\"a\" 1, \"b\" [2, 3], \"c\" {\"d\" true}}", .out = "{\"a\": 1, \"b\": [2, 3], \"c\": {\"d\": true}}" },
        // JS single-line and multi-line comments
        .{ .in = "/* top */\n{\"a\": 1 // inline\n, \"b\": /* mid */ 2}", .out = "{\"a\": 1, \"b\": 2}" },
        // UTF-8 BOM
        .{ .in = "\xEF\xBB\xBF[1, 2, 3]", .out = "[1, 2, 3]" },
        // Nonstandard Unicode whitespace (NBSP, ideographic space)
        .{ .in = "{\xC2\xA0\"a\":\xE3\x80\x801}", .out = "{\"a\": 1}" },
        // Numeric normalization without value alteration
        .{ .in = "[+1, .25, 3., 007, -00.5]", .out = "[1, 0.25, 3.0, 7, -0.5]" },
    };

    for (cases) |c| {
        const out = try mend.repair(alloc, c.in);
        defer alloc.free(out);
        try std.testing.expectEqualStrings(c.out, out);
        try std.testing.expect(try std.json.Scanner.validate(alloc, out));
    }
}

test "compatibility: intentional conservative vs permissive opt-in" {
    const alloc = std.testing.allocator;

    // Python literals: rejected in conservative, supported in permissive.
    try std.testing.expectError(error.InvalidLiteral, mend.repair(alloc, "[True, False, None]"));
    {
        var res = try mend.repairWithOptions(alloc, "[True, False, None]", .{ .policy = .permissive });
        defer res.deinit();
        try std.testing.expectEqualStrings("[true, false, null]", res.output);
    }

    // Markdown code fences: rejected in conservative, supported in permissive.
    try std.testing.expectError(error.InvalidLiteral, mend.repair(alloc, "```json\n{\"a\": 1}\n```"));
    {
        var res = try mend.repairWithOptions(alloc, "```json\n{\"a\": 1}\n```", .{ .policy = .permissive });
        defer res.deinit();
        try std.testing.expectEqualStrings("{\"a\": 1}", res.output);
    }

    // Unquoted string values: rejected in conservative, supported in permissive.
    try std.testing.expectError(error.InvalidLiteral, mend.repair(alloc, "{\"env\": production}"));
    {
        var res = try mend.repairWithOptions(alloc, "{\"env\": production}", .{ .policy = .permissive });
        defer res.deinit();
        try std.testing.expectEqualStrings("{\"env\": \"production\"}", res.output);
    }

    // Concatenated strings: rejected in conservative, supported in permissive.
    try std.testing.expectError(error.UnexpectedToken, mend.repair(alloc, "{\"s\": \"a\" + \"b\"}"));
    {
        var res = try mend.repairWithOptions(alloc, "{\"s\": \"a\" + \"b\"}", .{ .policy = .permissive });
        defer res.deinit();
        try std.testing.expectEqualStrings("{\"s\": \"ab\"}", res.output);
    }

    // Truncated containers: rejected by default, completed only with allow_truncation = true.
    try std.testing.expectError(error.UnexpectedEndOfInput, mend.repair(alloc, "{\"a\": [1, 2"));
    {
        var res = try mend.repairWithOptions(alloc, "{\"a\": [1, 2", .{ .allow_truncation = true });
        defer res.deinit();
        try std.testing.expectEqualStrings("{\"a\": [1, 2]}", res.output);
        try std.testing.expect(res.summary.truncated);
        try std.testing.expect(res.summary.completed);
    }
}

test "compatibility: documented policy differences (no semantic fabrication, preserve duplicates)" {
    const alloc = std.testing.allocator;

    // Policy difference vs Python json_repair: NEVER invent null/"" for missing object values.
    try std.testing.expectError(
        error.UnexpectedEndOfInput,
        mend.repairWithOptions(alloc, "{\"a\": 1, \"b\":", .{ .policy = .permissive, .allow_truncation = true }),
    );
    try std.testing.expectError(
        error.UnexpectedEndOfInput,
        mend.repairWithOptions(alloc, "{\"a\": 1, \"b\"", .{ .policy = .permissive, .allow_truncation = true }),
    );

    // Policy difference vs Python json_repair: NEVER invent exponent digits for truncated numbers.
    try std.testing.expectError(
        error.InvalidNumber,
        mend.repairWithOptions(alloc, "{\"n\": 1e}", .{ .policy = .permissive, .allow_truncation = true }),
    );

    // Duplicate keys MUST be preserved byte-for-byte on valid JSON and retained on repaired JSON.
    const dup_valid = "{\"k\": 1, \"k\": 2}";
    const dup_out = try mend.repair(alloc, dup_valid);
    defer alloc.free(dup_out);
    try std.testing.expectEqualStrings(dup_valid, dup_out);

    const dup_malformed = "{k: 1, k: 2,}";
    const dup_repaired = try mend.repair(alloc, dup_malformed);
    defer alloc.free(dup_repaired);
    try std.testing.expectEqualStrings("{\"k\": 1, \"k\": 2}", dup_repaired);
}
