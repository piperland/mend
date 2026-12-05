const std = @import("std");
const mend = @import("mend");

fn generateJson(
    alloc: std.mem.Allocator,
    rng: std.Random,
    buf: *std.ArrayList(u8),
    depth: usize,
    malform: bool,
) !void {
    const choice: u8 = if (depth >= 4) rng.intRangeAtMost(u8, 0, 3) else rng.intRangeAtMost(u8, 0, 5);
    switch (choice) {
        0 => {
            if (malform and rng.boolean()) {
                try buf.appendSlice(alloc, "True");
            } else {
                try buf.appendSlice(alloc, if (rng.boolean()) "true" else "false");
            }
        },
        1 => {
            if (malform and rng.boolean()) {
                try buf.appendSlice(alloc, "None");
            } else {
                try buf.appendSlice(alloc, "null");
            }
        },
        2 => {
            const n = rng.intRangeAtMost(i32, -9999, 9999);
            if (malform and n >= 0 and rng.boolean()) {
                try buf.append(alloc, '+');
            }
            var num_buf: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&num_buf, "{d}", .{n}) catch unreachable;
            try buf.appendSlice(alloc, s);
            if (malform and rng.uintLessThan(u8, 4) == 0) {
                try buf.append(alloc, '.');
            }
        },
        3 => {
            const single = malform and rng.boolean();
            try buf.append(alloc, if (single) '\'' else '"');
            const len = rng.intRangeAtMost(usize, 0, 12);
            for (0..len) |_| {
                const c = rng.intRangeAtMost(u8, 0, 10);
                switch (c) {
                    0 => try buf.appendSlice(alloc, if (malform) "\n" else "\\n"),
                    1 => try buf.appendSlice(alloc, "café"),
                    2 => try buf.appendSlice(alloc, "😀"),
                    3 => try buf.appendSlice(alloc, if (single) "\\'" else "\\\""),
                    else => try buf.append(alloc, 'a' + rng.intRangeAtMost(u8, 0, 25)),
                }
            }
            try buf.append(alloc, if (single) '\'' else '"');
        },
        4 => {
            try buf.append(alloc, '[');
            const count = rng.intRangeAtMost(usize, 0, 4);
            for (0..count) |idx| {
                if (idx > 0) {
                    if (!malform or rng.uintLessThan(u8, 4) != 0) {
                        try buf.appendSlice(alloc, ", ");
                    } else {
                        try buf.append(alloc, ' ');
                    }
                }
                try generateJson(alloc, rng, buf, depth + 1, malform);
            }
            if (malform and count > 0 and rng.boolean()) {
                try buf.append(alloc, ',');
            }
            try buf.append(alloc, ']');
        },
        5 => {
            try buf.append(alloc, '{');
            const count = rng.intRangeAtMost(usize, 0, 4);
            for (0..count) |idx| {
                if (idx > 0) {
                    if (!malform or rng.uintLessThan(u8, 4) != 0) {
                        try buf.appendSlice(alloc, ", ");
                    } else {
                        try buf.append(alloc, ' ');
                    }
                }
                const unquoted_key = malform and rng.boolean();
                if (!unquoted_key) try buf.append(alloc, '"');
                try buf.append(alloc, 'k');
                try buf.append(alloc, '0' + @as(u8, @intCast(idx)));
                if (!unquoted_key) try buf.append(alloc, '"');
                try buf.appendSlice(alloc, ": ");
                try generateJson(alloc, rng, buf, depth + 1, malform);
            }
            if (malform and count > 0 and rng.boolean()) {
                try buf.append(alloc, ',');
            }
            try buf.append(alloc, '}');
        },
        else => unreachable,
    }
}

test "property: valid JSON is preserved byte-for-byte across 250 generated documents" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5EED_CAFE_0001);
    const rng = prng.random();

    for (0..250) |_| {
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(alloc);
        try generateJson(alloc, rng, &doc, 0, false);

        var res = try mend.repairWithOptions(alloc, doc.items, .{ .collect_diagnostics = true });
        defer res.deinit();

        try std.testing.expectEqualStrings(doc.items, res.output);
        try std.testing.expect(!res.summary.repaired);
        try std.testing.expectEqual(@as(usize, 0), res.summary.repair_count);
        try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
        try std.testing.expect(try std.json.Scanner.validate(alloc, res.output));
    }
}

test "property: malformed repairs are valid JSON, idempotent, deterministic, and stream-equivalent" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5EED_CAFE_0002);
    const rng = prng.random();

    const opts: mend.Options = .{
        .policy = .permissive,
        .allow_truncation = false,
        .collect_diagnostics = true,
    };

    for (0..250) |_| {
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(alloc);
        try generateJson(alloc, rng, &doc, 0, true);

        // 1. First repair must succeed and yield strict RFC 8259 JSON.
        var r1 = try mend.repairWithOptions(alloc, doc.items, opts);
        defer r1.deinit();
        try std.testing.expect(try std.json.Scanner.validate(alloc, r1.output));

        // 2. Determinism: second run on same input yields identical output & summary.
        var r1_repeat = try mend.repairWithOptions(alloc, doc.items, opts);
        defer r1_repeat.deinit();
        try std.testing.expectEqualStrings(r1.output, r1_repeat.output);
        try std.testing.expectEqual(r1.summary.repair_count, r1_repeat.summary.repair_count);

        // 3. Idempotency: repairing the repaired output leaves it byte-for-byte unchanged!
        var r2 = try mend.repairWithOptions(alloc, r1.output, opts);
        defer r2.deinit();
        try std.testing.expectEqualStrings(r1.output, r2.output);
        try std.testing.expect(!r2.summary.repaired);
        try std.testing.expectEqual(@as(usize, 0), r2.summary.repair_count);

        // 4. Streaming equivalence with randomized chunk boundaries.
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        var sr = mend.StreamRepairer.init(alloc, &aw.writer, opts);
        defer sr.deinit();

        var pos: usize = 0;
        while (pos < doc.items.len) {
            const step = rng.intRangeAtMost(usize, 1, 9);
            const end = @min(doc.items.len, pos + step);
            try sr.feed(doc.items[pos..end]);
            pos = end;
        }
        _ = try sr.finish();
        try std.testing.expect(try std.json.Scanner.validate(alloc, aw.written()));

        // If input was repaired, whole-input and streaming emit identical canonical bytes.
        if (r1.summary.repaired) {
            try std.testing.expectEqualStrings(r1.output, aw.written());
        }
    }
}
