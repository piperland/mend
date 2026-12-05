const std = @import("std");
const mend = @import("mend");

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buf: [256]u8 = undefined;
    const len: usize = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..len]);
    const input = buf[0..len];

    const opts: mend.Options = .{
        .policy = .permissive,
        .allow_truncation = true,
        .limits = .{
            .max_input_bytes = 1024,
            .max_output_bytes = 2048,
            .max_depth = 32,
            .max_repairs = 256,
        },
    };

    if (mend.repairWithOptions(alloc, input, opts)) |res_val| {
        var res = res_val;
        defer res.deinit();
        try std.testing.expect(try std.json.Scanner.validate(alloc, res.output));
    } else |_| {}
}

test "fuzz: native std.testing.fuzz target" {
    try std.testing.fuzz({}, fuzzOne, .{});
}
